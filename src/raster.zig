//! The VIC-II as a program sees its timing when a machine is on (`c64.powerOn()`): the current line, the raster interrupt,
//! and the cycles it takes from the CPU in bad lines. No picture, no sprites.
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

/// Goes on to the line of cycle `now`.
pub fn sync(r: *Raster, now: u64) void {
    while (now >= r.line_start + r.line_cycles) {
        r.line_start += r.line_cycles;
        r.line += 1;
        if (r.line == r.lines) {
            r.line = 0;
            r.frame += 1;
            r.den = false;
        }
        if (r.line == first_bad_line and r.regs[0x11] & 0x10 != 0) r.den = true;
        // line 0 is one cycle late
        if (r.line == r.compareLine()) r.trigger(r.line_start + @intFromBool(r.line == 0));
    }
    r.schedule(now);
}

fn schedule(r: *Raster, now: u64) void {
    r.next = r.line_start + r.line_cycles;
    if (r.badLine() and now < r.line_start + steal_until) r.next = r.line_start + steal_from;
}

/// How many cycles a read in cycle `now` has to wait for the VIC.
pub fn stolen(r: *Raster, now: u64) u8 {
    r.sync(now);
    if (now < r.next or !r.badLine()) return 0;
    r.next = r.line_start + r.line_cycles;
    return @intCast(r.line_start + steal_until - now);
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
            if (r.compareLine() != compare and r.compareLine() == r.line) r.trigger(now);
            r.schedule(now);
        },
        0x19, 0x1A => r.updateLine(now),
        else => {},
    }
}
