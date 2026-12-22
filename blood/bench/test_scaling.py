#!/usr/bin/env python3
"""Checks of the scaling metric, its pairing and its refusals. No native library is needed."""
import contextlib
import gc
import io
import json
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

import bench
import scaling
from test_bench import FakeBlood, FakeZig, interpret

WORD = b"\x07" * 32


class FakeLib:
    """Answers the option calls; `ignore_request` keeps the default tiers whatever is asked."""

    def __init__(self, ignore_request=False, default_jit=False):
        self.ignore_request, self.default_jit = ignore_request, default_jit
        for name in ("init", "evm_create_with_fork", "evm_destroy", "set_code", "call", "free_result"):
            setattr(self, f"guillotine_{name}", mock.Mock())
        self.guillotine_get_last_error = mock.Mock(return_value=b"")
        self.guillotine_execution_options_default = mock.Mock(side_effect=self.default)
        self.guillotine_evm_create_with_options = mock.Mock(side_effect=self.create)
        self.guillotine_get_execution_options = mock.Mock(side_effect=self.effective)

    def fill(self, options, cold, fusion, jit):
        options._obj.struct_size = 24
        options._obj.enable_cold_tier0, options._obj.enable_fusion = cold, fusion
        options._obj.enable_jit, options._obj.jit_hot_threshold = jit, 2
        options._obj.cold_tier0_osr_gas = 50_000

    def default(self, options):
        self.fill(options, True, True, self.default_jit)

    def create(self, block, options):
        asked = options._obj
        self.tiers = (asked.enable_cold_tier0, asked.enable_fusion, asked.enable_jit)
        if self.ignore_request:
            self.tiers = (True, True, self.default_jit)
        return 1

    def effective(self, handle, options):
        self.fill(options, *self.tiers)
        return True


def tiers(name, **kwargs):
    with mock.patch.object(bench.engines.ctypes, "CDLL", return_value=FakeLib(**kwargs)):
        return scaling.TierZig("fake", scaling.REFERENCES[name]).tiers()


class Metric(unittest.TestCase):
    def test_fixed_cost_cancels(self):
        # Zig: 9000 ns fixed + 2 ns/gas. Blood: 10 ns fixed + 3 ns/gas. 100 gas, then 500.
        times = {"zig": ([9200] * 6, [10_000] * 6), "blood": ([310] * 6, [1510] * 6)}
        got = scaling.compare(times, 400)
        self.assertEqual(got["zig"]["ns_per_gas_p50"], 2)
        self.assertEqual(got["blood"]["ns_per_gas_p50"], 3)
        self.assertEqual(got["blood"]["ns_per_gas_ci95"], [3, 3])
        self.assertEqual(got["blood"]["median_time_growth_ns"], 1200)
        self.assertEqual(got["blood_over_zig_p50"], 1.5)
        self.assertEqual(got["verdict"], "Blood costs more")

    def test_growth_is_paired_by_round(self):
        # Drift moves both sizes of a round together, so the paired growth stays 10.
        got = scaling.growth([0, 100, 5, 70, 30, 900], [10, 110, 15, 80, 40, 910], 1)
        self.assertEqual(got["paired_growth_ns"], [10] * 6)
        self.assertEqual(got["ns_per_gas_ci95"], [10, 10])

    def verdict(self, zig, blood):
        zero = [0] * len(zig)
        return scaling.compare({"zig": (zero, zig), "blood": (zero, blood)}, 1)

    def test_blood_costs_less(self):
        self.assertEqual(self.verdict([10] * 6, [5] * 6)["verdict"], "Blood costs less")

    def test_interval_around_one_is_inconclusive(self):
        got = self.verdict([10] * 6, [9, 9, 9, 11, 11, 11])
        self.assertEqual(got["verdict"], "inconclusive: the interval includes 1")
        self.assertEqual(got["blood_over_zig_ci95"], [0.9, 1.1])

    def test_too_few_rounds_is_inconclusive(self):
        got = self.verdict([10] * 4, [5] * 4)
        self.assertEqual(got["verdict"], "inconclusive: fewer than 6 rounds")
        self.assertIsNone(got["zig"]["ns_per_gas_ci95"])

    def test_growth_lost_in_noise_has_no_ratio(self):
        for zig, blood in (([10] * 5 + [-1], [5] * 6), ([10] * 6, [5] * 5 + [0])):
            got = self.verdict(zig, blood)
            self.assertIsNone(got["blood_over_zig_p50"])
            self.assertEqual(got["verdict"], "inconclusive: a round did not take longer at 5N")


class Pairing(unittest.TestCase):
    args = types.SimpleNamespace(rounds=4, batch=2, warmup=3)

    def scale(self, make=lambda n: (n.to_bytes(2, "big"), WORD), gas=lambda n: 10 * n):
        calls = []

        def measure(blood, zig, name, code, output, args):
            n = int.from_bytes(code, "big")
            calls.append((n, args.rounds, args.batch, args.warmup))
            return {
                "gas_used": gas(n),
                "bytecode_sha256": str(n),
                "zig": {"batch_ns_per_call": [n, n]},
                "blood": {"batch_ns_per_call": [2 * n, 2 * n]},
            }

        with mock.patch.object(bench, "measure", measure):
            return scaling.scale(None, None, "fake", make, 100, self.args), calls

    def test_sizes_alternate_and_only_the_first_block_warms_up(self):
        got, calls = self.scale()
        self.assertEqual(calls, [(100, 2, 2, 3), (500, 2, 2, 3), (500, 2, 2, 0), (100, 2, 2, 0)])
        self.assertEqual(got["gas_growth"], 4000)
        self.assertEqual(got["zig"]["paired_growth_ns"], [400] * 4)
        self.assertEqual(got["blood_over_zig_p50"], 2)

    def test_programs_must_differ_only_in_count(self):
        with self.assertRaisesRegex(SystemExit, "length"):
            self.scale(make=lambda n: (bytes(n), WORD))

    def test_gas_must_grow(self):
        with self.assertRaisesRegex(SystemExit, "gas"):
            self.scale(gas=lambda n: 7)

    def test_a_wrong_result_stops_the_run(self):
        make = lambda n: (b"\x00", WORD)  # noqa: E731
        for blood, zig in (
            (FakeBlood(b"\x08" * 32), FakeZig(WORD)),
            (FakeBlood(WORD), FakeZig(b"\x08" * 32)),
            (FakeBlood(WORD, wrong_after=20), FakeZig(WORD)),
        ):
            with self.assertRaisesRegex(SystemExit, "returned"):
                scaling.scale(blood, zig, "fake", make, 100, self.args)

    def test_real_workloads_keep_their_length(self):
        for name, (make, n) in scaling.WORKLOADS.items():
            self.assertEqual(len(make(n)[0]), len(make(scaling.FACTOR * n)[0]), name)

    def test_real_workloads_return_the_expected_word_at_both_sizes(self):
        for name, (make, n) in scaling.WORKLOADS.items():
            for size in (n, scaling.FACTOR * n):
                code, output = make(size)
                self.assertEqual(interpret(code)[0], output, f"{name} n={size}")

    def test_both_memory_workloads_are_labeled(self):
        self.assertIs(scaling.WORKLOADS["memory-steady"][0], bench.memory_steady)
        self.assertIs(scaling.WORKLOADS["memory-expanding"][0], bench.memory_expanding)
        self.assertNotIn("memory", scaling.WORKLOADS)

    def test_a_gas_difference_stops_the_run(self):
        make, n = scaling.WORKLOADS["memory-steady"]
        output = make(n)[1]
        with self.assertRaisesRegex(SystemExit, "Zig returned"):
            scaling.scale(FakeBlood(output), FakeZig(output, left=122), "fake", make, n, self.args)


class Tiers(unittest.TestCase):
    def test_each_reference_records_configured_and_effective_tiers(self):
        want = {"tier0-start-unfused": (True, False), "tier1-fused": (False, True), "default": (True, True)}
        self.assertEqual(set(scaling.REFERENCES), set(want))
        for name, (cold, fusion) in want.items():
            got = tiers(name)
            self.assertEqual(got["configured"], got["effective"])
            self.assertEqual(got["effective"]["enable_cold_tier0"], cold)
            self.assertEqual(got["effective"]["enable_fusion"], fusion)
            self.assertFalse(got["effective"]["enable_jit"])

    def test_ignored_options_are_refused(self):
        with self.assertRaisesRegex(RuntimeError, "asked for"):
            tiers("tier1-fused", ignore_request=True)


class Main(unittest.TestCase):
    def run_main(self, default_jit):
        """Run the command line against a fake library: (timed names, report or None, error or None)."""
        timed, error = [], None

        def measure(blood, zig, name, code, output, args):
            timed.append(name)
            n = int(name.split("=")[1])
            batches = {"batch_ns_per_call": [n] * args.rounds}
            return {"gas_used": n, "bytecode_sha256": "", "zig": batches, "blood": batches}

        self.addCleanup(gc.enable)
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "report.json"
            argv = ["scaling.py", "--blood-lib", "b", "--zig-lib", "z", "--blood-build", "b", "--zig-build", "z"]
            argv += ["--revision", "r", "--rounds", "30", "--batch", "2", "--json", str(path)]
            with (
                mock.patch.object(sys, "argv", argv),
                mock.patch.object(bench.engines.ctypes, "CDLL", return_value=FakeLib(default_jit=default_jit)),
                mock.patch.object(bench.engines, "Blood"),
                mock.patch.object(bench.engines, "artifact", return_value={}),
                mock.patch.object(bench, "measure", measure),
                contextlib.redirect_stdout(io.StringIO()),
            ):
                try:
                    scaling.main()
                except SystemExit as stop:
                    error = str(stop)
            report = json.loads(path.read_text()) if path.exists() else None
        return timed, report, error

    def test_jit_in_the_last_reference_stops_the_run_before_any_timing(self):
        # Only `default` inherits the JIT here, so checking each reference as it is timed is too late.
        self.assertEqual(list(scaling.REFERENCES)[-1], "default")
        timed, report, error = self.run_main(default_jit=True)
        self.assertRegex(error, "default.*JIT")
        self.assertEqual(timed, [])
        self.assertIsNone(report)

    def test_references_without_jit_are_timed_and_recorded(self):
        timed, report, error = self.run_main(default_jit=False)
        self.assertIsNone(error)
        self.assertTrue(timed)
        self.assertEqual(set(report["references"]), set(scaling.REFERENCES))
        for entry in report["references"].values():
            self.assertIs(entry["tiers"]["effective"]["enable_jit"], False)
            self.assertEqual(set(entry["workloads"]), set(scaling.WORKLOADS))


if __name__ == "__main__":
    unittest.main()
