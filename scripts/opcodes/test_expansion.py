"""Marginal memory gas at byte, word and quadratic-cost boundaries."""

import random
import unittest

from native import execute
from transactions import check, memory_cost, push


def stores(writes):
    return b"".join(push(0xA5) + push(end - width) + (b"\x53" if width == 1 else b"\x52")
                    for end, width in writes)


def measured(writes):
    # Measure the stores with GAS, then read MSIZE before constructing
    # either output word. The second GAS charges itself before sampling.
    code = b"\x5a" + stores(writes) + bytes.fromhex("5a90035960205260005260406000f3")
    end = max((end for end, _ in writes), default=0)
    size = (end + 31) // 32 * 32
    gas = 9 * len(writes) + memory_cost(end) + 2
    output = gas.to_bytes(32, "big") + size.to_bytes(32, "big")
    return code, output, 30 + 9 * len(writes) + memory_cost(max(end, 64))


class Expansion(unittest.TestCase):
    def test_exact_store_budget(self):
        for words in (1, 2, 22, 23, 31, 32, 33, 127, 128, 255, 256, 257, 511, 512, 513, 4096, 32768):
            for width in (1, 32):
                for end in (32 * words - 1, 32 * words, 32 * words + 1):
                    if end < width:
                        continue
                    with self.subTest(width=width, end=end):
                        code = stores([(end, width)]) + b"\x00"
                        gas = 21_009 + memory_cost(end)
                        self.assertEqual(execute(code, gas=gas), (True, gas, b""))
                        self.assertEqual(execute(code, gas=gas-1), (False, gas-1, b""))

    def test_generated_store_sequences(self):
        rng = random.Random(0x070FD3FA)
        for i in range(160):
            writes = []
            for _ in range(i % 32):
                width = rng.choice((1, 32))
                end = rng.choice((32, 33, 704, 705, 4096, 4097, rng.randrange(32, 131072)))
                writes.append((end, width))
            code, output, gas = measured(writes)
            with self.subTest(i=i):
                self.assertEqual(execute(code), (True, 21_000 + gas, output))

    def test_cli_ramp_and_reuse(self):
        for count in (1, 32, 256, 1024):
            ramp = [(32 * (i + 1), 1 if i % 2 else 32) for i in range(count)]
            for order, writes in (("grow", ramp), ("reuse", ramp[::-1])):
                code, output, gas = measured(writes)
                elapsed = check(self, code, output, gas, repeats=5)
                print(f"MSTORE order={order} writes={count} ns_per_tx={elapsed}")


if __name__ == "__main__":
    unittest.main()
