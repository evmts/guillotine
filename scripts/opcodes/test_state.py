"""Cancun transaction state, SSTORE metering, commit and rollback."""

import ctypes as c
import itertools
import random
import unittest

from native import CALLER, TARGET, Word, buffer, call, library, machine
from transactions import MASK, check, push

SEED = 0xC81AE52B


def word(value):
    return buffer(value.to_bytes(32, "big"))


def required(success):
    if not success:
        raise RuntimeError(library().guillotine_get_last_error())


def observe(handle, key):
    lib = library()
    stored, sender, recipient, nonce = Word(), Word(), Word(), c.c_uint64()
    required(lib.guillotine_get_storage(handle, TARGET, word(key), stored))
    required(lib.guillotine_get_balance(handle, CALLER, sender))
    required(lib.guillotine_get_balance(handle, TARGET, recipient))
    required(lib.guillotine_get_nonce(handle, CALLER, c.byref(nonce)))
    return tuple(int.from_bytes(bytes(w), "big") for w in (stored, sender, recipient)) + (nonce.value,)


def transaction(key, writes, revert):
    code = b"".join(push(value) + push(key) + b"\x55" for value in writes)
    # Read back the warm slot in the same call even when it will be reverted.
    code += push(key) + b"\x54" + push(0) + b"\x52" + push(32) + push(0)
    return code + (b"\xfd" if revert else b"\xf3")


def metered(original, writes, revert):
    # First access is cold. Subsequent SSTOREs and the output SLOAD are warm.
    # Six gas per pair of pushes. Readback and output cost 100 + 4*3 + 3 + 3.
    gas = 21_000 + 2_100 + 6 * len(writes) + 118
    current, refund = original, 0
    for value in writes:
        clean_change = original == current and current != value
        gas += (20_000 if original == 0 else 2_900) if clean_change else 100
        if original != 0:
            refund += 4_800 * (int(value == 0) - int(current == 0))
        if original == value and current != original:
            refund += 2_800 if original else 19_900
        current = value
    return gas if revert else gas - min(refund, gas // 5)


class Storage(unittest.TestCase):
    def exercise(self, key, old, writes, revert, value, nonce):
        lib = library()
        with machine(transaction(key, writes, revert)) as handle:
            required(lib.guillotine_set_balance(handle, CALLER, word(10**18)))
            required(lib.guillotine_set_balance(handle, TARGET, word(10)))
            required(lib.guillotine_set_nonce(handle, CALLER, nonce))
            required(lib.guillotine_set_storage(handle, TARGET, word(key), word(old)))
            # A neighboring slot cannot be changed by a successful or failed write.
            other = key ^ 1
            required(lib.guillotine_set_storage(handle, TARGET, word(other), word(MASK)))
            sender, recipient = 10**18, 10
            for simulation in (True, False, False):
                before = (old, sender, recipient, nonce)
                self.assertEqual(observe(handle, key), before)
                gas = metered(old, writes, revert)
                receipt = call(handle, simulate=simulation, value=value)
                self.assertEqual(receipt, (not revert, gas, writes[-1].to_bytes(32, "big")))
                if not simulation:
                    nonce += 1
                    if not revert:
                        old, sender, recipient = writes[-1], sender - value, recipient + value
                self.assertEqual(observe(handle, key), (old, sender, recipient, nonce))
                self.assertEqual(observe(handle, other)[0], MASK)

    def test_equalities_and_zero(self):
        for old in (0, 1):
            for writes in itertools.product(range(3), repeat=3):
                for revert in (False, True):
                    with self.subTest(old=old, writes=writes, revert=revert):
                        self.exercise(0, old, writes, revert, 7, 0)

    def test_generated_storage(self):
        rng = random.Random(SEED)
        for i in range(192):
            key = rng.getrandbits(256)
            old = rng.choice([0, MASK, rng.getrandbits(256)])
            values = [0, old, rng.getrandbits(256), rng.getrandbits(256)]
            writes = rng.choices(values, k=rng.randint(1, 12))
            with self.subTest(seed=SEED, i=i):
                self.exercise(key, old, writes, bool(rng.getrandbits(1)), rng.randrange(100), rng.getrandbits(32))

    def test_cli_refunds_and_rollback(self):
        # Literal expected totals include the cap, the cold surcharge and output.
        key = MASK - 1
        for old, writes, gas in [(0, [1], 43_224), (1, [2], 26_124), (1, [0], 21_324),
                                 (0, [1, 0], 34_664), (1, [0, 1], 23_430)]:
            for revert in (False, True):
                with self.subTest(old=old, writes=writes, revert=revert):
                    expected = metered(old, writes, revert)
                    if not revert:
                        self.assertEqual(expected, gas)
                    ns = check(self, transaction(key, writes, revert), writes[-1].to_bytes(32, "big"),
                               expected - 21_000, success=not revert, storage=[(key, old)], value=7, repeats=3)
                    self.assertGreater(ns, 0)

    def test_sentry_and_cold_storage_boundary(self):
        # The two PUSHes leave either 2300 or 2301 gas at the SSTORE sentry.
        with machine(push(0) + push(0) + b"\x55\x00") as handle:
            self.assertEqual(call(handle, gas=23_306), (False, 23_306, b""))
            self.assertEqual(call(handle, gas=23_307), (True, 23_206, b""))


if __name__ == "__main__":
    unittest.main()
