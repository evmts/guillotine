"""Run the Python CLI against GUILLOTINE_FFI_LIB, including optimized interpreters."""

import hashlib
import json
import os
import random
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent


class NativeCLI(unittest.TestCase):
    def test_read_seeded_storage(self):
        self.assertIn("GUILLOTINE_FFI_LIB", os.environ, "point GUILLOTINE_FFI_LIB at the native library")
        workload = json.loads((HERE.parents[2] / "rust-suite/fixtures/arithmetic.json").read_text())
        workload["name"] = "read-seeded-storage"
        workload["hardfork"] = "CANCUN"
        workload["tx"]["input"] = "0x"
        contract, sender = workload["accounts"]
        rng = random.Random(0xEA728C03)
        cases = [(1, 2, 4), (2**256 - 1, 2**256 - 1, 0)]
        cases += [(rng.getrandbits(256), rng.getrandbits(256), rng.getrandbits(32)) for _ in range(12)]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "storage.json"
            for key, value, nonce in cases:
                # PUSH32 key, SLOAD, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN.
                contract["code"] = f"0x7f{key:064x}5460005260206000f3"
                contract["storage"] = [[hex(key), hex(value)]]
                sender["nonce"] = workload["tx"]["nonce"] = nonce
                path.write_text(json.dumps(workload))
                for mode in ([], ["-O"], ["-OO"]):
                    with self.subTest(key=key, value=value, nonce=nonce, mode=mode):
                        result = subprocess.run(
                            [sys.executable, "-E", *mode, str(HERE / "cli.py"),
                             "--workload", str(path), "--internal-runs", "2"],
                            capture_output=True, text=True, timeout=30,
                        )
                        self.assertEqual(result.returncode, 0, result.stderr)
                        receipt = json.loads(result.stdout)
                        self.assertTrue(receipt["success"])
                        # Intrinsic gas + one cold SLOAD + 4 pushes + MSTORE + one word of memory.
                        self.assertEqual(receipt["gas_used"], 21_000 + 2_100 + 4 * 3 + 3 + 3)
                        self.assertEqual(receipt["output_sha256"], hashlib.sha256(value.to_bytes(32, "big")).hexdigest())


if __name__ == "__main__":
    unittest.main()
