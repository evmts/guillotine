"""Replay 05242833 against the native benchmark binaries.

From the root on Linux, build bench-cli-zig and bench-rust-bridge, then run
python3 -B bench/test_legacy_fees.py -v. The CLI and bridge expose status,
gas and output but no account state. These fixtures have no contract code.
"""

import ctypes as c
import hashlib
import json
import random
import subprocess
import tempfile
import unittest
from pathlib import Path

Address = c.c_uint8 * 20
Word = c.c_uint8 * 32
U64 = c.c_uint64
Pointer = c.c_void_p
SENDER = bytes([0x11]) * 20
RECEIVER = bytes([0x22]) * 20
MINER = bytes([0x33]) * 20
GAS = 21_000
VALUE = 100
ROOT = Path(__file__).resolve().parents[1]


def word(n):
    return Word.from_buffer_copy(n.to_bytes(32, "big"))


def fixture(price, base, fork):
    def addr(b):
        return "0x" + b.hex()

    return {
        "name": "legacy-transfer",
        "hardfork": fork,
        "block": dict(number="0x1", timestamp="0x1", coinbase=addr(MINER),
                      basefee=hex(base), prevrandao="0x01", gas_limit="0x1000000",
                      chain_id="0x1"),
        "accounts": [dict(address=addr(SENDER), balance=hex(price * GAS + VALUE),
                          nonce=0, code="0x", storage=[])],
        "tx": dict(caller=addr(SENDER), to=addr(RECEIVER), value=hex(VALUE),
                   input="0x", gas_limit=hex(GAS), gas_price=hex(price), nonce=0),
    }


# Match the extern structs in rust-suite/guillotine_bridge.zig.
class Account(c.Structure):
    _fields_ = [("address", Address), ("balance", Word), ("nonce", U64),
                ("code", Pointer), ("code_len", c.c_size_t),
                ("storage", Pointer), ("storage_len", c.c_size_t)]


class Block(c.Structure):
    _fields_ = [("number", U64), ("timestamp", U64), ("gas_limit", U64),
                ("base_fee", U64), ("chain_id", U64), ("coinbase", Address),
                ("prev_randao", Word)]


class Tx(c.Structure):
    _fields_ = [("sender", Address), ("to", Address), ("has_to", c.c_uint8),
                ("nonce", U64), ("gas_limit", U64), ("gas_price", Word),
                ("value", Word), ("input", Pointer), ("input_len", c.c_size_t)]


class Outcome(c.Structure):
    _fields_ = [("success", c.c_uint8), ("gas_used", U64), ("output", Pointer),
                ("output_len", c.c_size_t), ("native", U64),
                ("interpreted", U64), ("failures", U64)]


def bridge(build):
    lib = c.CDLL(str(ROOT / f"zig-out/lib/libguillotine_rust_suite_{build}.so"))
    lib.gsuite_prepare.argtypes = [c.c_uint8, c.c_uint8, c.POINTER(Block),
                                   c.POINTER(Account), c.c_size_t, c.POINTER(Tx)]
    lib.gsuite_prepare.restype = Pointer
    lib.gsuite_reset_db.argtypes = [Pointer]
    lib.gsuite_reset_db.restype = c.c_int32
    lib.gsuite_exec.argtypes = [Pointer, c.POINTER(Outcome)]
    lib.gsuite_exec.restype = c.c_int32
    lib.gsuite_destroy.argtypes = [Pointer]
    lib.gsuite_destroy.restype = None
    return lib


class LegacyFees(unittest.TestCase):
    def test_price_encodings(self):
        for price in (0, 1, 255, 256, 1 << 128, (1 << 240) - 1):
            work = fixture(price, 0, "CANCUN")
            self.assertEqual(int(work["tx"]["gas_price"], 16), int.from_bytes(word(price), "big"))
            self.assertEqual(int(work["accounts"][0]["balance"], 16), GAS * price + VALUE)
            self.assertNotIn("max_fee_per_gas", work["tx"])
            self.assertNotIn("max_priority_fee_per_gas", work["tx"])

    def test_cli(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "transfer.json"
            for fork in ("CANCUN", "OSAKA"):
                for price, base in ((0, 0), (10, 3), (1 << 80, 1)):
                    for runs in (1, 3):
                        with self.subTest(fork=fork, price=price, runs=runs):
                            path.write_text(json.dumps(fixture(price, base, fork)))
                            result = subprocess.check_output([
                                ROOT / "zig-out/bin/guillotine-cli-bench",
                                "--workload", path, "--internal-runs", str(runs),
                            ], timeout=30)
                            row = json.loads(result)
                            self.assertIs(row["success"], True)
                            self.assertEqual(row["internal_runs"], runs)
                            self.assertEqual(row["gas_used"], GAS)
                            self.assertEqual(row["output_sha256"], hashlib.sha256(b"").hexdigest())
                            self.assertGreaterEqual(row["exec_total_ns"], 0)

    def test_bridge(self):
        rng = random.Random(0x05242833)
        prices = [(0, 0), (10, 3), (1 << 80, 1)]
        prices.extend((rng.getrandbits(128), 0) for _ in range(64))
        for build in ("fast", "safe"):
            lib = bridge(build)
            for spec in (0, 1):
                for price, base in prices:
                    with self.subTest(build=build, spec=spec, price=price):
                        block = Block(1, 1, 0x1000000, base, 1, Address(*MINER), word(1))
                        account = Account(Address(*SENDER), word(price * GAS + VALUE), 0)
                        tx = Tx(Address(*SENDER), Address(*RECEIVER), 1, 0, GAS,
                                word(price), word(VALUE))
                        handle = lib.gsuite_prepare(spec, 2, block, account, 1, tx)
                        self.assertTrue(handle)
                        try:
                            for _ in range(2):
                                self.assertEqual(lib.gsuite_reset_db(handle), 0)
                                out = Outcome()
                                self.assertEqual(lib.gsuite_exec(handle, out), 0)
                                self.assertEqual((out.success, out.gas_used, out.output_len),
                                                 (1, GAS, 0))
                        finally:
                            lib.gsuite_destroy(handle)


if __name__ == "__main__":
    unittest.main()
