"""Regression tests for compare.py."""
import contextlib
import io
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import compare

BRANCH = "3615600657005b5f54"  # STOP with calldata, SLOAD without.
FRAME = {"success": True, "status_code": 1, "gas_used": 21000, "frame_gas_used": 0,
         "output_hex": "0x", "median_ns": 1}


class MainTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.dir = Path(directory.name).resolve()
        self.tinygo = self.dir / "tools/tinygo"
        self.tinygo.parent.mkdir()
        self.tinygo.touch(mode=0o755)
        (self.dir / "zig").touch()
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.dir)
        self.calls = []

    def fake_run(self, args, **kwargs):
        self.calls.append((args, kwargs))
        if "-o" in args:
            Path(args[args.index("-o") + 1]).touch()
        return subprocess.CompletedProcess(args, 0, stdout=json.dumps(FRAME), stderr="")

    def compare(self, tinygo, data=""):
        address = "0x" + "12" * 20
        Path("case.json").write_text(json.dumps({
            "name": "case", "hardfork": "OSAKA",
            "tx": {"to": address, "value": "0x0", "input": "0x" + data, "gas_limit": "1000000"},
            "accounts": [{"address": address, "code": "0x00"}]}))
        argv = ["compare.py", "--zig", "zig", "--tinygo", tinygo, "--samples", "7",
                "--rounds", "1", "case.json"]
        with mock.patch("sys.argv", argv), mock.patch("subprocess.run", self.fake_run):
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                compare.main()

    def tinygo_command(self):
        return next(args[0] for args, _ in self.calls if "-opt=2" in args)

    def test_relative_tinygo_path(self):
        self.compare("./tools/tinygo")
        self.assertEqual(self.tinygo_command(), str(self.tinygo))

    def test_tinygo_name_uses_path(self):
        with mock.patch.dict(os.environ, {"PATH": str(self.tinygo.parent)}):
            self.compare("tinygo")
        self.assertEqual(self.tinygo_command(), str(self.tinygo))

    def test_missing_tinygo_fails_before_building(self):
        with self.assertRaises(SystemExit):
            self.compare("./missing/tinygo")
        self.assertEqual(self.calls, [])

    def test_large_calldata_is_not_an_argument(self):
        data = "00" * 65536
        self.compare(str(self.tinygo), data)
        self.assertLess(max(len(arg) for args, _ in self.calls for arg in args), 131072)
        measured = [kwargs["input"] for args, kwargs in self.calls
                    if args[1] in ("interp", "aot") and args[-1] == "7"]
        self.assertEqual(measured, [data] * 4)


class RejectionTest(unittest.TestCase):
    def check(self, interp, aot):
        def fake_run(args, **kwargs):
            code, stdout = interp if args[1] == "interp" else aot
            return subprocess.CompletedProcess(args, code, stdout=stdout, stderr="")
        with mock.patch("subprocess.run", fake_run):
            compare.check_runtime_inputs("runner", [("case", "00", "", "100000")])

    def test_one_sided_rejection_fails(self):
        success = (0, json.dumps(FRAME))
        rejected = (1, '{"unsupported_opcode":84,"unsupported_pc":8}')
        for interp, aot in [(success, rejected), (rejected, success)]:
            with self.assertRaisesRegex(ValueError, "frame mismatch"):
                self.check(interp, aot)

    def test_matching_crashes_fail(self):
        for crash in [(2, ""), (1, ""), (1, "panic: broken")]:
            with self.assertRaisesRegex(ValueError, "check failed"):
                self.check(crash, crash)


@unittest.skipUnless(shutil.which("go"), "requires Go")
class RunnerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        tmp = Path(directory.name)
        for src in [*compare.HERE.glob("*.go"), compare.HERE / "go.mod", compare.HERE / "go.sum"]:
            shutil.copy2(src, tmp / src.name)
        (tmp / "contracts.go").write_text(compare.run(
            ["go", "run", "-tags", "generator", "vm.go", "generate.go", "00", BRANCH], tmp))
        cls.binary = str(tmp / "runner")
        compare.run(["go", "build", "-o", cls.binary, "."], tmp)

    def test_skips_alternate_above_gas_limit(self):
        compare.check_runtime_inputs(self.binary, [("stop", "00", "", "21000")])

    def test_accepts_matching_unsupported_alternate(self):
        compare.check_runtime_inputs(self.binary, [("branch", BRANCH, "01", "100000")])

    def test_unsupported_measurement_still_fails(self):
        for mode in ("interp", "aot"):
            with self.assertRaisesRegex(RuntimeError, "status 1"):
                compare.run([self.binary, mode, BRANCH, "", "100000", "1"])

    def test_calldata_around_linux_argument_limit(self):
        for size in (65535, 65536):
            with self.subTest(size=size):
                compare.check_runtime_inputs(
                    self.binary, [("large", "00", "00" * size, "1000000")])


if __name__ == "__main__":
    unittest.main()
