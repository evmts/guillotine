"""Check the decoder across historical SnailTracer jumps and wide PUSHes."""

import random
import unittest

from native import GAS, execute
from test_bytecode import landing
from test_inspection import padded
from transactions import MASK, ROOT, check, memory_cost, push


def fixture(name):
    return bytes.fromhex((ROOT / "fixtures/snailtracer" / (name+".txt")).read_text())


def destinations(code):
    # A byte-by-byte reference independent of the iterator's PC increments.
    remaining = 0
    for index, byte in enumerate(code):
        if remaining:
            remaining -= 1
        elif 0x60 <= byte <= 0x7F:
            remaining = byte - 0x5F
        elif byte == 0x5B:
            yield index


def jump(runtime, position, valid):
    # Replace two PUSH1 instructions with PUSH2 and JUMP. Preserve every
    # following instruction boundary up to the target, including PUSH data.
    assert runtime[:4] == bytes.fromhex("60806040")
    prefix = padded(position, 2) + b"\x56"
    if valid:
        return prefix + runtime[4:position] + landing()
    return prefix + runtime[4:]


def divisions(width, count):
    # Preserve the original PUSH32(-8), PUSH1(3), SDIV. Store both
    # operand orders, then expose PC so even zero quotients check width.
    code = bytearray()
    expected = bytearray()
    for i in range(count):
        operand = padded(3, width)
        for pair, result in ((push(MASK-7)+operand, 0), (operand+push(MASK-7), MASK-1)):
            code.extend(pair + b"\x05" + push(len(expected)) + b"\x52")
            expected.extend(result.to_bytes(32, "big"))
    pc = len(code)
    code.extend(b"\x58" + push(len(expected)) + b"\x52")
    expected.extend(pc.to_bytes(32, "big"))
    code.extend(push(len(expected)) + push(0) + b"\xf3")
    return bytes(code), bytes(expected), count*34 + 8 + 6 + memory_cost(len(expected))


class Iteration(unittest.TestCase):
    def test_deployment_and_runtime_views(self):
        constructor = fixture("bytecode")
        runtime = fixture("deployed_bytecode")
        clean = fixture("deployed_clean")
        self.assertEqual(runtime, constructor[32:])
        self.assertEqual(runtime, fixture("runtime_correct"))
        self.assertEqual(clean, runtime[:-2-int.from_bytes(runtime[-2:], "big")])
        gas = 51 + 3*((len(runtime)+31)//32) + memory_cost(len(runtime))
        self.assertEqual(execute(constructor), (True, 21_000+gas, runtime))
        for view in (runtime, clean):
            self.assertNotIn(0x2E0, destinations(view))
            self.assertEqual(execute(jump(view, 0x2E0, False)), (False, GAS, b""))

    def test_generated_runtime_landings(self):
        rng = random.Random(0x5B71A67B)
        for name in ("deployed_bytecode", "deployed_clean"):
            runtime = fixture(name)
            targets = set(destinations(runtime))
            for positions in (sorted(targets), sorted(set(range(4, len(runtime))) - targets)):
                for pos in rng.sample(positions, 24):
                    valid = pos in targets
                    expected = (True, 21_029, (pos+1).to_bytes(32, "big")) if valid else (False, GAS, b"")
                    with self.subTest(name=name, pos=pos):
                        self.assertEqual(execute(jump(runtime, pos, valid)), expected)

    def test_push32_sdiv_and_pc(self):
        for width in range(1, 33):
            program, output, gas = divisions(width, 1)
            with self.subTest(width=width):
                self.assertEqual(execute(program), (True, 21_000 + gas, output))

    def test_cli_iteration(self):
        runtime = fixture("deployed_bytecode")
        check(self, jump(runtime, 0x2E0, False), b"", 0x1000000-21_000, success=False, repeats=5)
        for target in (min(destinations(runtime)), max(destinations(runtime))):
            check(self, jump(runtime, target, True), (target+1).to_bytes(32, "big"), 29, repeats=5)
        for width, count in ((1, 1), (1, 128), (32, 128)):
            program, output, gas = divisions(width, count)
            elapsed = check(self, program, output, gas, repeats=5)
            print(f"PUSH{width} bytes={len(program)} ns_per_tx={elapsed}")


if __name__ == "__main__":
    unittest.main()
