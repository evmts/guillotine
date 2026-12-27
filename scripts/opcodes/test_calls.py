"""Nested CALL-family stack, gas, return data and state on Cancun."""

import json
import random
import unittest

from native import Address, CALLER, GAS, TARGET, Word, buffer, call, execute, library, machine
from test_state import required, word
from transactions import FIXTURE, MASK, check, memory_cost, push

CHILD = Address(3)
ADDRESS = int.from_bytes(bytes(CHILD), "big")
CALL, CALLCODE, DELEGATE, STATIC = 0xF1, 0xF2, 0xF4, 0xFA
KINDS = (CALL, CALLCODE, DELEGATE, STATIC)
SEED = 0xE6FB6FF1


def invoke(kind, size=0, window=0, gas=80_000, value=0):
    args = [window, 0, size, 0]
    if kind in (CALL, CALLCODE):
        args.append(value)
    args.extend([ADDRESS, gas])
    return b"".join(map(push, args)) + bytes([kind]), 3 * len(args)


def install(handle, child):
    required(library().guillotine_set_code(handle, CHILD, buffer(child), len(child)))


def pair(kind, size, window, payload, revert):
    # The same code returns 0 bytes on the cold call, then size bytes on the
    # warm call. Keep both statuses, both lengths and *two* copies of data,
    # one implicitly truncated to the window, the other via RETURNDATACOPY.
    child = push(payload) + push(0) + b"\x52\x36" + push(0) + (b"\xfd" if revert else b"\xf3")
    parent = push(MASK) + push(0) + b"\x52"
    output = bytearray(b"\xff" * 32 + bytes(192))
    cost = 9
    for length, offset, access in [(0, 96, 2600), (size, 160, 100)]:
        code, setup = invoke(kind, length, window)
        parent += code + push(offset) + b"\x52\x3d" + push(offset + 32) + b"\x52"
        output[offset+31] = int(not revert)
        output[offset+63] = length
        cost += setup + access + 14 + memory_cost(max(length, 32)) + 14
    data = payload.to_bytes(32, "big")[:size].ljust(size, b"\0")
    copied = min(size, window)
    output[:copied] = data[:copied]
    output.extend(data)
    parent += push(size) + push(0) + push(224) + b"\x3e" + push(len(output)) + push(0) + b"\xf3"
    cost += 18 + 3 * ((size + 31) // 32) + memory_cost(len(output))
    return parent, child, bytes(output), cost


def message(kind, limit, request, caller, target, revert):
    value = 7 if kind in (CALL, CALLCODE) else 0
    parent, setup = invoke(kind, window=160, gas=request, value=value)
    parent += push(160) + b"\x52" + push(192) + push(0) + b"\xf3"
    # GAS, CALLVALUE, ADDRESS, CALLER, ORIGIN, then the caller's status.
    child = b"".join(bytes([op]) + push(i*32) + b"\x52"
                     for i, op in enumerate([0x5A, 0x34, 0x30, 0x33, 0x32]))
    child += push(160) + push(0) + (b"\xfd" if revert else b"\xf3")
    before = setup + 2600 + (9000 if value else 0) + 15
    available = limit - 21_000 - before
    stipend = 2300 if value else 0
    sent = min(request, available - available // 64) + stipend
    fields = [sent - 2, 11 if kind == DELEGATE else value,
              target if kind in (CALLCODE, DELEGATE) else ADDRESS,
              caller if kind == DELEGATE else target, caller, int(not revert)]
    output = b"".join(v.to_bytes(32, "big") for v in fields)
    # Five context opcodes, five stores, child memory and two pushes.
    child_cost = 5 * (2 + 6) + 15 + 6
    return parent, child, output, before + child_cost - stipend + 15


def write(kind, key, value, child_revert, parent_revert):
    child = push(value) + push(key) + b"\x55" + push(0) + push(0)
    child += b"\xfd" if child_revert else b"\xf3"
    parent, setup = invoke(kind)
    parent += push(0) + b"\x52" + push(key) + b"\x54" + push(32) + b"\x52"
    parent += push(64) + push(0) + (b"\xfd" if parent_revert else b"\xf3")
    child_ok = not child_revert and kind != STATIC
    child_gas = 80_000 if kind == STATIC else 22_112
    # Warmth of a write is rolled back with its frame. CALL warms the
    # child's address-slot pair, distinct from the parent's.
    visible = child_ok and kind in (CALLCODE, DELEGATE)
    cost = setup + 2600 + child_gas + 27 + (100 if visible else 2100)
    output = bytes(word(int(child_ok))) + bytes(word(value if visible else 0))
    return parent, child, output, cost


class Nested(unittest.TestCase):
    def test_value_forwarding_and_rollback(self):
        rng = random.Random(0xECA7233B)
        caller, target = (int.from_bytes(bytes(a), "big") for a in (CALLER, TARGET))
        for kind in KINDS:
            for i in range(32):
                revert = bool(i % 2)
                limit = rng.randint(50_000, GAS)
                requests = [MASK, rng.getrandbits(64), rng.randint(61, limit), 0 if kind in (CALL, CALLCODE) else 61]
                request = requests[(i // 2) % len(requests)]
                parent, child, output, cost = message(kind, limit, request, caller, target, revert)
                with self.subTest(kind=kind, i=i, limit=limit, request=request), machine(parent) as handle:
                    install(handle, child)
                    required(library().guillotine_set_balance(handle, CALLER, word(11)))
                    self.assertEqual(call(handle, gas=limit, value=11), (True, 21_000 + cost, output))
                    sent = 7 if kind == CALL and not revert else 0
                    for address, expected in [(CALLER, 0), (TARGET, 11-sent), (CHILD, sent)]:
                        balance = Word()
                        required(library().guillotine_get_balance(handle, address, balance))
                        self.assertEqual(bytes(balance), bytes(word(expected)))

    def test_cli_forwarding(self):
        tx = json.loads(FIXTURE.read_text())["tx"]
        limit, caller, target = (int(tx[key], 16) for key in ("gas_limit", "caller", "to"))
        for kind in KINDS:
            with self.subTest(kind=kind):
                request = 0 if kind in (CALL, CALLCODE) else MASK
                parent, child, output, cost = message(kind, limit, request, caller, target, False)
                check(self, parent, output, cost, value=11, contracts=[(CHILD, child)])

    def test_generated_pairs(self):
        rng = random.Random(SEED)
        for kind in KINDS:
            for i in range(64):
                edges = (0, 1, 31, 32, 33, 63, 64, 96)
                size = edges[i] if i < len(edges) else rng.randrange(97)
                window = rng.choice(edges)
                parent, child, output, cost = pair(kind, size, window, rng.getrandbits(256), i % 2)
                with self.subTest(seed=SEED, kind=kind, i=i), machine(parent) as handle:
                    install(handle, child)
                    self.assertEqual(call(handle), (True, 21_000 + cost, output))

    def test_cli_pairs(self):
        for kind in KINDS:
            for revert in (False, True):
                with self.subTest(kind=kind, revert=revert):
                    parent, child, output, cost = pair(kind, 33, 17, MASK - 1, revert)
                    elapsed = check(self, parent, output, cost, repeats=5, contracts=[(CHILD, child)])
                    self.assertGreater(elapsed, 0)

    def test_cold_boundary_and_underflow(self):
        # First access needs 2600 even when a failed fast path has warmed
        # the target. An empty target does not consume forwarded gas.
        for kind in KINDS:
            code, setup = invoke(kind)
            boundary = 21_000 + setup + 2600
            with self.subTest(kind=kind):
                self.assertEqual(execute(code, gas=boundary-1), (False, boundary-1, b""))
                self.assertEqual(execute(code, gas=boundary), (True, boundary, b""))
                for height in range(setup // 3):
                    self.assertEqual(execute(b"\x5f" * height + bytes([kind])), (False, GAS, b""))

    def test_returndatacopy_empty(self):
        for offset, count in ((0, 0), (1, 0), (MASK, 0), (MASK, 1), (0, 1), (1, MASK)):
            with self.subTest(offset=offset, count=count):
                code = push(count) + push(offset) + push(MASK) + b"\x3e"
                ok = not (offset or count)
                self.assertEqual(execute(code), (ok, 21_012 if ok else GAS, b""))

    def test_nested_storage_ownership(self):
        rng = random.Random(0x4321A727)
        for kind in KINDS:
            for i in range(32):
                inner, outer = bool(i & 1), bool(i & 2)
                key, value = rng.getrandbits(256), rng.randrange(1, MASK + 1)
                parent, child, output, cost = write(kind, key, value, inner, outer)
                with self.subTest(kind=kind, i=i), machine(parent) as handle:
                    install(handle, child)
                    self.assertEqual(call(handle), (not outer, 21_000 + cost, output))
                    for address in (CHILD, TARGET):
                        actual = Word()
                        required(library().guillotine_get_storage(handle, address, word(key), actual))
                        owner = CHILD if kind == CALL else TARGET
                        committed = not (inner or outer or kind == STATIC) and address is owner
                        self.assertEqual(bytes(actual), bytes(word(value if committed else 0)))

    def test_cli_storage_ownership(self):
        for kind in KINDS:
            with self.subTest(kind=kind):
                parent, child, output, cost = write(kind, MASK, 42, False, False)
                check(self, parent, output, cost, contracts=[(CHILD, child)])


if __name__ == "__main__":
    unittest.main()
