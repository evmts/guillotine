"""Check the Python runner's FFI calls without loading a shared library."""

import ctypes
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest.mock import MagicMock, patch

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("runner", HERE / "cli.py")
runner = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runner)


class RunnerTest(unittest.TestCase):
    def setUp(self):
        fixture = HERE.parents[2] / "rust-suite" / "fixtures" / "arithmetic.json"
        workload = json.loads(fixture.read_text())
        self.account = workload["accounts"][0]
        self.account["storage"] = [["0x01", "0x02"]]
        workload["accounts"] = [self.account]
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "workload.json"
        self.path.write_text(json.dumps(workload))
        self.lib = MagicMock()
        self.lib.guillotine_evm_create_with_fork.return_value = 1
        self.result = ctypes.pointer(runner.EvmResult(success=True, gas_left=10))
        self.lib.guillotine_execute_tx.return_value = self.result

    def run_workload(self, count=1):
        args = ["cli.py", "--workload", str(self.path), "--internal-runs", str(count)]
        output = io.StringIO()
        with patch.object(sys, "argv", args), patch.dict(os.environ, GUILLOTINE_FFI_LIB="stub"), \
             patch.object(ctypes, "CDLL", return_value=self.lib), redirect_stdout(output):
            runner.main()
        return json.loads(output.getvalue())

    def test_applies_account_state_before_execution(self):
        self.assertTrue(self.run_workload()["success"])
        calls = [call[0] for call in self.lib.method_calls]
        self.assertEqual(calls, [
            "guillotine_init", "guillotine_evm_create_with_fork",
            "guillotine_set_balance", "guillotine_set_nonce", "guillotine_set_code",
            "guillotine_set_storage", "guillotine_execute_tx",
            "guillotine_free_result", "guillotine_evm_destroy",
        ])
        _, _, key, value = self.lib.guillotine_set_storage.call_args.args
        self.assertEqual(int.from_bytes(key, "big"), 1)
        self.assertEqual(int.from_bytes(value, "big"), 2)

    def test_failed_setup_destroys_vm_without_executing(self):
        self.lib.guillotine_set_nonce.return_value = False
        with self.assertRaisesRegex(RuntimeError, "set_nonce"):
            self.run_workload()
        self.lib.guillotine_execute_tx.assert_not_called()
        self.lib.guillotine_evm_destroy.assert_called_once_with(1)

    def test_null_result_destroys_vm_without_freeing_null(self):
        self.lib.guillotine_execute_tx.return_value = None
        with self.assertRaisesRegex(RuntimeError, "execute_tx"):
            self.run_workload()
        self.lib.guillotine_free_result.assert_not_called()
        self.lib.guillotine_evm_destroy.assert_called_once_with(1)

    def test_detects_inconsistent_repetitions(self):
        changed = ctypes.pointer(runner.EvmResult(success=True, gas_left=11))
        self.lib.guillotine_execute_tx.side_effect = [self.result, self.result, changed]
        with self.assertRaisesRegex(RuntimeError, "inconsistent"):
            self.run_workload(2)
        self.assertEqual(self.lib.guillotine_free_result.call_count, 3)
        self.assertEqual(self.lib.guillotine_evm_destroy.call_count, 3)


if __name__ == "__main__":
    unittest.main()
