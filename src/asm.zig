const std = @import("std");

pub const Asm = @This();

pub const Group = enum {
    branch, // Jumps and branches (e.g., JSR, BEQ)
    load_store, // Load/store ops (e.g., LDA, STA)
    control, // CPU control (e.g., CLC, CLI, SEI)
    math, // Arithmetic (e.g., ADC, SBC)
    logic, // Bitwise (e.g., AND, ORA)
    compare, // Comparisons (e.g., CMP, CPX)
    shift, // Bit shifts (e.g., ASL, ROR)
    stack, // Stack ops (e.g., PHA, PHP)
    transfer, // Register transfers (e.g., TAX, TSX)
};

pub const AddrMode = enum {
    implied,
    immediate,
    zero_page,
    zero_page_x,
    zero_page_y,
    absolute,
    absolute_x,
    absolute_y,
    indirect,
    indexed_indirect_x, // (zp,x)
    indirect_indexed_y, // (zp),y
};

pub const OperandType = enum {
    none, // No operand source/target (e.g., NOP)
    register, // Direct register ops (e.g., TAX)
    memory, // Memory access (e.g., STA)
    immediate, // Literal value (e.g., LDA #$xx)
};

pub const OperandSize = enum {
    none,
    byte,
    word,
};

pub const AccessType = struct {
    pub const none: u2 = 0x00;
    pub const read: u2 = 0x01;
    pub const write: u2 = 0x02;
    pub const read_write: u2 = read | write; // 0x03
};

pub const OperandId = struct {
    pub const none: u8 = 0x00;
    pub const a: u8 = 0x01; // Accumulator
    pub const x: u8 = 0x02; // X register
    pub const y: u8 = 0x04; // Y register
    pub const sp: u8 = 0x08; // Stack pointer
    pub const memory: u8 = 0x10; // Memory access
    pub const constant: u8 = 0x20; // Immediate constant value (e.g., #$10)
};

pub const Operand = struct {
    id: u8,
    type: OperandType,
    size: OperandSize,
    access: u2,
    bytes: [2]u8 = [_]u8{ 0, 0 },
    len: u8 = 0, // How many bytes are valid
};

pub const Instruction = struct {
    opcode: u8, // e.g., 0xA9 for LDA immediate
    mnemonic: []const u8, // e.g., "LDA"
    addr_mode: AddrMode, // e.g., .immediate
    group: Group, // e.g., .load_store
    operand1: Operand, // e.g., the accumulator for LDA
    operand2: ?Operand = null, // Optional second operand, e.g., null or X for TAX
};

pub fn getInstructionSize(insn: Instruction) u8 {
    return switch (insn.addr_mode) {
        .implied => 1,
        .immediate,
        .zero_page,
        .zero_page_x,
        .zero_page_y,
        .indexed_indirect_x,
        .indirect_indexed_y,
        => 2,
        .absolute, .absolute_x, .absolute_y, .indirect => 3,
    };
}

pub fn disassembleForward(mem: []u8, pc_start: u16, count: usize) !void {
    var pc = pc_start;
    var counter: usize = 0;

    while (counter < count) : (counter += 1) {
        // Grab up to 3 bytes, pad with 0s if out of bounds
        var bytes: [3]u8 = .{ 0, 0, 0 };
        const end = @min(pc +% 3, mem.len);
        @memcpy(bytes[0..(end - pc)], mem[pc..end]);

        const insn = decodeInstruction(&bytes);
        var obuf: [32]u8 = undefined;
        const str = try disassembleCodeLine(&obuf, pc, insn);
        std.debug.print("{s}\n", .{str});
        pc = pc +% getInstructionSize(insn);
    }
}

pub fn disassembleInstruction(
    buffer: []u8,
    pc: u16,
    insn: Instruction,
) ![]const u8 {
    if (insn.group == .branch and insn.addr_mode == .immediate) {
        if (insn.operand1.len == 1) {
            const offset = @as(i8, @bitCast(insn.operand1.bytes[0]));
            const target = pc +% 2 +% @as(u16, @bitCast(@as(i16, offset)));
            return std.fmt.bufPrint(
                buffer,
                "{s} ${X:0>4}",
                .{ insn.mnemonic, target },
            );
        }
        return std.fmt.bufPrint(buffer, "{s}", .{insn.mnemonic});
    }

    switch (insn.addr_mode) {
        .implied => return std.fmt.bufPrint(buffer, "{s}", .{insn.mnemonic}),
        .immediate => {
            if (insn.operand2) |op| {
                return std.fmt.bufPrint(
                    buffer,
                    "{s} #${X:0>2}",
                    .{ insn.mnemonic, op.bytes[0] },
                );
            }
            return std.fmt.bufPrint(buffer, "{s}", .{insn.mnemonic});
        },
        .zero_page => {
            if (insn.operand2) |op| {
                return std.fmt.bufPrint(
                    buffer,
                    "{s} ${X:0>2}",
                    .{ insn.mnemonic, op.bytes[0] },
                );
            } else {
                return std.fmt.bufPrint(
                    buffer,
                    "{s} ${X:0>2}",
                    .{ insn.mnemonic, insn.operand1.bytes[0] },
                );
            }
        },
        .zero_page_x => {
            if (insn.operand2) |op| {
                return std.fmt.bufPrint(
                    buffer,
                    "{s} ${X:0>2},X",
                    .{ insn.mnemonic, op.bytes[0] },
                );
            }
            return std.fmt.bufPrint(buffer, "{s}", .{insn.mnemonic});
        },
        .zero_page_y => {
            if (insn.operand2) |op| {
                return std.fmt.bufPrint(
                    buffer,
                    "{s} ${X:0>2},Y",
                    .{ insn.mnemonic, op.bytes[0] },
                );
            }
            return std.fmt.bufPrint(buffer, "{s}", .{insn.mnemonic});
        },
        .absolute => {
            if (insn.operand2) |op| {
                const addr = @as(u16, op.bytes[0]) | (@as(u16, op.bytes[1]) << 8);
                return std.fmt.bufPrint(
                    buffer,
                    "{s} ${X:0>4}",
                    .{ insn.mnemonic, addr },
                );
            } else {
                const addr = @as(u16, insn.operand1.bytes[0]) |
                    (@as(u16, insn.operand1.bytes[1]) << 8);
                return std.fmt.bufPrint(
                    buffer,
                    "{s} ${X:0>4}",
                    .{ insn.mnemonic, addr },
                );
            }
        },
        .absolute_x => {
            if (insn.operand2) |op| {
                const addr = @as(u16, op.bytes[0]) |
                    (@as(u16, op.bytes[1]) << 8);
                return std.fmt.bufPrint(
                    buffer,
                    "{s} ${X:0>4},X",
                    .{ insn.mnemonic, addr },
                );
            }
            return std.fmt.bufPrint(buffer, "{s}", .{insn.mnemonic});
        },
        .absolute_y => {
            if (insn.operand2) |op| {
                const addr = @as(u16, op.bytes[0]) |
                    (@as(u16, op.bytes[1]) << 8);
                return std.fmt.bufPrint(
                    buffer,
                    "{s} ${X:0>4},Y",
                    .{ insn.mnemonic, addr },
                );
            }
            return std.fmt.bufPrint(buffer, "{s}", .{insn.mnemonic});
        },
        .indirect => {
            if (insn.operand1.len == 2) {
                const addr = @as(u16, insn.operand1.bytes[0]) |
                    (@as(u16, insn.operand1.bytes[1]) << 8);
                return std.fmt.bufPrint(
                    buffer,
                    "{s} (${X:0>4})",
                    .{ insn.mnemonic, addr },
                );
            }
            return std.fmt.bufPrint(buffer, "{s}", .{insn.mnemonic});
        },
        .indexed_indirect_x => {
            if (insn.operand2) |op| {
                return std.fmt.bufPrint(
                    buffer,
                    "{s} (${X:0>2},X)",
                    .{ insn.mnemonic, op.bytes[0] },
                );
            }
            return std.fmt.bufPrint(buffer, "{s}", .{insn.mnemonic});
        },
        .indirect_indexed_y => {
            if (insn.operand2) |op| {
                return std.fmt.bufPrint(
                    buffer,
                    "{s} (${X:0>2}),Y",
                    .{ insn.mnemonic, op.bytes[0] },
                );
            }
            return std.fmt.bufPrint(buffer, "{s}", .{insn.mnemonic});
        },
    }

    return std.fmt.bufPrint(buffer, "{s}", .{insn.mnemonic});
}

pub fn disassembleCodeLine(
    buffer: []u8,
    pc: u16,
    insn: Instruction,
) ![]const u8 {
    const size = getInstructionSize(insn);
    var temp_buffer: [16]u8 = undefined;
    const disasm = try disassembleInstruction(&temp_buffer, pc, insn);

    return switch (size) {
        1 => std.fmt.bufPrint(
            buffer,
            "{X:0>4}:  {X:0>2}        {s}",
            .{ pc, insn.opcode, disasm },
        ),

        2 => std.fmt.bufPrint(
            buffer,
            "{X:0>4}:  {X:0>2} {X:0>2}     {s}",
            .{
                pc,
                insn.opcode,
                if (insn.operand2) |op| op.bytes[0] else insn.operand1.bytes[0],
                disasm,
            },
        ),

        3 => std.fmt.bufPrint(
            buffer,
            "{X:0>4}:  {X:0>2} {X:0>2} {X:0>2}  {s}",
            .{
                pc,
                insn.opcode,
                if (insn.operand2) |op| op.bytes[0] else insn.operand1.bytes[0],
                if (insn.operand2) |op| op.bytes[1] else insn.operand1.bytes[1],
                disasm,
            },
        ),

        else => unreachable,
    };
}

pub fn decodeInstruction(bytes: []u8) Instruction {
    const dummy = Instruction{
        .opcode = if (bytes.len > 0) bytes[0] else 0x00,
        .mnemonic = "???",
        .addr_mode = .implied,
        .group = .control,
        .operand1 = Operand{
            .id = OperandId.none,
            .type = .none,
            .size = .none,
            .access = AccessType.none,
        },
    };
    if (bytes.len == 0) return dummy;

    const opcode = bytes[0];

    return switch (opcode) {
        // Branch Instructions
        brk.opcode => brk,
        jsr.opcode => {
            var insn = jsr;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        rti.opcode => rti,
        rts.opcode => rts,
        jmp_abs.opcode => {
            var insn = jmp_abs;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        jmp_ind.opcode => {
            var insn = jmp_ind;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        bpl.opcode => {
            var insn = bpl;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        bmi.opcode => {
            var insn = bmi;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        bvc.opcode => {
            var insn = bvc;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        bvs.opcode => {
            var insn = bvs;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        bcc.opcode => {
            var insn = bcc;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        bcs.opcode => {
            var insn = bcs;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        bne.opcode => {
            var insn = bne;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        beq.opcode => {
            var insn = beq;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },

        // Load/Store Instructions
        lda_imm.opcode => {
            var insn = lda_imm;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        lda_zp.opcode => {
            var insn = lda_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        lda_zpx.opcode => {
            var insn = lda_zpx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        lda_abs.opcode => {
            var insn = lda_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        lda_absx.opcode => {
            var insn = lda_absx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        lda_absy.opcode => {
            var insn = lda_absy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        lda_indx.opcode => {
            var insn = lda_indx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        lda_indy.opcode => {
            var insn = lda_indy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ldx_imm.opcode => {
            var insn = ldx_imm;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ldx_zp.opcode => {
            var insn = ldx_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ldx_zpy.opcode => {
            var insn = ldx_zpy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ldx_abs.opcode => {
            var insn = ldx_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        ldx_absy.opcode => {
            var insn = ldx_absy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        ldy_imm.opcode => {
            var insn = ldy_imm;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ldy_zp.opcode => {
            var insn = ldy_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ldy_zpx.opcode => {
            var insn = ldy_zpx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ldy_abs.opcode => {
            var insn = ldy_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        ldy_absx.opcode => {
            var insn = ldy_absx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        sta_zp.opcode => {
            var insn = sta_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        sta_zpx.opcode => {
            var insn = sta_zpx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        sta_abs.opcode => {
            var insn = sta_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        sta_absx.opcode => {
            var insn = sta_absx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        sta_absy.opcode => {
            var insn = sta_absy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        sta_indx.opcode => {
            var insn = sta_indx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        sta_indy.opcode => {
            var insn = sta_indy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        stx_zp.opcode => {
            var insn = stx_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        stx_zpy.opcode => {
            var insn = stx_zpy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        stx_abs.opcode => {
            var insn = stx_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        sty_zp.opcode => {
            var insn = sty_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        sty_zpx.opcode => {
            var insn = sty_zpx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        sty_abs.opcode => {
            var insn = sty_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        dec_zp.opcode => {
            var insn = dec_zp;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        dec_zpx.opcode => {
            var insn = dec_zpx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        dec_abs.opcode => {
            var insn = dec_abs;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        dec_absx.opcode => {
            var insn = dec_absx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        inc_zp.opcode => {
            var insn = inc_zp;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        inc_zpx.opcode => {
            var insn = inc_zpx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        inc_abs.opcode => {
            var insn = inc_abs;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        inc_absx.opcode => {
            var insn = inc_absx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },

        // Control Instructions
        clc.opcode => clc,
        sec.opcode => sec,
        cli.opcode => cli,
        sei.opcode => sei,
        clv.opcode => clv,
        cld.opcode => cld,
        sed.opcode => sed,
        nop.opcode => nop,

        // Math Instructions
        adc_imm.opcode => {
            var insn = adc_imm;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        adc_zp.opcode => {
            var insn = adc_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        adc_zpx.opcode => {
            var insn = adc_zpx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        adc_abs.opcode => {
            var insn = adc_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        adc_absx.opcode => {
            var insn = adc_absx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        adc_absy.opcode => {
            var insn = adc_absy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        adc_indx.opcode => {
            var insn = adc_indx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        adc_indy.opcode => {
            var insn = adc_indy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        sbc_imm.opcode => {
            var insn = sbc_imm;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        sbc_zp.opcode => {
            var insn = sbc_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        sbc_zpx.opcode => {
            var insn = sbc_zpx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        sbc_abs.opcode => {
            var insn = sbc_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        sbc_absx.opcode => {
            var insn = sbc_absx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        sbc_absy.opcode => {
            var insn = sbc_absy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        sbc_indx.opcode => {
            var insn = sbc_indx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        sbc_indy.opcode => {
            var insn = sbc_indy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },

        // Logic Instructions
        and_imm.opcode => {
            var insn = and_imm;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        and_zp.opcode => {
            var insn = and_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        and_zpx.opcode => {
            var insn = and_zpx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        and_abs.opcode => {
            var insn = and_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        and_absx.opcode => {
            var insn = and_absx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        and_absy.opcode => {
            var insn = and_absy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        and_indx.opcode => {
            var insn = and_indx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        and_indy.opcode => {
            var insn = and_indy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ora_imm.opcode => {
            var insn = ora_imm;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ora_zp.opcode => {
            var insn = ora_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ora_zpx.opcode => {
            var insn = ora_zpx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ora_abs.opcode => {
            var insn = ora_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        ora_absx.opcode => {
            var insn = ora_absx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        ora_absy.opcode => {
            var insn = ora_absy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        ora_indx.opcode => {
            var insn = ora_indx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        ora_indy.opcode => {
            var insn = ora_indy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        xor_imm.opcode => {
            var insn = xor_imm;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        xor_zp.opcode => {
            var insn = xor_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        xor_zpx.opcode => {
            var insn = xor_zpx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        xor_abs.opcode => {
            var insn = xor_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        xor_absx.opcode => {
            var insn = xor_absx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        xor_absy.opcode => {
            var insn = xor_absy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        xor_indx.opcode => {
            var insn = xor_indx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        xor_indy.opcode => {
            var insn = xor_indy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        bit_zp.opcode => {
            var insn = bit_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        bit_abs.opcode => {
            var insn = bit_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },

        // Compare Instructions
        cmp_imm.opcode => {
            var insn = cmp_imm;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        cmp_zp.opcode => {
            var insn = cmp_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        cmp_zpx.opcode => {
            var insn = cmp_zpx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        cmp_abs.opcode => {
            var insn = cmp_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        cmp_absx.opcode => {
            var insn = cmp_absx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        cmp_absy.opcode => {
            var insn = cmp_absy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        cmp_indx.opcode => {
            var insn = cmp_indx;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        cmp_indy.opcode => {
            var insn = cmp_indy;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        cpx_imm.opcode => {
            var insn = cpx_imm;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        cpx_zp.opcode => {
            var insn = cpx_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        cpx_abs.opcode => {
            var insn = cpx_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },
        cpy_imm.opcode => {
            var insn = cpy_imm;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        cpy_zp.opcode => {
            var insn = cpy_zp;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.len = 1;
            return insn;
        },
        cpy_abs.opcode => {
            var insn = cpy_abs;
            insn.operand2.?.bytes[0] = bytes[1];
            insn.operand2.?.bytes[1] = bytes[2];
            insn.operand2.?.len = 2;
            return insn;
        },

        // Shift Instructions
        asl_a.opcode => asl_a,
        asl_zp.opcode => {
            var insn = asl_zp;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        asl_zpx.opcode => {
            var insn = asl_zpx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        asl_abs.opcode => {
            var insn = asl_abs;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        asl_absx.opcode => {
            var insn = asl_absx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        rol_a.opcode => rol_a,
        rol_zp.opcode => {
            var insn = rol_zp;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        rol_zpx.opcode => {
            var insn = rol_zpx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        rol_abs.opcode => {
            var insn = rol_abs;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        rol_absx.opcode => {
            var insn = rol_absx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        lsr_a.opcode => lsr_a,
        lsr_zp.opcode => {
            var insn = lsr_zp;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        lsr_zpx.opcode => {
            var insn = lsr_zpx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        lsr_abs.opcode => {
            var insn = lsr_abs;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        lsr_absx.opcode => {
            var insn = lsr_absx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        ror_a.opcode => ror_a,
        ror_zp.opcode => {
            var insn = ror_zp;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        ror_zpx.opcode => {
            var insn = ror_zpx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.len = 1;
            return insn;
        },
        ror_abs.opcode => {
            var insn = ror_abs;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },
        ror_absx.opcode => {
            var insn = ror_absx;
            insn.operand1.bytes[0] = bytes[1];
            insn.operand1.bytes[1] = bytes[2];
            insn.operand1.len = 2;
            return insn;
        },

        // Stack Instructions
        pha.opcode => pha,
        pla.opcode => pla,
        php.opcode => php,
        plp.opcode => plp,

        // Transfer Instructions
        tax.opcode => tax,
        tay.opcode => tay,
        txa.opcode => txa,
        tya.opcode => tya,
        tsx.opcode => tsx,
        txs.opcode => txs,
        dex.opcode => dex,
        dey.opcode => dey,
        inx.opcode => inx,
        iny.opcode => iny,

        // Undocumented instructions
        else => {
            for (undocumented_instructions) |undoc| {
                if (undoc.opcode != opcode) continue;
                var insn = undoc;
                if (insn.operand2) |*op| {
                    op.len = getInstructionSize(insn) - 1;
                    @memcpy(op.bytes[0..op.len], bytes[1..][0..op.len]);
                }
                return insn;
            }
            unreachable; // all 256 opcodes are defined
        },
    };
}

// branch instructions
pub const brk = Instruction{
    .opcode = 0x00,
    .mnemonic = "BRK",
    .addr_mode = .implied,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.sp,
        .type = .register,
        .size = .none,
        .access = AccessType.write,
    },
    .operand2 = null,
};
pub const jsr = Instruction{
    .opcode = 0x20,
    .mnemonic = "JSR",
    .addr_mode = .absolute,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.sp | OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.write,
    }, // e.g., $1234
    .operand2 = null,
};
pub const rti = Instruction{
    .opcode = 0x40,
    .mnemonic = "RTI",
    .addr_mode = .implied,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.sp,
        .type = .register,
        .size = .none,
        .access = AccessType.read,
    },
    .operand2 = null,
};
pub const rts = Instruction{
    .opcode = 0x60,
    .mnemonic = "RTS",
    .addr_mode = .implied,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.sp,
        .type = .register,
        .size = .none,
        .access = AccessType.read,
    },
    .operand2 = null,
};
pub const jmp_abs = Instruction{
    .opcode = 0x4C,
    .mnemonic = "JMP",
    .addr_mode = .absolute,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    }, // e.g., $1234
    .operand2 = null,
};
pub const jmp_ind = Instruction{
    .opcode = 0x6C,
    .mnemonic = "JMP",
    .addr_mode = .indirect,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    }, // e.g., ($1234)
    .operand2 = null,
};
pub const bpl = Instruction{
    .opcode = 0x10,
    .mnemonic = "BPL",
    .addr_mode = .immediate,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    }, // e.g., +5
    .operand2 = null,
};
pub const bmi = Instruction{
    .opcode = 0x30,
    .mnemonic = "BMI",
    .addr_mode = .immediate,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = null,
};
pub const bvc = Instruction{
    .opcode = 0x50,
    .mnemonic = "BVC",
    .addr_mode = .immediate,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = null,
};
pub const bvs = Instruction{
    .opcode = 0x70,
    .mnemonic = "BVS",
    .addr_mode = .immediate,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = null,
};
pub const bcc = Instruction{
    .opcode = 0x90,
    .mnemonic = "BCC",
    .addr_mode = .immediate,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = null,
};
pub const bcs = Instruction{
    .opcode = 0xB0,
    .mnemonic = "BCS",
    .addr_mode = .immediate,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = null,
};
pub const bne = Instruction{
    .opcode = 0xD0,
    .mnemonic = "BNE",
    .addr_mode = .immediate,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = null,
};
pub const beq = Instruction{
    .opcode = 0xF0,
    .mnemonic = "BEQ",
    .addr_mode = .immediate,
    .group = .branch,
    .operand1 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = null,
};

// load/store instructions

pub const lda_imm = Instruction{
    .opcode = 0xA9,
    .mnemonic = "LDA",
    .addr_mode = .immediate,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    }, // #$10
};
pub const lda_zp = Instruction{
    .opcode = 0xA5,
    .mnemonic = "LDA",
    .addr_mode = .zero_page,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    }, // $50
};
pub const lda_zpx = Instruction{
    .opcode = 0xB5,
    .mnemonic = "LDA",
    .addr_mode = .zero_page_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const lda_abs = Instruction{
    .opcode = 0xAD,
    .mnemonic = "LDA",
    .addr_mode = .absolute,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    }, // $1234
};
pub const lda_absx = Instruction{
    .opcode = 0xBD,
    .mnemonic = "LDA",
    .addr_mode = .absolute_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const lda_absy = Instruction{
    .opcode = 0xB9,
    .mnemonic = "LDA",
    .addr_mode = .absolute_y,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const lda_indx = Instruction{
    .opcode = 0xA1,
    .mnemonic = "LDA",
    .addr_mode = .indexed_indirect_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    }, // ($50,X)
};
pub const lda_indy = Instruction{
    .opcode = 0xB1,
    .mnemonic = "LDA",
    .addr_mode = .indirect_indexed_y,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    }, // ($50),Y
};
pub const ldx_imm = Instruction{
    .opcode = 0xA2,
    .mnemonic = "LDX",
    .addr_mode = .immediate,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const ldx_zp = Instruction{
    .opcode = 0xA6,
    .mnemonic = "LDX",
    .addr_mode = .zero_page,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const ldx_zpy = Instruction{
    .opcode = 0xB6,
    .mnemonic = "LDX",
    .addr_mode = .zero_page_y,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const ldx_abs = Instruction{
    .opcode = 0xAE,
    .mnemonic = "LDX",
    .addr_mode = .absolute,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const ldx_absy = Instruction{
    .opcode = 0xBE,
    .mnemonic = "LDX",
    .addr_mode = .absolute_y,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const ldy_imm = Instruction{
    .opcode = 0xA0,
    .mnemonic = "LDY",
    .addr_mode = .immediate,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const ldy_zp = Instruction{
    .opcode = 0xA4,
    .mnemonic = "LDY",
    .addr_mode = .zero_page,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const ldy_zpx = Instruction{
    .opcode = 0xB4,
    .mnemonic = "LDY",
    .addr_mode = .zero_page_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const ldy_abs = Instruction{
    .opcode = 0xAC,
    .mnemonic = "LDY",
    .addr_mode = .absolute,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const ldy_absx = Instruction{
    .opcode = 0xBC,
    .mnemonic = "LDY",
    .addr_mode = .absolute_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const sta_zp = Instruction{
    .opcode = 0x85,
    .mnemonic = "STA",
    .addr_mode = .zero_page,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const sta_zpx = Instruction{
    .opcode = 0x95,
    .mnemonic = "STA",
    .addr_mode = .zero_page_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const sta_abs = Instruction{
    .opcode = 0x8D,
    .mnemonic = "STA",
    .addr_mode = .absolute,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.write,
    },
};
pub const sta_absx = Instruction{
    .opcode = 0x9D,
    .mnemonic = "STA",
    .addr_mode = .absolute_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.write,
    }, // $D400
};
pub const sta_absy = Instruction{
    .opcode = 0x99,
    .mnemonic = "STA",
    .addr_mode = .absolute_y,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .word,
        .access = AccessType.write,
    },
};
pub const sta_indx = Instruction{
    .opcode = 0x81,
    .mnemonic = "STA",
    .addr_mode = .indexed_indirect_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const sta_indy = Instruction{
    .opcode = 0x91,
    .mnemonic = "STA",
    .addr_mode = .indirect_indexed_y,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const stx_zp = Instruction{
    .opcode = 0x86,
    .mnemonic = "STX",
    .addr_mode = .zero_page,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const stx_zpy = Instruction{
    .opcode = 0x96,
    .mnemonic = "STX",
    .addr_mode = .zero_page_y,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const stx_abs = Instruction{
    .opcode = 0x8E,
    .mnemonic = "STX",
    .addr_mode = .absolute,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.write,
    },
};
pub const sty_zp = Instruction{
    .opcode = 0x84,
    .mnemonic = "STY",
    .addr_mode = .zero_page,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const sty_zpx = Instruction{
    .opcode = 0x94,
    .mnemonic = "STY",
    .addr_mode = .zero_page_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const sty_abs = Instruction{
    .opcode = 0x8C,
    .mnemonic = "STY",
    .addr_mode = .absolute,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.write,
    },
};
pub const dec_zp = Instruction{
    .opcode = 0xC6,
    .mnemonic = "DEC",
    .addr_mode = .zero_page,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const dec_zpx = Instruction{
    .opcode = 0xD6,
    .mnemonic = "DEC",
    .addr_mode = .zero_page_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const dec_abs = Instruction{
    .opcode = 0xCE,
    .mnemonic = "DEC",
    .addr_mode = .absolute,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const dec_absx = Instruction{
    .opcode = 0xDE,
    .mnemonic = "DEC",
    .addr_mode = .absolute_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const inc_zp = Instruction{
    .opcode = 0xE6,
    .mnemonic = "INC",
    .addr_mode = .zero_page,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const inc_zpx = Instruction{
    .opcode = 0xF6,
    .mnemonic = "INC",
    .addr_mode = .zero_page_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const inc_abs = Instruction{
    .opcode = 0xEE,
    .mnemonic = "INC",
    .addr_mode = .absolute,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const inc_absx = Instruction{
    .opcode = 0xFE,
    .mnemonic = "INC",
    .addr_mode = .absolute_x,
    .group = .load_store,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};

// control instructions
pub const clc = Instruction{
    .opcode = 0x18,
    .mnemonic = "CLC",
    .addr_mode = .implied,
    .group = .control,
    .operand1 = Operand{
        .id = OperandId.none,
        .type = .none,
        .size = .none,
        .access = AccessType.none,
    },
    .operand2 = null,
};
pub const sec = Instruction{
    .opcode = 0x38,
    .mnemonic = "SEC",
    .addr_mode = .implied,
    .group = .control,
    .operand1 = Operand{
        .id = OperandId.none,
        .type = .none,
        .size = .none,
        .access = AccessType.none,
    },
    .operand2 = null,
};
pub const cli = Instruction{
    .opcode = 0x58,
    .mnemonic = "CLI",
    .addr_mode = .implied,
    .group = .control,
    .operand1 = Operand{
        .id = OperandId.none,
        .type = .none,
        .size = .none,
        .access = AccessType.none,
    },
    .operand2 = null,
};
pub const sei = Instruction{
    .opcode = 0x78,
    .mnemonic = "SEI",
    .addr_mode = .implied,
    .group = .control,
    .operand1 = Operand{
        .id = OperandId.none,
        .type = .none,
        .size = .none,
        .access = AccessType.none,
    },
    .operand2 = null,
};
pub const clv = Instruction{
    .opcode = 0xB8,
    .mnemonic = "CLV",
    .addr_mode = .implied,
    .group = .control,
    .operand1 = Operand{
        .id = OperandId.none,
        .type = .none,
        .size = .none,
        .access = AccessType.none,
    },
    .operand2 = null,
};
pub const cld = Instruction{
    .opcode = 0xD8,
    .mnemonic = "CLD",
    .addr_mode = .implied,
    .group = .control,
    .operand1 = Operand{
        .id = OperandId.none,
        .type = .none,
        .size = .none,
        .access = AccessType.none,
    },
    .operand2 = null,
};
pub const sed = Instruction{
    .opcode = 0xF8,
    .mnemonic = "SED",
    .addr_mode = .implied,
    .group = .control,
    .operand1 = Operand{
        .id = OperandId.none,
        .type = .none,
        .size = .none,
        .access = AccessType.none,
    },
    .operand2 = null,
};
pub const nop = Instruction{
    .opcode = 0xEA,
    .mnemonic = "NOP",
    .addr_mode = .implied,
    .group = .control,
    .operand1 = Operand{
        .id = OperandId.none,
        .type = .none,
        .size = .none,
        .access = AccessType.none,
    },
    .operand2 = null,
};

// math instructions
pub const adc_imm = Instruction{
    .opcode = 0x69,
    .mnemonic = "ADC",
    .addr_mode = .immediate,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const adc_zp = Instruction{
    .opcode = 0x65,
    .mnemonic = "ADC",
    .addr_mode = .zero_page,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const adc_zpx = Instruction{
    .opcode = 0x75,
    .mnemonic = "ADC",
    .addr_mode = .zero_page_x,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const adc_abs = Instruction{
    .opcode = 0x6D,
    .mnemonic = "ADC",
    .addr_mode = .absolute,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const adc_absx = Instruction{
    .opcode = 0x7D,
    .mnemonic = "ADC",
    .addr_mode = .absolute_x,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const adc_absy = Instruction{
    .opcode = 0x79,
    .mnemonic = "ADC",
    .addr_mode = .absolute_y,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const adc_indx = Instruction{
    .opcode = 0x61,
    .mnemonic = "ADC",
    .addr_mode = .indexed_indirect_x,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const adc_indy = Instruction{
    .opcode = 0x71,
    .mnemonic = "ADC",
    .addr_mode = .indirect_indexed_y,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const sbc_imm = Instruction{
    .opcode = 0xE9,
    .mnemonic = "SBC",
    .addr_mode = .immediate,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const sbc_zp = Instruction{
    .opcode = 0xE5,
    .mnemonic = "SBC",
    .addr_mode = .zero_page,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const sbc_zpx = Instruction{
    .opcode = 0xF5,
    .mnemonic = "SBC",
    .addr_mode = .zero_page_x,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const sbc_abs = Instruction{
    .opcode = 0xED,
    .mnemonic = "SBC",
    .addr_mode = .absolute,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const sbc_absx = Instruction{
    .opcode = 0xFD,
    .mnemonic = "SBC",
    .addr_mode = .absolute_x,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const sbc_absy = Instruction{
    .opcode = 0xF9,
    .mnemonic = "SBC",
    .addr_mode = .absolute_y,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const sbc_indx = Instruction{
    .opcode = 0xE1,
    .mnemonic = "SBC",
    .addr_mode = .indexed_indirect_x,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const sbc_indy = Instruction{
    .opcode = 0xF1,
    .mnemonic = "SBC",
    .addr_mode = .indirect_indexed_y,
    .group = .math,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};

// logic instructions
pub const and_imm = Instruction{
    .opcode = 0x29,
    .mnemonic = "AND",
    .addr_mode = .immediate,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const and_zp = Instruction{
    .opcode = 0x25,
    .mnemonic = "AND",
    .addr_mode = .zero_page,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const and_zpx = Instruction{
    .opcode = 0x35,
    .mnemonic = "AND",
    .addr_mode = .zero_page_x,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const and_abs = Instruction{
    .opcode = 0x2D,
    .mnemonic = "AND",
    .addr_mode = .absolute,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const and_absx = Instruction{
    .opcode = 0x3D,
    .mnemonic = "AND",
    .addr_mode = .absolute_x,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const and_absy = Instruction{
    .opcode = 0x39,
    .mnemonic = "AND",
    .addr_mode = .absolute_y,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const and_indx = Instruction{
    .opcode = 0x21,
    .mnemonic = "AND",
    .addr_mode = .indexed_indirect_x,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const and_indy = Instruction{
    .opcode = 0x31,
    .mnemonic = "AND",
    .addr_mode = .indirect_indexed_y,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const ora_imm = Instruction{
    .opcode = 0x09,
    .mnemonic = "ORA",
    .addr_mode = .immediate,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const ora_zp = Instruction{
    .opcode = 0x05,
    .mnemonic = "ORA",
    .addr_mode = .zero_page,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const ora_zpx = Instruction{
    .opcode = 0x15,
    .mnemonic = "ORA",
    .addr_mode = .zero_page_x,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const ora_abs = Instruction{
    .opcode = 0x0D,
    .mnemonic = "ORA",
    .addr_mode = .absolute,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const ora_absx = Instruction{
    .opcode = 0x1D,
    .mnemonic = "ORA",
    .addr_mode = .absolute_x,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const ora_absy = Instruction{
    .opcode = 0x19,
    .mnemonic = "ORA",
    .addr_mode = .absolute_y,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const ora_indx = Instruction{
    .opcode = 0x01,
    .mnemonic = "ORA",
    .addr_mode = .indexed_indirect_x,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const ora_indy = Instruction{
    .opcode = 0x11,
    .mnemonic = "ORA",
    .addr_mode = .indirect_indexed_y,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const xor_imm = Instruction{
    .opcode = 0x49,
    .mnemonic = "XOR",
    .addr_mode = .immediate,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const xor_zp = Instruction{
    .opcode = 0x45,
    .mnemonic = "XOR",
    .addr_mode = .zero_page,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const xor_zpx = Instruction{
    .opcode = 0x55,
    .mnemonic = "XOR",
    .addr_mode = .zero_page_x,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const xor_abs = Instruction{
    .opcode = 0x4D,
    .mnemonic = "XOR",
    .addr_mode = .absolute,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const xor_absx = Instruction{
    .opcode = 0x5D,
    .mnemonic = "XOR",
    .addr_mode = .absolute_x,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const xor_absy = Instruction{
    .opcode = 0x59,
    .mnemonic = "XOR",
    .addr_mode = .absolute_y,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const xor_indx = Instruction{
    .opcode = 0x41,
    .mnemonic = "XOR",
    .addr_mode = .indexed_indirect_x,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const xor_indy = Instruction{
    .opcode = 0x51,
    .mnemonic = "XOR",
    .addr_mode = .indirect_indexed_y,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const bit_zp = Instruction{
    .opcode = 0x24,
    .mnemonic = "BIT",
    .addr_mode = .zero_page,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const bit_abs = Instruction{
    .opcode = 0x2C,
    .mnemonic = "BIT",
    .addr_mode = .absolute,
    .group = .logic,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};

// compare instructions
pub const cmp_imm = Instruction{
    .opcode = 0xC9,
    .mnemonic = "CMP",
    .addr_mode = .immediate,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const cmp_zp = Instruction{
    .opcode = 0xC5,
    .mnemonic = "CMP",
    .addr_mode = .zero_page,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const cmp_zpx = Instruction{
    .opcode = 0xD5,
    .mnemonic = "CMP",
    .addr_mode = .zero_page_x,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const cmp_abs = Instruction{
    .opcode = 0xCD,
    .mnemonic = "CMP",
    .addr_mode = .absolute,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const cmp_absx = Instruction{
    .opcode = 0xDD,
    .mnemonic = "CMP",
    .addr_mode = .absolute_x,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const cmp_absy = Instruction{
    .opcode = 0xD9,
    .mnemonic = "CMP",
    .addr_mode = .absolute_y,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const cmp_indx = Instruction{
    .opcode = 0xC1,
    .mnemonic = "CMP",
    .addr_mode = .indexed_indirect_x,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const cmp_indy = Instruction{
    .opcode = 0xD1,
    .mnemonic = "CMP",
    .addr_mode = .indirect_indexed_y,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory | OperandId.y,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const cpx_imm = Instruction{
    .opcode = 0xE0,
    .mnemonic = "CPX",
    .addr_mode = .immediate,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const cpx_zp = Instruction{
    .opcode = 0xE4,
    .mnemonic = "CPX",
    .addr_mode = .zero_page,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const cpx_abs = Instruction{
    .opcode = 0xEC,
    .mnemonic = "CPX",
    .addr_mode = .absolute,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};
pub const cpy_imm = Instruction{
    .opcode = 0xC0,
    .mnemonic = "CPY",
    .addr_mode = .immediate,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.constant,
        .type = .immediate,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const cpy_zp = Instruction{
    .opcode = 0xC4,
    .mnemonic = "CPY",
    .addr_mode = .zero_page,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
};
pub const cpy_abs = Instruction{
    .opcode = 0xCC,
    .mnemonic = "CPY",
    .addr_mode = .absolute,
    .group = .compare,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read,
    },
};

// shift instructions
pub const asl_a = Instruction{
    .opcode = 0x0A,
    .mnemonic = "ASL",
    .addr_mode = .implied,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const asl_zp = Instruction{
    .opcode = 0x06,
    .mnemonic = "ASL",
    .addr_mode = .zero_page,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const asl_zpx = Instruction{
    .opcode = 0x16,
    .mnemonic = "ASL",
    .addr_mode = .zero_page_x,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const asl_abs = Instruction{
    .opcode = 0x0E,
    .mnemonic = "ASL",
    .addr_mode = .absolute,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const asl_absx = Instruction{
    .opcode = 0x1E,
    .mnemonic = "ASL",
    .addr_mode = .absolute_x,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const rol_a = Instruction{
    .opcode = 0x2A,
    .mnemonic = "ROL",
    .addr_mode = .implied,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const rol_zp = Instruction{
    .opcode = 0x26,
    .mnemonic = "ROL",
    .addr_mode = .zero_page,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const rol_zpx = Instruction{
    .opcode = 0x36,
    .mnemonic = "ROL",
    .addr_mode = .zero_page_x,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const rol_abs = Instruction{
    .opcode = 0x2E,
    .mnemonic = "ROL",
    .addr_mode = .absolute,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const rol_absx = Instruction{
    .opcode = 0x3E,
    .mnemonic = "ROL",
    .addr_mode = .absolute_x,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const lsr_a = Instruction{
    .opcode = 0x4A,
    .mnemonic = "LSR",
    .addr_mode = .implied,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const lsr_zp = Instruction{
    .opcode = 0x46,
    .mnemonic = "LSR",
    .addr_mode = .zero_page,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const lsr_zpx = Instruction{
    .opcode = 0x56,
    .mnemonic = "LSR",
    .addr_mode = .zero_page_x,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const lsr_abs = Instruction{
    .opcode = 0x4E,
    .mnemonic = "LSR",
    .addr_mode = .absolute,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const lsr_absx = Instruction{
    .opcode = 0x5E,
    .mnemonic = "LSR",
    .addr_mode = .absolute_x,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const ror_a = Instruction{
    .opcode = 0x6A,
    .mnemonic = "ROR",
    .addr_mode = .implied,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const ror_zp = Instruction{
    .opcode = 0x66,
    .mnemonic = "ROR",
    .addr_mode = .zero_page,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const ror_zpx = Instruction{
    .opcode = 0x76,
    .mnemonic = "ROR",
    .addr_mode = .zero_page_x,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const ror_abs = Instruction{
    .opcode = 0x6E,
    .mnemonic = "ROR",
    .addr_mode = .absolute,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const ror_absx = Instruction{
    .opcode = 0x7E,
    .mnemonic = "ROR",
    .addr_mode = .absolute_x,
    .group = .shift,
    .operand1 = Operand{
        .id = OperandId.memory | OperandId.x,
        .type = .memory,
        .size = .word,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};

// stack instructions
pub const pha = Instruction{
    .opcode = 0x48,
    .mnemonic = "PHA",
    .addr_mode = .implied,
    .group = .stack,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.sp | OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const pla = Instruction{
    .opcode = 0x68,
    .mnemonic = "PLA",
    .addr_mode = .implied,
    .group = .stack,
    .operand1 = Operand{
        .id = OperandId.sp | OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const php = Instruction{
    .opcode = 0x08,
    .mnemonic = "PHP",
    .addr_mode = .implied,
    .group = .stack,
    .operand1 = Operand{
        .id = OperandId.sp | OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.write,
    },
    .operand2 = null,
};
pub const plp = Instruction{
    .opcode = 0x28,
    .mnemonic = "PLP",
    .addr_mode = .implied,
    .group = .stack,
    .operand1 = Operand{
        .id = OperandId.sp | OperandId.memory,
        .type = .memory,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = null,
};

// transfer instructions
pub const tax = Instruction{
    .opcode = 0xAA,
    .mnemonic = "TAX",
    .addr_mode = .implied,
    .group = .transfer,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const tay = Instruction{
    .opcode = 0xA8,
    .mnemonic = "TAY",
    .addr_mode = .implied,
    .group = .transfer,
    .operand1 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const txa = Instruction{
    .opcode = 0x8A,
    .mnemonic = "TXA",
    .addr_mode = .implied,
    .group = .transfer,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const tya = Instruction{
    .opcode = 0x98,
    .mnemonic = "TYA",
    .addr_mode = .implied,
    .group = .transfer,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.a,
        .type = .register,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const tsx = Instruction{
    .opcode = 0xBA,
    .mnemonic = "TSX",
    .addr_mode = .implied,
    .group = .transfer,
    .operand1 = Operand{
        .id = OperandId.sp,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const txs = Instruction{
    .opcode = 0x9A,
    .mnemonic = "TXS",
    .addr_mode = .implied,
    .group = .transfer,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read,
    },
    .operand2 = Operand{
        .id = OperandId.sp,
        .type = .register,
        .size = .byte,
        .access = AccessType.write,
    },
};
pub const dex = Instruction{
    .opcode = 0xCA,
    .mnemonic = "DEX",
    .addr_mode = .implied,
    .group = .transfer,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const dey = Instruction{
    .opcode = 0x88,
    .mnemonic = "DEY",
    .addr_mode = .implied,
    .group = .transfer,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const inx = Instruction{
    .opcode = 0xE8,
    .mnemonic = "INX",
    .addr_mode = .implied,
    .group = .transfer,
    .operand1 = Operand{
        .id = OperandId.x,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};
pub const iny = Instruction{
    .opcode = 0xC8,
    .mnemonic = "INY",
    .addr_mode = .implied,
    .group = .transfer,
    .operand1 = Operand{
        .id = OperandId.y,
        .type = .register,
        .size = .byte,
        .access = AccessType.read_write,
    },
    .operand2 = null,
};

// undocumented instructions: operand1 is the register, operand2 the memory or the constant
fn undocumented(
    opcode: u8,
    mnemonic: []const u8,
    addr_mode: AddrMode,
    group: Group,
    reg: u8,
    access: u2,
) Instruction {
    const implied = Operand{
        .id = OperandId.none,
        .type = .none,
        .size = .none,
        .access = AccessType.none,
    };
    const index: u8 = switch (addr_mode) {
        .zero_page_x, .absolute_x, .indexed_indirect_x => OperandId.x,
        .zero_page_y, .absolute_y, .indirect_indexed_y => OperandId.y,
        else => OperandId.none,
    };
    return .{
        .opcode = opcode,
        .mnemonic = mnemonic,
        .addr_mode = addr_mode,
        .group = group,
        .operand1 = if (reg == OperandId.none) implied else .{
            .id = reg,
            .type = .register,
            .size = .byte,
            // a store reads the register, everything else changes it
            .access = if (access == AccessType.write) AccessType.read else AccessType.read_write,
        },
        .operand2 = switch (addr_mode) {
            .implied => null,
            .immediate => .{
                .id = OperandId.constant,
                .type = .immediate,
                .size = .byte,
                .access = AccessType.read,
            },
            else => .{
                .id = OperandId.memory | index,
                .type = .memory,
                .size = switch (addr_mode) {
                    .absolute, .absolute_x, .absolute_y => .word,
                    else => .byte,
                },
                .access = access,
            },
        },
    };
}

// ASL memory, then ORA it
pub const slo_zp = undocumented(0x07, "SLO", .zero_page, .shift, OperandId.a, AccessType.read_write);
pub const slo_zpx = undocumented(0x17, "SLO", .zero_page_x, .shift, OperandId.a, AccessType.read_write);
pub const slo_abs = undocumented(0x0F, "SLO", .absolute, .shift, OperandId.a, AccessType.read_write);
pub const slo_absx = undocumented(0x1F, "SLO", .absolute_x, .shift, OperandId.a, AccessType.read_write);
pub const slo_absy = undocumented(0x1B, "SLO", .absolute_y, .shift, OperandId.a, AccessType.read_write);
pub const slo_indx = undocumented(0x03, "SLO", .indexed_indirect_x, .shift, OperandId.a, AccessType.read_write);
pub const slo_indy = undocumented(0x13, "SLO", .indirect_indexed_y, .shift, OperandId.a, AccessType.read_write);

// ROL memory, then AND it
pub const rla_zp = undocumented(0x27, "RLA", .zero_page, .shift, OperandId.a, AccessType.read_write);
pub const rla_zpx = undocumented(0x37, "RLA", .zero_page_x, .shift, OperandId.a, AccessType.read_write);
pub const rla_abs = undocumented(0x2F, "RLA", .absolute, .shift, OperandId.a, AccessType.read_write);
pub const rla_absx = undocumented(0x3F, "RLA", .absolute_x, .shift, OperandId.a, AccessType.read_write);
pub const rla_absy = undocumented(0x3B, "RLA", .absolute_y, .shift, OperandId.a, AccessType.read_write);
pub const rla_indx = undocumented(0x23, "RLA", .indexed_indirect_x, .shift, OperandId.a, AccessType.read_write);
pub const rla_indy = undocumented(0x33, "RLA", .indirect_indexed_y, .shift, OperandId.a, AccessType.read_write);

// LSR memory, then EOR it
pub const sre_zp = undocumented(0x47, "SRE", .zero_page, .shift, OperandId.a, AccessType.read_write);
pub const sre_zpx = undocumented(0x57, "SRE", .zero_page_x, .shift, OperandId.a, AccessType.read_write);
pub const sre_abs = undocumented(0x4F, "SRE", .absolute, .shift, OperandId.a, AccessType.read_write);
pub const sre_absx = undocumented(0x5F, "SRE", .absolute_x, .shift, OperandId.a, AccessType.read_write);
pub const sre_absy = undocumented(0x5B, "SRE", .absolute_y, .shift, OperandId.a, AccessType.read_write);
pub const sre_indx = undocumented(0x43, "SRE", .indexed_indirect_x, .shift, OperandId.a, AccessType.read_write);
pub const sre_indy = undocumented(0x53, "SRE", .indirect_indexed_y, .shift, OperandId.a, AccessType.read_write);

// ROR memory, then ADC it
pub const rra_zp = undocumented(0x67, "RRA", .zero_page, .shift, OperandId.a, AccessType.read_write);
pub const rra_zpx = undocumented(0x77, "RRA", .zero_page_x, .shift, OperandId.a, AccessType.read_write);
pub const rra_abs = undocumented(0x6F, "RRA", .absolute, .shift, OperandId.a, AccessType.read_write);
pub const rra_absx = undocumented(0x7F, "RRA", .absolute_x, .shift, OperandId.a, AccessType.read_write);
pub const rra_absy = undocumented(0x7B, "RRA", .absolute_y, .shift, OperandId.a, AccessType.read_write);
pub const rra_indx = undocumented(0x63, "RRA", .indexed_indirect_x, .shift, OperandId.a, AccessType.read_write);
pub const rra_indy = undocumented(0x73, "RRA", .indirect_indexed_y, .shift, OperandId.a, AccessType.read_write);

// DEC memory, then CMP it
pub const dcp_zp = undocumented(0xC7, "DCP", .zero_page, .compare, OperandId.a, AccessType.read_write);
pub const dcp_zpx = undocumented(0xD7, "DCP", .zero_page_x, .compare, OperandId.a, AccessType.read_write);
pub const dcp_abs = undocumented(0xCF, "DCP", .absolute, .compare, OperandId.a, AccessType.read_write);
pub const dcp_absx = undocumented(0xDF, "DCP", .absolute_x, .compare, OperandId.a, AccessType.read_write);
pub const dcp_absy = undocumented(0xDB, "DCP", .absolute_y, .compare, OperandId.a, AccessType.read_write);
pub const dcp_indx = undocumented(0xC3, "DCP", .indexed_indirect_x, .compare, OperandId.a, AccessType.read_write);
pub const dcp_indy = undocumented(0xD3, "DCP", .indirect_indexed_y, .compare, OperandId.a, AccessType.read_write);

// INC memory, then SBC it
pub const isc_zp = undocumented(0xE7, "ISC", .zero_page, .math, OperandId.a, AccessType.read_write);
pub const isc_zpx = undocumented(0xF7, "ISC", .zero_page_x, .math, OperandId.a, AccessType.read_write);
pub const isc_abs = undocumented(0xEF, "ISC", .absolute, .math, OperandId.a, AccessType.read_write);
pub const isc_absx = undocumented(0xFF, "ISC", .absolute_x, .math, OperandId.a, AccessType.read_write);
pub const isc_absy = undocumented(0xFB, "ISC", .absolute_y, .math, OperandId.a, AccessType.read_write);
pub const isc_indx = undocumented(0xE3, "ISC", .indexed_indirect_x, .math, OperandId.a, AccessType.read_write);
pub const isc_indy = undocumented(0xF3, "ISC", .indirect_indexed_y, .math, OperandId.a, AccessType.read_write);

// store A AND X
pub const sax_zp = undocumented(0x87, "SAX", .zero_page, .load_store, OperandId.a | OperandId.x, AccessType.write);
pub const sax_zpy = undocumented(0x97, "SAX", .zero_page_y, .load_store, OperandId.a | OperandId.x, AccessType.write);
pub const sax_abs = undocumented(0x8F, "SAX", .absolute, .load_store, OperandId.a | OperandId.x, AccessType.write);
pub const sax_indx = undocumented(0x83, "SAX", .indexed_indirect_x, .load_store, OperandId.a | OperandId.x, AccessType.write);

// LDA and LDX
pub const lax_zp = undocumented(0xA7, "LAX", .zero_page, .load_store, OperandId.a | OperandId.x, AccessType.read);
pub const lax_zpy = undocumented(0xB7, "LAX", .zero_page_y, .load_store, OperandId.a | OperandId.x, AccessType.read);
pub const lax_abs = undocumented(0xAF, "LAX", .absolute, .load_store, OperandId.a | OperandId.x, AccessType.read);
pub const lax_absy = undocumented(0xBF, "LAX", .absolute_y, .load_store, OperandId.a | OperandId.x, AccessType.read);
pub const lax_indx = undocumented(0xA3, "LAX", .indexed_indirect_x, .load_store, OperandId.a | OperandId.x, AccessType.read);
pub const lax_indy = undocumented(0xB3, "LAX", .indirect_indexed_y, .load_store, OperandId.a | OperandId.x, AccessType.read);

// AND #, then bit 7 to the carry
pub const anc_imm = undocumented(0x0B, "ANC", .immediate, .logic, OperandId.a, AccessType.read);
pub const anc_imm_2b = undocumented(0x2B, "ANC", .immediate, .logic, OperandId.a, AccessType.read);

// AND #, then LSR A / ROR A
pub const alr_imm = undocumented(0x4B, "ALR", .immediate, .logic, OperandId.a, AccessType.read);
pub const arr_imm = undocumented(0x6B, "ARR", .immediate, .logic, OperandId.a, AccessType.read);

// X = (A AND X) - #, without the carry
pub const sbx_imm = undocumented(0xCB, "SBX", .immediate, .math, OperandId.a | OperandId.x, AccessType.read);

// the same as $E9
pub const sbc_imm_eb = undocumented(0xEB, "SBC", .immediate, .math, OperandId.a, AccessType.read);

// unstable: the result depends on the chip and its temperature (ANE, LXA), or on the VIC (the stores)
pub const ane_imm = undocumented(0x8B, "ANE", .immediate, .logic, OperandId.a | OperandId.x, AccessType.read);
pub const lxa_imm = undocumented(0xAB, "LXA", .immediate, .load_store, OperandId.a | OperandId.x, AccessType.read);
pub const sha_absy = undocumented(0x9F, "SHA", .absolute_y, .load_store, OperandId.a | OperandId.x, AccessType.write);
pub const sha_indy = undocumented(0x93, "SHA", .indirect_indexed_y, .load_store, OperandId.a | OperandId.x, AccessType.write);
pub const shx_absy = undocumented(0x9E, "SHX", .absolute_y, .load_store, OperandId.x, AccessType.write);
pub const shy_absx = undocumented(0x9C, "SHY", .absolute_x, .load_store, OperandId.y, AccessType.write);
pub const tas_absy = undocumented(0x9B, "TAS", .absolute_y, .load_store, OperandId.a | OperandId.x | OperandId.sp, AccessType.write);
pub const las_absy = undocumented(0xBB, "LAS", .absolute_y, .load_store, OperandId.a | OperandId.x | OperandId.sp, AccessType.read);

// no operation; those with an address read it
pub const nop_1a = undocumented(0x1A, "NOP", .implied, .control, OperandId.none, AccessType.none);
pub const nop_3a = undocumented(0x3A, "NOP", .implied, .control, OperandId.none, AccessType.none);
pub const nop_5a = undocumented(0x5A, "NOP", .implied, .control, OperandId.none, AccessType.none);
pub const nop_7a = undocumented(0x7A, "NOP", .implied, .control, OperandId.none, AccessType.none);
pub const nop_da = undocumented(0xDA, "NOP", .implied, .control, OperandId.none, AccessType.none);
pub const nop_fa = undocumented(0xFA, "NOP", .implied, .control, OperandId.none, AccessType.none);
pub const nop_imm_80 = undocumented(0x80, "NOP", .immediate, .control, OperandId.none, AccessType.read);
pub const nop_imm_82 = undocumented(0x82, "NOP", .immediate, .control, OperandId.none, AccessType.read);
pub const nop_imm_89 = undocumented(0x89, "NOP", .immediate, .control, OperandId.none, AccessType.read);
pub const nop_imm_c2 = undocumented(0xC2, "NOP", .immediate, .control, OperandId.none, AccessType.read);
pub const nop_imm_e2 = undocumented(0xE2, "NOP", .immediate, .control, OperandId.none, AccessType.read);
pub const nop_zp_04 = undocumented(0x04, "NOP", .zero_page, .control, OperandId.none, AccessType.read);
pub const nop_zp_44 = undocumented(0x44, "NOP", .zero_page, .control, OperandId.none, AccessType.read);
pub const nop_zp_64 = undocumented(0x64, "NOP", .zero_page, .control, OperandId.none, AccessType.read);
pub const nop_zpx_14 = undocumented(0x14, "NOP", .zero_page_x, .control, OperandId.none, AccessType.read);
pub const nop_zpx_34 = undocumented(0x34, "NOP", .zero_page_x, .control, OperandId.none, AccessType.read);
pub const nop_zpx_54 = undocumented(0x54, "NOP", .zero_page_x, .control, OperandId.none, AccessType.read);
pub const nop_zpx_74 = undocumented(0x74, "NOP", .zero_page_x, .control, OperandId.none, AccessType.read);
pub const nop_zpx_d4 = undocumented(0xD4, "NOP", .zero_page_x, .control, OperandId.none, AccessType.read);
pub const nop_zpx_f4 = undocumented(0xF4, "NOP", .zero_page_x, .control, OperandId.none, AccessType.read);
pub const nop_abs_0c = undocumented(0x0C, "NOP", .absolute, .control, OperandId.none, AccessType.read);
pub const nop_absx_1c = undocumented(0x1C, "NOP", .absolute_x, .control, OperandId.none, AccessType.read);
pub const nop_absx_3c = undocumented(0x3C, "NOP", .absolute_x, .control, OperandId.none, AccessType.read);
pub const nop_absx_5c = undocumented(0x5C, "NOP", .absolute_x, .control, OperandId.none, AccessType.read);
pub const nop_absx_7c = undocumented(0x7C, "NOP", .absolute_x, .control, OperandId.none, AccessType.read);
pub const nop_absx_dc = undocumented(0xDC, "NOP", .absolute_x, .control, OperandId.none, AccessType.read);
pub const nop_absx_fc = undocumented(0xFC, "NOP", .absolute_x, .control, OperandId.none, AccessType.read);

// stops the CPU until a reset
pub const jam_02 = undocumented(0x02, "JAM", .implied, .control, OperandId.none, AccessType.none);
pub const jam_12 = undocumented(0x12, "JAM", .implied, .control, OperandId.none, AccessType.none);
pub const jam_22 = undocumented(0x22, "JAM", .implied, .control, OperandId.none, AccessType.none);
pub const jam_32 = undocumented(0x32, "JAM", .implied, .control, OperandId.none, AccessType.none);
pub const jam_42 = undocumented(0x42, "JAM", .implied, .control, OperandId.none, AccessType.none);
pub const jam_52 = undocumented(0x52, "JAM", .implied, .control, OperandId.none, AccessType.none);
pub const jam_62 = undocumented(0x62, "JAM", .implied, .control, OperandId.none, AccessType.none);
pub const jam_72 = undocumented(0x72, "JAM", .implied, .control, OperandId.none, AccessType.none);
pub const jam_92 = undocumented(0x92, "JAM", .implied, .control, OperandId.none, AccessType.none);
pub const jam_b2 = undocumented(0xB2, "JAM", .implied, .control, OperandId.none, AccessType.none);
pub const jam_d2 = undocumented(0xD2, "JAM", .implied, .control, OperandId.none, AccessType.none);
pub const jam_f2 = undocumented(0xF2, "JAM", .implied, .control, OperandId.none, AccessType.none);

/// All 105 of them.
pub const undocumented_instructions = [_]Instruction{
    slo_zp,      slo_zpx,     slo_abs,     slo_absx,   slo_absy,   slo_indx,   slo_indy,    rla_zp,      rla_zpx,
    rla_abs,     rla_absx,    rla_absy,    rla_indx,   rla_indy,   sre_zp,     sre_zpx,     sre_abs,     sre_absx,
    sre_absy,    sre_indx,    sre_indy,    rra_zp,     rra_zpx,    rra_abs,    rra_absx,    rra_absy,    rra_indx,
    rra_indy,    dcp_zp,      dcp_zpx,     dcp_abs,    dcp_absx,   dcp_absy,   dcp_indx,    dcp_indy,    isc_zp,
    isc_zpx,     isc_abs,     isc_absx,    isc_absy,   isc_indx,   isc_indy,   sax_zp,      sax_zpy,     sax_abs,
    sax_indx,    lax_zp,      lax_zpy,     lax_abs,    lax_absy,   lax_indx,   lax_indy,    anc_imm,     anc_imm_2b,
    alr_imm,     arr_imm,     sbx_imm,     sbc_imm_eb, ane_imm,    lxa_imm,    sha_absy,    sha_indy,    shx_absy,
    shy_absx,    tas_absy,    las_absy,    nop_1a,     nop_3a,     nop_5a,     nop_7a,      nop_da,      nop_fa,
    nop_imm_80,  nop_imm_82,  nop_imm_89,  nop_imm_c2, nop_imm_e2, nop_zp_04,  nop_zp_44,   nop_zp_64,   nop_zpx_14,
    nop_zpx_34,  nop_zpx_54,  nop_zpx_74,  nop_zpx_d4, nop_zpx_f4, nop_abs_0c, nop_absx_1c, nop_absx_3c, nop_absx_5c,
    nop_absx_7c, nop_absx_dc, nop_absx_fc, jam_02,     jam_12,     jam_22,     jam_32,      jam_42,      jam_52,
    jam_62,      jam_72,      jam_92,      jam_b2,     jam_d2,     jam_f2,
};
