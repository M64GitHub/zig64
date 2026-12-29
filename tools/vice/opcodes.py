#!/usr/bin/env python3
"""Runs single instructions with random registers, flags and operands in vsid and on the plain CPU of zig64, and compares
A, X, Y, P, SP, the memory, and the cycles. All opcodes but branches, jumps, stack instructions, CLI and JAM.

    opcodes.py                         100 tests per opcode
    opcodes.py --count 300 --seed 7
    opcodes.py --cases                 also writes src/test/vice-cases.zig, the cases for the unit tests, from VICE's results
"""
import argparse
import collections
import random
import re

from common import *

ORG, END = 0x1000, 0xA000
SOURCES = HERE.parent.parent / 'src'
JAM = {0x02, 0x12, 0x22, 0x32, 0x42, 0x52, 0x62, 0x72, 0x92, 0xB2, 0xD2, 0xF2}
FLOW = {0x00, 0x20, 0x40, 0x60, 0x4C, 0x6C, 0x10, 0x30, 0x50, 0x70, 0x90, 0xB0, 0xD0, 0xF0}
STACK = {0x08, 0x28, 0x48, 0x68, 0x9A, 0x58}
OPCODES = [op for op in range(256) if op not in JAM | FLOW | STACK]
STORE_AND_HIGH = {0x93: 'ax', 0x9B: 'ax', 0x9C: 'y', 0x9E: 'x', 0x9F: 'ax'}     # SHA, TAS, SHY, SHX: the registers they store
EDGES = [0x00, 0x01, 0x0F, 0x10, 0x7F, 0x80, 0x81, 0x99, 0x9A, 0xFE, 0xFF]
RESULTS = ['A', 'X', 'Y', 'P', 'memory', 'memory across the page', 'SP']


def addressing(op):
    """The opcodes are in a regular order, with a few exceptions."""
    if op in (0x9E, 0x9F, 0xBE, 0xBF): return 'absy'
    if op in (0x96, 0x97, 0xB6, 0xB7): return 'zpy'
    return ['imm', 'indx', 'imm', 'indx', 'zp', 'zp', 'zp', 'zp', 'imp', 'imm', 'imp', 'imm', 'abs', 'abs', 'abs', 'abs',
            None, 'indy', None, 'indy', 'zpx', 'zpx', 'zpx', 'zpx', 'imp', 'absy', 'imp', 'absy', 'absx', 'absx', 'absx', 'absx'][op & 0x1F]


class Test:
    def __init__(self, op, r):
        value = lambda: r.choice(EDGES) if r.random() < 0.3 else r.randrange(256)
        self.op, self.mode = op, addressing(op)
        self.a, self.x, self.y, self.value = value(), value(), value(), value()
        self.p, self.sp = r.randrange(256) | 0x04, r.randrange(0x40, 0xF0)
        arithmetic = op & 0x61 == 0x61                                          # ADC, SBC, RRA, ISC, ARR
        if not arithmetic and r.random() < 0.8: self.p &= ~0x08                 # decimal mode is for them
        if arithmetic and r.random() < 0.6:                                     # and sums and differences around a carry
            near = r.choice([0x80 - self.a, 0x9A - self.a, 0xA0 - self.a, 0x100 - self.a, self.a])
            self.value = near + r.randrange(-2, 3) & 0xFF
        if op in STORE_AND_HIGH: self.a |= 0x90; self.x |= 0x90; self.y |= 0x90    # across a page, these write to $9x00
        base, pointer = r.randrange(0x9000, 0x9E00), r.randrange(0x10, 0xF0)
        self.address, self.other, self.pointer = 0x9F00, 0x9F01, None           # where the operand is
        index = {'x': self.x, 'y': self.y}.get(self.mode[-1], 0) if self.mode != 'indx' else 0
        if self.mode in ('zp', 'zpx', 'zpy'):
            self.address = r.randrange(0x10, 0x100)
            operand = [(self.address - index) & 0xFF]
        elif self.mode == 'imm': operand = [self.value]
        elif self.mode == 'imp': operand = []
        elif self.mode == 'indx':
            self.address, self.pointer, operand = base, (pointer, base), [(pointer - self.x) & 0xFF]
        elif self.mode == 'indy':
            self.address, self.pointer, operand = base + index, (pointer, base), [pointer]
        else: self.address, operand = base + index, [lo(base), hi(base)]
        self.crossed = self.mode in ('absx', 'absy', 'indy') and hi(self.address) != hi(base)
        if self.crossed and op in STORE_AND_HIGH:
            stored = {'ax': self.a & self.x, 'x': self.x, 'y': self.y}[STORE_AND_HIGH[op]] & hi(base) + 1
            self.other = stored << 8 | lo(self.address)
        self.bytes = [op, *operand]

    def code(self):
        code = put(self.other, self.value ^ 0xFF) + put(self.address, self.value)
        if self.pointer:
            at, target = self.pointer
            code += [0xA9, lo(target), 0x85, at, 0xA9, hi(target), 0x85, at + 1]
        code += [0xA2, self.sp, 0x9A, 0xA9, self.p, 0x48, 0xA9, self.a, 0xA2, self.x, 0xA0, self.y, 0x28] + self.bytes
        code += [0x08] + sta(0xD400) + [0x8E, 0x01, 0xD4, 0x8C, 0x02, 0xD4, 0x68] + sta(0xD403)
        for address, register in ((self.address, 0xD404), (self.other, 0xD405)): code += [0xAD, lo(address), hi(address)] + sta(register)
        return code + [0xBA, 0x8E, 0x06, 0xD4]


def pack(tests):
    """Programs with as many tests as fit. No interrupts, and no screen: bad lines would take cycles."""
    tests = list(tests)
    while tests:
        p, inside = Program(ORG).add([0x78], put(0xD011, 0), put(0xD015, 0), [0xA2, 0x00, 0xA0, 0x40, 0xCA, 0xD0, 0xFD, 0x88, 0xD0, 0xFA]), []
        while tests and p.here < END - 0x1100:
            inside.append(tests.pop())
            p.add(inside[-1].code())
        p.stay()
        yield p.add([0] * (END - p.here)), inside


def results(writes, tests):
    """The seven values of every test, and the cycles since the test before."""
    writes = writes[-7 * len(tests):]
    assert [r for _, r, _ in writes] == list(range(7)) * len(tests), 'the recording is not complete'
    for i in range(0, len(writes), 7):
        yield [v for _, _, v in writes[i:i + 7]], writes[i + 6][0] - writes[i - 1][0] if i else 0


def compare(job):
    p, tests = job
    theirs, (ours, message) = vsid(p.sid(rsid=False), 6_000_000), zig64(p.sid(rsid=False), 0, '--cpu')
    assert len(ours) == 7 * len(tests), f'zig64 has stopped: {message}'
    differences = []
    for test, (a, cycles_a), (b, cycles_b) in zip(tests, results(theirs, tests), results(ours, tests)):
        test.result = a
        wrong = [f'{name}: vsid {x:02X}, zig64 {y:02X}' for name, x, y in zip(RESULTS, a, b) if x != y]
        if cycles_a != cycles_b: wrong.append(f'zig64 takes {cycles_b - cycles_a:+} cycles')
        if wrong: differences.append((test, wrong))
    return len(tests), differences


def write_cases(tests):
    """Two cases for every undocumented opcode, and six for ADC and SBC, the ones that change the most flags first."""
    names = {int(op, 16): name for name, op in re.findall(r'pub const (\w+) = undocumented\(0x(..)', (SOURCES / 'asm.zig').read_text())}
    names |= {0x69: 'adc_imm', 0xE9: 'sbc_imm'}
    per_opcode, rows = collections.defaultdict(list), []
    for test in tests: per_opcode[test.op].append(test)
    byte = lambda values: ', '.join(f'0x{v:02X}' for v in values)
    for op, name in names.items():
        decimal = op in (0x69, 0xE9, 0xEB, 0x6B) or name[:3] in ('rra', 'isc')
        interesting = lambda t: bin((t.p ^ t.result[3]) & 0xC3).count('1') + (t.a != t.result[0]) + (t.value not in (0, 0xFF))
        candidates = sorted(per_opcode[op], key=interesting, reverse=True)
        for second in (False, True) * (3 if op in (0x69, 0xE9) else 1):
            wanted = lambda t: (not t.crossed or second) and bool(t.p & 8) == (decimal and second)
            if second: wanted = lambda t: (t.crossed or t.mode not in ('absx', 'absy', 'indy')) and bool(t.p & 8) == decimal
            test = next((t for t in candidates if wanted(t)), None)
            if test is None: continue
            candidates.remove(test)
            a, x, y, p, near, across, sp = test.result
            row = f'.{{ .code = .{{ {byte((test.bytes + [0, 0])[:3])} }}, .in = .{{ {byte([test.a, test.x, test.y, test.p, test.sp])} }}, '
            if test.pointer: row += f'.ptr = .{{ 0x{test.pointer[0]:02X}, 0x{test.pointer[1]:04X} }}, '
            if test.mode not in ('imp', 'imm'):
                moved = test.other != 0x9F01
                before, after = (test.value ^ 0xFF, across) if moved else (test.value, near)
                row += f'.mem = .{{ 0x{test.other if moved else test.address:04X}, {byte([before, after])} }}, '
            notes = [name] + ['decimal'] * bool(test.p & 8 and decimal) + ['page crossed'] * test.crossed
            rows.append(f'    {row}.out = .{{ {byte([a, x, y, p, sp])} }} }}, // {", ".join(notes)}')
    file = SOURCES / 'test/vice-cases.zig'
    head = file.read_text().split('    // zig fmt: off\n')[0]
    file.write_text(head + '    // zig fmt: off\n' + '\n'.join(rows) + '\n    // zig fmt: on\n};\n')
    print(f'{len(rows)} cases in {file}')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--count', type=int, default=100, help='tests per opcode (100)')
    parser.add_argument('--seed', type=int, default=1)
    parser.add_argument('--cases', action='store_true', help='write the cases for the unit tests')
    options = parser.parse_args()
    r = random.Random(options.seed)
    tests = [Test(op, r) for op in OPCODES for _ in range(options.count)]
    shuffled = tests[:]
    r.shuffle(shuffled)
    total, wrong = 0, collections.defaultdict(list)
    for n, differences in parallel(compare, list(pack(shuffled))):
        total += n
        for test, text in differences: wrong[test.op].append((test, text))
    print(f'{total} tests on {len(OPCODES)} opcodes, {sum(map(len, wrong.values()))} differ')
    for op, cases in sorted(wrong.items()):
        test, text = cases[0]
        print(f'  ${op:02X}: {len(cases)} of {options.count}, e.g. {bytes(test.bytes).hex(" ")} with A={test.a:02X} X={test.x:02X} '
              f'Y={test.y:02X} P={test.p:02X}, operand {test.value:02X}: {"; ".join(text)}')
    if options.cases: write_cases(tests)
    sys.exit(bool(wrong))


if __name__ == '__main__': main()
