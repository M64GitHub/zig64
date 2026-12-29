"""What the scripts in this folder share: they run the same program in VICE and in zig64, and compare the SID writes.

VICE is found through VICE_BIN (the folder with x64sc and vsid), the PATH, or in /Applications. Its recordings are kept in
the folder cache, so that only the first run of a program takes time. JOBS sets how many programs run at a time.
"""
import glob
import hashlib
import os
import shutil
import struct
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
CACHE = HERE / 'cache'
JOBS = int(os.environ.get('JOBS', max(1, (os.cpu_count() or 2) // 2)))
PAL_CLOCK = 985248


# ---- small programs in machine code

def lo(address): return address & 0xFF
def hi(address): return address >> 8
def lda(value): return [0xA9, value]
def sta(address): return [0x8D, lo(address), hi(address)]
def put(address, value): return lda(value) + sta(address)                      # 6 cycles
def show(address): return [0xAD, lo(address), hi(address)] + sta(0xD400)       # 8 cycles
def jmp(address): return [0x4C, lo(address), hi(address)]


def delay(cycles):
    """Exactly this many cycles, any number but 1. Changes nothing but the flags."""
    assert cycles >= 0 and cycles != 1
    return ([0x24, 0xFB] if cycles % 2 else []) + [0xEA] * ((cycles - 3 if cycles % 2 else cycles) // 2)


class Program:
    def __init__(self, org=0x1000):
        self.org, self.code = org, []

    @property
    def here(self): return self.org + len(self.code)

    def add(self, *parts):
        for part in parts: self.code += part
        return self

    def write(self, address, data):
        """Code that copies `data` to `address`."""
        for i, byte in enumerate(data): self.add(put(address + i, byte))
        return self

    def stay(self): return self.add(jmp(self.here))

    def sid(self, ntsc=False, rsid=True): return sid_file(self.org, bytes(self.code), self.org, ntsc, rsid)


def sid_file(load, data, init, ntsc=False, rsid=True):
    head = (b'RSID' if rsid else b'PSID') + struct.pack('>HHHHHHHI', 2, 0x7C, 0, init, 0, 1, 1, 0)
    head += b'test'.ljust(96, b'\0') + struct.pack('>HBBH', 8 if ntsc else 4, 0, 0, 0)
    return head + struct.pack('<H', load) + data


# ---- the emulators. Recordings are lists of (cycle, register, value).

def parse(lines):
    writes, clock = [], 0
    for line in lines:
        cycles, register, value = map(int, line.split())
        clock += cycles
        writes.append((clock, register, value))
    return writes


def find(name):
    places = [os.environ.get('VICE_BIN', ''), *sorted(glob.glob('/Applications/vice*/bin'), reverse=True)]
    for place in places:
        if place and os.access(f'{place}/{name}', os.X_OK): return f'{place}/{name}'
    return shutil.which(name) or sys.exit(f'{name} not found: install VICE, or set VICE_BIN to the folder it is in')


def kernal():
    """VICE brings the original KERNAL. Programs that use more of it than the stub has need it."""
    base = Path(find('x64sc')).resolve().parent.parent
    for pattern in ('*.app/Contents/Resources/share/vice/C64', 'share/vice/C64'):
        for folder in base.glob(pattern):
            for rom in folder.glob('kernal-901227-03.bin'): return str(rom)
    return os.environ.get('KERNAL') or sys.exit('no KERNAL ROM found: set KERNAL to the file (901227-03)')


def record(emulator, data, suffix, cycles, options=()):
    """What VICE writes to the SID, from the cache if it is there."""
    CACHE.mkdir(exist_ok=True)
    name = hashlib.sha1(data + repr((emulator, cycles, options)).encode()).hexdigest()[:16]
    dump = CACHE / f'{name}.dump'
    if not dump.exists():
        temp = CACHE / f'{name}.{os.getpid()}-{threading.get_ident()}'
        program, recording = Path(f'{temp}{suffix}'), Path(f'{temp}.new')
        program.write_bytes(data)
        subprocess.run([find(emulator), '-default', '-console', '-warp', '-sound', '-soundwarpmode', '1', '-sounddev', 'dump',
                        '-soundarg', str(recording), '-limitcycles', str(cycles), *options, str(program)],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300)
        program.unlink()
        if not recording.exists(): raise RuntimeError(f'{emulator} has not recorded anything')
        recording.rename(dump)
    return parse(dump.read_text().splitlines())


def vsid(sid, cycles): return record('vsid', sid, '.sid', cycles)


def x64sc(start, memory, address, cycles, ntsc=False):
    """Loads `memory` to `start` and calls `address` from BASIC. The CIAs are old ones, as in vsid and zig64."""
    line = bytes([0x0C, 0x08, 0x0A, 0x00, 0x9E]) + b'%5d' % address + bytes(3)      # 10 SYS address
    assert start >= 0x0801 + len(line), 'no room for the BASIC line'
    prg = b'\x01\x08' + line.ljust(start - 0x0801, b'\0') + memory
    options = ('-ciamodel', '0', *(('-ntsc',) if ntsc else ()), '-autostartprgmode', '1')
    return record('x64sc', prg, '.prg', cycles, options)


_build = threading.Lock()
_built = False


def zig64(sid, cycles, *options):
    """The same in zig64. Returns the recording, and what play has to say."""
    global _built
    CACHE.mkdir(exist_ok=True)
    with _build:
        if not _built:
            subprocess.run(['zig', 'build-exe', '-O', 'ReleaseSafe', '--dep', 'zig64', f'-Mroot={HERE}/play.zig',
                            f'-Mzig64={HERE.parent.parent}/src/zig64.zig', '--cache-dir', str(CACHE / 'zig'),
                            f'-femit-bin={CACHE}/play'], check=True)
            _built = True
    file = CACHE / f'{os.getpid()}-{threading.get_ident()}.sid'
    file.write_bytes(sid)
    run = subprocess.run([str(CACHE / 'play'), str(file), str(cycles), *options], capture_output=True, text=True)
    file.unlink()
    return parse(run.stdout.splitlines()), run.stderr.strip()


def parallel(function, items):
    with ThreadPoolExecutor(JOBS) as pool: yield from pool.map(function, items)


# ---- the same position of the beam in x64sc and zig64

MARK = (24, 0x55)       # this write to $D418 says: from here on, both have to be the same
_SLIDE = 40


def lock_to_beam(p, slide, ntsc=False, scroll=0):
    """Adds code that ends in the same cycle of the same line in every emulator. Needs a free page at `slide`, and CIA 1.

    Timer A counts the cycles of a line. The first interrupt-free wait for line 98 is some cycles off, the timer says how
    many, and a jump into a row of LDA # takes them out. Then the program looks at $D012 one cycle later in every frame,
    until it has just changed. (`scroll`: $D011, bits 0-2. No bad line may come close to lines 98-100.)
    """
    assert scroll in (0, 1, 5, 6, 7)
    line_98 = lda(80) + [0xCD, 0x12, 0xD0, 0xD0, 0xFB] + lda(98) + [0xCD, 0x12, 0xD0, 0xD0, 0xFB]
    p.add([0x78], put(0xDC0D, 0x7F), [0xAD, 0x0D, 0xDC], put(0xD011, 0x18 | scroll), put(0xD015, 0))
    p.add(put(0xDC05, 0), put(0xDC04, 64 if ntsc else 62))
    p.write(slide, [0xA9] * _SLIDE + [0xA5, 0xEA, 0x60])
    p.add(line_98, delay(30), put(0xDC0E, 0x11), lda(0), [0x85, 0xF0])
    again = p.here
    p.add(line_98, lda(_SLIDE + 9), [0x38, 0xED, 0x04, 0xDC], [0x38, 0xE5, 0xF0])        # A = 49 - timer - tries
    p.add(sta(p.here + 4), [0x20, 0x00, hi(slide)])                                    # JSR to the slide + A
    p.add(delay(52), [0xAD, 0x12, 0xD0], [0xC9, 100], [0xF0, 5], [0xE6, 0xF0], jmp(again))


def after_mark(writes):
    """What comes after the mark, None if it is not there."""
    for i, (clock, register, value) in enumerate(writes):
        if (register, value) == MARK: return [(c - clock, r, v) for c, r, v in writes[i + 1:]]
    return None


def first_difference(a, b):
    """The index of the first write that is not the same, None if there is none in the shorter one."""
    return next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), None)
