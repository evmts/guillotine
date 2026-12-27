"""Regression families for copy directions, memory growth, return data and exceptional halts."""

import random
import unittest

from native import GAS, execute
from transactions import MASK, check, memory_cost, push

SEED = 0xAE7EB9C4
DATA = bytes(range(1, 98))


def copy(op, dest, src, size):
    return push(size) + push(src) + push(dest) + bytes([op])


def finish(offset, size, revert=False):
    return push(size) + push(offset) + (b"\xfd" if revert else b"\xf3")


def copy_gas(size):
    # Three PUSHes, base copy charge, per-word charge.
    return 12 + (size + 31) // 32 * 3


def workload(op, dest, src, size, offset, length, revert):
    # Prefill memory to make both overwrite and zero-padding errors observable.
    code = copy(0x37, 0, 0, len(DATA)) + copy(op, dest, src, size) + finish(offset, length, revert)
    end = max(len(DATA), offset + length if length else 0, dest + size if size else 0,
              src + size if size and op == 0x5E else 0)
    memory = bytearray(DATA.ljust(end, b"\0"))
    if size:
        # Take an independent before-image to model memmove overlap.
        read = {0x37: DATA, 0x39: code, 0x5E: bytes(memory)}[op]
        memory[dest:dest + size] = read[src:src + size].ljust(size, b"\0")
    cost = copy_gas(len(DATA)) + copy_gas(size) + 6 + memory_cost(end)
    return code, bytes(memory[offset:offset + length]), cost


class Memory(unittest.TestCase):
    def test_copy_and_return_boundaries(self):
        intrinsic = 21_000 + 16 * len(DATA)
        for op in (0x37, 0x39, 0x5E):
            for dest, src, size in [(7, 2, 64), (2, 7, 64), (0, 0, 0), (MASK, MASK, 0),
                                    (96, 0, 64), (31, 96, 33), (0, 200, 7)]:
                with self.subTest(op=op, dest=dest, src=src, size=size):
                    code, out, gas = workload(op, dest, src, size, 1, 159, False)
                    self.assertEqual(execute(code, DATA), (True, intrinsic + gas, out))

    def test_unrepresentable_external_source_is_zero_padded(self):
        # The source is a word, not a memory expansion request. Truncating
        # this value to a machine integer would copy from byte two.
        for op in (0x37, 0x39):
            with self.subTest(op=op):
                args = workload(op, 4, 2**192 + 2, 32, 1, 40, False)
                code, out, gas = args
                self.assertEqual(execute(code, DATA), (True, 21_000 + 16 * len(DATA) + gas, out))
                check(self, *args, data=DATA)

    def test_generated_copy(self):
        intrinsic = 21_000 + 16 * len(DATA)
        rng = random.Random(SEED)
        for op in (0x37, 0x39, 0x5E):
            for index in range(192):
                dest, src, offset = (rng.randrange(150) for _ in range(3))
                size = rng.choice([0, 1, 31, 32, 33, 63, 64, 65, rng.randrange(240)])
                length = rng.randrange(256)
                revert = rng.choice([False, True])
                with self.subTest(op=op, seed=SEED, index=index):
                    code, out, gas = workload(op, dest, src, size, offset, length, revert)
                    self.assertEqual(execute(code, DATA), (not revert, intrinsic + gas, out))

    def test_cli_copy_paths(self):
        for op in (0x37, 0x39, 0x5E):
            for revert in (False, True):
                # Exercise overlapping copies, payload truncation and the quadratic
                # memory cost term. Compare full output and exact gas after warmup.
                with self.subTest(op=op, revert=revert):
                    values = workload(op, 8, 4, 1024, 3, 1029, revert)
                    ns = check(self, *values, success=not revert, data=DATA, repeats=3)
                    self.assertGreater(ns, 0)

    def test_return_expansion_without_prior_writes(self):
        for revert in (False, True):
            for offset, length in [(MASK, 0), (32, 1), (63, 3), (703, 34), (8000, 5)]:
                with self.subTest(revert=revert, offset=offset, length=length):
                    code = finish(offset, length, revert)
                    cost = 21_006 + memory_cost(offset + length if length else 0)
                    self.assertEqual(execute(code), (not revert, cost, bytes(length)))

    def test_nonempty_oversize_destination_exhausts_gas(self):
        for op in (0x37, 0x39, 0x5E):
            with self.subTest(op=op):
                self.assertEqual(execute(copy(op, MASK, 0, 2)), (False, GAS, b""))


if __name__ == "__main__":
    unittest.main()
