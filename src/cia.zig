//! CIA 6526: timers and interrupts, exact to the cycle. Nobody clocks it all the time: `sync()` catches up when the CPU
//! looks at a register, or when an interrupt is due (`next`). Not there yet: the TOD clock and the serial port.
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
other: [5]u8 = @splat(0), // TOD and serial port: only stored
inputs: [2]u8 = @splat(0xFF), // what is connected to the ports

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

/// How many cycles from now on do nothing but count: 0 while anything is on its way through the delays.
fn quiet(cia: *const Cia) u64 {
    const a = cia.feed & count_a0 != 0;
    const b = cia.feed & count_b0 != 0;
    var steady = cia.feed;
    if (a) steady |= all_a;
    if (b) steady |= all_b;
    if (cia.delay != steady) return 0;
    var n: u64 = std.math.maxInt(u32);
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
        8...12 => cia.other[reg - 8],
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
        8...12 => cia.other[reg - 8] = value,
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
