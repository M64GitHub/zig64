//! CIA 6526: timers, clock and interrupts, exact to the cycle. Nobody clocks it all the time: `sync()` catches up when
//! the CPU looks at a register, or when an interrupt is due (`next`). Not there yet: the serial port.
//!
//! The chip needs a few cycles from an event to its effect. As in Wolfgang Lorenz' software model of the 6526, bits that
//! move on by one place per cycle stand for these delays (`delay`), and `feed` puts new ones in at the first place.
const std = @import("std");
const IrqLine = @import("irqline.zig");

pub const Cia = @This();

pub const Timer = struct {
    latch: u16 = 0xFFFF,
    counter: u16 = 0xFFFF,
    control: u8 = 0, // CRA, CRB
};

a: Timer = .{},
b: Timer = .{},
icr_mask: u8 = 0, // enabled interrupts
icr_flags: u8 = 0, // what has happened since the last read of the ICR; bit 7: the interrupt line is active
ports: [4]u8 = @splat(0), // PRA, PRB, DDRA, DDRB
serial: u8 = 0, // the serial port: only stored
inputs: [2]u8 = @splat(0xFF), // what is connected to the ports

/// The time of day (TOD): tenths, seconds, minutes, hours, all BCD. Bit 7 of the hours: PM. It stands still until the
/// tenths are written.
tod: [4]u8 = .{ 0, 0, 0, 1 },
alarm: [4]u8 = @splat(0),
tod_runs: bool = false,
/// What the CPU reads after it has read the hours, until it reads the tenths.
tod_latch: ?[4]u8 = null,
/// The clock counts the pulses of the mains: the cycle of the next one, and how many cycles there are between two.
pulse_next: u64 = std.math.maxInt(u64),
pulse_period: u32 = 0,
pulses: u3 = 0,

/// All cycles before this one are done.
clock: u64 = 0,
/// The interrupt line cannot change before this cycle.
next: u64 = 0,
line: IrqLine = .{},
/// The cycle of the last read of the ICR.
icr_read: u64 = 0,
delay: u32 = 0,
feed: u32 = 0,

const count_a0 = 1 << 0;
const count_a1 = 1 << 1;
const count_a2 = 1 << 2;
const count_a3 = 1 << 3;
const count_b0 = 1 << 4;
const count_b1 = 1 << 5;
const count_b2 = 1 << 6;
const count_b3 = 1 << 7;
const load_a0 = 1 << 8;
const load_a1 = 1 << 9;
const load_a2 = 1 << 10;
const load_b0 = 1 << 11;
const load_b1 = 1 << 12;
const load_b2 = 1 << 13;
const interrupt0 = 1 << 14;
const interrupt1 = 1 << 15;
const one_shot_a = 1 << 16;
const one_shot_b = 1 << 17;
/// The first places: nothing moves into them from the place before.
const first: u32 = count_a0 | count_b0 | load_a0 | load_b0 | interrupt0 | one_shot_a | one_shot_b | 1 << 18;
const all_a: u32 = count_a0 | count_a1 | count_a2 | count_a3;
const all_b: u32 = count_b0 | count_b1 | count_b2 | count_b3;

/// One cycle.
fn tick(cia: *Cia) void {
    var events: u8 = 0;

    if (cia.clock == cia.pulse_next) {
        cia.pulse_next += cia.pulse_period;
        if (cia.tod_runs and cia.pulse()) events |= 4;
    }

    if (cia.delay & count_a3 != 0) cia.a.counter -%= 1;
    if (cia.a.counter == 0 and cia.delay & count_a2 != 0) {
        events |= 1;
        cia.delay |= load_a1;
        if ((cia.delay | cia.feed) & one_shot_a != 0) {
            cia.a.control &= ~@as(u8, 1);
            cia.delay &= ~@as(u32, count_a0 | count_a1 | count_a2);
            cia.feed &= ~@as(u32, count_a0);
        }
        // timer B counts the underflows of timer A (CNT, the other condition, is always high)
        if (cia.b.control & 0x41 == 0x41) cia.delay |= count_b1;
    }
    if (cia.delay & load_a1 != 0) {
        cia.a.counter = cia.a.latch;
        cia.delay &= ~@as(u32, count_a2);
    }

    if (cia.delay & count_b3 != 0) cia.b.counter -%= 1;
    if (cia.b.counter == 0 and cia.delay & count_b2 != 0) {
        events |= 2;
        cia.delay |= load_b1;
        if ((cia.delay | cia.feed) & one_shot_b != 0) {
            cia.b.control &= ~@as(u8, 1);
            cia.delay &= ~@as(u32, count_b0 | count_b1 | count_b2);
            cia.feed &= ~@as(u32, count_b0);
        }
    }
    if (cia.delay & load_b1 != 0) {
        cia.b.counter = cia.b.latch;
        cia.delay &= ~@as(u32, count_b2);
    }

    // a bug of the chip: reading the ICR in the cycle in which timer B underflows loses the flag, but not the interrupt
    const lost: u8 = if (cia.icr_read == cia.clock) 2 else 0;
    cia.icr_flags |= events & ~lost;
    if (events & cia.icr_mask != 0) cia.delay |= interrupt0;
    if (cia.delay & interrupt1 != 0 and cia.line.since == null) {
        cia.icr_flags |= 0x80;
        cia.line.raise(cia.clock + 1); // the line follows one cycle after the flag
    }

    cia.delay = (cia.delay << 1) & ~first | cia.feed;
    cia.clock += 1;
}

/// One pulse of the mains. Returns true when it is time for the alarm.
fn pulse(cia: *Cia) bool {
    cia.pulses +%= 1;
    // CRA, bit 7: the mains have 50 Hz
    const per_tenth: u3 = if (cia.a.control & 0x80 != 0) 5 else 6;
    if (cia.pulses != per_tenth) return false;
    cia.pulses = 0;

    const t = &cia.tod;
    t[0] = (t[0] + 1) & 0x0F;
    if (t[0] == 10) {
        t[0] = 0;
        if (countTo60(&t[1]) and countTo60(&t[2])) {
            const pm = t[3] & 0x80;
            t[3] = switch (t[3] & 0x1F) {
                0x09 => pm | 0x10,
                0x11 => (pm ^ 0x80) | 0x12, // noon, midnight
                0x12 => pm | 0x01,
                else => |hour| pm | ((hour + 1) & 0x1F),
            };
        }
    }
    return std.mem.eql(u8, t, &cia.alarm);
}

/// BCD, returns true at the end of a minute or an hour.
fn countTo60(value: *u8) bool {
    value.* += 1;
    if (value.* & 0x0F == 10) value.* += 6;
    if (value.* != 0x60) {
        value.* &= 0x7F;
        return false;
    }
    value.* = 0;
    return true;
}

/// Writes to the clock, or to the alarm when bit 7 of CRB is set.
fn writeTod(cia: *Cia, digit: u2, value: u8) void {
    const set_alarm = cia.b.control & 0x80 != 0;
    const was_time = std.mem.eql(u8, &cia.tod, &cia.alarm);
    var new = value & ([4]u8{ 0x0F, 0x7F, 0x7F, 0x9F })[digit];
    if (set_alarm) {
        cia.alarm[digit] = new;
    } else {
        // the chip turns AM and PM around when it is set to 12
        if (digit == 3 and new & 0x1F == 0x12) new ^= 0x80;
        cia.tod[digit] = new;
        // the hours stop the clock, the tenths start it
        if (digit == 3) cia.tod_runs = false;
        if (digit == 0 and !cia.tod_runs) {
            cia.tod_runs = true;
            cia.pulses = 0;
        }
    }
    if (!was_time and std.mem.eql(u8, &cia.tod, &cia.alarm)) {
        cia.icr_flags |= 4;
        if (cia.icr_mask & 4 != 0) cia.delay |= interrupt0;
    }
}

/// How many cycles from now on do nothing but count: 0 while anything is on its way through the delays.
fn quiet(cia: *const Cia) u64 {
    const a = cia.feed & count_a0 != 0;
    const b = cia.feed & count_b0 != 0;
    var steady = cia.feed;
    if (a) steady |= all_a;
    if (b) steady |= all_b;
    if (cia.delay != steady) return 0;
    var n: u64 = @min(cia.pulse_next - cia.clock, std.math.maxInt(u32));
    if (a) n = @min(n, cia.a.counter -| 1);
    if (b) n = @min(n, cia.b.counter -| 1);
    return n;
}

/// Does everything before cycle `now`.
pub fn sync(cia: *Cia, now: u64) void {
    while (cia.clock < now) {
        const n = @min(cia.quiet(), now - cia.clock);
        if (n == 0) {
            cia.tick();
            continue;
        }
        if (cia.feed & count_a0 != 0) cia.a.counter -= @intCast(n);
        if (cia.feed & count_b0 != 0) cia.b.counter -= @intCast(n);
        cia.clock += n;
    }
    cia.next = cia.clock + cia.quiet();
}

/// The CPU reads register `reg` in cycle `now`.
pub fn read(cia: *Cia, reg: u4, now: u64) u8 {
    cia.sync(now);
    return switch (reg) {
        0, 1 => (cia.ports[reg] | ~cia.ports[@as(usize, reg) + 2]) & cia.inputs[reg],
        2, 3 => cia.ports[reg],
        4 => @truncate(cia.a.counter),
        5 => @truncate(cia.a.counter >> 8),
        6 => @truncate(cia.b.counter),
        7 => @truncate(cia.b.counter >> 8),
        8...11 => {
            if (reg == 11 and cia.tod_latch == null) cia.tod_latch = cia.tod;
            const time = cia.tod_latch orelse cia.tod;
            if (reg == 8) cia.tod_latch = null;
            return time[reg - 8];
        },
        12 => cia.serial,
        13 => {
            const flags = cia.icr_flags;
            cia.icr_flags = 0;
            cia.icr_read = now;
            cia.line.release(now);
            cia.delay &= ~@as(u32, interrupt0 | interrupt1);
            cia.next = now;
            return flags;
        },
        14 => cia.a.control,
        15 => cia.b.control,
    };
}

/// The CPU writes register `reg` in cycle `now`.
pub fn write(cia: *Cia, reg: u4, value: u8, now: u64) void {
    cia.sync(now);
    cia.next = now;
    switch (reg) {
        0...3 => cia.ports[reg] = value,
        // in the cycle after a reload, a new latch value still gets through to the counter
        4 => {
            cia.a.latch = cia.a.latch & 0xFF00 | value;
            if (cia.delay & load_a2 != 0) cia.a.counter = cia.a.latch;
        },
        5 => {
            cia.a.latch = cia.a.latch & 0x00FF | @as(u16, value) << 8;
            if (cia.delay & load_a2 != 0) cia.a.counter = cia.a.latch;
            if (cia.a.control & 1 == 0) cia.delay |= load_a0;
        },
        6 => {
            cia.b.latch = cia.b.latch & 0xFF00 | value;
            if (cia.delay & load_b2 != 0) cia.b.counter = cia.b.latch;
        },
        7 => {
            cia.b.latch = cia.b.latch & 0x00FF | @as(u16, value) << 8;
            if (cia.delay & load_b2 != 0) cia.b.counter = cia.b.latch;
            if (cia.b.control & 1 == 0) cia.delay |= load_b0;
        },
        8...11 => cia.writeTod(@truncate(reg), value),
        12 => cia.serial = value,
        13 => {
            // bit 7 set: enable the interrupts whose bits are set, clear: disable them
            if (value & 0x80 != 0) cia.icr_mask |= value & 0x1F else cia.icr_mask &= ~(value & 0x1F);
            if (cia.icr_flags & cia.icr_mask != 0 and cia.line.since == null) cia.delay |= interrupt0;
        },
        14 => {
            // bit 5: count CNT, which never changes
            cia.setCounting(value & 0x21 == 0x01, count_a0, count_a1);
            if (value & 0x08 != 0) cia.feed |= one_shot_a else cia.feed &= ~@as(u32, one_shot_a);
            if (value & 0x10 != 0) cia.delay |= load_a0;
            cia.a.control = value & ~@as(u8, 0x10);
        },
        15 => {
            // stopped: an underflow of timer A that is on its way does not count any more
            if (value & 1 == 0 and cia.b.control & 0x40 != 0) cia.delay &= ~@as(u32, count_b2);
            cia.setCounting(value & 0x61 == 0x01, count_b0, count_b1);
            if (value & 0x08 != 0) cia.feed |= one_shot_b else cia.feed &= ~@as(u32, one_shot_b);
            if (value & 0x10 != 0) cia.delay |= load_b0;
            cia.b.control = value & ~@as(u8, 0x10);
        },
    }
}

fn setCounting(cia: *Cia, on: bool, comptime count0: u32, comptime count1: u32) void {
    if (on) {
        cia.delay |= count0 | count1;
        cia.feed |= count0;
    } else {
        cia.delay &= ~(count0 | count1);
        cia.feed &= ~count0;
    }
}
