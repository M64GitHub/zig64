//! Runs a .sid file on zig64 and prints its SID writes in the format of VICE's sound device "dump":
//! <cycles since the last write> <register> <value>. The scripts in this folder build and use it.
const std = @import("std");
const C64 = @import("zig64");

const usage =
    \\play FILE.sid CYCLES [options]
    \\  --trace FROM:TO   print the instructions between these cycles instead (0 is the first one of the tune)
    \\  --kernal FILE     use this KERNAL instead of the built-in stub
    \\  --ram FILE        start with this RAM (64 KB, from $0800 on)
    \\  --cpu             no machine: only the CPU, until the program jumps to itself
    \\
;

const Options = struct {
    file: []const u8,
    cycles: u64,
    trace: ?[2]u64 = null,
    kernal: ?*const [0x2000]u8 = null,
    ram: ?[]const u8 = null,
    cpu: bool = false,
};

const Output = struct {
    writer: *std.Io.Writer,
    last: u64 = 0,
    voice3: Voice3 = .{},

    fn write(out: *Output, cycle: u64, reg: u16, value: u8) void {
        out.writer.print("{d} {d} {d}\n", .{ cycle - out.last, reg, value }) catch {};
        out.last = cycle;
    }

    fn onWrite(ctx: ?*anyopaque, cycle: u64, addr: u16, value: u8) void {
        const out: *Output = @ptrCast(@alignCast(ctx.?));
        if (addr & 0xFC00 != 0xD400) return;
        out.voice3.write(cycle, addr & 0x1F, value);
        out.write(cycle, addr & 0x1F, value);
    }

    fn onRead(ctx: ?*anyopaque, cycle: u64, addr: u16) u8 {
        const out: *Output = @ptrCast(@alignCast(ctx.?));
        return if (addr & 0xFC1F == 0xD41B) out.voice3.read(cycle) else 0;
    }
};

/// Just enough of the SID to answer $D41B: some tunes wait for it, and would stop without an error.
const Voice3 = struct {
    phase: u24 = 0,
    freq: u16 = 0,
    width: u12 = 0,
    control: u8 = 0,
    clock: u64 = 0,

    fn sync(v: *Voice3, cycle: u64) void {
        const reset = v.control & 0x08 != 0;
        v.phase = if (reset) 0 else v.phase +% @as(u24, @truncate((cycle - v.clock) *% v.freq));
        v.clock = cycle;
    }

    fn write(v: *Voice3, cycle: u64, reg: u16, value: u8) void {
        v.sync(cycle);
        switch (reg) {
            0x0E => v.freq = (v.freq & 0xFF00) | value,
            0x0F => v.freq = (v.freq & 0x00FF) | @as(u16, value) << 8,
            0x10 => v.width = (v.width & 0xF00) | value,
            0x11 => v.width = (v.width & 0x0FF) | @as(u12, value & 0x0F) << 8,
            0x12 => v.control = value,
            else => {},
        }
    }

    fn read(v: *Voice3, cycle: u64) u8 {
        v.sync(cycle);
        if (v.control & 0xF0 == 0) return 0;
        const falling = v.phase & 0x800000 != 0;
        const high = v.control & 0x08 != 0 or v.phase >> 12 >= v.width;
        var out: u8 = 0xFF;
        if (v.control & 0x10 != 0) out &= @truncate((if (falling) ~v.phase else v.phase) >> 15);
        if (v.control & 0x20 != 0) out &= @truncate(v.phase >> 16);
        if (v.control & 0x40 != 0 and !high) out = 0;
        return out;
    }
};

const Tune = struct {
    ntsc: bool,
    load: u16,
    init: u16,
    song: u8,
    data: []const u8,

    fn parse(file: []const u8) !Tune {
        if (file.len < 0x7E or !std.mem.eql(u8, file[1..4], "SID")) return error.NotASidFile;
        const word = struct {
            fn at(bytes: []const u8, i: usize) u16 {
                return std.mem.readInt(u16, bytes[i..][0..2], .big);
            }
        }.at;
        var data = file[word(file, 6)..];
        var load = word(file, 8);
        if (load == 0) {
            load = std.mem.readInt(u16, data[0..2], .little);
            data = data[2..];
        }
        const init = word(file, 10);
        return .{
            .ntsc = word(file, 4) >= 2 and word(file, 0x76) >> 2 & 3 == 2,
            .load = load,
            .init = if (init == 0) load else init,
            .song = @intCast(word(file, 0x10) - 1),
            .data = data,
        };
    }
};

pub fn main() !void {
    const gpa = std.heap.page_allocator;
    const options = parseArgs(gpa) catch |err| {
        std.debug.print("{s}\n{s}", .{ @errorName(err), usage });
        std.process.exit(2);
    };
    const tune = try Tune.parse(try std.fs.cwd().readFileAlloc(gpa, options.file, 1 << 20));
    const c64 = try C64.init(gpa, if (tune.ntsc) .ntsc else .pal, 0);

    var buffer: [1 << 16]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&buffer);
    defer stdout.interface.flush() catch {};
    var out = Output{ .writer = &stdout.interface };

    if (options.cpu) {
        @memcpy(c64.mem.data[tune.load..][0..tune.data.len], tune.data);
        c64.cpu.pc = tune.init;
        return runCpu(c64, &out);
    }
    c64.powerOn(.{
        .roms = .{ .kernal = options.kernal },
        .sid = .{ .ctx = &out, .write = Output.onWrite, .read = Output.onRead },
    });
    if (options.ram) |ram| @memcpy(c64.mem.data[0x0800..], ram[0x0800..0x10000]);
    @memcpy(c64.mem.data[tune.load..][0..tune.data.len], tune.data);
    c64.start(tune.init, tune.song);

    const begin = c64.machine.?.clock;
    if (options.trace) |range| return trace(c64, begin, range);
    const stop = c64.runUntil(begin + options.cycles);
    if (stop != .cycle) std.debug.print("{t} at ${X:0>4}, cycle {d}\n", .{ stop, c64.cpu.pc, c64.machine.?.clock - begin });
}

/// The plain CPU, without the cycles that its VIC takes: the test programs switch the screen off, but it does not look.
fn runCpu(c64: *C64, out: *Output) !void {
    var stolen: u64 = 0;
    while (true) {
        const pc = c64.cpu.pc;
        const cycles = c64.cpu.runStep();
        if (c64.sid.reg_written) {
            out.write(c64.sid.last_write_cycle - stolen, @intCast(c64.sid.reg_written_idx), c64.sid.reg_written_val);
        }
        if (c64.vic.badline_happened) stolen += C64.Vic.Timing.cyclesBadlineStealing;
        if (c64.cpu.pc == pc) return;
        if (cycles == 0) return std.debug.print("{t} at ${X:0>4}\n", .{ c64.cpu.exit_reason, pc });
    }
}

fn trace(c64: *C64, begin: u64, range: [2]u64) !void {
    const m = &c64.machine.?;
    const cpu = &c64.cpu;
    _ = c64.runUntil(begin + range[0]);
    std.debug.print("   cycle  line:cycle  PC    instruction    cycles  A  X  Y  SP\n", .{});
    while (m.clock < begin + range[1]) {
        const clock = m.clock;
        m.raster.sync(clock);
        const line = m.raster.line;
        const column = clock - m.raster.line_start;
        const pc = cpu.pc;
        const sp = cpu.sp;
        var bytes: [3]u8 = undefined;
        for (&bytes, 0..) |*byte, i| byte.* = m.look(pc +% @as(u16, @intCast(i)));
        var text: [32]u8 = undefined;
        const code = C64.Asm.disassembleInstruction(&text, pc, C64.Asm.decodeInstruction(&bytes)) catch "?";

        const running = cpu.runStep() != 0;
        // 7 cycles and 3 bytes on the stack, and the instruction is not a BRK: an interrupt came first
        const interrupted = m.entered and bytes[0] != 0 and cpu.sp == sp -% 3;
        std.debug.print("{d:>8}  {d:>4}:{d:<2}     {X:0>4}  {s:<14} {d:>4}    {X:0>2} {X:0>2} {X:0>2} {X:0>2}\n", .{
            clock - begin, line, column, pc, if (interrupted) "-- interrupt" else code, m.clock - clock, cpu.a, cpu.x, cpu.y, cpu.sp,
        });
        if (!running) return std.debug.print("{t}\n", .{cpu.exit_reason});
    }
}

fn parseArgs(gpa: std.mem.Allocator) !Options {
    const args = try std.process.argsAlloc(gpa);
    if (args.len < 3) return error.MissingArguments;
    var options = Options{ .file = args[1], .cycles = try std.fmt.parseInt(u64, args[2], 10) };
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--cpu")) {
            options.cpu = true;
            continue;
        }
        if (i + 1 == args.len) return error.MissingValue;
        i += 1;
        const name = args[i - 1];
        const value = args[i];
        if (std.mem.eql(u8, name, "--trace")) {
            const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.BadRange;
            options.trace = .{
                try std.fmt.parseInt(u64, value[0..colon], 10),
                try std.fmt.parseInt(u64, value[colon + 1 ..], 10),
            };
        } else if (std.mem.eql(u8, name, "--kernal")) {
            const rom = try std.fs.cwd().readFileAlloc(gpa, value, 1 << 16);
            if (rom.len != 0x2000) return error.NotAKernal;
            options.kernal = rom[0..0x2000];
        } else if (std.mem.eql(u8, name, "--ram")) {
            options.ram = try std.fs.cwd().readFileAlloc(gpa, value, 1 << 20);
            if (options.ram.?.len != 0x10000) return error.NotARamDump;
        } else return error.UnknownOption;
    }
    return options;
}
