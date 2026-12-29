pub const version = "0.8.0";
const std = @import("std");

pub const Cpu = @import("cpu.zig");
pub const Ram64k = @import("mem.zig");
pub const Sid = @import("sid.zig");
pub const Vic = @import("vic.zig");
pub const Asm = @import("asm.zig");
pub const Cia = @import("cia.zig");
pub const Raster = @import("raster.zig");
pub const Machine = @import("machine.zig");
pub const PowerOn = Machine.PowerOn;
pub const Roms = Machine.Roms;
pub const SidHooks = Machine.SidHooks;
pub const Stop = Machine.Stop;
const kernal = @import("kernal.zig");

pub const C64 = @This();

cpu: Cpu,
mem: Ram64k,
vic: Vic,
sid: Sid,
resid: ?*opaque {}, // optional resid integration  TODO: tbd
dbg_enabled: bool,
/// null until `powerOn()`.
machine: ?Machine,

pub fn init(
    allocator: std.mem.Allocator,
    vic_model: Vic.Model,
    init_addr: u16,
) !*C64 {
    var c64 = try allocator.create(C64);

    c64.mem = Ram64k.init();
    c64.cpu = Cpu.init(&c64.mem, &c64.sid, &c64.vic, init_addr);
    c64.vic = Vic.init(&c64.cpu, &c64.mem, vic_model);
    c64.sid = Sid.init(Sid.std_base);
    c64.resid = null;
    c64.dbg_enabled = false;
    c64.machine = null;

    // default startup value: BASIC ROM, KERNAL ROM, and I/O
    c64.mem.data[0x01] = 0x37;
    return c64;
}

pub fn deinit(c64: *C64, allocator: std.mem.Allocator) void {
    allocator.destroy(c64);
}

// -- a machine that keeps running, with real interrupts. Until powerOn(), none of this has any effect.

/// Resets the RAM and puts all chips into the RSID environment of HVSC's SID_file_format.txt: $01 = $37, raster interrupt
/// off, CIA 1 timer A at 60 Hz ($4025 PAL, $4295 NTSC) running with its IRQ active, all other timers $FFFF and stopped,
/// $02A6 = 1 for PAL and 0 for NTSC. As in VICE, the volume is 15, and the raster compare value 0: the $137 of the
/// document puts tunes that only write $D012 on the wrong line. Load the tune into `c64.mem.data` after this.
pub fn powerOn(c64: *C64, options: PowerOn) void {
    c64.machine = .init(&c64.cpu, c64.vic.model, options);
    const m = &c64.machine.?;
    c64.cpu.reset(false);
    c64.cpu.machine = m;
    c64.cpu.cycles_executed = @truncate(m.clock);

    const mem = &c64.mem.data;
    // RAM is never empty after power-on, and some tunes rely on it: from $0800 on, there is the pattern VICE uses
    for (mem, 0..) |*byte, addr| byte.* = if (addr >= 0x0800 and addr & 0x80 == 0) 0xFF else 0;
    mem[0x00] = 0x2F;
    mem[0x01] = 0x37;
    mem[0x02A6] = @intFromBool(c64.vic.model == .pal);
    const irq_default: u16 = if (options.roms.kernal == null) kernal.irq_default else 0xEA31;
    for ([_]u16{ irq_default, kernal.brk_default, kernal.nmi_default }, 0..) |address, i| {
        std.mem.writeInt(u16, mem[0x0314 + 2 * i ..][0..2], address, .little);
    }
    c64.sid.registers = @splat(0);
    c64.poke(c64.sid.base_address + 24, 0x0F);
}

/// Back to the plain CPU. call(), callWithLimit() and callSidTrace() need it: with a machine, a RTS does not end them.
pub fn powerOff(c64: *C64) void {
    c64.machine = null;
    c64.cpu.machine = null;
}

/// Writes like a program does, to whatever $01 makes visible, but takes no time: to set up I/O registers between
/// powerOn() and start(), e.g. the raster IRQ of a PSID.
pub fn poke(c64: *C64, addr: u16, value: u8) void {
    if (c64.machine) |*m| m.store(addr, value) else c64.mem.data[addr] = value;
}

/// Sets the PC and A, X, Y (the song number). If the routine returns, the CPU idles in an endless loop with interrupts
/// on. Nothing runs yet.
pub fn start(c64: *C64, address: u16, a: u8) void {
    const cpu = &c64.cpu;
    cpu.a = a;
    cpu.x = a;
    cpu.y = a;
    cpu.sp = 0xFD;
    std.mem.writeInt(u16, c64.mem.data[0x01FE..0x0200], Machine.idle_enter -% 1, .little);
    cpu.status = 0x24;
    cpu.psToFlags();
    cpu.updateFlags(a);
    cpu.pc = address;
    if (c64.machine) |*m| m.irq_masked = true;
}

/// Runs until `machine.clock` reaches `cycle` (absolute, so that nothing drifts). It ends after a whole instruction: the
/// clock can be a few cycles past `cycle`, the next call takes that into account.
pub fn runUntil(c64: *C64, cycle: u64) Stop {
    const m = &c64.machine.?;
    defer {
        m.raster.sync(m.clock);
        c64.vic.rasterline = m.raster.line;
        c64.vic.frame_ctr = @intCast(m.raster.frame);
    }
    while (m.clock < cycle) {
        if (c64.cpu.runStep() == 0) return if (c64.cpu.exit_reason == .jam) .jam else .brk;
    }
    return .cycle;
}

pub fn call(c64: *C64, address: u16) void {
    _ = c64.callWithLimit(address, 0);
}

/// Call a subroutine with a cycle limit.
/// max_cycles=0 means unlimited.
/// Returns true if routine completed
/// (cpu.exit_reason tells how),
/// false if cycle limit was exceeded.
pub fn callWithLimit(
    c64: *C64,
    address: u16,
    max_cycles: u32,
) bool {
    std.debug.assert(c64.machine == null); // powerOff() first
    c64.cpu.status = 0x00;
    c64.cpu.psToFlags();
    c64.cpu.sp = 0xFF;

    c64.sid.ext_reg_written = false;
    c64.cpu.pc = address;
    c64.cpu.rti_exited = false;
    if (c64.dbg_enabled) {
        std.debug.print(
            "[c64] calling address: {X:0>4}\n",
            .{address},
        );
    }
    var cycles: u32 = 0;
    while (c64.cpu.runStep() != 0) {
        cycles +%= c64.cpu.cycles_last_step;
        if (max_cycles > 0 and
            cycles >= max_cycles)
        {
            c64.sid.reg_written =
                c64.sid.ext_reg_written;
            c64.sid.reg_changed =
                c64.sid.ext_reg_changed;
            return false;
        }
    }
    c64.sid.reg_written =
        c64.sid.ext_reg_written;
    c64.sid.reg_changed =
        c64.sid.ext_reg_changed;
    return true;
}

pub fn callSidTrace(
    c64: *C64,
    address: u16,
    allocator: std.mem.Allocator,
) ![]Sid.RegisterChange {
    std.debug.assert(c64.machine == null); // powerOff() first
    c64.cpu.status = 0x00;
    c64.cpu.psToFlags();
    c64.cpu.sp = 0xFF;

    c64.sid.ext_reg_written = false;
    c64.cpu.pc = address;
    c64.cpu.rti_exited = false;

    if (c64.dbg_enabled) {
        std.debug.print(
            "[c64] tracing SID from address: {X:0>4}\n",
            .{address},
        );
    }

    // ArrayList to collect RegisterChange instances
    var changes = std.ArrayList(Sid.RegisterChange){};
    defer changes.deinit(allocator); // Frees the list memory, not the items

    // Run the program, collecting SID changes
    while (c64.cpu.runStep() != 0) {
        if (c64.sid.last_change) |change| {
            try changes.append(allocator, change); // Add the change to the array
        }
    }

    c64.sid.reg_written = c64.sid.ext_reg_written;
    c64.sid.reg_changed = c64.sid.ext_reg_changed;

    // Return the owned slice of changes
    return changes.toOwnedSlice(allocator);
}

pub fn loadPrg(
    c64: *C64,
    allocator: std.mem.Allocator,
    file_name: []const u8,
    pc_to_loadaddr: bool,
) !u16 {
    var file = try std.fs.cwd().openFile(file_name, .{});
    defer file.close();

    if (c64.dbg_enabled) {
        std.debug.print("[c64] loading file: '{s}'\n", .{
            file_name,
        });
    }
    const stat = try file.stat();
    const file_size = stat.size;

    const buffer = try allocator.alloc(u8, file_size);
    defer allocator.free(buffer);

    _ = try file.readAll(buffer);

    return c64.setPrg(buffer, pc_to_loadaddr);
}

pub fn run(c64: *C64) void {
    while (c64.cpu.runStep() != 0) {}
}

/// Runs for a number of frames, or until the program ends. Returns the number of whole frames executed.
pub fn runFrames(c64: *C64, frame_count: u32) u32 {
    var frames_executed: u32 = 0;
    var cycles_max: u32 = 0;
    var cycles: u32 = 0;

    if (c64.vic.model == .pal) cycles_max = Vic.Timing.cyclesVsyncPal;
    if (c64.vic.model == .ntsc) cycles_max = Vic.Timing.cyclesVsyncNtsc;

    while (frames_executed < frame_count) {
        const step = c64.cpu.runStep();
        if (step == 0) break;
        cycles += step;
        if (cycles >= cycles_max) {
            frames_executed += 1;
            cycles -= cycles_max;
        }
    }
    return frames_executed;
}

pub fn setPrg(c64: *C64, program: []const u8, pc_to_loadaddr: bool) !u16 {
    var load_address: u16 = 0;
    if ((program.len != 0) and (program.len > 2)) {
        var offs: u32 = 0;
        const lo: u16 = program[offs];
        offs += 1;
        const hi: u16 = @as(u16, program[offs]) << 8;
        offs += 1;
        load_address = @as(u16, lo) | @as(u16, hi);

        if (c64.dbg_enabled) {
            std.debug.print("[c64] file load address: ${X:0>4}\n", .{
                load_address,
            });
        }

        var i: u16 = load_address;
        while (i < (load_address +% program.len -% 2)) : (i +%= 1) {
            c64.mem.data[i] = program[offs];
            if (c64.dbg_enabled)
                std.debug.print(
                    "[c64] writing mem: {X:0>4} offs: {X:0>4} data: {X:0>2}\n",
                    .{
                        i,
                        offs,
                        program[offs],
                    },
                );
            offs += 1;
        }
    }
    if (pc_to_loadaddr) c64.cpu.pc = load_address;
    return load_address;
}

pub fn appendSidChanges(
    existing_changes: *std.ArrayList(Sid.RegisterChange),
    new_changes: []Sid.RegisterChange,
    allocator: std.mem.Allocator,
) !void {
    try existing_changes.appendSlice(allocator, new_changes);
}
