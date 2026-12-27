"""Native regressions for 1a177ea4 and 43df99db. Set GUILLOTINE_FFI_LIB before running.

The C analyzer and transaction interpreter use different scanners. Exercise both.
The generated grammar avoids arithmetic and ISZERO fusions, which can hide PUSHes.
"""
import ctypes as c
import hashlib
import json
import os
import random
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class Analysis(c.Structure):
    # src/bytecode/bytecode_c.zig CBytecodeAnalysis. The last three arrays stay opaque.
    _fields_ = [
        ("push_pcs", c.POINTER(c.c_uint32)), ("push_count", c.c_uint32),
        ("jumpdests", c.POINTER(c.c_uint32)), ("jump_count", c.c_uint32),
        ("blocks", c.c_void_p), ("block_count", c.c_uint32),
        ("jumps", c.c_void_p), ("jump_fusion_count", c.c_uint32),
        ("advanced", c.c_void_p), ("advanced_count", c.c_uint32),
    ]


class JumpDest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        lib = cls.lib = c.CDLL(os.environ["GUILLOTINE_FFI_LIB"])
        lib.guillotine_init.argtypes = []
        lib.guillotine_init.restype = None
        lib.guillotine_init()
        lib.evm_bytecode_create.argtypes = [c.c_char_p, c.c_size_t]
        lib.evm_bytecode_create.restype = c.c_void_p
        lib.evm_bytecode_analyze.argtypes = [c.c_void_p, c.POINTER(Analysis)]
        lib.evm_bytecode_analyze.restype = c.c_int
        lib.evm_bytecode_free_analysis.argtypes = [c.POINTER(Analysis)]
        lib.evm_bytecode_free_analysis.restype = None
        lib.evm_bytecode_destroy.argtypes = [c.c_void_p]
        lib.evm_bytecode_destroy.restype = None

    def check_positions(self, code, pushes, destinations):
        handle = self.lib.evm_bytecode_create(bytes(code), len(code))
        self.assertTrue(handle)
        result = Analysis()
        try:
            self.assertEqual(self.lib.evm_bytecode_analyze(handle, c.byref(result)), 0)
            self.assertEqual(result.push_count, len(pushes))
            self.assertEqual(result.jump_count, len(destinations))
            if pushes:
                self.assertEqual(result.push_pcs[:len(pushes)], pushes)
            if destinations:
                self.assertEqual(result.jumpdests[:len(destinations)], destinations)
        finally:
            self.lib.evm_bytecode_free_analysis(c.byref(result))
            self.lib.evm_bytecode_destroy(handle)

    def test_every_push_width_and_truncation(self):
        for width in range(1, 33):
            payload = (b"\x5b\x7f" * 16)[:width]
            prefix = bytes([0x5B, 0x5F + width])
            for available in range(width):
                with self.subTest(width=width, available=available):
                    self.check_positions(prefix + payload[:available], [1], [0])
            self.check_positions(prefix + payload + b"\x5b", [1], [0, width + 2])

    def test_generated_boundaries(self):
        rng = random.Random(0x1A177EA4)
        for case in range(512):
            # Record positions during construction, with no second decoder.
            code, pushes, destinations = bytearray(), [], []
            for _ in range(rng.randint(1, 40)):
                if rng.randrange(3) == 0:
                    destinations.append(len(code))
                    code.append(0x5B)
                else:
                    width = rng.randint(1, 32)
                    pushes.append(len(code))
                    code.append(0x5F + width)
                    code.extend(rng.choices([0x5B, 0x60, 0x7F, rng.randrange(256)], k=width))
            with self.subTest(case=case):
                self.check_positions(code, pushes, destinations)

    def test_maximum_contract_with_dense_fake_destinations(self):
        # PUSH31 occupies exactly 32 bytes. No per-payload metadata should escape.
        code = (b"\x7e" + b"\x5b" * 31) * 768
        self.check_positions(code, list(range(0, len(code), 32)), [])

    def test_interpreter_rejects_only_taken_jumps_to_data(self):
        workload = json.loads((ROOT / "bench/rust-suite/fixtures/arithmetic.json").read_text())
        workload["hardfork"] = "CANCUN"
        workload["tx"]["input"] = "0x"
        runner = ROOT / "bench/cli-suite/runners/guillotine-python/cli.py"
        # PUSH2 0x7f5b hides both PUSH32 and JUMPDEST, then a real JUMPDEST follows.
        for prefix, gas in [
            ("600556", None), ("600656", 21_012),  # JUMP
            ("600160085700", None), ("600160095700", 21_017),  # taken JUMPI
            ("600060085700", 21_016),  # untaken JUMPI, STOP
        ]:
            with self.subTest(prefix=prefix), tempfile.TemporaryDirectory() as directory:
                workload["accounts"][0]["code"] = "0x" + prefix + "617f5b5b00"
                path = Path(directory) / "jump.json"
                path.write_text(json.dumps(workload))
                result = subprocess.run([sys.executable, "-E", str(runner), "--workload", str(path)],
                                        capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stderr)
                receipt = json.loads(result.stdout)
                self.assertEqual(receipt["success"], gas is not None)
                self.assertEqual(receipt["gas_used"], gas if gas else int(workload["tx"]["gas_limit"], 16))
                self.assertEqual(receipt["output_sha256"], hashlib.sha256(b"").hexdigest())


if __name__ == "__main__":
    unittest.main()
