"""Execute real, deterministic Cancun and Osaka transactions through the Python benchmark CLI."""

import hashlib
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RUNNER = ROOT / "bench/cli-suite/runners/guillotine-python/cli.py"
FIXTURE = ROOT / "bench/rust-suite/fixtures/arithmetic.json"
LIMIT = 1 << 256
MASK = LIMIT - 1


def push(value):
    width = max(1, (value.bit_length() + 7) // 8)
    if not 0 <= value < LIMIT:
        raise ValueError(value)
    return bytes([0x5F + width]) + value.to_bytes(width, "big")


def memory_cost(size):
    words = (size + 31) // 32
    return 3 * words + words * words // 512


def run(code, data=b"", repeats=1, storage=(), value=0, contracts=(), fork="CANCUN", clean_output=False):
    if not os.environ.get("GUILLOTINE_FFI_LIB"):
        raise RuntimeError("Set GUILLOTINE_FFI_LIB to the guillotine_ffi shared library")
    if len(code) > 24_576:
        raise ValueError("Contract exceeds the EIP-170 limit")
    workload = json.loads(FIXTURE.read_text())
    workload["accounts"][0]["code"] = "0x" + code.hex()
    workload["accounts"][0]["storage"] = [[hex(k), hex(v)] for k, v in storage]
    for address, child in contracts:
        workload["accounts"].append({"address": "0x" + bytes(address).hex(), "code": "0x" + child.hex(),
                                     "nonce": 1, "balance": "0x0", "storage": []})
    workload["tx"]["value"] = hex(value)
    if fork not in ("CANCUN", "OSAKA"):
        raise ValueError(fork)
    workload["hardfork"] = fork
    workload["tx"]["input"] = "0x" + data.hex()
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "workload.json"
        path.write_text(json.dumps(workload))
        result = subprocess.run(
            [sys.executable, "-E", "-B", str(RUNNER), "--workload", str(path), "--internal-runs", str(repeats)],
            capture_output=True, text=True, timeout=30,
        )
    if result.returncode:
        raise RuntimeError(f"CLI exit {result.returncode}: {result.stderr}")
    if clean_output and (result.stderr or len(result.stdout.splitlines()) != 1):
        raise AssertionError(f"expected one receipt and no diagnostics: {result.stdout!r} {result.stderr!r}")
    return json.loads(result.stdout)


def check(test, code, expected, execution_gas, *, success=True, data=b"", repeats=1, storage=(), value=0, contracts=(), fork="CANCUN", clean_output=False):
    receipt = run(code, data, repeats, storage, value, contracts, fork, clean_output=clean_output)
    test.assertEqual(receipt["internal_runs"], repeats)
    test.assertIs(receipt["success"], success)
    intrinsic = 21_000 + sum(16 if byte else 4 for byte in data)
    test.assertEqual(receipt["gas_used"], intrinsic + execution_gas)
    test.assertEqual(receipt["output_sha256"], hashlib.sha256(expected).hexdigest())
    return receipt["exec_per_run_ns"]
