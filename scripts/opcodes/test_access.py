"""Access-list and destruction records, CALL range admission and failed transfers."""

import ctypes as c
import random
import unittest
from contextlib import ExitStack

from native import Address, CALLER, GAS, TARGET, Word, call, library, machine
from test_calls import ADDRESS, CALL, CALLCODE, CHILD, KINDS, install, invoke
from test_create import account
from test_forks import CANCUN, SHANGHAI, destruct
from test_receipts import submit
from test_state import required, word
from transactions import MASK, check, push


class StorageAccess(c.Structure):
    _fields_ = [("address", Address), ("slot", Word)]


class Destruction(c.Structure):
    _fields_ = [("contract", Address), ("beneficiary", Address)]


def addresses(row):
    ptr = c.cast(row.accessed_addresses, c.POINTER(Address))
    return [bytes(ptr[i]) for i in range(row.accessed_addresses_len)]


def slots(row):
    ptr = c.cast(row.accessed_storage, c.POINTER(StorageAccess))
    return [(bytes(ptr[i].address), int.from_bytes(bytes(ptr[i].slot), "big"))
            for i in range(row.accessed_storage_len)]


def destructions(row):
    ptr = c.cast(row.selfdestructs, c.POINTER(Destruction))
    return [(bytes(ptr[i].contract), bytes(ptr[i].beneficiary)) for i in range(row.selfdestructs_len)]


def reads(keys, accounts, revert):
    code, cost = bytearray(), 0
    for values, op, cold in [(keys, 0x54, 2100), (accounts, 0x31, 2600)]:
        seen = set()
        for value in values:
            code.extend(push(value) + bytes([op, 0x50]))
            cost += 5 + (100 if value in seen else cold)
            seen.add(value)
    code.extend(push(0) + push(0) + (b"\xfd" if revert else b"\xf3"))
    return bytes(code), cost + 6


def output():
    return push(0) + b"\x52" + push(32) + push(0) + b"\xf3"


class Access(unittest.TestCase):
    def test_read_sets_and_reversion(self):
        rng = random.Random(0xA4209FFE)
        for i in range(96):
            inputs = [0, MASK] + [rng.getrandbits(256) for _ in range(10)]
            targets = [ADDRESS + j for j in range(12)]
            keys = inputs + rng.choices(inputs, k=20)
            accounts = targets + rng.choices(targets, k=20)
            rng.shuffle(keys)
            rng.shuffle(accounts)
            revert = bool(i % 2)
            code, gas = reads(keys, accounts, revert)
            with self.subTest(i=i), machine(code) as handle, ExitStack() as owned:
                row = submit(owned, handle)
                self.assertEqual((row.success, GAS-row.gas_left), (not revert, 21_000+gas))
                base = [bytes(CALLER), bytes(TARGET)] + [j.to_bytes(20, "big") for j in range(11)]
                extra = [a.to_bytes(20, "big") for a in targets]
                self.assertCountEqual(addresses(row), base if revert else base + extra)
                expected = [(bytes(TARGET), key) for key in inputs]
                self.assertCountEqual(slots(row), [] if revert else expected)
                if i < 2:
                    check(self, code, b"", gas, success=not revert, repeats=5)

    def test_destruction_receipts(self):
        rng = random.Random(0xA8213AAD)
        for i in range(48):
            recipient = Address.from_buffer_copy(rng.randbytes(20))
            for fork in (SHANGHAI, CANCUN):
                with self.subTest(i=i, fork=fork), machine(destruct(recipient), fork) as handle, ExitStack() as owned:
                    required(library().guillotine_set_balance(handle, TARGET, word(7)))
                    row = submit(owned, handle)
                    self.assertEqual((row.success, GAS-row.gas_left), (True, 53_603))
                    expected = [(bytes(TARGET), bytes(recipient))]
                    self.assertEqual(destructions(row), expected if fork == SHANGHAI else [])
                    self.assertIn(bytes(recipient), addresses(row))
                    self.assertEqual(account(handle, recipient)[1], 7)

    def test_empty_call_ranges(self):
        rng = random.Random(0x9637EB56)
        for kind in KINDS:
            for i in range(32):
                offset = MASK if i < 4 else rng.randrange(1 << 64, MASK)
                in_len, out_len = i & 1, (i >> 1) & 1
                args = [out_len, offset, in_len, offset]
                if kind in (CALL, CALLCODE):
                    args.append(0)
                args.extend([ADDRESS, MASK])
                code = b"".join(map(push, args)) + bytes([kind]) + output()
                with self.subTest(kind=kind, i=i), machine(code) as handle:
                    install(handle, b"\x00")
                    valid = not (in_len or out_len)
                    data = bytes(word(1)) if valid else b""
                    cost = 2600 + 3*len(args) + 15
                    self.assertEqual(call(handle), (valid, 21_000+cost if valid else GAS, data))
                    if i < 2:
                        check(self, code, data, cost if valid else 0x1000000-21_000,
                              success=valid, contracts=[(CHILD, b"\x00")])

    def test_failed_call_value(self):
        for kind in (CALL, CALLCODE):
            for existing in (False, True):
                code, setup = invoke(kind, value=7)
                code += output()
                with self.subTest(kind=kind, existing=existing), machine(code) as handle:
                    if existing:
                        install(handle, b"\x00")
                    # The value charge and access fee apply. Unused forwarded
                    # gas and the stipend come back to the calling frame.
                    charge = 25_000 if kind == CALL and not existing else 0
                    cost = setup + 2600 + 9000 - 2300 + charge + 15
                    self.assertEqual(call(handle), (True, 21_000+cost, bytes(32)))
                    self.assertEqual(account(handle, TARGET)[1], 0)
                    self.assertEqual(account(handle, CHILD)[1], 0)
                    contracts = [(CHILD, b"\x00")] if existing else []
                    check(self, code, bytes(32), cost, contracts=contracts)


if __name__ == "__main__":
    unittest.main()
