#!/usr/bin/env python3
"""Runs random programs in VICE and zig64, and compares every SID write: register, value and cycle.

    programs.py                        the whole round
    programs.py badlines               one kind, see KINDS below
    programs.py raster --sprites all --acknowledge --ntsc --count 20 --seed 7

A program that differs is kept in cache/, together with the command that shows the instructions around the difference.
"""
import argparse
import random

from common import *

LENGTH = 12_000         # compare this many writes of a program

# the programs use $3000-$33FF, $FA-$FE, and the RTS at $0FF0
CLEAR = [0xA2, 0x00, 0x8A] + sum(([0x9D, 0x00, page] for page in (0x30, 0x31, 0x32, 0x33)), []) + [0xE8, 0xD0, 0xF1, 0xA8]
POINTERS = [0xA9, 0x00, 0x85, 0xFD, 0x85, 0xFB, 0xA9, 0x32, 0x85, 0xFE, 0x85, 0xFC] + put(0x0FF0, 0x60)
SCREEN_OFF = [0x78] + put(0xD011, 0x0B) + [0xA2, 0x00, 0xCA, 0xD0, 0xFD] * 20       # and wait for more than a frame

SAVE = [0x48, 0x8A, 0x48, 0x98, 0x48]
RESTORE = [0x68, 0xA8, 0x68, 0xAA, 0x68, 0x40]

INSTRUCTIONS = [
    [0xEA], [0xE8], [0x0A], [0x48, 0x68],                               # NOP, INX, ASL A, PHA PLA
    [0xEE, 0x00, 0x30], [0xFE, 0x80, 0x30], [0xE6, 0xFA],               # INC in all lengths
    [0x85, 0xFA], [0x99, 0x00, 0x31], [0x91, 0xFD], [0xB1, 0xFB],       # STA, LDA
    [0x1F, 0x00, 0x31],                                                 # SLO
    [0x20, 0xF0, 0x0F], 'jmp',
    [0xD0, 0x00], [0xF0, 0x00], [0xB0, 0x00], [0x90, 0x00],             # branches to the next instruction
    'sid',
]
INTERRUPT_FLAG = [[0x78], [0x58], [0x58], [0x08, 0x28], [0x78, 0x58], [0x58, 0x78], [0x08, 0x78, 0x28]]
ACKNOWLEDGE_CIA = [[0x58, 0xAD, 0x0D, 0xDC], [0xAD, 0x0D, 0xDC], [0x58, 0xEA, 0xAD, 0x0D, 0xDC]]
ACKNOWLEDGE_VIC = [[0x58, 0x0E, 0x19, 0xD0], [0x58, 0xEE, 0x19, 0xD0], [0x4E, 0x19, 0xD0], [0x58] + put(0xD019, 0xFF),
                   [0x58, 0x8D, 0x19, 0xD0]]


def sprite_change(r, what='all'):
    what = {'on': 0.1, 'height': 0.4, 'y': 0.9}.get(what) or r.random()
    if what < 0.35: return put(0xD015, r.choice([0, 0xFF, r.randrange(256), 1 << r.randrange(8)]))
    if what < 0.5: return put(0xD017, r.randrange(256))
    return put(0xD001 + 2 * r.randrange(8), r.choice([r.randrange(256), r.randrange(40, 250), 100, 100 + r.randrange(8)]))


def body(p, r, count, extra=(), sprites=None):
    """An endless loop of random instructions."""
    top = p.here
    choices = INSTRUCTIONS + list(extra) + (['sprite'] * 2 if sprites else [])
    for _ in range(count):
        instruction = r.choice(choices)
        if instruction == 'jmp': instruction = jmp(p.here + 3)
        elif instruction == 'sid': instruction = sta(0xD400 + r.randrange(3))
        elif instruction == 'sprite': instruction = sprite_change(r, sprites)
        p.add(instruction)
    return p.add(jmp(top))


def start_timer(cia, latch): return put(cia + 4, lo(latch)) + put(cia + 5, hi(latch)) + put(cia + 13, 0x81) + put(cia + 14, 0x11)
def vector(address, handler): return put(address, lo(handler)) + put(address + 1, hi(handler))


# ---- against vsid: the screen is off

def cia_program(r, cia):
    """Writes and reads the registers of a CIA at random, mostly with very short timer periods."""
    p = Program().add(SCREEN_OFF, put(cia + 13, 0x7F), [0xAD, 0x0D, hi(cia)], put(cia + 14, 0), put(cia + 15, 0))
    pauses = [[0xEA], [0x24, 0xFB], [0xEA, 0xEA], [0x2C, 0x00, 0x02], [0xE8], [0xB5, 0xFB]]
    masks = [0x81, 0x82, 0x83, 0x7F, 0x01, 0x02] if cia == 0xDC00 else [0x7F, 0x01, 0x02]     # CIA 2 would make NMIs
    for _ in range(300):
        what = r.random()
        if what < 0.55: p.add([0xAD, r.choice([4, 4, 5, 6, 6, 7, 13, 13, 14, 15]), hi(cia)], sta(0xD400 + r.randrange(7)))
        elif what < 0.67: p.add(put(cia + r.choice([4, 6]), r.choice([0, 1, 2, 3, 4, 5, 7, 10, 15, 20, 33, 60])))
        elif what < 0.75: p.add(put(cia + r.choice([5, 7]), 0))
        elif what < 0.85: p.add(put(cia + 14, r.choice([0x00, 0x01, 0x01, 0x09, 0x11, 0x11, 0x19, 0x19, 0x10, 0x08])))
        elif what < 0.95: p.add(put(cia + 15, r.choice([0x00, 0x01, 0x01, 0x09, 0x11, 0x19, 0x41, 0x41, 0x51, 0x59, 0x49, 0x10])))
        else: p.add(put(cia + 13, r.choice(masks)))
        p.add(*(r.choice(pauses) for _ in range(r.randrange(4))))
    return p.stay()


def interrupt_program(r, irq, nmi):
    """Timer interrupts, through the KERNAL or without it, in a program that also plays with the I flag."""
    p = Program().add(SCREEN_OFF, CLEAR, POINTERS, put(0xDC0D, 0x7F), put(0xDD0D, 0x7F), [0xAD, 0x0D, 0xDC, 0xAD, 0x0D, 0xDD])
    no_kernal = r.random() < 0.4
    wait = lambda: r.choice([[], delay(r.randrange(2, 30))])
    leave_irq = RESTORE if no_kernal else jmp(r.choice([0xEA31, 0xEA7E, 0xEA81]))
    leave_nmi = RESTORE if no_kernal or r.random() < 0.5 else jmp(0xFEBC)
    p.write(0x0C00, (SAVE if no_kernal else []) + sta(0xD403) + wait() + [0xAD, 0x0D, 0xDC] + sta(0xD405) + leave_irq)
    p.write(0x0D00, SAVE + sta(0xD404) + wait() + [0xAD, 0x0D, 0xDD] + sta(0xD405) + leave_nmi)
    if no_kernal: p.add([0xA9, 0x35, 0x85, 0x01])
    p.add(vector(0xFFFE if no_kernal else 0x0314, 0x0C00), vector(0xFFFA if no_kernal else 0x0318, 0x0D00))
    if irq: p.add(start_timer(0xDC00, r.randrange(0x0100, 0x0300)))
    if nmi: p.add(start_timer(0xDD00, r.randrange(0x0100, 0x0300)))
    return body(p.add([0x58]), r, 400, INTERRUPT_FLAG)


# ---- against x64sc: the screen is on

def screen_program(r, source=None, sprites=None, acknowledge=False, ntsc=False):
    """Bad lines, and with a `source`, interrupts in them."""
    p, step = Program(), r.choice([0, 8, 40, 63])
    if source == 'raster':
        next_line = [0xAD, 0x12, 0xD0, 0x18, 0x69, step] + sta(0xD012) if step else []
        ack = r.choice([[0x0E, 0x19, 0xD0], [0xEE, 0x19, 0xD0], put(0xD019, 0xFF)])
        p.write(0x0C00, sta(0xD403) + [0xAD, 0x12, 0xD0] + sta(0xD405) + ack + next_line + jmp(0xEA81))
    elif source == 'timer':
        p.write(0x0C00, sta(0xD403) + [0xAD, 0x0D, 0xDC] + sta(0xD405) + jmp(r.choice([0xEA7E, 0xEA81])))
    lock_to_beam(p, 0x0F00, ntsc, r.choice([0, 1, 5, 6, 7]))
    p.add(CLEAR, POINTERS)
    if sprites: p.add(*(sprite_change(r) for _ in range(14)))
    p.add([0xA2, 0x00, 0xA0, 0x00], lda(MARK[1]), [0x18], sta(0xD418))
    extra = []
    if source:
        p.add(vector(0x0314, 0x0C00))
        if source == 'raster': p.add(put(0xD012, r.randrange(48, 250)), put(0xD019, 1), put(0xD01A, 1))
        else: p.add(put(0xDC0E, 0), [0xAD, 0x0D, 0xDC], start_timer(0xDC00, r.randrange(0x0100, 0x0300)))
        p.add(lda(0x55), [0xA2, 0x00, 0xA0, 0x00, 0x58])
        extra = list(INTERRUPT_FLAG)
        if acknowledge: extra += (ACKNOWLEDGE_VIC if source == 'raster' else ACKNOWLEDGE_CIA) * 2
    return body(p, r, 330 if source else 500, extra, sprites)


KINDS = {
    'cia1': ('vsid', lambda r, o: cia_program(r, 0xDC00)),
    'cia2': ('vsid', lambda r, o: cia_program(r, 0xDD00)),
    'irq': ('vsid', lambda r, o: interrupt_program(r, True, False)),
    'nmi': ('vsid', lambda r, o: interrupt_program(r, False, True)),
    'both': ('vsid', lambda r, o: interrupt_program(r, True, True)),
    'badlines': ('x64sc', lambda r, o: screen_program(r, None, o.sprites, ntsc=o.ntsc)),
    'raster': ('x64sc', lambda r, o: screen_program(r, 'raster', o.sprites, o.acknowledge, o.ntsc)),
    'timer': ('x64sc', lambda r, o: screen_program(r, 'timer', o.sprites, o.acknowledge, o.ntsc)),
}
ROUND = ['cia1', 'cia2', 'irq', 'nmi', 'both', 'badlines', 'raster --acknowledge', 'timer --acknowledge',
         'badlines --sprites all', 'badlines --sprites height', 'raster --acknowledge --sprites all',
         'timer --acknowledge --sprites all', 'badlines --ntsc', 'badlines --ntsc --sprites all']


def compare(emulator, program, options):
    """(writes compared, None or the first difference)"""
    sid = program.sid(options.ntsc)
    if emulator == 'vsid':
        ours, message = zig64(sid, 700_000, '--kernal', kernal())
        theirs = vsid(sid, 700_000)[1:]                                 # without the volume that vsid sets, and ours
        ours = [(c - ours[1][0], *w) for c, *w in ours[1:]]
        theirs = [(c - theirs[0][0], *w) for c, *w in theirs]
    else:
        ours, message = zig64(sid, 1_500_000, '--kernal', kernal())
        theirs = x64sc(program.org, bytes(program.code), program.org, 6_000_000, options.ntsc)
        ours, theirs = after_mark(ours), after_mark(theirs)
        if ours is None or theirs is None: return 0, f'has not found the beam {message}'
    ours, theirs = ours[:LENGTH], theirs[:LENGTH]
    at = first_difference(theirs, ours)
    if at is None: return min(len(ours), len(theirs)), None
    around = slice(max(0, at - 1), at + 3)
    return min(len(ours), len(theirs)), f'write {at}: {emulator} {theirs[around]}, zig64 {ours[around]}'


def run(options):
    emulator, make = KINDS[options.kind]
    programs = [make(random.Random(f'{options.kind} {options.seed} {i}'), options) for i in range(options.count)]
    writes, different = 0, []
    for i, (n, difference) in enumerate(parallel(lambda p: compare(emulator, p, options), programs)):
        writes += n
        if difference: different.append((i, difference))
    name = ' '.join([options.kind, *(f'--sprites {options.sprites}',) * bool(options.sprites),
                     *('--acknowledge',) * options.acknowledge, *('--ntsc',) * options.ntsc])
    print(f'{name:36} {emulator:5}  {options.count} programs, {writes:7} writes, {len(different)} differ', flush=True)
    for i, difference in different[:options.show]:
        file = CACHE / f'{options.kind}-{options.seed}-{i}.sid'
        file.write_bytes(programs[i].sid(options.ntsc))
        print(f'    #{i} {difference}\n       {CACHE / "play"} {file} 0 --kernal KERNAL --trace FROM:TO')
    return len(different)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kind', nargs='?', choices=KINDS, help='default: the whole round')
    parser.add_argument('--count', type=int, default=10, help='programs per kind (10)')
    parser.add_argument('--seed', type=int, default=1)
    parser.add_argument('--show', type=int, default=3, help='show this many differences (3)')
    parser.add_argument('--sprites', choices=['all', 'on', 'height', 'y'], help='change the sprites while the program runs')
    parser.add_argument('--acknowledge', action='store_true', help='acknowledge interrupts in the main program, too')
    parser.add_argument('--ntsc', action='store_true')
    options = parser.parse_args()
    if options.kind: sys.exit(run(options) != 0)
    common = ['--count', str(options.count), '--seed', str(options.seed), '--show', str(options.show)]
    sys.exit(sum(run(parser.parse_args(line.split() + common)) for line in ROUND) != 0)


if __name__ == '__main__': main()
