"""Check branch patterns against the same programs with a fusion barrier."""

import random
import unittest

from native import execute
from transactions import MASK, check, memory_cost, push


def branch(values, predicate, retained, taken, width, barrier):
    code = b"".join(map(push, values)) + predicate
    if barrier:
        # A JUMPDEST here costs one gas and splits the straight-line pattern.
        code += b"\x5b"
    length = 32 * (1 + len(retained))
    epilogue = b"".join(push(offset) + b"\x52" for offset in range(0, length, 32))
    epilogue += push(length) + push(0) + b"\xf3"
    fallthrough = push(0xAA) + epilogue
    dest = len(code) + width + 2 + len(fallthrough)
    code += bytes([0x5F + width]) + dest.to_bytes(width, "big") + b"\x57"
    code += fallthrough + b"\x5b" + push(0xBB) + epilogue
    output = [0xBB if taken else 0xAA, *reversed(retained)]
    gas = 3 * (len(values) + len(predicate)) + barrier + 13 + taken
    gas += 3 + 6 * len(output) + 6 + memory_cost(length)
    return code, b"".join(v.to_bytes(32, "big") for v in output), gas


class BranchFusion(unittest.TestCase):
    def verify(self, *args):
        for barrier in (False, True):
            code, output, gas = branch(*args, barrier)
            with self.subTest(barrier=barrier):
                self.assertEqual(execute(code), (True, 21_000 + gas, output))

    def test_iszero_and_duplicate_depth(self):
        rng = random.Random(0x0CDB1164)
        for value in (0, 1, 1 << 64, 1 << 128, 1 << 192, MASK):
            self.verify([value], b"\x15", [], value == 0, 1)
            for depth in range(1, 17):
                words = [value] + [rng.getrandbits(256) for _ in range(depth - 1)]
                with self.subTest(depth=depth, value=value):
                    self.verify(words, bytes([0x7F + depth, 0x15]), words, value == 0, depth + 1)

    def test_generated_compare_branches(self):
        rng = random.Random(0x9D8A1369)
        for width in range(1, 33):
            a = rng.getrandbits(256)
            b = a if width % 3 == 0 else a ^ (1 << rng.randrange(256))
            for opcode, outcome in ((0x10, a < b), (0x11, a > b), (0x14, a == b)):
                for invert in (False, True):
                    predicate = bytes([opcode]) + b"\x15" * invert
                    with self.subTest(width=width, opcode=opcode, invert=invert):
                        self.verify([0x42, b, a], predicate, [0x42], outcome != invert, width)

    def test_cli_alternating_branches(self):
        for count in (2, 32, 512):
            for barrier in (False, True):
                code = bytearray()
                for i in range(count):
                    code.extend(push(i & 1) + b"\x15" + b"\x5b" * barrier)
                    code.extend(b"\x61" + (len(code)+7).to_bytes(2, "big") + b"\x57\x60\x01\x50\x5b")
                gas = (20 + barrier)*count + 5*(count//2)
                elapsed = check(self, bytes(code), b"", gas, repeats=5)
                print(f"ISZERO_JUMPI branches={count} barrier={barrier} ns_per_tx={elapsed}")


if __name__ == "__main__":
    unittest.main()
