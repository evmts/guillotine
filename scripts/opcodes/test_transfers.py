"""Exercise all sender, recipient and beneficiary address partitions."""

import random
import unittest

from native import CALLER, TARGET, call, library, machine
from test_admission import block, submit, transaction
from test_calls import CHILD
from test_create import account
from test_state import observe, required, word
from transactions import MASK, check

# Each account is an independently queried SDK address. The same index
# in more than one role means the same underlying account.
ACCOUNTS = (CALLER, TARGET, CHILD)
ROLES = [(1, 2), (0, 2), (1, 0), (1, 1), (0, 0)]
WRITE = bytes.fromhex("600160005500")


def funds(handle):
    return tuple(account(handle, address)[:2] for address in ACCOUNTS)


def seed(handle, amounts):
    for address, amount in zip(ACCOUNTS, amounts):
        required(library().guillotine_set_balance(handle, address, word(amount)))


class Transfers(unittest.TestCase):
    def test_alias_partitions(self):
        rng = random.Random(0x33CD1BDA)
        for to, miner in ROLES:
            for i in range(24):
                base, tip = rng.getrandbits(32), rng.getrandbits(32)
                amount = rng.getrandbits(128) if i else 0
                price = tip + base
                funded = 100_000*price + amount
                start = [funded, rng.getrandbits(128), rng.getrandbits(128)]
                info = block(base)
                info.coinbase = ACCOUNTS[miner]
                # The sender cannot carry code on self-transfer. The SDK
                # opens an outer snapshot even for plain EOA transfers.
                code = b"\x00" if to and i % 2 else b""
                with self.subTest(to=to, miner=miner, i=i), machine(code, 17, info) as handle:
                    seed(handle, start)
                    tx = transaction(0, 100_000, amount, price, tip)
                    tx.to = ACCOUNTS[to]
                    self.assertEqual(submit(handle, tx), (True, 21_000, b""))
                    expected = start.copy()
                    expected[0] -= amount + 21_000*price
                    expected[to] += amount
                    expected[miner] += 21_000*tip
                    self.assertEqual(funds(handle), tuple((int(j == 0), v) for j, v in enumerate(expected)))
                    self.assertEqual(sum(start)-sum(expected), 21_000*base)

    def test_credit_overflow_rolls_back(self):
        # Failure at the final fee credit must undo the nonce, payment,
        # refund and storage write. Retry on the exact representable edge.
        for code, used in [(b"", 21_000), (WRITE, 43_106)]:
            for miner in (1, 2):
                info = block(1)
                info.coinbase = ACCOUNTS[miner]
                with self.subTest(code=code, miner=miner), machine(code, 17, info) as handle:
                    amounts = [500_000, 0, 0]
                    amounts[miner] = MASK - 2*used - 7*(miner == 1) + 1
                    seed(handle, amounts)
                    before = funds(handle)
                    tx = transaction(0, 100_000, 7, 3, 2)
                    self.assertIn(b"HostFailure", submit(handle, tx))
                    self.assertEqual(funds(handle), before)
                    self.assertEqual(observe(handle, 0)[0], 0)
                    amounts[miner] -= 1
                    seed(handle, amounts)
                    self.assertEqual(submit(handle, tx), (True, used, b""))
                    amounts[0] -= 7 + 3*used
                    amounts[1] += 7
                    amounts[miner] += 2*used
                    self.assertEqual(funds(handle), tuple((int(j == 0), v) for j, v in enumerate(amounts)))
                    self.assertEqual(observe(handle, 0)[0], int(bool(code)))

    def test_exact_beneficiary_credit_limit(self):
        # Run independently of the failed-credit retry to tell failures
        # in the boundary itself from stale state left by rejection.
        for code, used in [(b"", 21_000), (WRITE, 43_106)]:
            for miner in (1, 2):
                info = block(1)
                info.coinbase = ACCOUNTS[miner]
                with self.subTest(code=code, miner=miner), machine(code, 17, info) as handle:
                    amounts = [500_000, 0, 0]
                    amounts[miner] = MASK - 2*used - 7*(miner == 1)
                    seed(handle, amounts)
                    tx = transaction(0, 100_000, 7, 3, 2)
                    self.assertEqual(submit(handle, tx), (True, used, b""))
                    self.assertEqual(funds(handle)[miner][1], MASK)
                    self.assertEqual(observe(handle, 0)[0], int(bool(code)))

    def test_recipient_boundary(self):
        rng = random.Random(0x1138255C)
        for i in range(48):
            amount = 1 if not i else rng.randrange(1, MASK)
            for overflow in (False, True):
                before = MASK - amount + int(overflow)
                with self.subTest(i=i, overflow=overflow), machine(b"\x00") as handle:
                    seed(handle, [amount, before, 0])
                    ok, _, output = call(handle, value=amount)
                    self.assertEqual((ok, output), (not overflow, b""))
                    self.assertEqual(funds(handle)[0][1], amount if overflow else 0)
                    self.assertEqual(funds(handle)[1], (0, before if overflow else MASK))

    def test_cli_payment_visibility(self):
        # Read the live balance before either persisting or rolling back a
        # write to slot zero. The CLI exercises the ordinary sender path.
        for revert in (True, False):
            for amount in (0, 1, 1 << 64):
                code = WRITE[:-1] + bytes.fromhex("4760005260206000") + (b"\xfd" if revert else b"\xf3")
                check(self, code, bytes(word(amount)), 22_126, value=amount, success=not revert)


if __name__ == "__main__":
    unittest.main()
