# Comparing zig64 with VICE

These scripts run the same programs in [VICE](https://vice-emu.sourceforge.io) and in zig64, and compare every write to the SID: register, value and cycle. The first difference leads to the bug. They have found, among others, wrong flags after `ADC`, interrupts that came a cycle too early, and a raster interrupt that got lost in line 0.

They are not part of `zig build test`: use them after changes to the CPU, the CIAs, the VIC timing or the interrupts.

You need Python 3, Zig, and VICE 3.9 with its ROMs (the KERNAL is taken from there, it is not in this repository). If VICE is not in the `PATH` or in `/Applications`, set `VICE_BIN` to the folder with `x64sc` and `vsid`.

## The scripts

```sh
./programs.py                                   # random programs: CIA, interrupts, bad lines, sprites, PAL and NTSC
./programs.py raster --sprites all --acknowledge --count 20 --seed 7
./tunes.py FILE.sid ...                         # real tunes against x64sc, cycle by cycle
./tunes.py --vsid FILE.sid ...                  # real tunes against vsid, register by register
./opcodes.py                                    # single instructions: registers, flags, memory, cycles
./opcodes.py --cases                            # also writes the cases for the unit tests (src/test/vice-cases.zig)
```

VICE's recordings are kept in `cache/`, so only the first run of a program is slow. After a change to zig64, the same command takes seconds. Use another `--seed` for new programs. Half of the CPU cores are used, `JOBS=1` is gentler.

`play.zig` is the zig64 side. It writes in the format of VICE's sound device `dump`, and can show what the CPU does:

```sh
./programs.py cia1 --count 1                    # any script builds cache/play
cache/play FILE.sid 100000                      # <cycles since the last write> <register> <value>
cache/play FILE.sid 0 --trace 5000:5200         # the instructions in these cycles, with the position of the beam
```

## x64sc or vsid?

**x64sc is the judge.** It is VICE's cycle-exact emulator, and zig64 agrees with it in all programs and tunes tested so far. vsid is much easier to use, it plays `.sid` files directly, but it is built on VICE's older, simpler C64:

- At the start of a bad line, vsid is up to 2 cycles off when it meets an instruction that writes twice (`INC`, `ASL`, ...), a `JSR` or an interrupt. Usually this does not matter. But in tunes that play samples from a free-running loop, or restart their timer in every NMI, it adds up. Writes from an IRQ and an NMI can also swap places.
- vsid is exact as long as the screen is off. That is why the programs for CIA and interrupts run there.

So if a tune differs from vsid, try it with x64sc before you look for a bug.

## Traps

- **The same beam.** x64sc has to boot first, so a program meets the beam somewhere. `lock_to_beam()` in `common.py` waits until it is in the same cycle of the same line in both emulators.
- **The same RAM.** Some tunes use memory they have never written. x64sc and vsid fill the RAM with different patterns, and x64sc has booted: there are leftovers in the zero page, on the stack and up to `$07FF`. `tunes.py` takes care of it.
- **The starter in the way.** `tunes.py` puts a program into free memory to start the tune. If the tune copies something there later, it crashes in both. `tunes.py` tries the next place then, or the one you want with `--starter 9000`.
- **Another start, another end.** The starter begins at another position of the beam than a SID player. In rare cases the tune itself does not survive that: Poing by Lead goes silent after 4 seconds, because an NMI interrupts its own NMI routine at the wrong moment. x64sc and zig64 agree on that, too. `tunes.py` tells you when a tune goes silent.
- **The same CIA.** x64sc has the new 8521 by default, which is one cycle faster with interrupts. vsid and zig64 have the old 6526.
- **Few writes match easily.** A tune that waits for `$D41B` forever is "identical" in the few writes before. Always look at the number of writes. `play` answers with a simple voice 3 (no noise), all other SID registers read as 0.
- **What is known to differ:** if timer B counts timer A, and a program stops it in the very cycle an underflow is on its way and then starts it again, VICE still counts this underflow. zig64 does not. Random CIA programs hit this about once in 40.

## How VICE starts a tune

`c64.powerOn()` does the same as vsid, with these measured values:

- CIA 1 timer A starts 66 cycles before the first instruction, one less if init is at `$A000` or above.
- The first instruction runs in line 8, cycle 4 (PAL), or line 7, cycle 51 (NTSC).
- The raster compare value is 0, not `$137` as in HVSC's `SID_file_format.txt`, and the volume is 15.
- When init returns, it takes 9 cycles until interrupts are on, then the CPU runs a `JMP` to itself.
- RAM is 0 up to `$07FF`, then 128 bytes of `$FF` and 128 bytes of 0 in turn.
