"""Top-level transaction admission, gas settlement and sender accounting."""

import ctypes as c
import random
import unittest

from native import CALLER, GAS, TARGET, Word, cli, library, machine
from test_calls import CHILD
from test_context import inspect_context
from test_state import observe, required, word
from transactions import MASK, check, run


def transaction(nonce, gas, value, maximum, tip):
    return cli.TxParamsFFI(tx_type=0 if tip is None else 2, from_addr=CALLER, to=TARGET,
                           has_to=True, has_nonce=True, nonce=nonce, gas_limit=gas, value=word(value),
                           gas_price=word(maximum if tip is None else 0),
                           max_fee_per_gas=word(maximum), has_max_fee=tip is not None,
                           max_priority_fee_per_gas=word(tip or 0))


def block(base):
    return cli.BlockInfoFFI(number=1, chain_id=1, gas_limit=GAS, base_fee=base, coinbase=CHILD)


def submit(handle, tx):
    lib = library()
    ptr = lib.guillotine_execute_tx(handle, c.byref(tx))
    if not ptr:
        return lib.guillotine_get_last_error()
    try:
        row = ptr.contents
        return row.success, tx.gas_limit - row.gas_left, bytes(row.output[:row.output_len])
    finally:
        lib.guillotine_free_result(ptr)


def balances(handle):
    tip = Word()
    required(library().guillotine_get_balance(handle, CHILD, tip))
    _, sender, target, nonce = observe(handle, 0)
    return sender, target, nonce, int.from_bytes(bytes(tip), "big")


class Admission(unittest.TestCase):
    def settle(self, base, maximum, tip, value, nonce, gas, outcome):
        price = maximum if tip is None else min(maximum, base+tip)
        if outcome == "plain":
            code, output, cost = b"", b"", 0
        else:
            code, output, cost = inspect_context([(b"\x3a", price, 2), (b"\x48", base, 2), (b"\x34", value, 2)])
            if outcome == "revert":
                code = code[:-1] + b"\xfd"
        ok = outcome != "revert"
        funded = maximum*gas + value
        with machine(code, block=block(base)) as handle:
            lib = library()
            required(lib.guillotine_set_nonce(handle, CALLER, nonce))
            required(lib.guillotine_set_balance(handle, CALLER, word(funded)))
            tx = transaction(nonce, gas, value, maximum, tip)
            used = 21_000 + cost
            self.assertEqual(submit(handle, tx), (ok, used, output))
            transfer = value if ok else 0
            funds = (funded - price*used - transfer, transfer, nonce+1, used*(price-base))
            self.assertEqual(balances(handle), funds)
            self.assertEqual(sum(funds[:2]) + funds[3] + base*used, funded)
            # The same signed envelope cannot consume the nonce twice.
            self.assertIn(b"NonceMismatch", submit(handle, tx))
            self.assertEqual(balances(handle), funds)

    def test_fee_boundaries(self):
        for outcome in ("plain", "return", "revert"):
            for base, maximum, tip in [(0, 0, None), (5, 5, None), (1, 5, 0), (1, 5, 2), (1, 5, 5)]:
                with self.subTest(outcome=outcome, base=base, maximum=maximum, tip=tip):
                    self.settle(base, maximum, tip, 17, 0, 21_000 if outcome == "plain" else 21_039, outcome)

    def test_generated_settlement(self):
        rng = random.Random(0xD51BF421)
        for i in range(192):
            base = rng.getrandbits(32)
            maximum = base + rng.getrandbits(32)
            tip = None if i % 2 else rng.randrange(maximum+1)
            outcome = ("plain", "return", "revert")[i%3]
            with self.subTest(i=i, outcome=outcome):
                self.settle(base, maximum, tip, rng.getrandbits(128), rng.getrandbits(63),
                            rng.randint(21_039, GAS), outcome)

    def test_preflight_rejections(self):
        cases = [
            ("GasBelowIntrinsic", 0, 20_999, 10, 2, 1_000_000),
            ("NonceMismatch", 1, 21_000, 10, 2, 1_000_000),
            ("NonceOverflow", (1 << 64)-1, 21_000, 10, 2, 1_000_000),
            ("InsufficientBalance", 0, 21_000, 10, 2, 210_016),
            ("PriorityFeeExceedsMaxFee", 0, 21_000, 10, 11, 1_000_000),
            ("MaxFeeBelowBaseFee", 0, 21_000, 4, 2, 1_000_000),
        ]
        for reason, nonce, limit, maximum, tip, amount in cases:
            with self.subTest(reason=reason, maximum=maximum), machine(b"\x00", block=block(5)) as handle:
                current = nonce if reason == "NonceOverflow" else 0
                required(library().guillotine_set_nonce(handle, CALLER, current))
                required(library().guillotine_set_balance(handle, CALLER, word(amount)))
                tx = transaction(nonce, limit, 17, maximum, tip)
                self.assertIn(reason.encode(), submit(handle, tx))
                self.assertEqual(balances(handle), (amount, 0, current, 0))

    def test_checked_upfront_cost(self):
        # The effective EIP-1559 price is only six in both dynamic cases.
        # The admission check must reserve at the cap, including value.
        for maximum, amount in [(MASK, 0), (MASK//21_000, 21_000)]:
            with self.subTest(maximum=maximum), machine(b"\x00", block=block(5)) as handle:
                required(library().guillotine_set_balance(handle, CALLER, word(MASK)))
                tx = transaction(0, 21_000, amount, maximum, 1)
                self.assertIn(b"InsufficientBalance", submit(handle, tx))
                self.assertEqual(balances(handle), (MASK, 0, 0, 0))

    def test_legacy_floor(self):
        with machine(b"\x00", block=block(5)) as handle:
            required(library().guillotine_set_balance(handle, CALLER, word(1_000_000)))
            tx = transaction(0, 21_000, 0, 4, None)
            self.assertIn(b"MaxFeeBelowBaseFee", submit(handle, tx))
            self.assertEqual(balances(handle), (1_000_000, 0, 0, 0))

    def test_cli_fee_fields(self):
        for value in (0, 17, 1<<64):
            with self.subTest(value=value):
                code, out, cost = inspect_context([(b"\x3a", 10**9, 2), (b"\x48", 10**9, 2), (b"\x34", value, 2)])
                check(self, code, out, cost, value=value, repeats=5)
                check(self, code[:-1]+b"\xfd", out, cost, value=value, repeats=5, success=False)

    def test_cli_overflow_rejection(self):
        with self.assertRaisesRegex(RuntimeError, "execute_tx"):
            run(b"\x00", value=MASK)


if __name__ == "__main__":
    unittest.main()
