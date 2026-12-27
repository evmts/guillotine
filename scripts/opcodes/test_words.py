"""Word operations. Arguments are in pop order, starting at the stack top."""

import json
import random
import unittest

from native import execute
from transactions import LIMIT, MASK, check, memory_cost, push

SIGN = LIMIT >> 1
SEED = 0xB4655E0B
# opcode: (base gas, operands in pop order, output). The fixed vectors never
# consult the generator's reference functions.
EXAMPLES = {
    0x01: (3, (MASK, 1), 0),
    0x02: (5, (SIGN, 2), 0),
    0x03: (3, (7, 11), LIMIT - 4),
    0x04: (5, (23, 5), 4),
    0x05: (5, (LIMIT - 23, 5), LIMIT - 4),
    0x06: (5, (23, 5), 3),
    0x07: (5, (LIMIT - 23, 5), LIMIT - 3),
    0x08: (8, (MASK, MASK, MASK - 1), 2),
    0x09: (8, (MASK, MASK, MASK - 1), 1),
    0x0A: (10, (2, 5), 32),
    0x0B: (5, (0, 0x178), 0x78),
    0x10: (3, (7, SIGN), 1),
    0x11: (3, (7, SIGN), 0),
    0x12: (3, (7, SIGN), 0),
    0x13: (3, (7, SIGN), 1),
    0x14: (3, (SIGN, SIGN), 1),
    0x15: (3, (0,), 1),
    0x16: (3, (0xAB, 0xD2), 0x82),
    0x17: (3, (0xAB, 0xD2), 0xFB),
    0x18: (3, (0xAB, 0xD2), 0x79),
    0x19: (3, (0xAB,), MASK - 0xAB),
    0x1A: (3, (30, 0xABCD), 0xAB),
    0x1B: (3, (255, 3), SIGN),
    0x1C: (3, (255, MASK), 1),
    0x1D: (3, (256, SIGN), MASK),
}


def signed(word):
    return word if word < SIGN else word - LIMIT


def signed_divide(x, y):
    if not y:
        return 0
    # Python // rounds down. EVM division truncates toward zero.
    magnitude = abs(x) // abs(y)
    return -magnitude if (x < 0) != (y < 0) else magnitude


def extend(index, word):
    size = min(index + 1, 32)
    return int.from_bytes(word.to_bytes(32, "big")[-size:], "big", signed=True)


# These use unbounded intermediate Python integers, including a 257th bit
# for ADDMOD and the entire 512-bit product for MULMOD.
REFERENCE = {
    0x01: lambda x, y: x + y,
    0x02: lambda x, y: x * y,
    0x03: lambda x, y: x - y,
    0x04: lambda x, y: x // y if y else 0,
    0x05: lambda x, y: signed_divide(signed(x), signed(y)),
    0x06: lambda x, y: x % y if y else 0,
    0x07: lambda x, y: signed(x) - signed_divide(signed(x), signed(y)) * signed(y) if y else 0,
    0x08: lambda x, y, m: (x + y) % m if m else 0,
    0x09: lambda x, y, m: (x * y) % m if m else 0,
    0x0A: lambda x, y: pow(x, y, LIMIT),
    0x0B: extend,
    0x10: lambda x, y: x < y,
    0x11: lambda x, y: x > y,
    0x12: lambda x, y: signed(x) < signed(y),
    0x13: lambda x, y: signed(x) > signed(y),
    0x14: lambda x, y: x == y,
    0x15: lambda x: x == 0,
    0x16: lambda x, y: x & y,
    0x17: lambda x, y: x | y,
    0x18: lambda x, y: x ^ y,
    0x19: lambda x: ~x,
    0x1A: lambda x, y: y.to_bytes(32, "big")[x] if x < 32 else 0,
    0x1B: lambda x, y: y << min(x, 256),
    0x1C: lambda x, y: y >> min(x, 256),
    0x1D: lambda x, y: signed(y) >> min(x, 256),
}


def batch(rows):
    code, out, gas = bytearray(), bytearray(), 0
    for op, args, result in rows:
        for value in reversed(args):
            code.extend(push(value))
        code.append(op)
        code.extend(push(len(out)) + b"\x52")  # MSTORE into a fresh, aligned word
        out.extend(result.to_bytes(32, "big"))
        gas += 3 * len(args) + EXAMPLES[op][0] + 6
        if op == 0x0A:
            gas += 50 * ((args[1].bit_length() + 7) // 8)
    code.extend(push(len(out)) + push(0) + b"\xf3")
    return bytes(code), bytes(out), gas + 6 + memory_cost(len(out))


def generated(op, count):
    rng = random.Random(SEED + op)
    edges = [0, 1, 2, 7, 31, 32, 63, 64, 127, 128, 255, 256, 257, SIGN - 1, SIGN, MASK]
    for i in range(count):
        width = rng.choice([8, 64, 128, 192, 256])
        args = [rng.getrandbits(width) for _ in EXAMPLES[op][1]]
        if i % 2 == 0:
            args[0] = edges[(i // 2) % len(edges)]
        if i % 3 == 0:
            args[-1] = rng.choice(edges)
        yield op, args, REFERENCE[op](*args) & MASK


class Words(unittest.TestCase):
    def test_fixed_opcode_vectors(self):
        self.assertEqual(EXAMPLES.keys(), REFERENCE.keys())
        for op, (_, args, expected) in EXAMPLES.items():
            with self.subTest(op=hex(op)):
                self.assertEqual(REFERENCE[op](*args) & MASK, expected)
                code, output, gas = batch([(op, args, expected)])
                self.assertEqual(execute(code), (True, 21_000 + gas, output))

    def test_signed_and_zero_boundaries(self):
        cases = [(op, (SIGN, 0), 0) for op in range(4, 8)]
        cases.extend([(5, (SIGN, MASK), SIGN), (7, (SIGN, MASK), 0),
                      (8, (1, 2, 0), 0), (9, (MASK, 1, 0), 0),
                      (11, (0, 0x80), LIMIT - 128), (0x1A, (32, MASK), 0)])
        check(self, *batch(cases))

    def test_generated_native_words(self):
        for op in EXAMPLES:
            with self.subTest(seed=SEED + op, op=hex(op)):
                check(self, *batch(generated(op, 192)))

    def test_operand_costs(self):
        # Expose actual transaction execution time, excluding setup and warmup.
        # Gas is the deterministic CI bound. Wall time is for same-host comparisons.
        for op in EXAMPLES:
            with self.subTest(op=hex(op)):
                ns = check(self, *batch(generated(op, 96)), repeats=7)
                self.assertGreater(ns, 0)
                print(json.dumps(dict(op=hex(op), cases=96, runs=7, ns_per_batch=ns)))


if __name__ == "__main__":
    unittest.main()
