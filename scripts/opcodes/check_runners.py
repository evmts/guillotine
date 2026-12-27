"""Compare the two native benchmark runners against the same independent receipt."""

import hashlib
import json
import random
import subprocess
import sys
import tempfile
from pathlib import Path

from transactions import FIXTURE, RUNNER, memory_cost


def compare(rust_runner):
    rng = random.Random(0xD3E01DD0)
    runners = {"python": [sys.executable, "-E", "-B", str(RUNNER)], "rust": [rust_runner]}
    tx = json.loads(FIXTURE.read_text())
    tx["hardfork"] = "CANCUN"
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "abi.json"
        for i, size in enumerate([0, 1, 31, 32, 33, 224, 232, 1024]):
            data = rng.randbytes(size)
            # Copy and echo the exact input bytes, alternating RETURN and REVERT.
            tx["accounts"][0]["code"] = "0x366000600037366000" + ("fd" if i % 2 else "f3")
            tx["accounts"][1]["nonce"] = tx["tx"]["nonce"] = rng.getrandbits(32)
            tx["tx"]["value"] = hex(rng.getrandbits(40))
            tx["tx"]["input"] = "0x" + data.hex()
            path.write_text(json.dumps(tx))
            cost = 21_000 + sum(16 if b else 4 for b in data)
            cost += 16 + 3*((size+31)//32) + memory_cost(size)
            expected = (not i % 2, cost, hashlib.sha256(data).hexdigest(), 3)
            for name, cmd in runners.items():
                args = cmd + ["--workload", str(path), "--internal-runs", "3"]
                out = json.loads(subprocess.check_output(args, timeout=30, text=True))
                actual = (out["success"], out["gas_used"], out["output_sha256"], out["internal_runs"])
                if actual != expected or out["exec_per_run_ns"] <= 0:
                    raise AssertionError((name, size, actual, expected))
                print(name, size, "bytes", out["exec_per_run_ns"], "ns per run")


if __name__ == "__main__":
    compare(sys.argv[1])
