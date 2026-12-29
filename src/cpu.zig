const std = @import("std");

const Ram64k = @import("mem.zig");
const Sid = @import("sid.zig");
const Vic = @import("vic.zig");
const Asm = @import("asm.zig");
const Machine = @import("machine.zig");

pub const Cpu = @This();

pc: u16,
sp: u8,
a: u8,
x: u8,
y: u8,
status: u8,
flags: CpuFlags,
opcode_last: u8,
cycles_executed: u32,
cycles_last_step: u8,
mem: *Ram64k,
sid: *Sid,
vic: *Vic,
dbg_enabled: bool,
rti_exited: bool,
exit_reason: ExitReason,
/// Set while a machine is on (`c64.powerOn()`): memory accesses and interrupts are up to it.
machine: ?*Machine = null,

/// Why the last `runStep()` returned 0.
pub const ExitReason = enum {
    none, // it did not: the program goes on
    rts, // RTS with nothing left on the stack
    rti, // jumped to the end of the KERNAL's interrupt routine ($EA31, $EA81)
    brk, // BRK: the PC is at the handler from $FFFE
    jam, // a JAM opcode: the PC stays on it, only a reset gets a real 6510 out of this
};

pub const CpuFlags = struct {
    c: u1,
    z: u1,
    i: u1,
    d: u1,
    b: u1,
    unused: u1,
    v: u1,
    n: u1,
};

pub const FlagBit = enum(u8) {
    negative = 0b10000000,
    overflow = 0b01000000,
    unused = 0b000100000,
    brk = 0b000010000,
    decimal = 0b000001000,
    intDisable = 0b000000100,
    zero = 0b000000010,
    carry = 0b000000001,
};

pub fn init(mem: *Ram64k, sid: *Sid, vic: *Vic, pc_start: u16) Cpu {
    return Cpu{
        .pc = pc_start,
        .sp = 0xFF,
        .a = 0,
        .x = 0,
        .y = 0,
        .status = 0x00, // Default status flags (Interrupt disable set)
        .flags = CpuFlags{
            .c = 0,
            .z = 0,
            .i = 1, // Interrupt Disable set on boot
            .d = 0,
            .b = 0,
            .unused = 1, // Always 1 in 6502
            .v = 0,
            .n = 0,
        },
        .cycles_executed = 0,
        .cycles_last_step = 0,
        .opcode_last = 0x00, // No opcode executed yet
        .mem = mem,
        .sid = sid,
        .vic = vic,
        .dbg_enabled = false,
        .rti_exited = false,
        .exit_reason = .none,
    };
}

fn doReset(cpu: *Cpu) void {
    // leaves memory unchanged
    cpu.a = 0;
    cpu.x = 0;
    cpu.y = 0;
    cpu.sp = 0xFD;
    cpu.status = 0x24;
    cpu.pc = 0xFFFC;
    cpu.flags = CpuFlags{
        .c = 0,
        .z = 0,
        .i = 0,
        .d = 0,
        .b = 0,
        .unused = 1,
        .v = 0,
        .n = 0,
    };

    cpu.cycles_executed = 0;
    cpu.cycles_last_step = 0;
    cpu.opcode_last = 0x00;
    cpu.rti_exited = false;
    cpu.exit_reason = .none;
}

// Reset Cpu and clear memory
fn doHardReset(cpu: *Cpu) void {
    cpu.doReset();
    cpu.mem.clear();
}

pub fn reset(cpu: *Cpu, hard: bool) void {
    if (hard) {
        if (cpu.dbg_enabled)
            std.debug.print("[cpu] hard reset\n", .{});
        cpu.doHardReset();
    } else {
        if (cpu.dbg_enabled)
            std.debug.print("[cpu] reset\n", .{});
        cpu.doReset();
    }
}

pub fn writeMem(cpu: *Cpu, data: []const u8, addr: u16) void {
    var offs: u32 = 0;
    var i: u16 = addr;
    while (offs < data.len) : (i +%= 1) {
        cpu.mem.data[i] = data[offs];
        offs += 1;
    }
}

fn bytesToHex(memory: []u8, pc: usize, size: usize) [8]u8 {
    // Result is always 8 chars: "xx xx xx" or "xx xx   " or "xx      "
    var result: [8]u8 = "        ".*; // Start with 8 spaces
    const hex_chars = "0123456789ABCDEF";

    const clamped_size = @min(size, 3);
    const max_bytes = @min(clamped_size, memory.len - pc);

    for (0..max_bytes) |i| {
        const byte = memory[pc + i];
        const pos = i * 3;
        result[pos] = hex_chars[byte >> 4];
        result[pos + 1] = hex_chars[byte & 0xF];
    }

    return result;
}

fn padTo16(input: []const u8, maxlen: usize, buffer: *[16]u8) []u8 {
    buffer.* = "                ".*;
    const limit = @min(maxlen, 16);
    const len = @min(input.len, limit);
    @memcpy(buffer[0..len], input[0..len]);
    return buffer[0..limit]; // Safe because buffer lives outside
}

pub fn printStatus(cpu: *Cpu) void {
    var buf_disasm: [16]u8 = undefined;
    var buf_disasm_pad: [16]u8 = undefined;

    var bytes: [3]u8 = .{ 0, 0, 0 };
    const end = @min(cpu.pc +% 3, cpu.mem.data.len);
    @memcpy(bytes[0..(end - cpu.pc)], cpu.mem.data[cpu.pc..end]);
    const insn = Asm.decodeInstruction(&bytes);
    const disasm = Asm.disassembleInstruction(&buf_disasm, cpu.pc, insn) catch
        "???";

    const insn_size = Asm.getInstructionSize(insn);

    std.debug.print("[cpu] PC: {X:0>4} | {s} | {s} | A: {X:0>2} | X: {X:0>2} | Y: {X:0>2} | SP: {X:0>2} | Cycl: {d:0>2} | Cycl-TT: {d} | ", .{
        cpu.pc,
        bytesToHex(&cpu.mem.data, cpu.pc, insn_size),
        padTo16(disasm, 12, &buf_disasm_pad),
        cpu.a,
        cpu.x,
        cpu.y,
        cpu.sp,
        cpu.cycles_last_step,
        cpu.cycles_executed,
    });
    printFlags(cpu);
    std.debug.print("\n", .{});
}

pub fn printTrace(cpu: *Cpu) void {
    std.debug.print("PC: {X:0>4} OP: {X:0>2} {X:0>2} {X:0>2} A:{X:0>2} X:{X:0>2} Y:{X:0>2} FL:{X:0>2}", .{
        cpu.pc,
        cpu.mem.data[cpu.pc],
        cpu.mem.data[cpu.pc + 1],
        cpu.mem.data[cpu.pc + 2],
        cpu.a,
        cpu.x,
        cpu.y,
        cpu.status,
    });
    std.debug.print("\n", .{});
}

pub fn printFlags(cpu: *Cpu) void {
    cpu.flagsToPS();
    std.debug.print("FL: {b:0>8}", .{cpu.status});
}

pub fn readByte(cpu: *Cpu, addr: u16) u8 {
    const sid_base = cpu.sid.base_address;
    if ((addr >= sid_base) and (addr < (sid_base + 25))) {
        const val = cpu.sid.registers[addr - 0xD400];
        if (cpu.sid.dbg_enabled) {
            std.debug.print(
                "[sid] Read ${X:04} = {X:02}, PC={X:04}\n",
                .{ addr, val, cpu.pc },
            );
        }
        return val;
    }
    return cpu.mem.data[addr];
}

pub fn readWord(cpu: *Cpu, addr: u16) u16 {
    const LoByte: u8 = cpu.readByte(addr);
    const HiByte: u8 = cpu.readByte(addr + 1); // No wrap for stack, etc.
    return @as(u16, LoByte) | (@as(u16, HiByte) << 8);
}

pub fn readWordZP(cpu: *Cpu, addr: u8) u16 {
    const LoByte: u8 = cpu.readByte(addr);
    const HiByte: u8 = cpu.readByte((addr +% 1) & 0xFF); // Wrap for zero page
    return @as(u16, LoByte) | (@as(u16, HiByte) << 8);
}

/// A read an instruction makes: one cycle (`readByte` alone takes no time, for programs that look into memory).
fn loadByte(cpu: *Cpu, addr: u16) u8 {
    cpu.stall();
    const val = if (cpu.machine) |m| m.load(addr) else cpu.readByte(addr);
    cpu.cycles_executed +%= 1;
    return val;
}

/// The read of an instruction that writes the same address afterwards. The CPU uses the cycle between the two to write
/// the old value back; whoever does the operation counts it.
fn loadToModify(cpu: *Cpu, addr: u16) u8 {
    const val = cpu.loadByte(addr);
    if (cpu.machine) |m| m.store(addr, val);
    return val;
}

/// A cycle in which the CPU reads something it does not need.
fn idle(cpu: *Cpu) void {
    cpu.stall();
    cpu.cycles_executed +%= 1;
}

/// The same in the second cycle of instructions without an operand: it reads the byte after the opcode. (Programs put an
/// RTI into $DD0C and jump to it, this read acknowledges the NMI then.)
fn idleAtPc(cpu: *Cpu) void {
    cpu.stall();
    if (cpu.machine) |m| _ = m.load(cpu.pc);
    cpu.cycles_executed +%= 1;
}

/// The same, where it matters what it reads: indexed addressing reads before the high byte of the address is right.
fn idleAt(cpu: *Cpu, base: u16, addr: u16) void {
    cpu.stall();
    if (cpu.machine) |m| _ = m.load((base & 0xFF00) | (addr & 0x00FF));
    cpu.cycles_executed +%= 1;
}

/// Before every read: the VIC may have the bus.
fn stall(cpu: *Cpu) void {
    if (cpu.machine) |m| m.wait();
}

fn loadWord(cpu: *Cpu, addr: u16) u16 {
    const lo: u8 = cpu.loadByte(addr);
    const hi: u8 = cpu.loadByte(addr +% 1);
    return @as(u16, lo) | (@as(u16, hi) << 8);
}

fn loadWordZP(cpu: *Cpu, addr: u8) u16 {
    const lo: u8 = cpu.loadByte(addr);
    const hi: u8 = cpu.loadByte(addr +% 1);
    return @as(u16, lo) | (@as(u16, hi) << 8);
}

pub fn writeByte(cpu: *Cpu, val: u8, addr: u16) void {
    if (cpu.machine) |m| {
        m.store(addr, val);
        cpu.cycles_executed +%= 1;
        return;
    }
    const sid_base = cpu.sid.base_address;
    // check sid reg writes
    if ((addr >= sid_base) and (addr < (sid_base + 25))) {
        cpu.sid.writeRegisterCycle(addr - sid_base, val, cpu.cycles_executed);
    }
    cpu.mem.data[addr] = val;
    cpu.cycles_executed +%= 1;
}

pub fn writeWord(cpu: *Cpu, val: u16, addr: u16) void {
    cpu.mem.data[addr] = @truncate(val & 0xFF);
    cpu.mem.data[addr + 1] = @truncate(val >> 8);
    cpu.cycles_executed +%= 2;
}

pub fn sidRegWritten(cpu: *Cpu) bool {
    return cpu.sid.reg_written;
}

fn flagsToPS(cpu: *Cpu) void {
    var ps: u8 = 0;
    if (cpu.flags.unused != 0) {
        ps |= @intFromEnum(Cpu.FlagBit.unused);
    }
    if (cpu.flags.c != 0) {
        ps |= @intFromEnum(Cpu.FlagBit.carry);
    }
    if (cpu.flags.z != 0) {
        ps |= @intFromEnum(Cpu.FlagBit.zero);
    }
    if (cpu.flags.i != 0) {
        ps |= @intFromEnum(Cpu.FlagBit.intDisable);
    }
    if (cpu.flags.d != 0) {
        ps |= @intFromEnum(Cpu.FlagBit.decimal);
    }
    if (cpu.flags.b != 0) {
        ps |= @intFromEnum(Cpu.FlagBit.brk);
    }
    if (cpu.flags.v != 0) {
        ps |= @intFromEnum(Cpu.FlagBit.overflow);
    }
    if (cpu.flags.n != 0) {
        ps |= @intFromEnum(Cpu.FlagBit.negative);
    }
    cpu.status = ps;
}

pub fn psToFlags(cpu: *Cpu) void {
    cpu.flags.unused = @intFromBool((cpu.status & @intFromEnum(
        Cpu.FlagBit.unused,
    )) != 0);
    cpu.flags.c = @intFromBool((cpu.status & @intFromEnum(
        Cpu.FlagBit.carry,
    )) != 0);
    cpu.flags.z = @intFromBool((cpu.status & @intFromEnum(
        Cpu.FlagBit.zero,
    )) != 0);
    cpu.flags.i = @intFromBool((cpu.status & @intFromEnum(
        Cpu.FlagBit.intDisable,
    )) != 0);
    cpu.flags.d = @intFromBool((cpu.status & @intFromEnum(
        Cpu.FlagBit.decimal,
    )) != 0);
    cpu.flags.b = @intFromBool((cpu.status & @intFromEnum(
        Cpu.FlagBit.brk,
    )) != 0);
    cpu.flags.v = @intFromBool((cpu.status & @intFromEnum(
        Cpu.FlagBit.overflow,
    )) != 0);
    cpu.flags.n = @intFromBool((cpu.status & @intFromEnum(
        Cpu.FlagBit.negative,
    )) != 0);
}

fn fetchByte(cpu: *Cpu) i8 {
    return @as(i8, @bitCast(fetchUByte(cpu)));
}

fn fetchUByte(cpu: *Cpu) u8 {
    cpu.stall();
    const data: u8 = if (cpu.machine) |m| m.load(cpu.pc) else cpu.mem.data[cpu.pc];
    cpu.pc +%= 1;
    cpu.cycles_executed +%= 1;
    return data;
}

fn fetchWord(cpu: *Cpu) u16 {
    const lo: u16 = cpu.fetchUByte();
    return lo | @as(u16, cpu.fetchUByte()) << 8;
}

fn spToAddr(cpu: *Cpu) u16 {
    return @as(u16, cpu.sp) | 0x100;
}

fn push(cpu: *Cpu, val: u8) void {
    cpu.mem.data[spToAddr(cpu)] = val;
    cpu.sp -%= 1;
    cpu.cycles_executed +%= 1;
}

fn pushB(cpu: *Cpu, val: u8) void {
    cpu.idleAtPc();
    cpu.push(val);
}

fn popB(cpu: *Cpu) u8 {
    cpu.sp +%= 1;
    cpu.idle();
    return cpu.loadByte(spToAddr(cpu));
}

pub fn pushW(cpu: *Cpu, val: u16) void {
    cpu.writeByte(@truncate(val >> 8), spToAddr(cpu)); // High byte at current sp
    cpu.sp -%= 1;
    cpu.writeByte(@truncate(val & 0xff), spToAddr(cpu)); // Low byte at sp - 1
    cpu.sp -%= 1;
}

pub fn popW(cpu: *Cpu) u16 {
    cpu.sp +%= 1;
    const low = cpu.loadByte(spToAddr(cpu)); // Low byte first
    cpu.sp +%= 1;
    const high = cpu.loadByte(spToAddr(cpu)); // High byte second
    return (@as(u16, high) << 8) | low;
}

pub fn updateFlags(cpu: *Cpu, reg: u8) void {
    cpu.flags.z = 0;
    if (reg == 0) cpu.flags.z = 1;
    cpu.flags.n = 0;
    if ((reg & @intFromEnum(Cpu.FlagBit.negative)) != 0) cpu.flags.n = 1;
    cpu.flagsToPS();
}

fn loadReg(cpu: *Cpu, addr: u16, reg: *u8) void {
    reg.* = cpu.loadByte(addr);
    cpu.updateFlags(reg.*);
}

pub fn bitAnd(cpu: *Cpu, addr: u16) void {
    cpu.a &= cpu.loadByte(addr);
    cpu.updateFlags(cpu.a);
}

pub fn bitOra(cpu: *Cpu, addr: u16) void {
    cpu.a |= cpu.loadByte(addr);
    cpu.updateFlags(cpu.a);
}

pub fn bitXor(cpu: *Cpu, addr: u16) void {
    cpu.a ^= cpu.loadByte(addr);
    cpu.updateFlags(cpu.a);
}

pub fn branch(cpu: *Cpu, t1: u8, t2: u8) void {
    const offs: i8 = fetchByte(cpu);
    if (t1 == t2) {
        const old_pc = @as(u32, cpu.pc);
        var s_pc = @as(i32, cpu.pc);
        s_pc += @as(i32, offs);
        const u_pc = @as(u32, @bitCast(s_pc));
        cpu.pc = @as(u16, @truncate(u_pc));
        cpu.idle();
        if ((u_pc >> 8) != (old_pc >> 8)) {
            cpu.idle();
        } else if (cpu.machine) |m| {
            m.late = 1 + m.halted;
        }
    }
}

pub fn adc(cpu: *Cpu, op: u8) void {
    const old_a: u16 = cpu.a;
    const m: u16 = op;
    const bin: u16 = old_a + m + cpu.flags.c;
    var sum: u16 = bin;
    if (cpu.flags.d == 1) {
        var lo: u16 = (old_a & 0x0F) + (m & 0x0F) + cpu.flags.c;
        if (lo > 0x09) lo = ((lo + 0x06) & 0x0F) + 0x10;
        sum = (old_a & 0xF0) + (m & 0xF0) + lo;
    }
    // decimal mode: N and V are from before the high digit is corrected, Z is the one of the binary sum
    cpu.flags.v = @intFromBool((old_a ^ sum) & (m ^ sum) & 0x80 != 0);
    const n = sum & 0x80 != 0;
    if (cpu.flags.d == 1 and sum > 0x9F) sum += 0x60;
    cpu.flags.c = @intFromBool(sum > 0xFF);
    cpu.a = @truncate(sum);
    cpu.flags.z = @intFromBool(bin & 0xFF == 0);
    cpu.flags.n = @intFromBool(n);
    cpu.flagsToPS();
}

pub fn sbc(cpu: *Cpu, op: u8) void {
    const old_a: u8 = cpu.a;
    const borrow: i16 = 1 - @as(i16, cpu.flags.c);
    const result: i16 = @as(i16, old_a) - @as(i16, op) - borrow;
    const bin: u8 = @truncate(@as(u16, @bitCast(result)));
    cpu.a = bin;
    if (cpu.flags.d == 1) {
        var lo: i16 = @as(i16, old_a & 0x0F) - @as(i16, op & 0x0F) - borrow;
        if (lo < 0) lo = ((lo - 0x06) & 0x0F) - 0x10;
        var dec: i16 = @as(i16, old_a & 0xF0) - @as(i16, op & 0xF0) + lo;
        if (dec < 0) dec -= 0x60;
        cpu.a = @truncate(@as(u16, @bitCast(dec)));
    }
    // decimal mode: all flags are the ones of the binary result
    cpu.flags.c = @intFromBool(result >= 0);
    cpu.flags.v = @intFromBool((old_a ^ op) & (old_a ^ bin) & 0x80 != 0);
    cpu.updateFlags(bin);
}

pub fn asl(cpu: *Cpu, op: u8) u8 {
    cpu.flags.c = @as(u1, @intFromBool(op &
        @intFromEnum(Cpu.FlagBit.negative) > 0));
    const res: u8 = op << 1;
    cpu.updateFlags(res);
    cpu.cycles_executed +%= 1;
    return res;
}

pub fn lsr(cpu: *Cpu, op: u8) u8 {
    cpu.flags.c = @as(u1, @intFromBool(op &
        @intFromEnum(Cpu.FlagBit.carry) > 0));
    const res: u8 = op >> 1;
    cpu.updateFlags(res);
    cpu.cycles_executed +%= 1;
    return res;
}

pub fn rol(cpu: *Cpu, op: u8) u8 {
    const old_carry: u8 = cpu.flags.c;
    cpu.flags.c = @intFromBool((op &
        @intFromEnum(Cpu.FlagBit.negative)) != 0); // Store bit 7 in carry flag
    const res: u8 = (op << 1) | old_carry; // Rotate left, inserting old carry
    cpu.updateFlags(res);
    cpu.cycles_executed +%= 1;
    return res;
}

pub fn ror(cpu: *Cpu, op: u8) u8 {
    const old_carry: u8 = cpu.flags.c; // Store the old carry bit before shifting
    cpu.flags.c = @intFromBool((op &
        @intFromEnum(Cpu.FlagBit.carry)) != 0); // Store bit 0 in carry flag
    const res: u8 = (op >> 1) | (old_carry << 7); // Rotate right, inserting old carry
    cpu.updateFlags(res);
    cpu.cycles_executed +%= 1;
    return res;
}

fn pushPs(cpu: *Cpu) void {
    cpu.flagsToPS();
    const ps_stack: u8 = cpu.status |
        @intFromEnum(Cpu.FlagBit.brk) | @intFromEnum(Cpu.FlagBit.unused);
    cpu.pushB(@as(u8, @bitCast(ps_stack)));
}

fn popPs(cpu: *Cpu) void {
    cpu.status = popB(cpu);
    psToFlags(cpu);
    cpu.flags.b = 0;
    cpu.flags.unused = 0;
}

fn addrZp(cpu: *Cpu) u16 {
    const zp_addr = fetchUByte(cpu);
    return @as(u16, zp_addr);
}

fn addrZpX(cpu: *Cpu) u16 {
    var zp_addr: u8 = fetchUByte(cpu);
    zp_addr +%= cpu.x;
    cpu.idle();
    return @as(u16, zp_addr);
}

fn addrZpY(cpu: *Cpu) u16 {
    var zp_addr: u8 = fetchUByte(cpu);
    zp_addr +%= cpu.y;
    cpu.idle();
    return @as(u16, zp_addr);
}

fn addrAbs(cpu: *Cpu) u16 {
    const abs_addr: u16 = fetchWord(cpu);
    return abs_addr;
}

fn addrAbsX(cpu: *Cpu) u16 {
    const abs_addr: u16 = fetchWord(cpu);
    const abs_addr_x: u16 = abs_addr +% cpu.x;
    const pg_boundary: u16 = (abs_addr ^ abs_addr_x) >> 8;
    if (pg_boundary != 0) {
        cpu.idleAt(abs_addr, abs_addr_x);
    }
    return abs_addr_x;
}

fn addrAbsX5(cpu: *Cpu) u16 {
    const abs_addr: u16 = fetchWord(cpu);
    const abs_addr_x: u16 = abs_addr +% cpu.x;
    cpu.idleAt(abs_addr, abs_addr_x); // always: the CPU reads before it writes, page crossed or not
    return abs_addr_x;
}

fn addrAbsY(cpu: *Cpu) u16 {
    const abs_addr: u16 = fetchWord(cpu);
    const abs_addr_y: u16 = abs_addr +% cpu.y; // Wrapping addition
    const pg_boundary: u16 = (abs_addr ^ abs_addr_y) >> 8;
    if (pg_boundary != 0) {
        cpu.idleAt(abs_addr, abs_addr_y);
    }
    return abs_addr_y;
}

fn addrIndX(cpu: *Cpu) u16 {
    var zp_addr: u8 = fetchUByte(cpu);
    zp_addr +%= cpu.x;
    cpu.idle();
    return cpu.loadWordZP(zp_addr);
}

fn addrIndY(cpu: *Cpu) u16 {
    const zp_addr: u8 = fetchUByte(cpu);
    const eff_addr: u16 = cpu.loadWordZP(zp_addr); // Use zero-page version
    const eff_addr_y: u16 = eff_addr +% cpu.y;
    const pg_boundary: u16 = (eff_addr ^ eff_addr_y) >> 8;
    if (pg_boundary != 0) {
        cpu.idleAt(eff_addr, eff_addr_y);
    }
    return eff_addr_y;
}

fn addrAbsY5(cpu: *Cpu) u16 {
    const abs_addr: u16 = fetchWord(cpu);
    const abs_addr_y: u16 = abs_addr +% cpu.y;
    cpu.idleAt(abs_addr, abs_addr_y); // always: the CPU reads before it writes, page crossed or not
    return abs_addr_y;
}

fn addrIndY6(cpu: *Cpu) u16 {
    const zp_addr: u8 = fetchUByte(cpu);
    const eff_addr: u16 = cpu.loadWordZP(zp_addr);
    const eff_addr_y: u16 = eff_addr +% cpu.y;
    cpu.idleAt(eff_addr, eff_addr_y); // always: the CPU reads before it writes, page crossed or not
    return eff_addr_y;
}

fn cmpReg(cpu: *Cpu, op: u8, reg_val: u8) void {
    const tmp: i8 = @as(i8, @bitCast(reg_val -% op));
    cpu.flags.n = @intFromBool((@as(u8, @bitCast(tmp)) &
        @intFromEnum(Cpu.FlagBit.negative)) != 0);
    cpu.flags.z = @intFromBool(reg_val == op);
    cpu.flags.c = @intFromBool(reg_val >= op);
    cpu.flagsToPS();
}

// -- undocumented instructions

// (`asl()`, `rol()`, `lsr()` and `ror()` count the cycle between the read and the write)

fn slo(cpu: *Cpu, addr: u16) void {
    const val = cpu.asl(cpu.loadToModify(addr));
    cpu.writeByte(val, addr);
    cpu.a |= val;
    cpu.updateFlags(cpu.a);
}

fn rla(cpu: *Cpu, addr: u16) void {
    const val = cpu.rol(cpu.loadToModify(addr));
    cpu.writeByte(val, addr);
    cpu.a &= val;
    cpu.updateFlags(cpu.a);
}

fn sre(cpu: *Cpu, addr: u16) void {
    const val = cpu.lsr(cpu.loadToModify(addr));
    cpu.writeByte(val, addr);
    cpu.a ^= val;
    cpu.updateFlags(cpu.a);
}

fn rra(cpu: *Cpu, addr: u16) void {
    const val = cpu.ror(cpu.loadToModify(addr));
    cpu.writeByte(val, addr);
    cpu.adc(val); // with the carry from the ROR
}

fn dcp(cpu: *Cpu, addr: u16) void {
    const val = cpu.loadToModify(addr) -% 1;
    cpu.cycles_executed +%= 1;
    cpu.writeByte(val, addr);
    cpu.cmpReg(val, cpu.a);
}

fn isc(cpu: *Cpu, addr: u16) void {
    const val = cpu.loadToModify(addr) +% 1;
    cpu.cycles_executed +%= 1;
    cpu.writeByte(val, addr);
    cpu.sbc(val);
}

fn lax(cpu: *Cpu, addr: u16) void {
    cpu.loadReg(addr, &cpu.a);
    cpu.x = cpu.a;
}

fn anc(cpu: *Cpu, op: u8) void {
    cpu.a &= op;
    cpu.flags.c = @intFromBool(cpu.a & 0x80 != 0);
    cpu.updateFlags(cpu.a);
}

fn alr(cpu: *Cpu, op: u8) void {
    cpu.flags.c = @truncate(cpu.a & op);
    cpu.a = (cpu.a & op) >> 1;
    cpu.updateFlags(cpu.a);
}

fn arr(cpu: *Cpu, op: u8) void {
    const val = cpu.a & op;
    const res = (val >> 1) | (@as(u8, cpu.flags.c) << 7);
    cpu.a = res;
    cpu.updateFlags(res);
    cpu.flags.v = @truncate((res >> 6) ^ (res >> 5));
    if (cpu.flags.d == 0) {
        cpu.flags.c = @truncate(res >> 6);
    } else {
        // decimal mode corrects each digit on its own
        if ((val & 0x0F) + (val & 0x01) > 0x05)
            cpu.a = (cpu.a & 0xF0) | ((cpu.a +% 0x06) & 0x0F);
        const carry = @as(u16, val & 0xF0) + (val & 0x10) > 0x50;
        if (carry) cpu.a +%= 0x60;
        cpu.flags.c = @intFromBool(carry);
    }
    cpu.flagsToPS();
}

fn sbx(cpu: *Cpu, op: u8) void {
    const val = cpu.a & cpu.x;
    cpu.cmpReg(op, val);
    cpu.x = val -% op;
}

fn las(cpu: *Cpu, addr: u16) void {
    cpu.sp &= cpu.loadByte(addr);
    cpu.a = cpu.sp;
    cpu.x = cpu.sp;
    cpu.updateFlags(cpu.a);
}

// Which bits of A get through depends on the chip: the values VICE uses.
const ane_magic = 0xEF;
const lxa_magic = 0xEE;

/// The stores of SHA, SHX, SHY and TAS: `val` AND the high byte of the address before indexing + 1. When the index
/// crosses a page, the value becomes the high byte of the address, too.
fn storeAndHigh(cpu: *Cpu, val: u8, base: u16, index: u8) void {
    const res: u8 = val & (@as(u8, @truncate(base >> 8)) +% 1);
    var addr: u16 = base +% index;
    if ((addr ^ base) >> 8 != 0) addr = @as(u16, res) << 8 | (addr & 0xFF);
    cpu.idleAt(base, base +% index); // always, as in every indexed store
    cpu.writeByte(res, addr);
}

/// Ends the run: what `runStep()` returns then.
fn exit(cpu: *Cpu, reason: ExitReason, cycles_before: u32) u8 {
    cpu.exit_reason = reason;
    cpu.cycles_last_step =
        @as(u8, @truncate(cpu.cycles_executed -% cycles_before));
    return 0;
}

// -- with a machine

fn endStep(cpu: *Cpu, m: *Machine, irq_masked: bool, cycles_before: u32) u8 {
    m.irq_masked = irq_masked;
    m.clock = m.now();
    cpu.cycles_last_step =
        @as(u8, @truncate(cpu.cycles_executed -% cycles_before));
    return cpu.cycles_last_step;
}

fn enterInterrupt(cpu: *Cpu, m: *Machine, vector: u16) void {
    cpu.idleAtPc();
    cpu.idleAtPc();
    cpu.pushW(cpu.pc);
    cpu.flagsToPS();
    cpu.push((cpu.status | @intFromEnum(FlagBit.unused)) & ~@intFromEnum(FlagBit.brk));
    cpu.flags.i = 1;
    // an NMI that comes in the meantime takes the IRQ's place, the IRQ has to wait for the next chance
    cpu.pc = cpu.loadWord(if (m.nmiTakesOver()) 0xFFFA else vector);
    m.entered = true;
}

/// The program that has called the tune: 7 cycles on the way out, CLI, then a JMP to itself.
fn idleLoop(cpu: *Cpu) void {
    if (cpu.pc == Machine.idle_enter) {
        for (0..7 + 2) |_| cpu.idle();
        cpu.flags.i = 0;
        cpu.pc = Machine.idle_loop;
    }
    for (0..3) |_| cpu.idle();
}

/// Executes one instruction and returns its cycles, or 0 when the program ends: `exit_reason` tells why.
pub fn runStep(cpu: *Cpu) u8 {
    cpu.exit_reason = .none;
    cpu.sid.reg_written = false;
    cpu.sid.reg_changed = false;
    cpu.sid.last_change = null;
    cpu.vic.vsync_happened = false;
    cpu.vic.hsync_happened = false;
    cpu.vic.badline_happened = false;
    cpu.vic.rasterline_changed = false;

    // dbg output
    if (cpu.dbg_enabled) {
        cpu.opcode_last = cpu.mem.data[cpu.pc];
        cpu.printStatus();
    }

    const cycles_now: u32 = cpu.cycles_executed;
    const i_before = cpu.flags.i;
    if (cpu.machine) |m| {
        const vector = m.interrupt();
        m.late = 0;
        if (vector) |v| {
            cpu.enterInterrupt(m, v);
            return cpu.endStep(m, true, cycles_now);
        }
        if (cpu.pc <= Machine.idle_loop) {
            cpu.idleLoop();
            return cpu.endStep(m, false, cycles_now);
        }
    }
    const opcode: u8 = fetchUByte(cpu);
    cpu.opcode_last = opcode;

    switch (opcode) {
        Asm.and_imm.opcode => {
            cpu.a &= fetchUByte(cpu);
            cpu.updateFlags(cpu.a);
        },
        Asm.ora_imm.opcode => {
            cpu.a |= fetchUByte(cpu);
            cpu.updateFlags(cpu.a);
        },
        Asm.xor_imm.opcode => {
            cpu.a ^= fetchUByte(cpu);
            cpu.updateFlags(cpu.a);
        },
        Asm.and_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            cpu.bitAnd(addr);
        },
        Asm.ora_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            cpu.bitOra(addr);
        },
        Asm.xor_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            cpu.bitXor(addr);
        },
        Asm.and_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            cpu.bitAnd(addr);
        },
        Asm.ora_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            cpu.bitOra(addr);
        },
        Asm.xor_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            cpu.bitXor(addr);
        },
        Asm.and_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            cpu.bitAnd(addr);
        },
        Asm.ora_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            cpu.bitOra(addr);
        },
        Asm.xor_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            cpu.bitXor(addr);
        },
        Asm.and_absx.opcode => {
            const addr: u16 = addrAbsX(cpu);
            cpu.bitAnd(addr);
        },
        Asm.ora_absx.opcode => {
            const addr: u16 = addrAbsX(cpu);
            cpu.bitOra(addr);
        },
        Asm.xor_absx.opcode => {
            const addr: u16 = addrAbsX(cpu);
            cpu.bitXor(addr);
        },
        Asm.and_absy.opcode => {
            const addr: u16 = addrAbsY(cpu);
            cpu.bitAnd(addr);
        },
        Asm.ora_absy.opcode => {
            const addr: u16 = addrAbsY(cpu);
            cpu.bitOra(addr);
        },
        Asm.xor_absy.opcode => {
            const addr: u16 = addrAbsY(cpu);
            cpu.bitXor(addr);
        },
        Asm.and_indx.opcode => {
            const addr: u16 = addrIndX(cpu);
            cpu.bitAnd(addr);
        },
        Asm.ora_indx.opcode => {
            const addr: u16 = addrIndX(cpu);
            cpu.bitOra(addr);
        },
        Asm.xor_indx.opcode => {
            const addr: u16 = addrIndX(cpu);
            cpu.bitXor(addr);
        },
        Asm.and_indy.opcode => {
            const addr: u16 = addrIndY(cpu);
            cpu.bitAnd(addr);
        },
        Asm.ora_indy.opcode => {
            const addr: u16 = addrIndY(cpu);
            cpu.bitOra(addr);
        },
        Asm.xor_indy.opcode => {
            const addr: u16 = addrIndY(cpu);
            cpu.bitXor(addr);
        },
        Asm.bit_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            const val: u8 = cpu.loadByte(addr);
            cpu.flags.z = @intFromBool(!((cpu.a & val) != 0));
            cpu.flags.n = @intFromBool((val & 128) != 0);
            cpu.flags.v = @intFromBool((val & 64) != 0);
        },
        Asm.bit_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            const val: u8 = cpu.loadByte(addr);
            cpu.flags.z = @intFromBool(!((cpu.a & val) != 0));
            cpu.flags.n = @intFromBool((val & 128) != 0);
            cpu.flags.v = @intFromBool((val & 64) != 0);
        },
        Asm.lda_imm.opcode => {
            cpu.a = fetchUByte(cpu);
            cpu.updateFlags(cpu.a);
        },
        Asm.ldx_imm.opcode => {
            cpu.x = fetchUByte(cpu);
            cpu.updateFlags(cpu.x);
        },
        Asm.ldy_imm.opcode => {
            cpu.y = fetchUByte(cpu);
            cpu.updateFlags(cpu.y);
        },
        Asm.lda_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            cpu.loadReg(addr, &cpu.a);
        },
        Asm.ldx_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            cpu.loadReg(addr, &cpu.x);
        },
        Asm.ldx_zpy.opcode => {
            const addr: u16 = addrZpY(cpu);
            cpu.loadReg(addr, &cpu.x);
        },
        Asm.ldy_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            cpu.loadReg(addr, &cpu.y);
        },
        Asm.lda_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            cpu.loadReg(addr, &cpu.a);
        },
        Asm.ldy_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            cpu.loadReg(addr, &cpu.y);
        },
        Asm.lda_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            cpu.loadReg(addr, &cpu.a);
        },
        Asm.ldx_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            cpu.loadReg(addr, &cpu.x);
        },
        Asm.ldy_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            cpu.loadReg(addr, &cpu.y);
        },
        Asm.lda_absx.opcode => {
            const addr: u16 = addrAbsX(cpu);
            cpu.loadReg(addr, &cpu.a);
        },
        Asm.ldy_absx.opcode => {
            const addr: u16 = addrAbsX(cpu);
            cpu.loadReg(addr, &cpu.y);
        },
        Asm.lda_absy.opcode => {
            const addr: u16 = addrAbsY(cpu);
            cpu.loadReg(addr, &cpu.a);
        },
        Asm.ldx_absy.opcode => {
            const addr: u16 = addrAbsY(cpu);
            cpu.loadReg(addr, &cpu.x);
        },
        Asm.lda_indx.opcode => {
            const addr: u16 = addrIndX(cpu);
            cpu.loadReg(addr, &cpu.a);
        },
        Asm.sta_indx.opcode => {
            const addr: u16 = addrIndX(cpu);
            cpu.writeByte(cpu.a, addr);
        },
        Asm.lda_indy.opcode => {
            const addr: u16 = addrIndY(cpu);
            cpu.loadReg(addr, &cpu.a);
        },
        Asm.sta_indy.opcode => {
            const addr: u16 = addrIndY6(cpu);
            cpu.writeByte(cpu.a, addr);
        },
        Asm.sta_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            cpu.writeByte(cpu.a, addr);
        },
        Asm.stx_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            cpu.writeByte(cpu.x, addr);
        },
        Asm.stx_zpy.opcode => {
            const addr: u16 = addrZpY(cpu);
            cpu.writeByte(cpu.x, addr);
        },
        Asm.sty_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            cpu.writeByte(cpu.y, addr);
        },
        Asm.sta_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            cpu.writeByte(cpu.a, addr);
        },
        Asm.stx_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            cpu.writeByte(cpu.x, addr);
        },
        Asm.sty_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            cpu.writeByte(cpu.y, addr);
        },
        Asm.sta_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            cpu.writeByte(cpu.a, addr);
        },
        Asm.sty_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            cpu.writeByte(cpu.y, addr);
        },
        Asm.sta_absx.opcode => {
            const addr: u16 = addrAbsX5(cpu);
            cpu.writeByte(cpu.a, addr);
        },
        Asm.sta_absy.opcode => {
            const addr: u16 = addrAbsY5(cpu);
            cpu.writeByte(cpu.a, addr);
        },

        Asm.jsr.opcode => {
            const lo: u16 = fetchUByte(cpu);
            const ret_addr = cpu.pc;
            cpu.idle();
            cpu.pushW(ret_addr);
            const jsr_addr: u16 = lo | @as(u16, fetchUByte(cpu)) << 8;
            cpu.pc = jsr_addr;
            if (cpu.dbg_enabled) {
                std.debug.print("[cpu] JSR {X:0>4}, return to {X:0>4}\n", .{
                    jsr_addr,
                    ret_addr,
                });
            }
        },

        Asm.rts.opcode => {
            if (cpu.sp == 0xFF and cpu.machine == null) {
                if (cpu.dbg_enabled) {
                    std.debug.print("[cpu] RTS EXIT!\n", .{});
                }
                return cpu.exit(.rts, cycles_now);
            }

            cpu.idleAtPc();
            cpu.idle(); // the stack pointer is not right yet
            cpu.pc = popW(cpu);
            cpu.idleAtPc(); // the PC is not right yet
            cpu.pc +%= 1;
            if (cpu.dbg_enabled) {
                std.debug.print("[cpu] RTS to {X:0>4}\n", .{
                    cpu.pc,
                });
            }
        },

        Asm.jmp_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            cpu.pc = addr;
            if (cpu.dbg_enabled) {
                std.debug.print("[cpu] JMP {X:0>4}\n", .{addr});
            }
        },

        Asm.jmp_ind.opcode => {
            const addr: u16 = addrAbs(cpu);
            const lo: u8 = cpu.loadByte(addr);
            const hi_addr: u16 = (addr & 0xFF00) | ((addr + 1) & 0x00FF); // Wrap to $xx00
            const hi: u8 = cpu.loadByte(hi_addr);
            cpu.pc = @as(u16, lo) | (@as(u16, hi) << 8);
        },

        Asm.tsx.opcode => {
            cpu.x = cpu.sp;
            cpu.idleAtPc();
            cpu.updateFlags(cpu.x);
        },
        Asm.txs.opcode => {
            cpu.sp = cpu.x;
            cpu.idleAtPc();
        },
        Asm.pha.opcode => {
            cpu.pushB(cpu.a);
        },
        Asm.pla.opcode => {
            cpu.idleAtPc();
            cpu.a = popB(cpu);
            cpu.updateFlags(cpu.a);
        },
        Asm.php.opcode => {
            pushPs(cpu);
        },
        Asm.plp.opcode => {
            cpu.idleAtPc();
            popPs(cpu);
        },
        Asm.tax.opcode => {
            cpu.x = cpu.a;
            cpu.idleAtPc();
            cpu.updateFlags(cpu.x);
        },
        Asm.tay.opcode => {
            cpu.y = cpu.a;
            cpu.idleAtPc();
            cpu.updateFlags(cpu.y);
        },
        Asm.txa.opcode => {
            cpu.a = cpu.x;
            cpu.idleAtPc();
            cpu.updateFlags(cpu.a);
        },
        Asm.tya.opcode => {
            cpu.a = cpu.y;
            cpu.idleAtPc();
            cpu.updateFlags(cpu.a);
        },
        Asm.inx.opcode => {
            cpu.x +%= 1;
            cpu.idleAtPc();
            cpu.updateFlags(cpu.x);
        },
        Asm.iny.opcode => {
            cpu.y +%= 1;
            cpu.idleAtPc();
            cpu.updateFlags(cpu.y);
        },
        Asm.dex.opcode => {
            cpu.x -%= 1;
            cpu.idleAtPc();
            cpu.updateFlags(cpu.x);
        },
        Asm.dey.opcode => {
            cpu.y -%= 1;
            cpu.idleAtPc();
            cpu.updateFlags(cpu.y);
        },
        Asm.dec_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            var val: u8 = cpu.loadToModify(addr);
            val -%= 1;
            cpu.cycles_executed +%= 1;
            cpu.writeByte(val, addr);
            cpu.updateFlags(val);
        },
        Asm.dec_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            var val: u8 = cpu.loadToModify(addr);
            val -%= 1;
            cpu.cycles_executed +%= 1;
            cpu.writeByte(val, addr);
            cpu.updateFlags(val);
        },
        Asm.dec_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            var val: u8 = cpu.loadToModify(addr);
            val -%= 1;
            cpu.cycles_executed +%= 1;
            cpu.writeByte(val, addr);
            cpu.updateFlags(val);
        },
        Asm.dec_absx.opcode => {
            const addr: u16 = addrAbsX5(cpu);
            var val: u8 = cpu.loadToModify(addr);
            val -%= 1;
            cpu.cycles_executed +%= 1;
            cpu.writeByte(val, addr);
            cpu.updateFlags(val);
        },
        Asm.inc_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            var val: u8 = cpu.loadToModify(addr);
            val +%= 1;
            cpu.cycles_executed +%= 1;
            cpu.writeByte(val, addr);
            cpu.updateFlags(val);
        },
        Asm.inc_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            var val: u8 = cpu.loadToModify(addr);
            val +%= 1;
            cpu.cycles_executed +%= 1;
            cpu.writeByte(val, addr);
            cpu.updateFlags(val);
        },
        Asm.inc_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            var val: u8 = cpu.loadToModify(addr);
            val +%= 1;
            cpu.cycles_executed +%= 1;
            cpu.writeByte(val, addr);
            cpu.updateFlags(val);
        },
        Asm.inc_absx.opcode => {
            const addr: u16 = addrAbsX5(cpu);
            var val: u8 = cpu.loadToModify(addr);
            val +%= 1;
            cpu.cycles_executed +%= 1;
            cpu.writeByte(val, addr);
            cpu.updateFlags(val);
        },
        Asm.beq.opcode => {
            cpu.branch(@as(u8, cpu.flags.z), 1);
        },
        Asm.bne.opcode => {
            cpu.branch(@as(u8, cpu.flags.z), 0);
        },
        Asm.bcs.opcode => {
            cpu.branch(@as(u8, cpu.flags.c), 1);
        },
        Asm.bcc.opcode => {
            cpu.branch(@as(u8, cpu.flags.c), 0);
        },
        Asm.bmi.opcode => {
            cpu.branch(@as(u8, cpu.flags.n), 1);
        },
        Asm.bpl.opcode => {
            cpu.branch(@as(u8, cpu.flags.n), 0);
        },
        Asm.bvc.opcode => {
            cpu.branch(@as(u8, cpu.flags.v), 0);
        },
        Asm.bvs.opcode => {
            cpu.branch(@as(u8, cpu.flags.v), 1);
        },
        Asm.clc.opcode => {
            cpu.flags.c = 0;
            cpu.idleAtPc();
            cpu.flagsToPS();
        },
        Asm.sec.opcode => {
            cpu.flags.c = 1;
            cpu.idleAtPc();
            cpu.flagsToPS();
        },
        Asm.cld.opcode => {
            cpu.flags.d = 0;
            cpu.idleAtPc();
            cpu.flagsToPS();
        },
        Asm.sed.opcode => {
            cpu.flags.d = 1;
            cpu.idleAtPc();
            cpu.flagsToPS();
        },
        Asm.cli.opcode => {
            cpu.flags.i = 0;
            cpu.idleAtPc();
            cpu.flagsToPS();
        },
        Asm.sei.opcode => {
            cpu.flags.i = 1;
            cpu.idleAtPc();
            cpu.flagsToPS();
        },
        Asm.clv.opcode => {
            cpu.flags.v = 0;
            cpu.idleAtPc();
            cpu.flagsToPS();
        },
        Asm.nop.opcode => {
            cpu.idleAtPc();
        },
        Asm.adc_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.adc(op);
        },
        Asm.adc_absx.opcode => {
            const addr: u16 = addrAbsX(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.adc(op);
        },
        Asm.adc_absy.opcode => {
            const addr: u16 = addrAbsY(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.adc(op);
        },
        Asm.adc_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.adc(op);
        },
        Asm.adc_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.adc(op);
        },
        Asm.adc_indx.opcode => {
            const addr: u16 = addrIndX(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.adc(op);
        },
        Asm.adc_indy.opcode => {
            const addr: u16 = addrIndY(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.adc(op);
        },
        Asm.adc_imm.opcode => {
            const op: u8 = fetchUByte(cpu);
            cpu.adc(op);
        },
        Asm.sbc_imm.opcode => {
            const op: u8 = fetchUByte(cpu);
            cpu.sbc(op);
        },
        Asm.sbc_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.sbc(op);
        },
        Asm.sbc_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.sbc(op);
        },
        Asm.sbc_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.sbc(op);
        },
        Asm.sbc_absx.opcode => {
            const addr: u16 = addrAbsX(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.sbc(op);
        },
        Asm.sbc_absy.opcode => {
            const addr: u16 = addrAbsY(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.sbc(op);
        },
        Asm.sbc_indx.opcode => {
            const addr: u16 = addrIndX(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.sbc(op);
        },
        Asm.sbc_indy.opcode => {
            const addr: u16 = addrIndY(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.sbc(op);
        },
        Asm.cpx_imm.opcode => {
            const op: u8 = fetchUByte(cpu);
            cpu.cmpReg(op, cpu.x);
        },
        Asm.cpy_imm.opcode => {
            const op: u8 = fetchUByte(cpu);
            cpu.cmpReg(op, cpu.y);
        },
        Asm.cpx_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.cmpReg(op, cpu.x);
        },
        Asm.cpy_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.cmpReg(op, cpu.y);
        },
        Asm.cpx_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.cmpReg(op, cpu.x);
        },
        Asm.cpy_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.cmpReg(op, cpu.y);
        },
        Asm.cmp_imm.opcode => {
            const op: u8 = fetchUByte(cpu);
            cpu.cmpReg(op, cpu.a);
        },
        Asm.cmp_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.cmpReg(op, cpu.a);
        },
        Asm.cmp_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.cmpReg(op, cpu.a);
        },
        Asm.cmp_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.cmpReg(op, cpu.a);
        },
        Asm.cmp_absx.opcode => {
            const addr: u16 = addrAbsX(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.cmpReg(op, cpu.a);
        },
        Asm.cmp_absy.opcode => {
            const addr: u16 = addrAbsY(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.cmpReg(op, cpu.a);
        },
        Asm.cmp_indx.opcode => {
            const addr: u16 = addrIndX(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.cmpReg(op, cpu.a);
        },
        Asm.cmp_indy.opcode => {
            const addr: u16 = addrIndY(cpu);
            const op: u8 = cpu.loadByte(addr);
            cpu.cmpReg(op, cpu.a);
        },
        Asm.asl_a.opcode => {
            cpu.stall();
            if (cpu.machine) |m| _ = m.load(cpu.pc);
            cpu.a = cpu.asl(cpu.a);
        },
        Asm.asl_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.asl(op);
            cpu.writeByte(res, addr);
        },
        Asm.asl_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.asl(op);
            cpu.writeByte(res, addr);
        },
        Asm.asl_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.asl(op);
            cpu.writeByte(res, addr);
        },
        Asm.asl_absx.opcode => {
            const addr: u16 = addrAbsX5(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.asl(op);
            cpu.writeByte(res, addr);
        },
        Asm.lsr_a.opcode => {
            cpu.stall();
            if (cpu.machine) |m| _ = m.load(cpu.pc);
            cpu.a = cpu.lsr(cpu.a);
        },
        Asm.lsr_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.lsr(op);
            cpu.writeByte(res, addr);
        },
        Asm.lsr_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.lsr(op);
            cpu.writeByte(res, addr);
        },
        Asm.lsr_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.lsr(op);
            cpu.writeByte(res, addr);
        },
        Asm.lsr_absx.opcode => {
            const addr: u16 = addrAbsX5(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.lsr(op);
            cpu.writeByte(res, addr);
        },
        Asm.rol_a.opcode => {
            cpu.stall();
            if (cpu.machine) |m| _ = m.load(cpu.pc);
            cpu.a = cpu.rol(cpu.a);
        },
        Asm.rol_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.rol(op);
            cpu.writeByte(res, addr);
        },
        Asm.rol_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.rol(op);
            cpu.writeByte(res, addr);
        },
        Asm.rol_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.rol(op);
            cpu.writeByte(res, addr);
        },
        Asm.rol_absx.opcode => {
            const addr: u16 = addrAbsX5(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.rol(op);
            cpu.writeByte(res, addr);
        },
        Asm.ror_a.opcode => {
            cpu.stall();
            if (cpu.machine) |m| _ = m.load(cpu.pc);
            cpu.a = cpu.ror(cpu.a);
        },
        Asm.ror_zp.opcode => {
            const addr: u16 = addrZp(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.ror(op);
            cpu.writeByte(res, addr);
        },
        Asm.ror_zpx.opcode => {
            const addr: u16 = addrZpX(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.ror(op);
            cpu.writeByte(res, addr);
        },
        Asm.ror_abs.opcode => {
            const addr: u16 = addrAbs(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.ror(op);
            cpu.writeByte(res, addr);
        },
        Asm.ror_absx.opcode => {
            const addr: u16 = addrAbsX5(cpu);
            const op: u8 = cpu.loadToModify(addr);
            const res: u8 = cpu.ror(op);
            cpu.writeByte(res, addr);
        },
        Asm.brk.opcode => {
            if (cpu.machine) |m| if (m.brkIsCrash()) {
                cpu.pc -%= 1;
                return cpu.exit(.brk, cycles_now);
            };
            cpu.idleAtPc();
            cpu.pushW(cpu.pc +% 1);
            cpu.flagsToPS();
            cpu.push(cpu.status | @intFromEnum(FlagBit.brk) | @intFromEnum(FlagBit.unused));
            cpu.pc = cpu.loadWord(65534);
            cpu.flags.b = 1;
            cpu.flags.i = 1;
            const m = cpu.machine orelse return cpu.exit(.brk, cycles_now);
            m.entered = true;
        },
        Asm.rti.opcode => {
            cpu.idleAtPc();
            popPs(cpu);
            cpu.pc = popW(cpu);
        },
        // -- undocumented instructions
        Asm.slo_zp.opcode => cpu.slo(addrZp(cpu)),
        Asm.slo_zpx.opcode => cpu.slo(addrZpX(cpu)),
        Asm.slo_abs.opcode => cpu.slo(addrAbs(cpu)),
        Asm.slo_absx.opcode => cpu.slo(addrAbsX5(cpu)),
        Asm.slo_absy.opcode => cpu.slo(addrAbsY5(cpu)),
        Asm.slo_indx.opcode => cpu.slo(addrIndX(cpu)),
        Asm.slo_indy.opcode => cpu.slo(addrIndY6(cpu)),

        Asm.rla_zp.opcode => cpu.rla(addrZp(cpu)),
        Asm.rla_zpx.opcode => cpu.rla(addrZpX(cpu)),
        Asm.rla_abs.opcode => cpu.rla(addrAbs(cpu)),
        Asm.rla_absx.opcode => cpu.rla(addrAbsX5(cpu)),
        Asm.rla_absy.opcode => cpu.rla(addrAbsY5(cpu)),
        Asm.rla_indx.opcode => cpu.rla(addrIndX(cpu)),
        Asm.rla_indy.opcode => cpu.rla(addrIndY6(cpu)),

        Asm.sre_zp.opcode => cpu.sre(addrZp(cpu)),
        Asm.sre_zpx.opcode => cpu.sre(addrZpX(cpu)),
        Asm.sre_abs.opcode => cpu.sre(addrAbs(cpu)),
        Asm.sre_absx.opcode => cpu.sre(addrAbsX5(cpu)),
        Asm.sre_absy.opcode => cpu.sre(addrAbsY5(cpu)),
        Asm.sre_indx.opcode => cpu.sre(addrIndX(cpu)),
        Asm.sre_indy.opcode => cpu.sre(addrIndY6(cpu)),

        Asm.rra_zp.opcode => cpu.rra(addrZp(cpu)),
        Asm.rra_zpx.opcode => cpu.rra(addrZpX(cpu)),
        Asm.rra_abs.opcode => cpu.rra(addrAbs(cpu)),
        Asm.rra_absx.opcode => cpu.rra(addrAbsX5(cpu)),
        Asm.rra_absy.opcode => cpu.rra(addrAbsY5(cpu)),
        Asm.rra_indx.opcode => cpu.rra(addrIndX(cpu)),
        Asm.rra_indy.opcode => cpu.rra(addrIndY6(cpu)),

        Asm.dcp_zp.opcode => cpu.dcp(addrZp(cpu)),
        Asm.dcp_zpx.opcode => cpu.dcp(addrZpX(cpu)),
        Asm.dcp_abs.opcode => cpu.dcp(addrAbs(cpu)),
        Asm.dcp_absx.opcode => cpu.dcp(addrAbsX5(cpu)),
        Asm.dcp_absy.opcode => cpu.dcp(addrAbsY5(cpu)),
        Asm.dcp_indx.opcode => cpu.dcp(addrIndX(cpu)),
        Asm.dcp_indy.opcode => cpu.dcp(addrIndY6(cpu)),

        Asm.isc_zp.opcode => cpu.isc(addrZp(cpu)),
        Asm.isc_zpx.opcode => cpu.isc(addrZpX(cpu)),
        Asm.isc_abs.opcode => cpu.isc(addrAbs(cpu)),
        Asm.isc_absx.opcode => cpu.isc(addrAbsX5(cpu)),
        Asm.isc_absy.opcode => cpu.isc(addrAbsY5(cpu)),
        Asm.isc_indx.opcode => cpu.isc(addrIndX(cpu)),
        Asm.isc_indy.opcode => cpu.isc(addrIndY6(cpu)),

        Asm.sax_zp.opcode => cpu.writeByte(cpu.a & cpu.x, addrZp(cpu)),
        Asm.sax_zpy.opcode => cpu.writeByte(cpu.a & cpu.x, addrZpY(cpu)),
        Asm.sax_abs.opcode => cpu.writeByte(cpu.a & cpu.x, addrAbs(cpu)),
        Asm.sax_indx.opcode => cpu.writeByte(cpu.a & cpu.x, addrIndX(cpu)),

        Asm.lax_zp.opcode => cpu.lax(addrZp(cpu)),
        Asm.lax_zpy.opcode => cpu.lax(addrZpY(cpu)),
        Asm.lax_abs.opcode => cpu.lax(addrAbs(cpu)),
        Asm.lax_absy.opcode => cpu.lax(addrAbsY(cpu)),
        Asm.lax_indx.opcode => cpu.lax(addrIndX(cpu)),
        Asm.lax_indy.opcode => cpu.lax(addrIndY(cpu)),

        Asm.anc_imm.opcode, Asm.anc_imm_2b.opcode => cpu.anc(fetchUByte(cpu)),
        Asm.alr_imm.opcode => cpu.alr(fetchUByte(cpu)),
        Asm.arr_imm.opcode => cpu.arr(fetchUByte(cpu)),
        Asm.sbx_imm.opcode => cpu.sbx(fetchUByte(cpu)),
        Asm.sbc_imm_eb.opcode => cpu.sbc(fetchUByte(cpu)),

        Asm.ane_imm.opcode => {
            cpu.a = (cpu.a | ane_magic) & cpu.x & fetchUByte(cpu);
            cpu.updateFlags(cpu.a);
        },
        Asm.lxa_imm.opcode => {
            cpu.a = (cpu.a | lxa_magic) & fetchUByte(cpu);
            cpu.x = cpu.a;
            cpu.updateFlags(cpu.a);
        },
        Asm.sha_absy.opcode => cpu.storeAndHigh(cpu.a & cpu.x, fetchWord(cpu), cpu.y),
        Asm.sha_indy.opcode => {
            const base: u16 = cpu.loadWordZP(fetchUByte(cpu));
            cpu.storeAndHigh(cpu.a & cpu.x, base, cpu.y);
        },
        Asm.shx_absy.opcode => cpu.storeAndHigh(cpu.x, fetchWord(cpu), cpu.y),
        Asm.shy_absx.opcode => cpu.storeAndHigh(cpu.y, fetchWord(cpu), cpu.x),
        Asm.tas_absy.opcode => {
            cpu.sp = cpu.a & cpu.x;
            cpu.storeAndHigh(cpu.sp, fetchWord(cpu), cpu.y);
        },
        Asm.las_absy.opcode => cpu.las(addrAbsY(cpu)),

        // NOPs: all but the implied ones read their operand
        Asm.nop_1a.opcode,
        Asm.nop_3a.opcode,
        Asm.nop_5a.opcode,
        Asm.nop_7a.opcode,
        Asm.nop_da.opcode,
        Asm.nop_fa.opcode,
        => cpu.idleAtPc(),
        Asm.nop_imm_80.opcode,
        Asm.nop_imm_82.opcode,
        Asm.nop_imm_89.opcode,
        Asm.nop_imm_c2.opcode,
        Asm.nop_imm_e2.opcode,
        => _ = fetchUByte(cpu),
        Asm.nop_zp_04.opcode,
        Asm.nop_zp_44.opcode,
        Asm.nop_zp_64.opcode,
        => _ = cpu.loadByte(addrZp(cpu)),
        Asm.nop_zpx_14.opcode,
        Asm.nop_zpx_34.opcode,
        Asm.nop_zpx_54.opcode,
        Asm.nop_zpx_74.opcode,
        Asm.nop_zpx_d4.opcode,
        Asm.nop_zpx_f4.opcode,
        => _ = cpu.loadByte(addrZpX(cpu)),
        Asm.nop_abs_0c.opcode => _ = cpu.loadByte(addrAbs(cpu)),
        Asm.nop_absx_1c.opcode,
        Asm.nop_absx_3c.opcode,
        Asm.nop_absx_5c.opcode,
        Asm.nop_absx_7c.opcode,
        Asm.nop_absx_dc.opcode,
        Asm.nop_absx_fc.opcode,
        => _ = cpu.loadByte(addrAbsX(cpu)),

        Asm.jam_02.opcode,
        Asm.jam_12.opcode,
        Asm.jam_22.opcode,
        Asm.jam_32.opcode,
        Asm.jam_42.opcode,
        Asm.jam_52.opcode,
        Asm.jam_62.opcode,
        Asm.jam_72.opcode,
        Asm.jam_92.opcode,
        Asm.jam_b2.opcode,
        Asm.jam_d2.opcode,
        Asm.jam_f2.opcode,
        => {
            cpu.pc -%= 1;
            if (cpu.dbg_enabled) {
                std.debug.print("[cpu] JAM at {X:0>4}\n", .{cpu.pc});
            }
            return cpu.exit(.jam, cycles_now);
        },
    }
    if (cpu.machine) |m| {
        // These three change the I flag when the CPU has already looked for the next interrupt. If the VIC holds up the
        // last cycle of CLI, the CPU looks again. If it holds up SEI, only what the CPU had seen before counts.
        const masked = switch (opcode) {
            Asm.cli.opcode => if (m.halted != 0) 0 else i_before,
            Asm.sei.opcode, Asm.plp.opcode => i_before,
            else => cpu.flags.i,
        };
        m.irq_late = if (opcode == Asm.sei.opcode) m.halted else 0;
        return cpu.endStep(m, masked == 1, cycles_now);
    }
    cpu.cycles_last_step =
        @as(u8, @truncate(cpu.cycles_executed -% cycles_now));

    const vic_cycles = cpu.vic.emulate(cpu.cycles_last_step);
    cpu.cycles_last_step += vic_cycles;
    cpu.cycles_executed += vic_cycles;

    // dbg output vic, sid

    if (cpu.vic.dbg_enabled) {
        cpu.vic.printStatus();
    }

    // return from interrupt vector
    if ((cpu.mem.data[0x01] & 0x07) != 0x5 and
        ((cpu.pc == 0xea31) or (cpu.pc == 0xea81)))
    {
        if (cpu.dbg_enabled) {
            std.debug.print("[cpu] RTI\n", .{});
        }
        cpu.rti_exited = true;
        cpu.exit_reason = .rti;
        return 0;
    }

    return cpu.cycles_last_step;
}
