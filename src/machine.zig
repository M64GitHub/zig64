//! A C64 that keeps running, with real interrupts: what `c64.powerOn()` turns on. The CPU sends all its memory accesses
//! through here, each one in its own cycle.
const std = @import("std");
const Cpu = @import("cpu.zig");
const Vic = @import("vic.zig");
const Cia = @import("cia.zig");
const Raster = @import("raster.zig");
const kernal = @import("kernal.zig");

pub const Machine = @This();

/// Cycles since the machine was turned on, `cpu.cycles_executed` is the lower half of it. The tune starts at `clock_start`.
clock: u64,
cpu: *Cpu,
cia1: Cia = .{}, // IRQ
cia2: Cia = .{ .inputs = .{ 0x3F, 0xFF } }, // NMI
raster: Raster,
roms: Roms,
sid: SidHooks,

port: [2]u8 = .{ 0x2F, 0x37 }, // the direction and data registers of the CPU's port, $00 and $01
/// LORAM, HIRAM, CHAREN: what is visible in $A000-$FFFF.
bank: u3 = 7,
color_ram: [0x400]u8 = @splat(0),

/// The cycle of an NMI that has not been taken yet.
nmi_since: ?u64 = null,
/// The I flag as the interrupt logic sees it: CLI, SEI and PLP change it one instruction later.
irq_masked: bool = true,
/// How long the VIC has held up the last read.
halted: u8 = 0,
/// How many more cycles than usual an interrupt has to wait after this instruction. A taken branch does not look for
/// interrupts in its last cycle.
late: u8 = 0,
/// The same for an IRQ only: SEI held up by the VIC lets through what the CPU had seen before.
irq_late: u8 = 0,
/// An interrupt or BRK has just been entered: the first instruction of the handler comes before any other interrupt.
entered: bool = false,

pub const Stop = enum {
    cycle, // the cycle was reached
    brk, // BRK while $0316 still points to the KERNAL: the tune has crashed. With a handler of its own it goes on.
    jam, // a JAM opcode
};

pub const PowerOn = struct {
    roms: Roms = .{},
    sid: SidHooks = .{},
};

/// null: a small stub of our own for the KERNAL (the vectors, register save, the jumps through $0314, $0316 and $0318,
/// and the exits $EA31, $EA7E, $EA81, $FEBC; everything else is $60, so that a call to any other routine returns), RAM
/// for BASIC and the characters.
pub const Roms = struct {
    kernal: ?*const [0x2000]u8 = null,
    basic: ?*const [0x2000]u8 = null,
    chargen: ?*const [0x1000]u8 = null,
};

/// Every access to $D400-$D7FF and $DE00-$DFFF while I/O is visible, with the raw address: 2SID and 3SID work without
/// more API. `c64.sid.registers` follows the writes to $D400-$D418 as before. `cycle` is the one of the access itself,
/// not of the instruction. Read-modify-write instructions write twice.
pub const SidHooks = struct {
    ctx: ?*anyopaque = null,
    write: ?*const fn (ctx: ?*anyopaque, cycle: u64, addr: u16, value: u8) void = null,
    /// For $D41B and $D41C: clock reSID up to `cycle`, then ask it. Without a hook, reads return the last value written.
    read: ?*const fn (ctx: ?*anyopaque, cycle: u64, addr: u16) u8 = null,
};

/// Where a routine called by `start()` returns to: here the CPU idles. The address is the CPU's port, no program is there.
pub const idle_enter: u16 = 0x0000;
pub const idle_loop: u16 = 0x0001;

// The state VICE's player starts a tune in: it turns timer A on, and gets to the first instruction 66 cycles later.
pub const clock_start = 128;
const timer_start = clock_start - 66;

// The mains drive the clocks of the CIAs: cycles between two pulses at 50 and 60 Hz, and the first one after the start.
const mains_pal = 19706;
const mains_ntsc = 17046;
const mains_start = 19209;

pub fn init(cpu: *Cpu, model: Vic.Model, options: PowerOn) Machine {
    var m = Machine{
        .clock = clock_start,
        .cpu = cpu,
        .raster = .init(model, clock_start),
        .roms = options.roms,
        .sid = options.sid,
    };
    m.raster.regs[0x11] = 0x1B; // screen on, the raster compare value is 0
    const latch: u16 = switch (model) {
        .pal => 0x4025,
        .ntsc => 0x4295,
    };
    m.cia1.write(4, @truncate(latch), 0);
    m.cia1.write(5, @truncate(latch >> 8), 0);
    m.cia1.write(13, 0x81, timer_start - 4);
    m.cia1.write(14, 0x01, timer_start);
    for ([_]*Cia{ &m.cia1, &m.cia2 }) |cia| {
        cia.pulse_period = switch (model) {
            .pal => mains_pal,
            .ntsc => mains_ntsc,
        };
        cia.pulse_next = clock_start + mains_start;
    }
    return m;
}

/// The cycle the CPU is in.
pub fn now(m: *const Machine) u64 {
    return m.clock + (m.cpu.cycles_executed -% @as(u32, @truncate(m.clock)));
}

// ---- what the CPU does in a cycle

/// Reads wait while the VIC has the bus.
pub fn wait(m: *Machine) void {
    const cycle = m.now();
    m.halted = if (cycle >= m.raster.next) m.raster.stolen(cycle) else 0;
    m.cpu.cycles_executed +%= m.halted;
}

/// Reads in the current cycle. The caller has waited, and counts the cycle.
pub fn load(m: *Machine, addr: u16) u8 {
    return if (m.isIo(addr)) m.loadIo(addr) else m.look(addr);
}

fn isIo(m: *const Machine, addr: u16) bool {
    return addr >> 12 == 0xD and m.bank & 3 != 0 and m.bank & 4 != 0;
}

/// RAM or ROM, whatever is visible. It never touches the chips: for I/O, it shows the RAM below.
pub fn look(m: *const Machine, addr: u16) u8 {
    if (addr >= 0xA000) switch (addr >> 12) {
        0xA, 0xB => if (m.bank & 3 == 3) if (m.roms.basic) |rom| return rom[addr - 0xA000],
        0xD => if (m.bank & 3 != 0 and m.bank & 4 == 0) if (m.roms.chargen) |rom| return rom[addr - 0xD000],
        0xE, 0xF => if (m.bank & 2 != 0) return (m.roms.kernal orelse &kernal.rom)[addr - 0xE000],
        else => {},
    };
    return m.cpu.mem.data[addr];
}

/// Writes in the current cycle. ROM does not get in the way: the RAM below it is written.
pub fn store(m: *Machine, addr: u16, value: u8) void {
    if (addr < 2) {
        m.port[addr] = value;
        // what is an input reads as 1, if there is something on the line: the memory configuration and the datasette
        const data = (m.port[1] & m.port[0]) | (~m.port[0] & 0x17);
        m.bank = @truncate(data);
        m.cpu.mem.data[0] = m.port[0];
        m.cpu.mem.data[1] = data;
        return;
    }
    if (m.isIo(addr)) return m.storeIo(addr, value);
    m.cpu.mem.data[addr] = value;
}

fn loadIo(m: *Machine, addr: u16) u8 {
    const cycle = m.now();
    switch (@as(u4, @truncate(addr >> 8))) {
        0x0...0x3 => return m.raster.read(@truncate(addr), cycle),
        0x8...0xB => return m.color_ram[addr & 0x3FF] | 0xF0,
        0xC => return m.cia1.read(@truncate(addr), cycle),
        0xD => {
            m.syncCia2(cycle);
            return m.cia2.read(@truncate(addr), cycle);
        },
        0x4...0x7, 0xE, 0xF => {
            if (m.sid.read) |read| return read(m.sid.ctx, cycle, addr);
            const reg = addr -% m.cpu.sid.base_address;
            return if (reg < m.cpu.sid.registers.len) m.cpu.sid.registers[reg] else 0;
        },
    }
}

fn storeIo(m: *Machine, addr: u16, value: u8) void {
    const cycle = m.now();
    switch (@as(u4, @truncate(addr >> 8))) {
        0x0...0x3 => m.raster.write(@truncate(addr), value, cycle),
        0x8...0xB => m.color_ram[addr & 0x3FF] = value & 0x0F,
        0xC => m.cia1.write(@truncate(addr), value, cycle),
        0xD => {
            m.syncCia2(cycle);
            m.cia2.write(@truncate(addr), value, cycle);
        },
        0x4...0x7, 0xE, 0xF => {
            const reg = addr -% m.cpu.sid.base_address;
            if (reg < m.cpu.sid.registers.len) m.cpu.sid.writeRegisterCycle(reg, value, cycle);
            if (m.sid.write) |write| write(m.sid.ctx, cycle, addr, value);
        },
    }
}

// ---- interrupts

/// The NMI is an edge: it counts when the line becomes active, even if it is not any more when the CPU gets to it.
fn syncCia2(m: *Machine, cycle: u64) void {
    const before = m.cia2.line.since;
    m.cia2.sync(cycle);
    if (before == null) if (m.cia2.line.since) |since| {
        m.nmi_since = since;
    };
}

/// This many cycles after its line has become active, an interrupt is taken instead of the next instruction.
const interrupt_delay = 2;

/// Has the CPU seen the line, active since cycle `since`, for long enough? (It does so while the VIC halts it, too.)
fn seen(m: *const Machine, since: u64, cycle: u64) bool {
    return cycle >= since + interrupt_delay + m.late;
}

/// Between two instructions: the vector of the interrupt that comes now, null if there is none.
pub fn interrupt(m: *Machine) ?u16 {
    if (m.clock > m.cia1.next) m.cia1.sync(m.clock);
    if (m.clock > m.cia2.next) m.syncCia2(m.clock);
    if (m.clock >= m.raster.next) m.raster.sync(m.clock);

    if (m.entered) {
        m.entered = false;
        return null;
    }
    if (m.nmi_since) |since| if (m.seen(since, m.clock)) {
        m.nmi_since = null;
        return 0xFFFA;
    };
    // the IRQ is a level: it comes again and again until the program has acknowledged it, or has set I
    if (m.irq_masked) return null;
    const never = std.math.maxInt(u32) << 16;
    // the CPU has looked in the last cycle but one, whatever has released the line then or later came too late
    const looked = m.clock - 2;
    const since = @min(
        m.cia1.line.activeIn(looked) orelse never,
        m.raster.irq.activeIn(looked) orelse never,
    );
    return if (m.seen(since + m.irq_late, m.clock)) 0xFFFE else null;
}

/// An IRQ is being entered, all but the vector is done.
pub fn nmiTakesOver(m: *Machine) bool {
    const cycle = m.now();
    if (cycle > m.cia2.next) m.syncCia2(cycle);
    const since = m.nmi_since orelse return false;
    if (!m.seen(since, cycle)) return false;
    m.nmi_since = null;
    return true;
}

/// BRK without anybody to handle it.
pub fn brkIsCrash(m: *const Machine) bool {
    const mem = &m.cpu.mem.data;
    return m.bank & 2 != 0 and mem[0x0316] == kernal.brk_default & 0xFF and mem[0x0317] == kernal.brk_default >> 8;
}
