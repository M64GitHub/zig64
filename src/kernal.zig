//! A stand-in for the KERNAL ROM, for programs that only need its interrupt handling: the vectors, the way through $0314,
//! $0316 and $0318, and the exits. The timing is the one of the original. Everything else is RTS, so that a call to any
//! other routine returns.

/// Not the original's $EA31: this one acknowledges the raster interrupt, too. Some tunes switch it on without a handler.
pub const irq_default = 0xEC00;
pub const brk_default = 0xFE66;
pub const nmi_default = 0xFE47;

pub const rom: [0x2000]u8 = blk: {
    var r: [0x2000]u8 = @splat(0x60);
    // the end of the interrupt routine: count the jiffy clock, then wait as long as the original looks after the cursor
    // and the keyboard (164 cycles in total). Programs also jump to $EA34, $EA61 and $EA7B.
    put(&r, 0xEA31, &(.{ 0x20, 0x9B, 0xF6 } ++ // JSR $F69B
        .{ 0xA2, 0x1C } ++ //             $EA34: LDX #28
        .{ 0xCA, 0xD0, 0xFD } ++ //        loop: DEX, BNE loop
        .{ 0x4C, 0x7E, 0xEA })); //              JMP $EA7E
    @memset(r[0xEA3C - 0xE000 .. 0xEA7E - 0xE000], 0xEA); // NOP
    const jiffy_clock = .{
        0xE6, 0xA2, 0xD0, 0x06, // INC $A2, BNE end
        0xE6, 0xA1, 0xD0, 0x02, // INC $A1, BNE end
        0xE6, 0xA0, //             INC $A0
        0x60, //              end: RTS
    };
    put(&r, 0xF69B, &jiffy_clock);
    put(&r, 0xFFEA, &.{ 0x4C, 0x9B, 0xF6 }); // UDTIM
    put(&r, 0xEA7E, &.{ 0xAD, 0x0D, 0xDC }); // LDA $DC0D: acknowledge
    const restore = .{ 0x68, 0xA8, 0x68, 0xAA, 0x68, 0x40 }; // PLA, TAY, PLA, TAX, PLA, RTI
    put(&r, 0xEA81, &restore);
    put(&r, 0xFEBC, &restore);
    // as long as the default handler of VICE's player
    put(&r, irq_default, &(.{
        0xEE, 0xA2, 0x00, 0xD0, 0x06, // INC $00A2, BNE end
        0xE6, 0xA1, 0xD0, 0x02, //      INC $A1, BNE end
        0xE6, 0xA0, //                  INC $A0
        0x0E, 0x19, 0xD0, //       end: ASL $D019
        0xAD, 0x0D, 0xDC, //            LDA $DC0D
    } ++ restore));
    put(&r, brk_default, &restore);
    put(&r, nmi_default, &.{ 0x2C, 0x0D, 0xDD, 0x40 }); // BIT $DD0D, RTI
    put(&r, 0xFE43, &.{ 0x78, 0x6C, 0x18, 0x03 }); // NMI: SEI, JMP ($0318)
    put(&r, 0xFF48, &.{
        0x48, 0x8A, 0x48, 0x98, 0x48, // IRQ and BRK: PHA, TXA, PHA, TYA, PHA
        0xBA, 0xBD, 0x04, 0x01, //      TSX, LDA $0104,X: the status register before the interrupt
        0x29, 0x10, 0xF0, 0x03, //      AND #$10, BEQ irq
        0x6C, 0x16, 0x03, //            JMP ($0316)
        0x6C, 0x14, 0x03, //       irq: JMP ($0314)
    });
    // a millisecond: 931 cycles as in the original, X and Y survive
    put(&r, 0xEEB3, &.{
        0xA9, 0xB8, 0x38, 0xEA, // LDA #184, SEC, NOP
        0xE9, 0x01, 0xD0, 0xFC, // SBC #1, BNE to the SBC
        0x60, //                   RTS
    });
    put(&r, 0xFFE1, &.{ 0xA9, 0x01, 0x60 }); // STOP: the key is not pressed
    put(&r, 0xFFE4, &.{ 0xA9, 0x00, 0x60 }); // GETIN: no key
    put(&r, 0xFFFA, &.{ 0x43, 0xFE, 0xE2, 0xFC, 0x48, 0xFF });
    break :blk r;
};

fn put(r: *[0x2000]u8, address: u16, bytes: []const u8) void {
    @memcpy(r[address - 0xE000 ..][0..bytes.len], bytes);
}
