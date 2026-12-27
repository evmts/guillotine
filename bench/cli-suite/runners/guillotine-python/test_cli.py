"""Check the Python runner's FFI calls without loading a shared library."""

import ctypes
import importlib.util
import io
import itertools
import json
import marshal
import os
import random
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

    def test_transaction_layout_and_balance_check(self):
        if ctypes.sizeof(ctypes.c_void_p) == 8:
            self.assertEqual(ctypes.sizeof(runner.TxParamsFFI), 232)
            self.assertEqual(runner.TxParamsFFI.disable_balance_check.offset, 224)
        rng = random.Random(0xBE8067F3)
        workload = json.loads(self.path.read_text())
        for size in [0, 1, 31, 32, 33, 224] + [rng.randrange(512) for _ in range(32)]:
            data = rng.randbytes(size)
            workload["tx"]["input"] = "0x" + data.hex()
            self.path.write_text(json.dumps(workload))
            with self.subTest(size=size):
                self.run_workload()
                _, ptr = self.lib.guillotine_execute_tx.call_args.args
                tx = ctypes.cast(ptr, ctypes.POINTER(runner.TxParamsFFI)).contents
                self.assertIs(tx.disable_balance_check, False)
                self.assertEqual(tx.input_len, size)
                self.assertEqual(ctypes.string_at(tx.input, size), data)

    def test_optimization_preserves_the_entire_program(self):
        # Check structural equality of the compiled module, including nested functions,
        # constants, jump targets and exception handlers.
        script = HERE / "cli.py"
        source = script.read_bytes()
        baseline = compile(source, str(script), "exec", dont_inherit=True, optimize=0)
        for level in (1, 2):
            with self.subTest(level=level):
                optimized = compile(source, str(script), "exec", dont_inherit=True, optimize=level)
                self.assertEqual(marshal.dumps(optimized), marshal.dumps(baseline))

    def test_only_transaction_execution_is_measured(self):
        # Large warmup, then measured durations of 7 and 11 ns.
        self.lib.clock.side_effect = [0, 1000, 1100, 1107, 1200, 1211]
        with patch.object(runner.time, "perf_counter_ns", self.lib.clock):
            result = self.run_workload(2)
        self.assertEqual(result["exec_total_ns"], 18)
        self.assertEqual(result["exec_per_run_ns"], 9)
        calls = [call[0] for call in self.lib.method_calls]
        self.assertEqual(calls.count("clock"), 6)
        for index, name in enumerate(calls):
            if name == "guillotine_execute_tx":
                self.assertEqual(calls[index - 1:index + 2], ["clock", name, "clock"])

    def test_all_setup_traces_through_two_accounts_and_two_slots(self):
        # The first failed call determines the entire remaining trace. Enumerate
        # each such prefix and the all-success case, quotienting unused outcomes.
        workload = json.loads(self.path.read_text())
        layouts = list(itertools.product((False, True), range(3)))
        for count in range(3):
            for shape in itertools.product(layouts, repeat=count):
                workload["accounts"] = []
                calls = ["evm_create_with_fork"]
                for index, (has_code, slots) in enumerate(shape):
                    workload["accounts"].append(dict(
                        self.account, address=hex(index + 1),
                        code="0x00" if has_code else "0x",
                        storage=[[hex(key), "0x01"] for key in range(slots)],
                    ))
                    calls += ["set_balance", "set_nonce"]
                    if has_code:
                        calls.append("set_code")
                    calls += ["set_storage"] * slots
                calls.append("execute_tx")
                self.path.write_text(json.dumps(workload))
                for stop in range(len(calls) + 1):
                    with self.subTest(shape=shape, stop=stop):
                        self.lib.reset_mock(side_effect=True)
                        for name in set(calls):
                            outcomes = [i != stop for i, call in enumerate(calls) if call == name]
                            if name == "execute_tx":
                                outcomes = [self.result if outcomes[0] else None]
                            getattr(self.lib, "guillotine_" + name).side_effect = outcomes
                        expected = ["init", *calls[:stop + 1]]
                        if stop == len(calls):
                            self.assertTrue(self.run_workload()["success"])
                            expected.append("free_result")
                        else:
                            with self.assertRaises(RuntimeError):
                                self.run_workload()
                        if stop > 0:
                            expected.append("evm_destroy")
                        self.assertEqual([call[0] for call in self.lib.method_calls],
                                         ["guillotine_" + name for name in expected])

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
