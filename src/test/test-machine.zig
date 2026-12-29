//! The machine that `c64.powerOn()` turns on. Where a test has numbers, they are measured in VICE 3.9: in vsid, and in
//! x64sc where bad lines are involved, because vsid is not exact there.
const std = @import("std");
const testing = std.testing;
const C64 = @import("zig64");

const Access = struct { cycle: u64, addr: u16, value: u8 };

const Setup = struct {
    c64: *C64,
    writes: std.ArrayList(Access) = .{},
    osc3: u8 = 0,
    last_read: u64 = 0,

    fn onWrite(ctx: ?*anyopaque, cycle: u64, addr: u16, value: u8) void {
        const s: *Setup = @ptrCast(@alignCast(ctx.?));
        s.writes.append(testing.allocator, .{ .cycle = cycle, .addr = addr, .value = value }) catch unreachable;
    }

    fn onRead(ctx: ?*anyopaque, cycle: u64, addr: u16) u8 {
        const s: *Setup = @ptrCast(@alignCast(ctx.?));
        s.last_read = cycle;
        return if (addr == 0xD41B) s.osc3 else 0;
    }

    fn init(model: C64.Vic.Model) !*Setup {
        const s = try testing.allocator.create(Setup);
        s.* = .{ .c64 = try C64.init(testing.allocator, model, 0) };
        s.powerOn();
        return s;
    }

    /// Without the write that sets the volume.
    fn powerOn(s: *Setup) void {
        s.c64.powerOn(.{ .sid = .{ .ctx = s, .write = onWrite, .read = onRead } });
        s.writes.clearRetainingCapacity();
    }

    fn deinit(s: *Setup) void {
        s.writes.deinit(testing.allocator);
        s.c64.deinit(testing.allocator);
        testing.allocator.destroy(s);
    }

    /// Puts a program to $1000 and runs it for a number of cycles.
    fn run(s: *Setup, code: []const u8, cycles: u64) C64.Stop {
        s.c64.cpu.writeMem(code, 0x1000);
        s.c64.start(0x1000, 0);
        return s.c64.runUntil(s.c64.machine.?.clock + cycles);
    }

    fn values(s: *const Setup, buf: []u8) []u8 {
        for (s.writes.items, 0..) |w, i| buf[i] = w.value;
        return buf[0..s.writes.items.len];
    }
};

/// Puts programs together.
const Code = struct {
    buf: [0x4000]u8 = undefined,
    len: u16 = 0,

    fn add(c: *Code, new: []const u8) void {
        @memcpy(c.buf[c.len..][0..new.len], new);
        c.len += @intCast(new.len);
    }

    /// Exactly `n` cycles, any number but 1.
    fn delay(c: *Code, n: usize) void {
        if (n % 2 == 1) c.add(&.{ 0x24, 0xFB }); // BIT $FB
        for (0..(if (n % 2 == 1) n - 3 else n) / 2) |_| c.add(&.{0xEA}); // NOP
    }

    /// LDA #value, STA addr: 6 cycles.
    fn set(c: *Code, addr: u16, value: u8) void {
        c.add(&.{ 0xA9, value, 0x8D, @truncate(addr), @truncate(addr >> 8) });
    }

    /// LDA addr, STA $D400: 8 cycles.
    fn show(c: *Code, addr: u16) void {
        c.add(&.{ 0xAD, @truncate(addr), @truncate(addr >> 8), 0x8D, 0x00, 0xD4 });
    }

    /// JMP to itself.
    fn stay(c: *Code) void {
        const here = 0x1000 + c.len;
        c.add(&.{ 0x4C, @truncate(here), @truncate(here >> 8) });
    }

    fn bytes(c: *const Code) []const u8 {
        return c.buf[0..c.len];
    }
};

test "a tune starts with the registers and chips as in VICE" {
    for ([_]C64.Vic.Model{ .pal, .ntsc }, [_]u16{ 0x4025, 0x4295 }, [_]u8{ 1, 0 }) |model, latch, pal| {
        const s = try Setup.init(model);
        defer s.deinit();
        var c = Code{};
        for ([_]u16{ 0xDC04, 0xDC05, 0xDC06, 0xDC0D, 0xDC0E, 0xDD0E, 0xD011, 0xD019, 0xD01A, 0x0001, 0x02A6 }) |a| c.show(a);
        c.stay();
        s.c64.cpu.writeMem(c.bytes(), 0x1000);
        s.c64.start(0x1000, 3);
        const cpu = &s.c64.cpu;
        try testing.expectEqual([5]u8{ 3, 3, 3, 0xFD, 1 }, [5]u8{ cpu.a, cpu.x, cpu.y, cpu.sp, cpu.flags.i });
        try testing.expectEqual(.cycle, s.c64.runUntil(s.c64.machine.?.clock + 200));
        var buf: [16]u8 = undefined;
        const v = s.values(&buf);
        // timer A has been counting for 64 cycles when the tune starts, the first read is 3 cycles later
        try testing.expectEqual(latch - 67, @as(u16, v[1]) << 8 | v[0]);
        try testing.expectEqualSlices(u8, &.{ 0xFF, 0x00, 0x01, 0x00, 0x1B, 0x70, 0xF0, 0x37, pal }, v[2..]);
    }
}

test "when init returns, the CPU idles and the KERNAL's interrupt goes on" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    try testing.expectEqual(.cycle, s.run(&.{0x60}, 985248)); // RTS, one second
    try testing.expectEqual(@as(u8, 59), s.c64.mem.data[0xA2]); // the jiffy clock: 985248 / 16422 = 59.99
    try testing.expectEqual(C64.Machine.idle_loop, s.c64.cpu.pc);
    try testing.expectEqual(@as(usize, 50), s.c64.vic.frame_ctr);
}

test "SID hooks get the cycle of the access" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    s.osc3 = 0x5A;
    const start = s.c64.machine.?.clock;
    // LDA #1, STA $D404, INC $D404, LDA $D41B, STA $D420 (a second SID), JMP *
    _ = s.run(&.{ 0xA9, 1, 0x8D, 4, 0xD4, 0xEE, 4, 0xD4, 0xAD, 0x1B, 0xD4, 0x8D, 0x20, 0xD4, 0x4C, 0x0E, 0x10 }, 40);
    try testing.expectEqualSlices(Access, &.{
        .{ .cycle = start + 5, .addr = 0xD404, .value = 1 },
        .{ .cycle = start + 10, .addr = 0xD404, .value = 0 }, // INC writes what it has read (here from the hook), then the result
        .{ .cycle = start + 11, .addr = 0xD404, .value = 1 },
        .{ .cycle = start + 19, .addr = 0xD420, .value = 0x5A },
    }, s.writes.items);
    try testing.expectEqual(start + 15, s.last_read);
    try testing.expectEqual(@as(u8, 1), s.c64.sid.registers[4]);
}

test "runUntil does not drift" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    const m = &s.c64.machine.?;
    _ = s.run(&.{ 0xEE, 0, 0x30, 0x4C, 0, 0x10 }, 0); // INC $3000, JMP $1000
    const start = m.clock;
    for (1..1000) |i| {
        try testing.expectEqual(.cycle, s.c64.runUntil(start + 100 * i));
        try testing.expect(m.clock >= start + 100 * i and m.clock < start + 100 * i + 60);
    }
}

// ---- CIA

/// Timer B counts timer A, which underflows every 15 cycles, and the program changes the mode of B `k` cycles later:
/// how far B has counted.
fn timerB(comptime program: fn (c: *Code, k: usize) void) ![24]u8 {
    const s = try Setup.init(.pal);
    defer s.deinit();
    var c = Code{};
    c.set(0xD011, 0x0B); // screen off
    for (0..20) |_| c.add(&.{ 0xA2, 0, 0xCA, 0xD0, 0xFD }); // wait for more than a frame
    c.set(0xDC0D, 0x7F);
    for (2..26) |k| {
        c.set(0xDC0E, 0);
        c.set(0xDC0F, 0);
        c.set(0xDC04, 14);
        c.set(0xDC05, 0);
        c.set(0xDC06, 0x80);
        c.set(0xDC07, 0);
        c.set(0xDC0F, 0x10);
        c.set(0xDC0E, 0x11);
        program(&c, k);
        c.show(0xDC06);
    }
    c.stay();
    try testing.expectEqual(.cycle, s.run(c.bytes(), 60_000));
    var r: [24]u8 = undefined;
    for (&r, s.writes.items) |*x, w| x.* = 0x80 - w.value;
    return r;
}

test "timer B counts timer A" {
    try testing.expectEqual([24]u8{ 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2 }, try timerB(struct {
        fn f(c: *Code, k: usize) void {
            c.delay(k);
            c.set(0xDC0F, 0x41);
            c.delay(24);
            c.set(0xDC0F, 0);
        }
    }.f));
    // from counting timer A to counting cycles
    try testing.expectEqual([24]u8{ 27, 27, 27, 27, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 29, 29, 29, 29, 29 }, try timerB(struct {
        fn f(c: *Code, k: usize) void {
            c.set(0xDC0F, 0x41);
            c.delay(k + 14);
            c.set(0xDC0F, 1);
            c.delay(20);
            c.set(0xDC0F, 0);
            c.delay(8);
        }
    }.f));
    // and back
    try testing.expectEqual([24]u8{ 26, 27, 28, 29, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 43, 44, 45, 46, 47 }, try timerB(struct {
        fn f(c: *Code, k: usize) void {
            c.set(0xDC0F, 1);
            c.delay(k + 14);
            c.set(0xDC0F, 0x41);
            c.delay(50 - k);
            c.set(0xDC0F, 0);
            c.delay(8);
        }
    }.f));
}

test "a one-shot timer stops, and reading the ICR clears it" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    var c = Code{};
    c.set(0xDD04, 20);
    c.set(0xDD05, 0);
    c.set(0xDD0E, 0x19); // force load, one-shot, start
    c.delay(40);
    for ([_]u16{ 0xDD0D, 0xDD0D, 0xDD0E, 0xDD04 }) |a| c.show(a);
    c.stay();
    _ = s.run(c.bytes(), 200);
    var buf: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0x08, 20 }, s.values(&buf));
}

test "the clock of the CIA" {
    var cia = C64.Cia{ .pulse_next = 100, .pulse_period = 100 };
    // it stands still at 1 o'clock until somebody sets it
    try testing.expectEqual(@as(u8, 0), cia.read(8, 100_000));
    try testing.expectEqual(@as(u8, 1), cia.read(11, 100_000));
    try testing.expectEqual(@as(u8, 0), cia.read(8, 100_000));
    // 11:59:59.9 PM, the alarm is at midnight. Bit 7 of CRA: 5 pulses are a tenth of a second, not 6
    cia.write(14, 0x80, 100_001);
    cia.write(15, 0x80, 100_002);
    for ([_]u4{ 11, 10, 9, 8 }, [_]u8{ 0x12, 0, 0, 0 }) |reg, value| cia.write(reg, value, 100_003);
    cia.write(15, 0, 100_004);
    for ([_]u4{ 11, 10, 9, 8 }, [_]u8{ 0x91, 0x59, 0x59, 9 }) |reg, value| cia.write(reg, value, 100_005);
    cia.write(13, 0x84, 100_006);
    try testing.expectEqual(@as(u8, 9), cia.read(8, 100_500));
    try testing.expectEqual(@as(?u64, null), cia.line.since);
    cia.sync(100_600);
    try testing.expect(cia.line.since != null);
    try testing.expectEqual(@as(u8, 0x84), cia.read(13, 100_600));
    // reading the hours holds the time until the tenths are read
    try testing.expectEqual(@as(u8, 0x12), cia.read(11, 100_600));
    try testing.expectEqual(@as(u8, 0), cia.read(9, 107_600));
    try testing.expectEqual(@as(u8, 0), cia.read(8, 107_600));
    try testing.expectEqual(@as(u8, 1), cia.read(9, 107_600));
    try testing.expectEqual(@as(u8, 4), cia.read(8, 107_600));
}

// ---- interrupts

/// SEI, timer A of `cia` interrupts every `period` + 1 cycles, `vector` points to $1200.
fn timerInterrupt(c: *Code, cia: u16, period: u16, vector: u16) void {
    c.add(&.{0x78});
    c.set(vector, 0x00);
    c.set(vector + 1, 0x12);
    c.set(0xDC0D, 0x7F);
    c.set(cia + 4, @truncate(period));
    c.set(cia + 5, @truncate(period >> 8));
    c.set(cia + 0xD, 0x81);
    c.set(cia + 0xE, 0x11);
}

test "the default handler acknowledges the raster interrupt" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    var c = Code{};
    c.set(0xDC0D, 0x7F);
    c.set(0xD01A, 1);
    c.add(&.{0x58}); // CLI
    c.stay();
    try testing.expectEqual(.cycle, s.run(c.bytes(), 10 * 19656));
    try testing.expectEqual(@as(u8, 10), s.c64.mem.data[0xA2]);
}

test "RTI in $DD0C acknowledges the NMI" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    var c = Code{};
    timerInterrupt(&c, 0xDD00, 499, 0x0318);
    c.set(0xDD0C, 0x40); // RTI
    c.stay();
    s.c64.cpu.writeMem(&.{ 0x8D, 0, 0xD4, 0x4C, 0x0C, 0xDD }, 0x1200); // STA $D400, JMP $DD0C
    try testing.expectEqual(.cycle, s.run(c.bytes(), 50_000));
    try testing.expectEqual(@as(usize, 99), s.writes.items.len);
}

test "without an acknowledge there is only one NMI, but an IRQ again and again" {
    for ([_]u16{ 0xDD00, 0xDC00 }, [_]u16{ 0x0318, 0x0314 }, [_]bool{ true, false }) |cia, vector, once| {
        const s = try Setup.init(.pal);
        defer s.deinit();
        var c = Code{};
        timerInterrupt(&c, cia, 499, vector);
        c.add(&.{0x58}); // CLI
        c.stay();
        // STA $D400, and to the exit that does not acknowledge
        const exit: u16 = if (once) 0xFEBC else 0xEA81;
        // the NMI's handler has to save the registers itself
        const save = [_]u8{ 0x48, 0x8A, 0x48, 0x98, 0x48 };
        const handler = [_]u8{ 0x8D, 0, 0xD4, 0x4C, @truncate(exit), @truncate(exit >> 8) };
        s.c64.cpu.writeMem(if (once) &(save ++ handler) else &handler, 0x1200);
        try testing.expectEqual(.cycle, s.run(c.bytes(), 20_000));
        if (once) try testing.expectEqual(@as(usize, 1), s.writes.items.len) else try testing.expect(s.writes.items.len > 200);
    }
}

test "an indexed store reads its address first" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    var c = Code{};
    c.add(&.{0x78});
    c.set(0xDD04, 5);
    c.set(0xDD05, 0);
    c.set(0xDD0E, 0x19); // one-shot
    c.delay(20);
    c.add(&.{ 0xA2, 0x0D, 0xA9, 0, 0x9D, 0, 0xDD }); // LDX #$0D, LDA #0, STA $DD00,X
    c.show(0xDD0D);
    c.stay();
    _ = s.run(c.bytes(), 200);
    var buf: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{0}, s.values(&buf));
}

test "an acknowledge in the last cycle of an instruction comes too late" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    var c = Code{};
    timerInterrupt(&c, 0xDC00, 400, 0x0314);
    c.delay(450);
    c.add(&.{ 0x58, 0xAD, 0x0D, 0xDC, 0x78 }); // CLI, LDA $DC0D, SEI: the CPU has seen the IRQ before LDA clears it
    c.set(0xDC0E, 0);
    c.stay();
    s.c64.cpu.writeMem(&.{ 0x8D, 0, 0xD4, 0x4C, 0x81, 0xEA }, 0x1200);
    try testing.expectEqual(.cycle, s.run(c.bytes(), 1000));
    try testing.expectEqual(@as(usize, 1), s.writes.items.len);
}

test "so does one by a read-modify-write instruction" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    var c = Code{};
    c.add(&.{0x78});
    c.set(0x0314, 0x00);
    c.set(0x0315, 0x12);
    c.set(0xDC0D, 0x7F);
    c.set(0xD012, 11);
    c.set(0xD01A, 1);
    c.delay(4 * 63); // line 11 has come
    c.add(&.{ 0x58, 0x0E, 0x19, 0xD0, 0x78 }); // CLI, ASL $D019, SEI
    c.stay();
    s.c64.cpu.writeMem(&.{ 0x8D, 0, 0xD4, 0x4C, 0x81, 0xEA }, 0x1200);
    try testing.expectEqual(.cycle, s.run(c.bytes(), 3000));
    try testing.expectEqual(@as(usize, 1), s.writes.items.len);
}

test "the raster comparison of line 0 is one cycle late" {
    var raster = C64.Raster.init(.pal, 1000);
    raster.write(0x1A, 1, 1000);
    const line_0 = raster.line_start + (312 - 8) * 63;
    raster.sync(line_0);
    try testing.expectEqual(@as(u8, 0x37), raster.read(0x12, line_0)); // still line 311
    try testing.expectEqual(@as(u8, 0x70), raster.read(0x19, line_0));
    raster.write(0x19, 0xFF, line_0); // too early to acknowledge anything
    try testing.expectEqual(line_0 + 1, raster.next);
    raster.sync(line_0 + 1);
    try testing.expectEqual(@as(?u64, line_0 + 1), raster.irq.since);
    try testing.expectEqual(@as(u8, 0), raster.read(0x12, line_0 + 1));
}

test "raster interrupts come once per frame in their line" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    var c = Code{};
    c.add(&.{0x78});
    c.set(0x0314, 0x00);
    c.set(0x0315, 0x12);
    c.set(0xDC0D, 0x7F);
    c.set(0xD012, 100);
    c.set(0xD01A, 1);
    c.add(&.{0x58});
    c.stay();
    s.c64.cpu.writeMem(&.{ 0xAD, 0x12, 0xD0, 0x8D, 0, 0xD4, 0x0E, 0x19, 0xD0, 0x4C, 0x81, 0xEA }, 0x1200); // ASL $D019: acknowledge
    try testing.expectEqual(.cycle, s.run(c.bytes(), 10 * 19656));
    try testing.expectEqual(@as(usize, 10), s.writes.items.len);
    for (s.writes.items[1..], s.writes.items[0..9]) |b, a| {
        try testing.expectEqual(@as(u8, 100), b.value);
        try testing.expect(@abs(@as(i64, @intCast(b.cycle - a.cycle)) - 19656) <= 2); // the JMP takes 3 cycles
    }
}

// ---- the VIC

/// Cycles the VIC takes, when `insn` starts in cycle `at` of the bad line 51.
fn stolen(insn: []const u8, insn_cycles: u64, at: usize) !u64 {
    const s = try Setup.init(.pal);
    defer s.deinit();
    var c = Code{};
    c.add(&.{0x78});
    c.set(0x0F00, 0x60); // a RTS for the JSR
    c.add(&.{ 0x8D, 0, 0xD4 }); // the end of this STA is 12 cycles after the start, which is in cycle 4 of line 8
    c.delay((51 - 8) * 63 - 4 - 12 + at);
    c.add(insn);
    c.delay(80);
    c.add(&.{ 0x8D, 1, 0xD4 });
    c.stay();
    _ = s.run(c.bytes(), 4000);
    const w = s.writes.items;
    return w[1].cycle - w[0].cycle - ((51 - 8) * 63 - 4 - 12 + at) - insn_cycles - 80 - 4;
}

test "a bad line takes 43 cycles, less while the CPU writes" {
    const nop = [_]u8{0xEA};
    const sta = [_]u8{ 0x8D, 0, 0x30 };
    const inc = [_]u8{ 0xEE, 0, 0x30 };
    const jsr = [_]u8{ 0x20, 0, 0x0F };
    for (1..15) |at| {
        try testing.expectEqual(@as(u64, 43), try stolen(&nop, 2, at));
        try testing.expectEqual(@as(u64, if (at == 8) 42 else 43), try stolen(&sta, 4, at));
        try testing.expectEqual(@as(u64, if (at == 6) 42 else if (at == 7) 41 else 43), try stolen(&inc, 6, at));
        try testing.expectEqual(@as(u64, if (at == 7) 42 else if (at == 8) 41 else 43), try stolen(&jsr, 12, at));
    }
}

/// Cycles the VIC takes in one frame, screen off, with these sprites in line 100.
fn stolenBySprites(model: C64.Vic.Model, sprites: u8, double: u8) !u64 {
    const s = try Setup.init(model);
    defer s.deinit();
    var c = Code{};
    c.add(&.{0x78});
    c.set(0xD011, 0x0B);
    for (0..8) |n| c.set(0xD001 + 2 * @as(u16, @intCast(n)), 100);
    c.set(0xD017, double);
    c.set(0xD015, sprites);
    c.add(&.{ 0x8D, 0, 0xD4 });
    c.delay(15_000); // until behind line 200
    c.add(&.{ 0x8D, 1, 0xD4 });
    c.stay();
    _ = s.run(c.bytes(), 19_000);
    return s.writes.items[1].cycle - s.writes.items[0].cycle - 15_000 - 4;
}

test "sprites take cycles in 21 lines, or 42" {
    for ([_]C64.Vic.Model{ .pal, .ntsc }) |model| {
        try testing.expectEqual(@as(u64, 0), try stolenBySprites(model, 0, 0));
        try testing.expectEqual(@as(u64, 21 * 5), try stolenBySprites(model, 0x01, 0));
        try testing.expectEqual(@as(u64, 21 * 5), try stolenBySprites(model, 0x80, 0));
        try testing.expectEqual(@as(u64, 42 * 5), try stolenBySprites(model, 0x01, 0x01));
        try testing.expectEqual(@as(u64, 21 * 7), try stolenBySprites(model, 0x03, 0)); // neighbours: one block
        try testing.expectEqual(@as(u64, 21 * 9), try stolenBySprites(model, 0x05, 0)); // too close to let go of the bus
        try testing.expectEqual(@as(u64, 21 * 10), try stolenBySprites(model, 0x09, 0)); // two blocks
        try testing.expectEqual(@as(u64, 21 * 19), try stolenBySprites(model, 0xFF, 0));
    }
}

test "no bad lines with the screen off" {
    for ([_]u8{ 0x1B, 0x0B }, [_]u64{ 25 * 43, 0 }) |d011, taken| {
        const s = try Setup.init(.pal);
        defer s.deinit();
        var c = Code{};
        c.add(&.{0x78});
        c.set(0xD011, d011);
        c.add(&.{ 0x8D, 0, 0xD4 });
        for (0..60) |_| c.delay(300);
        c.add(&.{ 0x8D, 0, 0xD4 });
        c.stay();
        _ = s.run(c.bytes(), 20_000);
        try testing.expectEqual(60 * 300 + 4 + taken, s.writes.items[1].cycle - s.writes.items[0].cycle);
    }
}

// ---- memory

test "$01 decides what is visible" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    var c = Code{};
    c.add(&.{0x78});
    c.show(0xFFFE); // the KERNAL
    c.set(0xFFFE, 0x12); // the RAM below it
    c.set(0x0001, 0x34); // RAM only
    c.set(0xDC04, 0x34);
    c.set(0xD400, 0x56);
    c.add(&.{ 0xAE, 0xFE, 0xFF }); // LDX $FFFE
    c.set(0x0001, 0x35); // I/O only
    c.add(&.{ 0x8E, 0, 0xD4 }); // STX $D400
    c.show(0xFFFE);
    c.show(0x0001);
    c.stay();
    try testing.expectEqual(.cycle, s.run(c.bytes(), 200));
    var buf: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0x48, 0x12, 0x12, 0x35 }, s.values(&buf));
    try testing.expectEqual(@as(u8, 0x34), s.c64.mem.data[0xDC04]);
    try testing.expectEqual(@as(u8, 0x56), s.c64.mem.data[0xD400]);
    try testing.expectEqual(@as(u16, 0x4025), s.c64.machine.?.cia1.a.latch);
}

test "calls to other KERNAL routines return" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    // JSR $FFD2, JSR $E544, JSR $FFE4 (no key), STA $D400, JMP *
    _ = s.run(&.{ 0x20, 0xD2, 0xFF, 0x20, 0x44, 0xE5, 0x20, 0xE4, 0xFF, 0x8D, 0, 0xD4, 0x4C, 0x0C, 0x10 }, 200);
    var buf: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{0}, s.values(&buf));
}

test "the KERNAL's delay takes a millisecond" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    var c = Code{};
    c.set(0xD011, 0x0B);
    // LDX #$42, STA $D400, JSR $EEB3, STX $D401
    c.add(&.{ 0x78, 0xA2, 0x42, 0x8D, 0, 0xD4, 0x20, 0xB3, 0xEE, 0x8E, 1, 0xD4 });
    c.stay();
    _ = s.run(c.bytes(), 1500);
    const w = s.writes.items;
    try testing.expectEqual(@as(u64, 6 + 931 + 4), w[1].cycle - w[0].cycle);
    try testing.expectEqual(@as(u8, 0x42), w[1].value);
}

test "a ROM of your own" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    const rom: [0x2000]u8 = @splat(0x77);
    s.c64.powerOn(.{ .roms = .{ .kernal = &rom, .basic = &rom }, .sid = .{ .ctx = s, .write = Setup.onWrite } });
    s.writes.clearRetainingCapacity();
    var c = Code{};
    c.show(0xE000);
    c.show(0xBFFF);
    c.stay();
    _ = s.run(c.bytes(), 50);
    var buf: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0x77, 0x77 }, s.values(&buf));
}

// ---- the end

test "a crash stops the machine" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    try testing.expectEqual(.jam, s.run(&.{ 0xEA, 0x02 }, 100));
    try testing.expectEqual(@as(u16, 0x1001), s.c64.cpu.pc);
    try testing.expectEqual(.brk, s.run(&.{ 0xEA, 0x00 }, 100));
    try testing.expectEqual(@as(u16, 0x1001), s.c64.cpu.pc);
    // with a handler, BRK is an instruction like any other
    var c = Code{};
    c.set(0x0316, 0x00);
    c.set(0x0317, 0x12);
    c.add(&.{ 0x00, 0xEA, 0x8D, 1, 0xD4 }); // BRK, a byte it skips, STA $D401
    c.stay();
    s.c64.cpu.writeMem(&.{ 0x8D, 0, 0xD4, 0x4C, 0x81, 0xEA }, 0x1200);
    try testing.expectEqual(.cycle, s.run(c.bytes(), 200));
    try testing.expectEqual(@as(usize, 2), s.writes.items.len);
}

test "poke sets I/O registers without taking time" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    const m = &s.c64.machine.?;
    const clock = m.clock;
    s.c64.poke(0xD012, 0x80);
    s.c64.poke(0xD01A, 1);
    s.c64.poke(0xDC0D, 0x7F);
    try testing.expectEqual(clock, m.now());
    try testing.expectEqual(@as(u8, 0), m.cia1.icr_mask);
    s.c64.cpu.writeMem(&.{ 0x8D, 0, 0xD4, 0x0E, 0x19, 0xD0, 0x4C, 0x81, 0xEA }, 0x1200);
    s.c64.poke(0x0314, 0x00);
    s.c64.poke(0x0315, 0x12);
    try testing.expectEqual(.cycle, s.run(&.{0x60}, 5 * 19656));
    try testing.expectEqual(@as(usize, 5), s.writes.items.len);
}

test "after powerOff, call works as always" {
    const s = try Setup.init(.pal);
    defer s.deinit();
    _ = s.run(&.{0x60}, 100_000);
    s.c64.powerOff();
    s.writes.clearRetainingCapacity();
    s.c64.cpu.writeMem(&.{ 0xA9, 5, 0x8D, 0, 0xD4, 0x60 }, 0x1000);
    s.c64.call(0x1000);
    try testing.expectEqual(.rts, s.c64.cpu.exit_reason);
    try testing.expectEqual(@as(u8, 5), s.c64.sid.registers[0]);
    try testing.expectEqual(@as(usize, 0), s.writes.items.len);
}
