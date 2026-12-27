"""State dump contents, trace endpoints and machine-readable CLI output."""

from contextlib import ExitStack
import ctypes as c
import json
import random
import subprocess
import sys
import unittest

from native import Address, Buffer, GAS, TARGET, Word, call, library, machine
from test_receipts import submit
from test_state import required, word
from transactions import check, push


class Account(c.Structure):
    _fields_ = [
        ("address", Address), ("balance", Word), ("nonce", c.c_uint64),
        ("code", Buffer), ("code_len", c.c_size_t), ("keys", c.POINTER(Word)),
        ("values", c.POINTER(Word)), ("count", c.c_size_t),
    ]


class Dump(c.Structure):
    _fields_ = [("accounts", c.POINTER(Account)), ("count", c.c_size_t)]


def snapshot(owned, handle):
    lib = library()
    lib.guillotine_dump_state.argtypes = [c.c_void_p]
    lib.guillotine_dump_state.restype = c.POINTER(Dump)
    lib.guillotine_free_state_dump.argtypes = [c.POINTER(Dump)]
    lib.guillotine_free_state_dump.restype = None
    pointer = lib.guillotine_dump_state(handle)
    required(pointer)
    owned.callback(lib.guillotine_free_state_dump, pointer)
    return pointer.contents


def dump_workloads():
    rng = random.Random(0x6381FDD7)
    for count in (1, 2, 8, 64, 256):
        entries = {rng.getrandbits(256): rng.getrandbits(256) or 1 for _ in range(count)}
        code = b"".join(push(v) + push(k) + b"\x55" for k, v in entries.items())
        balance = rng.getrandbits(256)
        with ExitStack() as owned:
            with machine(code) as handle:
                required(library().guillotine_set_balance(handle, TARGET, word(balance)))
                if not call(handle)[0]:
                    raise AssertionError("writes failed")
                first = snapshot(owned, handle)
                for key in list(entries)[::2]:
                    required(library().guillotine_set_storage(handle, TARGET, word(key), word(0)))
                second = snapshot(owned, handle)
            # Each dump must outlive both later mutations and the original VM.
            for dump, expected in [(first, entries), (second, dict(list(entries.items())[1::2]))]:
                [row] = [acc for acc in dump.accounts[:dump.count] if bytes(acc.address) == bytes(TARGET)]
                values = {int.from_bytes(row.keys[i], "big"): int.from_bytes(row.values[i], "big")
                          for i in range(row.count)}
                if values != expected or row.count != len(expected):
                    raise AssertionError(("storage", count, row.count, len(expected)))
                if bytes(row.code[:row.code_len]) != code or int.from_bytes(row.balance, "big") != balance:
                    raise AssertionError(("account", count))


def verify_trace(test, code, steps):
    with machine(code, tracing=True) as handle, ExitStack() as owned:
        row = submit(owned, handle)
        trace = json.loads(c.string_at(row.trace_json, row.trace_json_len))["structLogs"]
        test.assertEqual(len(trace), len(steps))
        gas = GAS - 21_000
        for entry, (pc, name, cost, stack) in zip(trace, steps):
            test.assertEqual((entry["pc"], entry["op"], entry["gas"], entry["gasCost"]),
                             (pc, name, gas, cost))
            test.assertEqual([int(v, 16) for v in entry["stack"]], stack)
            gas -= cost
        test.assertEqual((row.success, row.gas_left, row.output_len), (True, gas, 0))


class Observations(unittest.TestCase):
    def test_quiet_state_dumps(self):
        result = subprocess.run([sys.executable, "-B", __file__, "--dump"], timeout=60,
                                capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))

    def test_trace_at_final_instruction(self):
        verify_trace(self, bytes.fromhex("6003565b"),
                     [(0, "PUSH1", 3, []), (2, "JUMP", 8, [3]), (3, "JUMPDEST", 1, [])])
        verify_trace(self, bytes.fromhex("6001005b"),
                     [(0, "PUSH1", 3, []), (2, "STOP", 0, [1])])
        verify_trace(self, bytes.fromhex("5f50"), [(0, "PUSH0", 2, []), (1, "POP", 2, [0])])

    def test_generated_trace_endpoints(self):
        rng = random.Random(0x2F673899)
        for width in range(1, 33):
            for length in sorted({0, width-1, width}):
                a, b = rng.randrange(256), rng.randrange(256)
                code = push(a) + push(b) + b"\x01" + bytes([0x5f + width]) + rng.randbytes(length)
                steps = [(0, "PUSH1", 3, []), (2, "PUSH1", 3, [a]), (4, "ADD", 3, [b, a]),
                         (5, f"PUSH{width}", 3, [a+b])]
                with self.subTest(width=width, length=length):
                    verify_trace(self, code, steps)

    def test_cli_single_receipt(self):
        for n in (1, 64, 2048):
            prefix = bytes.fromhex("600150") * n
            for suffix, success, cost in (("", True, 0), ("00", True, 0),
                                           ("60006000f3", True, 6), ("60006000fd", False, 6)):
                elapsed = check(self, prefix + bytes.fromhex(suffix), b"", 5*n + cost,
                                success=success, repeats=3, clean_output=True)
                print(f"quiet_cli pairs={n} halt={suffix or 'implicit'} ns_per_tx={elapsed}")


if __name__ == "__main__":
    if sys.argv[1:] == ["--dump"]:
        dump_workloads()
    else:
        unittest.main()
