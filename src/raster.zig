//! The VIC-II as a program sees its timing when a machine is on (`c64.powerOn()`): the current line, the raster interrupt,
//! and the cycles it takes from the CPU for bad lines and sprites. No picture, and no collisions.
const std = @import("std");
const Vic = @import("vic.zig");
const IrqLine = @import("irqline.zig");

pub const Raster = @This();

regs: [0x40]u8 = @splat(0),
lines: u16,
line_cycles: u8,

line: u16 = 0,
/// The first cycle of the current line.
line_start: u64 = 0,
frame: u64 = 0,
/// The screen was on in line $30: this frame has bad lines.
den: bool = false,
/// The sprites whose data the VIC reads in this line, the position in their 63 bytes, and for the ones with double height:
/// whether the row is over after this line.
sprites: u8 = 0,
sprite_bytes: [8]u6 = @splat(0),
row_ends: u8 = 0xFF,
/// What comes next in this line, see `sync()`.
stage: enum { compare, rows, first_check, second_check, done } = .rows,
irq_flags: u8 = 0, // $D019, bits 0-3
irq: IrqLine = .{},
/// Nothing happens before this cycle: no new line, no cycle taken from the CPU.
next: u64 = 0,

const first_bad_line = 0x30;
const last_bad_line = 0xF7;
/// In a bad line, the CPU cannot read from the 12th cycle on until the 54th is over. (It can still write in the first
/// three of them, more than three writes in a row do not exist.)
const steal_from = 11;
const steal_until = 54;

// The 16th cycle ends a row of a sprite. In the 55th and 56th, the VIC looks which sprites begin in this line, and in the
// 56th it goes on with the ones of double height. From the 55th on, it takes the bus for sprite 0: 3 cycles ahead, as in a
// bad line, and 2 for the data. The others follow at a distance of 2 cycles, the last ones at the start of the next line.
// All of this is one cycle later on NTSC, with its longer lines, but for the double height.
const row_cycle = 15;
const check_cycle = 54;
const height_cycle = 55;
const sprite_cycles = 5;

/// Where the beam is when a tune starts in cycle `start`: measured in VICE.
pub fn init(model: Vic.Model, start: u64) Raster {
    return switch (model) {
        .pal => .{ .lines = 312, .line_cycles = 63, .line = 8, .line_start = start - 4 },
        .ntsc => .{ .lines = 263, .line_cycles = 65, .line = 7, .line_start = start - 51 },
    };
}

fn compareLine(r: *const Raster) u16 {
    return @as(u16, r.regs[0x11] & 0x80) << 1 | r.regs[0x12];
}

fn badLine(r: *const Raster) bool {
    return r.den and r.line >= first_bad_line and r.line <= last_bad_line and
        r.line & 7 == r.regs[0x11] & 7;
}

/// Goes on to cycle `now`.
pub fn sync(r: *Raster, now: u64) void {
    while (true) {
        const cycle = now - r.line_start;
        switch (r.stage) {
            .compare => {
                const late = @intFromBool(r.line == 0); // line 0 is one cycle late
                if (cycle < late) break;
                if (r.line == r.compareLine()) r.trigger(r.line_start + late);
                r.stage = .rows;
            },
            .rows => {
                if (cycle < row_cycle) break;
                r.endRows();
                r.stage = .first_check;
            },
            .first_check => {
                if (cycle < r.checkCycle()) break;
                r.beginSprites();
                if (r.checkCycle() == height_cycle) r.nextHalfRow();
                r.stage = .second_check;
            },
            .second_check => {
                if (cycle < r.checkCycle() + 1) break;
                r.beginSprites();
                if (r.checkCycle() + 1 == height_cycle) r.nextHalfRow();
                r.stage = .done;
            },
            .done => {
                if (cycle < r.line_cycles) break;
                r.nextLine();
                r.stage = .compare;
            },
        }
    }
    r.schedule(now);
}

fn nextLine(r: *Raster) void {
    r.line_start += r.line_cycles;
    r.line += 1;
    if (r.line == r.lines) {
        r.line = 0;
        r.frame += 1;
        r.den = false;
    }
    if (r.line == first_bad_line and r.regs[0x11] & 0x10 != 0) r.den = true;
}

/// Double height: a row ends every other line.
fn nextHalfRow(r: *Raster) void {
    r.row_ends ^= r.regs[0x17] & r.sprites;
}

fn checkCycle(r: *const Raster) u8 {
    return check_cycle + (r.line_cycles - 63) / 2;
}

fn beginSprites(r: *Raster) void {
    for (0..8) |n| {
        const bit = @as(u8, 1) << @intCast(n);
        if (r.regs[0x15] & bit == 0 or r.sprites & bit != 0) continue;
        if (r.regs[2 * n + 1] != @as(u8, @truncate(r.line))) continue;
        r.sprites |= bit;
        r.sprite_bytes[n] = 0;
        r.row_ends |= bit;
    }
}

fn endRows(r: *Raster) void {
    for (0..8) |n| {
        const bit = @as(u8, 1) << @intCast(n);
        if (r.sprites & r.row_ends & bit == 0) continue;
        r.sprite_bytes[n] +%= 3;
        if (r.sprite_bytes[n] == 63) r.sprites &= ~bit;
    }
}

/// Back to normal height, which ends the row at once. In the cycle before the VIC counts, this mixes up the bits of the
/// old and the new position ("sprite crunch").
fn setHeight(r: *Raster, double: u8, now: u64) void {
    const changed = ~double & ~r.row_ends;
    if (now - r.line_start == row_cycle - 1) for (&r.sprite_bytes, 0..) |*byte, n| {
        if (changed & @as(u8, 1) << @intCast(n) == 0) continue;
        const new = byte.* +% 3;
        byte.* = ((0x2A & byte.* & new) | (0x15 & (byte.* | new))) -% 3;
    };
    r.row_ends |= changed;
}

fn schedule(r: *Raster, now: u64) void {
    r.next = r.line_start + r.line_cycles;
    if (r.stage == .compare) r.next = r.line_start + 1;
    if (r.badLine() and now < r.line_start + steal_until) r.next = r.line_start + steal_from;
    // with sprites, every read has to look
    if (r.sprites | r.regs[0x15] != 0) r.next = now;
}

/// How many cycles a read in cycle `now` has to wait for the VIC.
pub fn stolen(r: *Raster, now: u64) u8 {
    var cycle = now;
    while (true) : (cycle += 1) {
        r.sync(cycle);
        if (!r.takesBus(cycle)) return @intCast(cycle - now);
    }
}

fn takesBus(r: *const Raster, now: u64) bool {
    const cycle = now - r.line_start;
    if (cycle >= steal_from and cycle < steal_until and r.badLine()) return true;
    if (r.sprites == 0) return false;
    // since the beginning of the block for sprite 0, which can be in the line before
    const start = r.checkCycle();
    const since = if (cycle >= start) cycle - start else cycle + r.line_cycles - start;
    for (0..8) |n| {
        if (r.sprites & @as(u8, 1) << @intCast(n) == 0) continue;
        if (since >= 2 * n and since < 2 * n + sprite_cycles) return true;
    }
    return false;
}

fn trigger(r: *Raster, now: u64) void {
    r.irq_flags |= 1;
    r.updateLine(now);
}

fn updateLine(r: *Raster, now: u64) void {
    if (r.irq_flags & r.regs[0x1A] & 0x0F == 0) {
        r.irq.release(now);
    } else {
        r.irq.raise(now);
    }
}

/// The line counter goes back to 0 one cycle late.
fn visibleLine(r: *const Raster, now: u64) u16 {
    return if (r.line == 0 and now == r.line_start) r.lines - 1 else r.line;
}

pub fn read(r: *Raster, reg: u6, now: u64) u8 {
    r.sync(now);
    return switch (reg) {
        0x11 => r.regs[0x11] & 0x7F | @as(u8, @intCast(r.visibleLine(now) >> 8)) << 7,
        0x12 => @truncate(r.visibleLine(now)),
        0x16 => r.regs[reg] | 0xC0,
        0x18 => r.regs[reg] | 0x01,
        0x19 => r.irq_flags | 0x70 | @as(u8, if (r.irq.since != null) 0x80 else 0),
        0x1A => r.regs[reg] | 0xF0,
        0x1E, 0x1F => 0, // no sprites, no collisions
        0x20...0x2E => r.regs[reg] | 0xF0,
        0x2F...0x3F => 0xFF,
        else => r.regs[reg],
    };
}

pub fn write(r: *Raster, reg: u6, value: u8, now: u64) void {
    r.sync(now);
    const compare = r.compareLine();
    if (reg == 0x19) r.irq_flags &= ~value else r.regs[reg] = value;
    switch (reg) {
        0x11, 0x12 => {
            if (r.line == first_bad_line and r.regs[0x11] & 0x10 != 0) r.den = true;
            // the comparison never stops: setting it to the current line triggers, too
            if (r.compareLine() != compare and r.compareLine() == r.visibleLine(now)) r.trigger(now);
            r.schedule(now);
        },
        0x15 => r.schedule(now),
        0x17 => r.setHeight(value, now),
        0x19, 0x1A => r.updateLine(now),
        else => {},
    }
}
