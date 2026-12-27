"""Replay the SLOAD/SSTORE and constructor workloads from skipped Zig tests."""

import random
import unittest

from native import execute
from test_access import reads
from transactions import MASK, check, memory_cost, push


def multiple_slots(keys, fresh):
    # The historical test read five distinct slots twice, followed by one
    # previously unseen slot. Preserve that shape for the generated cases.
    return reads(keys + keys + [fresh], [], False)


def overwrite(first, second, values):
    code = bytearray()
    for slot, value in zip((first, first, second), values):
        code.extend(push(value) + push(slot) + b"\x55")
    for slot, offset in ((first, 0), (second, 32)):
        code.extend(push(slot) + b"\x54" + push(offset) + b"\x52")
    code.extend(bytes.fromhex("60406000f3"))
    expected = b"".join(v.to_bytes(32, "big") for v in values[1:])
    gas = 2*22100 + 100 + 18 + 2*109 + memory_cost(64) + 6
    return bytes(code), expected, gas


def deploy(value, salt):
    # The old fixture labels opcode 0x52 as MSTORE8. Use the correct
    # single-byte store to reproduce the intended byte sequence.
    runtime = push(value) + bytes.fromhex("60005260206000f3")
    size = len(runtime)
    init = push(size) + push(12) + push(0) + b"\x39" + push(size) + push(0) + b"\xf3" + runtime
    code = b"".join(push(byte) + push(i) + b"\x53" for i, byte in enumerate(init))
    # Leave the destination range for EXTCODECOPY under the CREATE
    # operands, so the new address is its first argument.
    code += push(size) + push(0) + push(0)
    if salt is not None:
        code += push(salt)
    code += push(len(init)) + push(0) + push(0) + (b"\xf0" if salt is None else b"\xf5")
    code += b"\x3c" + push(size) + push(0) + b"\xf3"
    words = (len(init) + 31)//32
    copied = (size + 31)//32
    init_gas = 18 + 3*copied + memory_cost(size)
    create = 32000 + 2*words + (3 + 6*words if salt is not None else 0)
    cost = 9*len(init) + memory_cost(len(init)) + 18 + create + init_gas + 200*size
    return code, runtime, cost + 100 + 3*copied + 6


class Recovered(unittest.TestCase):
    def test_original_eip2929_reads_and_writes(self):
        program, gas = multiple_slots([0, 1, 100, 0xFFFF, MASK], 0xDEADBEEF)
        self.assertEqual(gas, 6*2100 + 5*100 + 11*5 + 6)
        self.assertEqual(execute(program), (True, 21_000 + gas, b""))
        code, output, gas = overwrite(1, 2, (0x42, 0x43, 0x44))
        self.assertEqual(execute(code), (True, 21_000 + gas, output))

    def test_generated_eip2929_accesses(self):
        rng = random.Random(0x92947756)
        for i in range(80):
            width = (1, 5, 7, 8, 9, 63, 64, 65)[i % 8]
            keys = [rng.getrandbits(256) for _ in range(width+1)]
            code, gas = multiple_slots(keys[:-1], keys[-1])
            with self.subTest(i=i):
                self.assertEqual(execute(code), (True, 21_000 + gas, b""))
                values = [rng.getrandbits(256) or 1 for _ in range(3)]
                code, output, gas = overwrite(keys[0], keys[-1], values)
                self.assertEqual(execute(code), (True, 21_000 + gas, output))

    def test_constructor_code_roundtrip(self):
        rng = random.Random(0x8229A2E0)
        for width in range(1, 33):
            value = 0x42 if width == 1 else (1 << (8*width-1)) | rng.getrandbits(8*width-1)
            for salt in (None, 0x123456789ABCDEF):
                code, runtime, gas = deploy(value, salt)
                with self.subTest(width=width, salt=salt):
                    self.assertEqual(execute(code), (True, 21_000 + gas, runtime))

    def test_cli_recovered_workloads(self):
        for count in (5, 64, 256):
            code, gas = multiple_slots(list(range(count)), MASK)
            elapsed = check(self, code, b"", gas, repeats=5)
            print(f"SLOAD unique={count+1} warm={count} ns_per_tx={elapsed}")
        check(self, *overwrite(1, 2, (0x42, 0x43, 0x44)), repeats=5)
        for value in (0x42, MASK):
            for salt in (None, 0x123456789ABCDEF):
                check(self, *deploy(value, salt), repeats=5)


if __name__ == "__main__":
    unittest.main()
