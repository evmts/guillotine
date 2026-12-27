"""Real nested-call fixtures and empty-account results on the benchmark host."""

import json
import random
import subprocess
import sys
import unittest

from native import Address, TARGET, Word, buffer, call, execute, library, machine
from test_calls import KINDS, invoke
from test_state import required, word
from transactions import FIXTURE, MASK, RUNNER, check, memory_cost, push


def empty_calls(kinds, payload):
    # First copy a word through the identity precompile, leaving a nonempty
    # return buffer. A subsequent empty call must clear the length but
    # preserve the caller's output window, even if 32 bytes were requested.
    program = push(payload) + push(0) + b"\x52"
    program += b"".join(map(push, (32, 0, 32, 0, 4, 1000))) + b"\xfa"
    program += push(32) + b"\x52\x3d" + push(64) + b"\x52"
    result = [payload, 1, 32]
    gas = 9 + 18 + 100 + 18 + 6 + 8
    for i, (kind, request) in enumerate(kinds):
        code, setup = invoke(kind, gas=request, window=32)
        offset = 32*len(result)
        program += code + push(offset) + b"\x52\x3d" + push(offset+32) + b"\x52"
        gas += setup + (2600 if i == 0 else 100) + 6 + 8
        result.extend((1, 0))
    output = b"".join(v.to_bytes(32, "big") for v in result)
    program += push(len(output)) + push(0) + b"\xf3"
    return program, output, gas + 6 + memory_cost(len(output))


def fixture_storage(handle, account):
    value = Word()
    required(library().guillotine_get_storage(handle, account, word(0), value))
    return int.from_bytes(value, "big")


class BenchmarkHost(unittest.TestCase):
    def test_empty_call_refunds(self):
        for kind in KINDS:
            for request in (0, 1, 2300, 10_000_000, MASK):
                code, output, gas = empty_calls([(kind, request)], MASK)
                with self.subTest(kind=kind, request=request):
                    self.assertEqual(execute(code), (True, 21_000+gas, output))

    def test_generated_empty_chains(self):
        rng = random.Random(0x37D601F5)
        for i in range(96):
            kinds = [(rng.choice(KINDS), rng.getrandbits(rng.choice((8, 20, 24, 256))))
                     for _ in range(rng.randrange(1, 17))]
            code, output, gas = empty_calls(kinds, rng.getrandbits(256))
            with self.subTest(i=i):
                self.assertEqual(execute(code, fork=16 if i % 2 else 18), (True, 21_000+gas, output))

    def test_contract_calls_fixture(self):
        fixture = json.loads(FIXTURE.with_name("contractcalls.json").read_text())
        parent, child, _ = fixture["accounts"]
        address = int(child["address"], 16)
        target = Address.from_buffer_copy(address.to_bytes(20, "big"))
        child_code = bytes.fromhex(child["code"][2:])
        data = bytes.fromhex(fixture["tx"]["input"][2:])
        self.assertEqual(int(parent["storage"][0][1], 16), address)
        self.assertEqual(int(child["storage"][0][1], 16), 42)
        rng = random.Random(0x13BE02FD)
        for initial in [42, 0, 100] + [rng.getrandbits(224) for _ in range(24)]:
            with self.subTest(initial=initial), machine(bytes.fromhex(parent["code"][2:]), fork=18) as handle:
                lib = library()
                required(lib.guillotine_set_code(handle, target, buffer(child_code), len(child_code)))
                required(lib.guillotine_set_storage(handle, TARGET, word(0), word(address)))
                required(lib.guillotine_set_storage(handle, target, word(0), word(initial)))
                old = initial
                for simulate in (True, False, False):
                    # CALL reads old, CALL writes 100, STATICCALL reads 100
                    # and DELEGATECALL reads the parent's target address.
                    output = (old + 100 + address).to_bytes(32, "big")
                    gas = 34_822 + (17_100 if old == 0 else -2800 if old == 100 else 0)
                    self.assertEqual(call(handle, data, simulate=simulate), (True, gas, output))
                    if not simulate:
                        old = 100
                    self.assertEqual(fixture_storage(handle, target), old)
                    self.assertEqual(fixture_storage(handle, TARGET), address)

    def test_cli_empty_chains(self):
        for count in (1, 8, 64, 256):
            kinds = [(KINDS[i % 4], MASK) for i in range(count)]
            elapsed = check(self, *empty_calls(kinds, 42), repeats=5, fork="OSAKA")
            print(f"empty nested calls={count} ns_per_tx={elapsed}")

    def test_cli_manifest(self):
        manifest = json.loads(FIXTURE.with_name("manifest.json").read_text())
        files = {path.stem for path in FIXTURE.parent.glob("*.json")} - {"manifest"}
        self.assertEqual(sorted(row["name"] for row in manifest), sorted(files))
        for row in manifest:
            name = row["name"]
            path = FIXTURE.with_name(name + ".json")
            with self.subTest(name=name):
                cmd = [sys.executable, "-E", "-B", str(RUNNER), "--workload", str(path), "--internal-runs", "2"]
                result = json.loads(subprocess.check_output(cmd, timeout=60, text=True))
                self.assertEqual((result["workload"], result["internal_runs"]), (name, 2))
                self.assertTrue(result["success"])
                self.assertEqual(result["gas_used"], row["expected_gas_used"])
                self.assertEqual(result["output_sha256"], row["expected_output_sha256"])
                self.assertGreater(result["exec_per_run_ns"], 0)
                self.assertEqual(result["exec_per_run_ns"], round(result["exec_total_ns"] / 2, 2))
                print(f"{name} ns_per_tx={result['exec_per_run_ns']}")


if __name__ == "__main__":
    unittest.main()
