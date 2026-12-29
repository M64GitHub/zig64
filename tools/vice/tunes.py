#!/usr/bin/env python3
"""Plays .sid files in VICE and zig64, and compares their SID writes.

    tunes.py FILE.sid ...              x64sc, cycle by cycle: a starter program gives both the same beam, RAM and chips
    tunes.py --vsid FILE.sid ...       vsid, register by register: for tunes that leave no room for the starter

x64sc is exact, vsid is not (see README.md). PAL only with x64sc. Tunes that read $D418 or noise from $D41B can differ,
because play has no real SID.
"""
import argparse

from common import *

STARTER_SIZE = 0x0900
STARTER_PLACES = (0xC000, 0xC600, 0x0900, 0x9000, 0x8000, 0x7000, 0x5000, 0x3000)
FIRST, LAST = 0x0810, 0xC900        # this part of the RAM is the same in both, whatever the tune loads


class Tune:
    def __init__(self, path):
        self.path, self.file = path, Path(path).read_bytes()
        word = lambda i: self.file[i] << 8 | self.file[i + 1]
        if self.file[1:4] != b'SID': raise ValueError('not a .sid file')
        self.data, self.load, self.song = self.file[word(6):], word(8), word(0x10) - 1
        if self.load == 0: self.load, self.data = self.data[0] | self.data[1] << 8, self.data[2:]
        self.end, self.init = self.load + len(self.data), word(0x0A) or self.load
        self.ntsc = word(4) >= 2 and word(0x76) >> 2 & 3 == 2


def starter(tune, org):
    """Brings a C64 that has just started into the state a SID player starts a tune in, and calls the tune."""
    p = Program(org)
    lock_to_beam(p, org + 0x0800)
    p.add([0xA9, 0x00, 0xA2, 0x02, 0x95, 0x00, 0xE8, 0xD0, 0xFB])                       # zero page
    p.add([0xA9, 0x00, 0xA2, 0xE0, 0x9D, 0xFF, 0x00, 0xCA, 0xD0, 0xFA])                 # stack
    p.add([0xA9, 0x00, 0xAA] + [0x9D, 0x00, 0x02, 0x9D, 0x00, 0x04, 0x9D, 0x00, 0x05, 0x9D, 0x00, 0x06, 0x9D, 0x00, 0x07,
                                0xE8, 0xD0, 0xEE])                                      # $0200-$07FF, but not page 3:
    p.add([0xA2, 0x34, 0x9D, 0x00, 0x03, 0xE8, 0xD0, 0xFA])                             # it begins with the vectors
    p.add([0xA9, 0x01, 0x85, 0xCC], sta(0x02A6))                                        # no cursor, PAL
    for register in (0xDC02, 0xDC00, 0xDC03, 0xDC01, 0xDD02, 0xDD00): p.add(put(register, 0))
    p.add(put(0xD011, 0x1B), put(0xD012, 0), put(0xDC0E, 0), put(0xDC04, 0x25), put(0xDC05, 0x40), put(0xD019, 0xFF))
    p.add(put(0xDC0D, 0x81), put(0xDC0E, 0x11), put(0xD418, 0x0F), put(MARK[0] + 0xD400, MARK[1]))
    # some tunes return to the caller of their caller: there are more return addresses on the stack
    idle = p.here + 3 + 4 * 6 + 7
    p.add([0xA2, 0xFF, 0x9A], [0xA9, hi(idle - 1), 0x48, 0xA9, lo(idle - 1), 0x48] * 4)
    p.add([0xA9, tune.song, 0xAA, 0xA8, 0x20, lo(tune.init), hi(tune.init)])
    assert p.here == idle
    p.add([0x58]).stay()
    assert len(p.code) <= 0x0800
    return p


def power_on_ram():
    """The RAM of x64sc after it has started, for tunes that use what they have not written."""
    file = CACHE / 'x64sc-ram.bin'
    if not file.exists():
        p = Program().add([0x78, 0xA9, 0x00, 0x85, 0xFB, 0x85, 0xFC, 0xA0, 0x00], lda(MARK[1]), sta(0xD418))
        top = p.here                                # with $01 = $34 for the read, and $37 for the write to the SID
        p.add([0xA9, 0x34, 0x85, 0x01, 0xB1, 0xFB, 0xA2, 0x37, 0x86, 0x01], sta(0xD400), [0xC8, 0xD0, 0xF0, 0xE6, 0xFC, 0xD0, 0xEC])
        assert p.here - top == 20
        writes = after_mark(x64sc(p.org, bytes(p.stay().code), p.org, 7_000_000))
        file.write_bytes(bytes(value for _, _, value in writes[:0x10000]))
    return str(file)


def against_x64sc(tune, options):
    if tune.ntsc: return None, 'NTSC: only with --vsid'
    if tune.load < FIRST: return None, f'loads to ${tune.load:04X}, where the BASIC line is: only with --vsid'
    places = [at for at in ([options.starter] if options.starter else STARTER_PLACES) if at + STARTER_SIZE <= tune.load or at >= tune.end]
    if not places: return None, 'no room for the starter: only with --vsid'
    for org in places:
        result = play_both(tune, org, options)
        if not result[2]: break                     # it has crashed: maybe the tune uses this memory, try the next place
    return result[:2]


def play_both(tune, org, options):
    """(identical, a text, what has stopped zig64)"""
    p = starter(tune, org)
    start, end = FIRST, max(LAST, tune.end, org + STARTER_SIZE)
    memory = bytearray(end - start)
    memory[tune.load - start:tune.end - start] = tune.data
    memory[org - start:org - start + len(p.code)] = bytes(p.code)

    cycles = int(options.seconds * PAL_CLOCK)
    lead = 1_500_000                                # the time for the starter in zig64; x64sc has to boot, too
    theirs = after_mark(x64sc(start, bytes(memory), org, cycles + lead + 4_000_000))
    ours, message = zig64(sid_file(start, bytes(memory), org), cycles + lead, '--kernal', kernal(), '--ram', power_on_ram())
    ours = after_mark(ours)
    if ours is None or theirs is None: return None, f'the starter has not found the beam {message}', message
    ours, theirs = ([w for w in writes if w[0] < cycles] for writes in (ours, theirs))
    at = first_difference(theirs, ours)
    if at is None and len(ours) == len(theirs):
        last = ours[-1][0] / PAL_CLOCK if ours else 0
        silent = f', silent after {last:.1f} s' if last < 0.8 * options.seconds else ''
        return True, f'{len(ours):6} writes in {options.seconds:g} s, IDENTICAL{silent} {message}', message
    at = min(len(ours), len(theirs)) if at is None else at
    around = slice(max(0, at - 1), at + 2)
    return False, (f'{len(theirs)} writes, {len(ours)} in zig64, the first {at} are identical {message}\n'
                   f'      x64sc {theirs[around]}\n      zig64 {ours[around]}\n'
                   f'      (starter at ${org:04X}: if the tune uses this memory, try --starter)'), message


def against_vsid(tune, options):
    cycles = int(options.seconds * PAL_CLOCK)
    theirs = vsid(tune.file, cycles + 500_000)
    ours, message = zig64(tune.file, cycles)
    # vsid sets the volume 103 cycles before the first one of the tune, 102 if init is above $A000
    begin = theirs[0][0] + 103 - (tune.init >= 0xA000)
    theirs = [(c - begin, r, v) for c, r, v in theirs[1:] if c - begin < cycles]
    ours = [(c - ours[0][0], r, v) for c, r, v in ours[1:]]
    total = same = 0
    offsets = []
    for register in range(25):
        a, b = [w for w in theirs if w[1] == register], [w for w in ours if w[1] == register]
        n = min(len(a), len(b))
        good = next((i for i in range(n) if a[i][2] != b[i][2]), n)
        total, same = total + max(len(a), len(b)), same + good
        offsets += [y[0] - x[0] for x, y in zip(a[:good], b[:good])]
    if not offsets: return False, f'nothing to compare: {len(theirs)} writes, {len(ours)} in zig64 {message}'
    offsets.sort()
    part, exact = same / total, sum(o == 0 for o in offsets) / len(offsets)
    return part > 0.99, (f'{len(theirs):6} writes, {100 * part:5.1f} % with the same value in the same order, of these '
                         f'{100 * exact:5.1f} % in the same cycle, median {offsets[len(offsets) // 2]:+}, '
                         f'at most {max(-offsets[0], offsets[-1])} cycles off {message}')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('files', nargs='+', metavar='FILE.sid')
    parser.add_argument('--vsid', action='store_true', help='compare with vsid instead of x64sc')
    parser.add_argument('--seconds', type=float, default=8, help='of C64 time (8)')
    parser.add_argument('--starter', type=lambda x: int(x, 16), help='hex address for the starter, it needs $900 bytes')
    options = parser.parse_args()
    if not options.vsid: power_on_ram()

    def one(path):
        try: return path, (against_vsid if options.vsid else against_x64sc)(Tune(path), options)
        except (OSError, ValueError, IndexError) as error: return path, (None, str(error))
    results = []
    for path, (good, text) in parallel(one, options.files):
        print(f'{Path(path).stem[:32]:32} {text}', flush=True)
        results.append(good)
    print(f'{results.count(True)} of {len(results)} {"match" if options.vsid else "are identical"}'
          + (f', {results.count(None)} could not be compared' if None in results else ''))
    sys.exit(False in results)


if __name__ == '__main__': main()
