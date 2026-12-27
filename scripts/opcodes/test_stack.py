"""Stack validation, PUSH boundaries and conditional jump execution."""

import random
import unittest

from native import GAS, execute
from transactions import MASK, check, memory_cost, push

SEED = 0x1281BB15


def permute(values, depth, swap):
    code = b"".join(map(push, values)) + bytes([(0x8F if swap else 0x7F) + depth])
    # Materialize the entire post-operation stack. Top-of-stack alone would
    # miss a SWAP that copied its source without restoring the old top.
    stack = list(reversed(values))
    if swap:
        stack[0], stack[depth] = stack[depth], stack[0]
    else:
        stack.insert(0, stack[depth - 1])
    out = b"".join(word.to_bytes(32, "big") for word in stack)
    for i in range(len(stack)):
        code += push(32 * i) + b"\x52"
    code += push(len(out)) + push(0) + b"\xf3"
    cost = 3 * len(values) + 3 + 6 * len(stack) + 6 + memory_cost(len(out))
    return code, out, cost


def branch(condition, valid):
    start = push(condition)
    # PUSH2 target; JUMPI; STOP; PUSH1 0x5b; JUMPDEST; STOP.
    # One target is the immediate that looks like a destination.
    target = len(start) + (7 if valid else 6)
    return start + bytes([0x61, 0, target, 0x57, 0, 0x60, 0x5B, 0x5B, 0])


class Stack(unittest.TestCase):
    def test_first_block_underflow(self):
        entries = [(0x56, 1), (0x57, 2), (0xF3, 2), (0xFD, 2), (0x5E, 3)]
        entries += [(0x7F + n, n) for n in range(1, 17)]
        entries += [(0x8F + n, n + 1) for n in range(1, 17)]
        for op, minimum in entries:
            for depth in range(minimum):
                with self.subTest(op=hex(op), depth=depth):
                    code = b"\x5f" * depth + bytes([op])
                    self.assertEqual(execute(code), (False, GAS, b""))

    def test_stack_capacity_and_exceptional_halt(self):
        for depth in [1023, 1024, 1025]:
            for op in (0x00, 0x80, 0x8F, 0x9F):
                with self.subTest(op=op, depth=depth):
                    code = b"\x5f" * depth + bytes([op])
                    overflow = depth + int(op in (0x80, 0x8F)) > 1024
                    gas = GAS if overflow else 21_000 + 2 * depth + (3 if op else 0)
                    self.assertEqual(execute(code), (not overflow, gas, b""))
        self.assertEqual(execute(b"\xfe"), (False, GAS, b""))

    def test_generated_permutations(self):
        rng = random.Random(SEED)
        for depth in range(1, 17):
            for swap in (False, True):
                for extra in (0, 1, 2, 3, 7, 11, 15, 31):
                    with self.subTest(depth=depth, swap=swap, extra=extra):
                        values = [rng.getrandbits(256) for _ in range(depth + int(swap) + extra)]
                        code, out, cost = permute(values, depth, swap)
                        self.assertEqual(execute(code), (True, 21_000 + cost, out))

    def test_generated_jumpi(self):
        rng = random.Random(0x0799B6F9)
        for case in range(192):
            condition = rng.choice([0, MASK, 1, rng.getrandbits(256)])
            valid = bool(rng.randrange(2))
            taken = condition != 0
            succeeds = valid or not taken
            with self.subTest(case=case):
                cost = 21_016 + int(taken) if succeeds else GAS
                self.assertEqual(execute(branch(condition, valid)), (succeeds, cost, b""))

    def test_truncated_pushes_terminate(self):
        rng = random.Random(0x435772FB)
        for width in range(1, 33):
            for length in range(width):
                with self.subTest(width=width, length=length):
                    data = bytes(rng.choice([0xFE, 0x5B, 0xFD, rng.randrange(256)]) for _ in range(length))
                    self.assertEqual(execute(bytes([0x5F + width]) + data), (True, 21_003, b""))

    def test_cli_boundaries(self):
        for swap in (False, True):
            check(self, *permute(list(range(80)), 16, swap), repeats=3)
        for code in (b"\xfe", b"\xfd", b"\x57", b"\x8f", b"\x9f", branch(1, False)):
            check(self, code, b"", 0x1000000 - 21_000, success=False)
        check(self, branch(MASK, True), b"", 17)
        check(self, branch(0, False), b"", 16)
        check(self, b"\x7f\xfe\x5b\xfd", b"", 3)
        check(self, b"\x5f" * 1024, b"", 2048, repeats=3)


if __name__ == "__main__":
    unittest.main()
