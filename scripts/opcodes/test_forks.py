"""Fork activation boundaries and effects on subsequent transactions."""

import random
import unittest

from native import CALLER, GAS, TARGET, call, execute, library, machine
from test_calls import CALLCODE, CHILD, DELEGATE, KINDS, STATIC, install, invoke
from test_context import inspect_context
from test_create import account, factory
from test_state import observe, required, word
from transactions import MASK, check, push

SHANGHAI, CANCUN, PRAGUE, OSAKA = FORKS = (15, 16, 17, 18)


def destruct(address):
    return push(int.from_bytes(bytes(address), "big")) + b"\xff"


def transient(key, values):
    out = bytearray()
    code = bytearray()
    for i, value in enumerate([0] + values):
        if i:
            code.extend(push(value) + push(key) + b"\x5d")
        code.extend(push(key) + b"\x5c" + push(i*32) + b"\x52")
        out.extend(bytes(word(value)))
    code.extend(push(len(out)) + push(0) + b"\xf3")
    return bytes(code), bytes(out), (len(values)+1)*112 + len(values)*106 + 6


class Forks(unittest.TestCase):
    def test_opcode_activation(self):
        for fork in FORKS:
            vectors = [
                (SHANGHAI, b"\x5f", 2),
                (CANCUN, push(0) + b"\x49", 6),
                (CANCUN, b"\x4a", 2),
                (CANCUN, push(1) + b"\x5c", 103),
                (CANCUN, push(1) + push(2) + b"\x5d", 106),
                (CANCUN, push(0)*3 + b"\x5e", 12),
                (OSAKA, push(1) + b"\x1e", 8),
            ]
            for first, code, price in vectors:
                with self.subTest(fork=fork, code=code):
                    expected = (True, 21_000 + price, b"") if fork >= first else (False, GAS, b"")
                    self.assertEqual(execute(code, fork=fork), expected)

    def test_generated_clz(self):
        rng = random.Random(0x64A11238)
        for count in range(257):
            value = (1 << (255-count)) | rng.getrandbits(255-count) if count < 256 else 0
            code, output, price = inspect_context([(push(value) + b"\x1e", count, 8)])
            with self.subTest(count=count):
                self.assertEqual(execute(code, fork=OSAKA), (True, 21_000 + price, output))

    def test_generated_calldata_floor(self):
        rng = random.Random(0x2D6D233B)
        for i in range(128):
            data = bytes(rng.choice([0, 1, rng.getrandbits(8)]) for _ in range(rng.randrange(128)))
            tokens = len(data) + 3 * (len(data)-data.count(0))
            pushes = rng.randrange(512)
            code = b"\x5f" * pushes + b"\x00"
            for fork in FORKS:
                cost = 4*tokens + 2*pushes
                if fork >= PRAGUE:
                    cost = max(cost, 10*tokens)
                with self.subTest(i=i, fork=fork):
                    self.assertEqual(execute(code, data, fork=fork), (True, 21_000 + cost, b""))

    def test_transient_reset(self):
        rng = random.Random(0x98BFC196)
        for i in range(96):
            key = rng.getrandbits(256)
            code, output, price = transient(key, [rng.getrandbits(256) for _ in range(rng.randint(2, 20))])
            with self.subTest(i=i), machine(code) as handle:
                required(library().guillotine_set_storage(handle, TARGET, word(key), word(MASK)))
                for simulate in (False, True, False):
                    self.assertEqual(call(handle, simulate=simulate), (True, 21_000 + price, output))
                    self.assertEqual(observe(handle, key)[0], MASK)

    def test_nested_transient_rollback(self):
        rng = random.Random(0xC4674582)
        for kind in KINDS:
            for i in range(32):
                key, old, value = (rng.getrandbits(256) for _ in range(3))
                revert = bool(i % 2)
                child = push(value) + push(key) + b"\x5d" + push(0) + push(0)
                child += b"\xfd" if revert else b"\xf3"
                args, setup = invoke(kind)
                code = push(old) + push(key) + b"\x5d" + args + push(0) + b"\x52"
                code += push(key) + b"\x5c" + push(32) + b"\x52" + push(64) + push(0) + b"\xf3"
                ok = kind != STATIC and not revert
                visible = ok and kind in (DELEGATE, CALLCODE)
                cost = 106 + setup + 2600 + (80_000 if kind == STATIC else 112) + 127
                output = bytes(word(int(ok))) + bytes(word(value if visible else old))
                with self.subTest(kind=kind, i=i), machine(code) as handle:
                    install(handle, child)
                    self.assertEqual(call(handle), (True, 21_000 + cost, output))
                    if i < 2:
                        check(self, code, output, cost, contracts=[(CHILD, child)])

    def test_selfdestruct_existing(self):
        rng = random.Random(0x3B08736C)
        for fork in FORKS:
            for recipient in (CALLER, TARGET, CHILD):
                for amount in [0, 1, 2**128] + [rng.getrandbits(255) for _ in range(5)]:
                    code = destruct(recipient)
                    cold = recipient is CHILD
                    gas = 26_003 + 2600*cold + 25_000*int(cold and amount > 0)
                    with self.subTest(fork=fork, recipient=bytes(recipient), amount=amount), machine(code, fork) as handle:
                        required(library().guillotine_set_balance(handle, TARGET, word(amount)))
                        required(library().guillotine_set_storage(handle, TARGET, word(7), word(23)))
                        self.assertEqual(call(handle), (True, gas, b""))
                        survives = fork >= CANCUN
                        kept = amount if survives and recipient is TARGET else 0
                        self.assertEqual(account(handle, TARGET), (0, kept, code if survives else b""))
                        self.assertEqual(observe(handle, 7)[0], 23 if survives else 0)
                        if recipient is not TARGET:
                            self.assertEqual(account(handle, recipient)[1], amount)

    def test_selfdestruct_during_creation(self):
        init = destruct(TARGET)
        for fork in FORKS:
            with self.subTest(fork=fork), machine(factory(False, 0, 7), fork) as handle:
                required(library().guillotine_set_balance(handle, CALLER, word(7)))
                ok, gas, output = call(handle, init, value=7)
                intrinsic = 21_000 + sum(16 if b else 4 for b in init)
                self.assertEqual((ok, gas), (True, intrinsic + 42 + 6 + 32_002 + 5003))
                self.assertEqual(account(handle, TARGET)[1], 7)
                self.assertEqual(len(output), 64)
                self.assertTrue(any(output[12:32]))
                created = type(TARGET).from_buffer_copy(output[12:32])
                self.assertEqual(account(handle, created), (0, 0, b""))

    def test_cli_forks(self):
        values = [0, 1, MASK] + [1 << i for i in range(256)]
        code, output, gas = inspect_context([(push(v) + b"\x1e", 256-v.bit_length(), 8) for v in values])
        check(self, code, output, gas, repeats=5, fork="OSAKA")
        check(self, code, b"", 0x1000000 - 21_000, success=False)
        for fork in ("CANCUN", "OSAKA"):
            data = bytes(range(256))
            extra = 6*(1 + 255*4) if fork == "OSAKA" else 0
            check(self, b"\x00", b"", extra, data=data, fork=fork)
            check(self, *transient(MASK, values[:20]), repeats=3, fork=fork)
            check(self, destruct(CHILD), b"", 32_603, value=7, fork=fork)


if __name__ == "__main__":
    unittest.main()
