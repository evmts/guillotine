"""Recover the traced EQ cases disabled in 978ec5f9, including the jump form."""

import random
import unittest

from test_inspection import padded
from test_observations import verify_trace
from test_words import REFERENCE, SIGN
from transactions import MASK, check, push

NAMES = ("LT", "GT", "SLT", "SGT", "EQ")


def traced(first, second, op, jump):
    code = padded(first, 32) + padded(second, 32)
    steps = [(0, "PUSH32", 3, []), (33, "PUSH32", 3, [first])]
    if jump:
        code += bytes.fromhex("6045565b")
        steps.extend([(66, "PUSH1", 3, [second, first]), (68, "JUMP", 8, [69, second, first]),
                      (69, "JUMPDEST", 1, [second, first])])
    steps.append((len(code), NAMES[op-0x10], 3, [second, first]))
    return code + bytes([op]), steps


def workload(first, second, op, jump):
    code, steps = traced(first, second, op, jump)
    flag = int(REFERENCE[op](second, first))
    code += push(0) + b"\x52" + push(32) + push(0) + b"\xf3"
    return code, flag.to_bytes(32, "big"), sum(step[2] for step in steps) + 15


class TracedComparisons(unittest.TestCase):
    def test_original_eq_traces(self):
        for a, b, jump in ((5, 5, False), (5, 10, False), (100, 100, True), (100, 99, True)):
            with self.subTest(a=a, b=b):
                code, steps = traced(a, b, 0x14, jump)
                verify_trace(self, code, steps)
                verify_trace(self, code+b"\x00", steps + [(len(code), "STOP", 0, [int(a == b)])])

    def test_generated_comparison_traces(self):
        rng = random.Random(0x978EC5F9)
        for i in range(40):
            first = (0, 1, SIGN-1, SIGN, MASK)[i] if i < 5 else rng.getrandbits(256)
            second = (first, first ^ SIGN, first ^ 1, rng.getrandbits(256))[i % 4]
            for op in range(0x10, 0x15):
                code, steps = traced(first, second, op, bool(i % 3))
                flag = int(REFERENCE[op](second, first))
                with self.subTest(i=i, op=op):
                    verify_trace(self, code+b"\x15\x00", steps + [
                        (len(code), "ISZERO", 3, [flag]), (len(code)+1, "STOP", 0, [1-flag])])

    def test_cli_comparison_results(self):
        for op in range(0x10, 0x15):
            for jump in (False, True):
                a, b = (42, 42) if op == 0x14 and jump else (SIGN-1, SIGN)
                ns = check(self, *workload(a, b, op, jump), repeats=5, clean_output=True)
                print(f"{NAMES[op-0x10]} jump={jump} ns_per_tx={ns}")


if __name__ == "__main__":
    unittest.main()
