"""Compare native eth_call-style ephemeral views with committed execution."""

import random
import subprocess
import sys
import unittest
from time import perf_counter_ns

from native import Address, CALLER, TARGET, call, library, machine
from test_calls import ADDRESS, CALL, CHILD, invoke
from test_create import CLI, NATIVE, RUNTIME, account, constructor
from test_inspection import CODES
from test_state import required, word
from transactions import MASK, check, memory_cost, push


def payments(amounts, revert=False):
    # A first credit makes a previously absent account exist. Every later
    # payment sees it, so neither cold nor creation charges can recur.
    parent = bytearray()
    output = bytearray()
    cost, paid = 0, 0
    for i, amount in enumerate(amounts):
        send, setup = invoke(CALL, value=amount)
        paid += amount
        parent.extend(send + push(len(output)) + b"\x52")
        output.extend(bytes(word(1)))
        cost += setup + 9000 - 2300 + (27600 if i == 0 else 100) + 6
        for op, expected, fee in [(push(ADDRESS) + b"\x31", paid, 103),
                                   (push(ADDRESS) + b"\x3f", CODES[1][1], 103),
                                   (b"\x47", sum(amounts) - paid, 5)]:
            parent.extend(op + push(len(output)) + b"\x52")
            output.extend(bytes(word(expected)))
            cost += fee + 6
    parent.extend(push(len(output)) + push(0) + (b"\xfd" if revert else b"\xf3"))
    return bytes(parent), bytes(output), cost + 6 + memory_cost(len(output))


def factory(runtimes):
    # Keep a scratch word at offset 0. Each CREATE must observe the
    # preceding nonce increment and immediately expose its runtime code.
    code = bytearray()
    cost = 0
    for i, runtime in enumerate(runtimes):
        init = constructor(runtime)
        code.extend(push(int.from_bytes(init, "big")) + push(0) + b"\x52")
        code.extend(push(len(init)) + push(32-len(init)) + push(0) + b"\xf0")
        code.extend(b"\x80\x3b" + push(64*i + 64) + b"\x52" + push(64*i + 32) + b"\x52")
        cost += 9 + 9 + 32_002 + 18 + 200*len(runtime) + 3 + 100 + 12
    code.extend(push(64*len(runtimes)) + push(32) + b"\xf3")
    return bytes(code), cost + 6 + memory_cost(64*len(runtimes) + 32)


class Overlay(unittest.TestCase):
    def test_credits_are_visible_then_discarded(self):
        rng = random.Random(0x3EA19DA8)
        for i in range(80):
            amounts = [MASK] if i < 2 else [rng.randrange(1, 1 << 248) for _ in range(2 + i % 13)]
            revert = bool(i % 2)
            code, output, cost = payments(amounts, revert)
            with self.subTest(i=i), machine(code) as handle:
                required(library().guillotine_set_balance(handle, CALLER, word(sum(amounts))))
                base = [account(handle, a) for a in (CALLER, TARGET, CHILD)]
                expected = (not revert, 21_000+cost, output)
                for _ in range(2):
                    self.assertEqual(call(handle, simulate=True, value=sum(amounts)), expected)
                    self.assertEqual([account(handle, a) for a in (CALLER, TARGET, CHILD)], base)
                self.assertEqual(call(handle, value=sum(amounts)), expected)
                self.assertEqual(account(handle, CHILD), (0, 0 if revert else sum(amounts), b""))
                self.assertEqual(account(handle, CALLER)[1], sum(amounts) if revert else 0)

    def test_multiple_creations_restore_nonce_and_code(self):
        rng = random.Random(0xEA856163)
        for i in range(48):
            runtimes = [RUNTIME] + [b"\x00" + rng.randbytes(rng.randrange(20)) for _ in range(i % 12)]
            code, cost = factory(runtimes)
            nonce = rng.choice([0, 1, 127, 128, 255, 256, rng.getrandbits(63)]) if i else 0
            with self.subTest(i=i), machine(code) as handle:
                required(library().guillotine_set_nonce(handle, TARGET, nonce))
                ok, used, data = call(handle, simulate=True)
                self.assertEqual((ok, used, len(data)), (True, 21_000+cost, 64*len(runtimes)))
                self.assertEqual(call(handle, simulate=True), (ok, used, data))
                self.assertEqual(account(handle, TARGET), (nonce, 0, code))
                created = []
                for j, runtime in enumerate(runtimes):
                    start = j*64
                    address = data[start:start+32]
                    self.assertEqual(address[:12], bytes(12))
                    self.assertNotEqual(address, bytes(32))
                    self.assertNotIn(address, created)
                    created.append(address)
                    self.assertEqual(data[start+32:start+64], bytes(word(len(runtime))))
                    self.assertEqual(account(handle, Address.from_buffer_copy(address[12:])), (0, 0, b""))
                if nonce == 0:
                    self.assertEqual(created[0], bytes(word(NATIVE[0])))
                self.assertEqual(call(handle), (ok, used, data))
                self.assertEqual(account(handle, TARGET), (nonce+len(runtimes), 0, code))
                for address, runtime in zip(created, runtimes):
                    self.assertEqual(account(handle, Address.from_buffer_copy(address[12:])), (1, 0, runtime))

    def test_simulation_batch_cost(self):
        for count in (1, 8, 16, 32):
            code, cost = factory([bytes([0, i]) for i in range(count)])
            with self.subTest(count=count), machine(code) as handle:
                expected = call(handle, simulate=True)
                self.assertEqual(expected[:2], (True, 21_000 + cost))
                start = perf_counter_ns()
                for _ in range(12):
                    self.assertEqual(call(handle, simulate=True), expected)
                elapsed = perf_counter_ns() - start
                self.assertEqual(account(handle, TARGET), (0, 0, code))
                print(f"overlay CREATE count={count} ns_per_simulation={elapsed//12}")

    def test_trace_loop_terminates(self):
        # A safety counter previously accumulated across about 30 calls.
        # Isolate this case so a hang cannot hold the rest of the suite.
        subprocess.run([sys.executable, "-B", __file__, "--trace-loop"], check=True, timeout=30)

    def test_cli_committed_equivalents(self):
        for revert in (False, True):
            code, output, cost = payments([1, 17, 5555, 99], revert)
            check(self, code, output, cost, value=5672, success=not revert)
        code, cost = factory([RUNTIME])
        check(self, code, bytes(word(CLI[0])) + bytes(word(len(RUNTIME))), cost)


if __name__ == "__main__":
    if sys.argv[1:] == ["--trace-loop"]:
        code, expected, cost = payments([7, 7])
        with machine(code, tracing=True) as handle:
            required(library().guillotine_set_balance(handle, CALLER, word(14)))
            for attempt in range(96):
                if call(handle, simulate=True, value=14) != (True, 21_000+cost, expected):
                    raise AssertionError(f"trace or execution state carried into call {attempt}")
    else:
        unittest.main()
