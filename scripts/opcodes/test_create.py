"""CREATE and CREATE2 address, gas, constructor outcomes, nonce and ownership."""

import ctypes as c
import random
import unittest

from native import Address, Buffer, CALLER, GAS, TARGET, Word, call, execute, library, machine
from test_state import required, word
from transactions import MASK, check, memory_cost, push

RUNTIME = bytes.fromhex("602a60005260206000f3")
# Foundry cast compute-address, using the native and fixture factory
# addresses with nonces 0 and 1, or salt 0xff...ff and constructor(RUNTIME).
NATIVE = (0x523F99698E739F98664C3EB1967FE1D17F17A946, 0xB215656F97991AF503659E1165960F0B1CB41731)
CLI = (0x64C8D3F0EFB1410D7D1D1761F231D76C1035714A, 0x0868D0E0943EB106A172F60BCBB5C7E1D6DA1893)
SEED = 0xB7797C34


def constructor(code, revert=False):
    return (bytes([0x5F+len(code)]) + code + push(0) + b"\x52" +
            push(len(code)) + push(32-len(code)) + (b"\xfd" if revert else b"\xf3"))


def factory(create2, salt, amount, revert=False):
    code = b"\x36" + push(0) + push(0) + b"\x37"  # copy the constructor
    if create2:
        code += push(salt)
    code += b"\x36" + push(0) + push(amount) + (b"\xf5" if create2 else b"\xf0")
    code += push(0) + b"\x52\x3d" + push(32) + b"\x52" + push(64) + push(0)
    return code + (b"\xfd" if revert else b"\xf3")


def price(create2, init, runtime, revert):
    words = (len(init) + 31) // 32
    # Copy, stack setup, address and return-size output, expansion.
    overhead = 11 + 3*words + 8 + 3*create2 + 20 + memory_cost(max(64, len(init)))
    charge = 32_000 + (8 if create2 else 2)*words
    return overhead + charge + 18 + (0 if revert else 200*len(runtime))


def account(handle, address):
    lib = library()
    code, length = Buffer(), c.c_size_t()
    balance, nonce = Word(), c.c_uint64()
    required(lib.guillotine_get_nonce(handle, address, c.byref(nonce)))
    required(lib.guillotine_get_balance(handle, address, balance))
    required(lib.guillotine_get_code(handle, address, c.byref(code), c.byref(length)))
    try:
        data = bytes(code[:length.value]) if length.value else b""
        return nonce.value, int.from_bytes(bytes(balance), "big"), data
    finally:
        if length.value:
            lib.guillotine_free_code(code, length)


def failure_price(create2, init, limit, admitted):
    intrinsic = 21_000 + sum(16 if b else 4 for b in init)
    words = (len(init) + 31) // 32
    setup = 19 + 3 * (words + create2) + memory_cost(len(init))
    available = limit - intrinsic - setup - 32_000 - words * (8 if create2 else 2)
    # A precheck refusal returns all forwarded gas. Collision and invalid
    # runtime consume the forwarded part, leaving the EIP-150 reserve.
    remaining = available // 64 if admitted else available
    finish = 20 + memory_cost(max(len(init), 64)) - memory_cost(len(init))
    return limit - remaining + finish


class Creation(unittest.TestCase):
    def exercise(self, create2, runtime, salt, amount, nonce, inner, outer, pad, expected=None):
        parent = factory(create2, salt, amount, outer)
        init = constructor(runtime, inner) + pad
        with machine(parent) as handle:
            required(library().guillotine_set_balance(handle, CALLER, word(amount)))
            required(library().guillotine_set_nonce(handle, TARGET, nonce))
            ok, gas, output = call(handle, init, value=amount)
            self.assertEqual(ok, not outer)
            self.assertEqual(gas, 21_000 + sum(16 if b else 4 for b in init) + price(create2, init, runtime, inner))
            self.assertEqual(len(output), 64)
            address = int.from_bytes(output[:32], "big")
            self.assertEqual(output[32:], bytes(word(len(runtime) if inner else 0)))
            self.assertLess(address, 1 << 160)
            self.assertEqual(address == 0, inner)
            if expected is not None:
                self.assertEqual(address, 0 if inner else expected)
            self.assertEqual(account(handle, TARGET), (nonce + int(not outer), amount if inner and not outer else 0, parent))
            if address or expected:
                deployed = Address.from_buffer_copy((address or expected).to_bytes(20, "big"))
                actual = account(handle, deployed)
                self.assertEqual(actual, (0, 0, b"") if inner or outer else (1, amount, runtime))
                if runtime == RUNTIME and not (inner or outer):
                    self.assertEqual(call(handle, target=deployed), (True, 21_018, bytes(word(42))))

    def test_deploy_and_call(self):
        for create2 in (False, True):
            for inner in (False, True):
                for outer in (False, True):
                    with self.subTest(create2=create2, inner=inner, outer=outer):
                        self.exercise(create2, RUNTIME, MASK, 7, 0, inner, outer, b"", NATIVE[create2])

    def test_generated_deployments(self):
        rng = random.Random(SEED)
        for i in range(192):
            runtime = bytes([rng.randrange(0xEF)]) + rng.randbytes(rng.randrange(32))
            nonce = rng.choice([0, 1, 127, 128, 255, 256, rng.getrandbits(63)])
            with self.subTest(seed=SEED, i=i):
                self.exercise(bool(i & 1), runtime, rng.getrandbits(256), rng.getrandbits(64), nonce,
                              bool(i & 2), bool(i & 4), rng.randbytes(rng.randrange(128)))

    def test_cli_deploy(self):
        for create2 in (False, True):
            for inner in (False, True):
                with self.subTest(create2=create2, inner=inner):
                    init = constructor(RUNTIME, inner)
                    output = bytes(word(0 if inner else CLI[create2])) + bytes(word(len(RUNTIME) if inner else 0))
                    cost = price(create2, init, RUNTIME, inner)
                    check(self, factory(create2, MASK, 7), output, cost, data=init, value=7, repeats=3)

    def test_creation_failures(self):
        for create2 in (False, True):
            for failure in ("balance", "nonce", "collision", "prefix", "oversize"):
                parent = factory(create2, MASK, 1)
                with self.subTest(create2=create2, failure=failure), machine(parent) as handle:
                    init = constructor(RUNTIME)
                    if failure == "prefix":
                        init = constructor(b"\xef")
                    elif failure == "oversize":
                        init = push(24_577) + push(0) + b"\xf3"
                    nonce = (1 << 64)-1 if failure == "nonce" else 0
                    funded = int(failure != "balance")
                    admitted = failure not in ("balance", "nonce")
                    lib = library()
                    required(lib.guillotine_set_nonce(handle, TARGET, nonce))
                    required(lib.guillotine_set_balance(handle, TARGET, word(funded)))
                    deployed = Address.from_buffer_copy(NATIVE[create2].to_bytes(20, "big"))
                    if failure == "collision":
                        required(lib.guillotine_set_nonce(handle, deployed, 17))
                    gas = failure_price(create2, init, GAS, admitted)
                    self.assertEqual(call(handle, init), (True, gas, bytes(64)))
                    self.assertEqual(account(handle, TARGET), (nonce + int(admitted), funded, parent))
                    if failure == "collision":
                        self.assertEqual(account(handle, deployed), (17, 0, b""))

    def test_cli_collision(self):
        init = constructor(RUNTIME)
        intrinsic = 21_000 + sum(16 if b else 4 for b in init)
        for create2 in (False, True):
            with self.subTest(create2=create2):
                gas = failure_price(create2, init, 0x1000000, True) - intrinsic
                address = CLI[create2].to_bytes(20, "big")
                check(self, factory(create2, MASK, 0), bytes(64), gas, data=init, contracts=[(address, b"\x00")])

    def test_size_and_overhead(self):
        for create2 in (False, True):
            for size in (0, 1, 31, 32, 33, 49151, 49152, 49153):
                with self.subTest(create2=create2, size=size):
                    code = (push(1) if create2 else b"") + push(size) + push(MASK if not size else 0) + push(0)
                    code += b"\xf5" if create2 else b"\xf0"
                    overhead = (8 if create2 else 2) * ((size + 31) // 32)
                    gas = 21_000 + 9 + 3*create2 + memory_cost(size) + 32_000 + overhead
                    if size > 49152:
                        self.assertEqual(execute(code), (False, GAS, b""))
                    else:
                        self.assertEqual(execute(code, gas=gas), (True, gas, b""))
                        self.assertEqual(execute(code, gas=gas-1), (False, gas-1, b""))


if __name__ == "__main__":
    unittest.main()
