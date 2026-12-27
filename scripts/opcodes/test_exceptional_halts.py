"""Gas, return data and continuation after a child frame stops abnormally."""

import random
import unittest

from native import GAS, call, execute, machine
from test_calls import CHILD, KINDS, STATIC, install, invoke
from transactions import check, memory_cost, push

# A zero static gas cost must not suppress RETURN or REVERT validation.
REQUIRED = {
    0x01: 2, 0x37: 3, 0x39: 3, 0x50: 1, 0x51: 1, 0x52: 2, 0x53: 2,
    0x54: 1, 0x55: 2, 0x56: 1, 0x57: 2, 0xF0: 3, 0xF1: 7, 0xF2: 7,
    0xF3: 2, 0xF4: 6, 0xF5: 4, 0xFA: 6, 0xFD: 2,
}


def parent(kind, budgets, child_cost=None):
    # Each child returns no data. Keep a marker in the output window
    # and return the status and return-data length from each call.
    code = push(0xAB) + push(0) + b"\x52"
    length = 32 + 64*len(budgets)
    cost = 9 + memory_cost(length) + 6
    for i, budget in enumerate(budgets):
        message, setup = invoke(kind, window=32, gas=budget)
        code += message + push(32+64*i) + b"\x52\x3d" + push(64+64*i) + b"\x52"
        cost += setup + (2600 if i == 0 else 100) + 14
        cost += budget if child_cost is None else child_cost
    code += push(length) + push(0) + b"\xf3"
    return code, (0xAB).to_bytes(32, "big") + bytes(length-32), cost


class ExceptionalHalts(unittest.TestCase):
    def test_top_level_exceptions(self):
        for opcode, height in REQUIRED.items():
            for n in range(height):
                with self.subTest(op=hex(opcode), n=n):
                    code = b"\x5f"*n + bytes([opcode])
                    self.assertEqual(execute(code), (False, GAS, b""))
        for child in (b"\x0c", b"\xfe", b"\x60\x01\x56", b"\x5f"*1025):
            self.assertEqual(execute(child), (False, GAS, b""))

    def test_generated_nested_halts(self):
        rng = random.Random(0xC0CA0C65)
        for kind in KINDS:
            for opcode, height in REQUIRED.items():
                child = b"\x5f"*rng.randrange(height) + bytes([opcode])
                budgets = [rng.randrange(10000, 85000) for _ in range(3)]
                code, output, gas = parent(kind, budgets)
                with self.subTest(kind=kind, opcode=opcode), machine(code) as handle:
                    install(handle, child)
                    self.assertEqual(call(handle), (True, 21_000 + gas, output))
                    # An empty REVERT returns unspent child gas with the
                    # same zero status as an exceptional halt.
                    install(handle, bytes.fromhex("60006000fd"))
                    _, _, reverted = parent(kind, budgets, 6)
                    self.assertEqual(call(handle), (True, 21_000 + reverted, output))

    def test_cli_failure_continuation(self):
        for count in (1, 32, 96):
            for child, cost in ((b"\xfd", None), (bytes.fromhex("60006000fd"), 6),
                                (b"\x0c", None), (bytes.fromhex("600156"), None)):
                code, output, gas = parent(STATIC, [40000]*count, cost)
                elapsed = check(self, code, output, gas, repeats=3, contracts=[(CHILD, child)])
                print(f"STATICCALL failed={count} child={child.hex()} ns_per_tx={elapsed}")


if __name__ == "__main__":
    unittest.main()
