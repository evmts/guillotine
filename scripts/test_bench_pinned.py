#!/usr/bin/env python3
"""Unit tests for scripts/bench-pinned.py (pure logic; runs on any OS)."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT_PATH = Path(__file__).resolve().parent / "bench-pinned.py"
SPEC = importlib.util.spec_from_file_location("bench_pinned", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
bench_pinned = importlib.util.module_from_spec(SPEC)
sys.modules["bench_pinned"] = bench_pinned
SPEC.loader.exec_module(bench_pinned)

# A real result from the 2026-12-06 main sweep (nyc-01, core 1, JIT threshold 256).
GOOD = {
    "engine": "guillotine", "threads": 1, "jit": True, "start_block": 26498000, "end_block": 26498999,
    "blocks": 1000, "transactions": 298346, "exact_matches": 298346, "status_matches": 298346,
    "gas_matches": 298346, "actual_gas_total": 30287119142, "expected_gas_total": 30287119142,
    "cold_ms": 9706.68, "realistic_warm_ms": 4782.19, "realistic_warm_gas": 14966092430,
}
CLEAN_META = {"ncores": 1, "cpu_over_wall": 0.9991, "sib_busy_pct": 0.02, "runq_delay_ms": 2}

# EPYC 7443P: thread n pairs with n+24, six cores per L3.
SIBLINGS = {c: [c, c + 24] for c in range(24)}
L3 = {c: (c % 24) // 6 * 6 for c in range(48)}


class ParityTests(unittest.TestCase):
    def test_canonical_result_is_exact(self) -> None:
        self.assertEqual(bench_pinned.parity_errors(GOOD), [])

    def test_one_missing_transaction_fails(self) -> None:
        bad = dict(GOOD, exact_matches=298345)
        errors = bench_pinned.parity_errors(bad)
        self.assertTrue(any("exact_matches 298,345" in e for e in errors), errors)

    def test_gas_mismatch_fails_even_when_counts_match(self) -> None:
        bad = dict(GOOD, actual_gas_total=30287119141)
        self.assertTrue(bench_pinned.parity_errors(bad))

    def test_truncated_bundle_that_matches_itself_still_fails(self) -> None:
        short = dict(GOOD, transactions=1000, exact_matches=1000, status_matches=1000, gas_matches=1000)
        errors = bench_pinned.parity_errors(short)
        self.assertTrue(any("298,346" in e for e in errors), errors)

    def test_other_bundle_needs_an_explicit_count(self) -> None:
        other = dict(GOOD, start_block=1, end_block=500, transactions=77, exact_matches=77, status_matches=77,
                     gas_matches=77, actual_gas_total=5, expected_gas_total=5)
        self.assertTrue(any("--expect-txs" in e for e in bench_pinned.parity_errors(other)))
        self.assertEqual(bench_pinned.parity_errors(other, expect_txs=77), [])
        self.assertTrue(bench_pinned.parity_errors(other, expect_txs=78))

    def test_result_without_parity_fields_fails(self) -> None:
        self.assertTrue(bench_pinned.parity_errors({"cold_ms": 1.0}))


class NoiseTests(unittest.TestCase):
    def test_clean_run_passes(self) -> None:
        self.assertEqual(bench_pinned.noise_reasons(CLEAN_META), [])

    def test_preempted_run_is_rejected(self) -> None:
        reasons = bench_pinned.noise_reasons(dict(CLEAN_META, cpu_over_wall=0.9899))
        self.assertTrue(any("cpu/wall" in r for r in reasons), reasons)

    def test_busy_sibling_is_rejected_even_at_full_cpu_share(self) -> None:
        reasons = bench_pinned.noise_reasons(dict(CLEAN_META, cpu_over_wall=1.0, sib_busy_pct=10.5))
        self.assertTrue(any("sibling" in r for r in reasons), reasons)

    def test_timed_pass_ratio_overrides_process_ratio(self) -> None:
        log = "Cold run:     9706.68 ms\nCPU time:     cold 9705.94 ms, warm median 8953.20 ms (min: 8908.59 ms)\n"
        ratio = bench_pinned.timed_cpu_over_wall(log, GOOD)
        self.assertAlmostEqual(ratio, 0.9999, places=4)
        # Bundle-load I/O drags the process ratio to 0.98 on a clean core; the timed pass decides.
        self.assertEqual(bench_pinned.noise_reasons(dict(CLEAN_META, cpu_over_wall=0.981, timed_cpu_over_wall=ratio)), [])
        self.assertTrue(bench_pinned.noise_reasons(dict(CLEAN_META, cpu_over_wall=0.999, timed_cpu_over_wall=0.97)))
        self.assertIsNone(bench_pinned.timed_cpu_over_wall("no cpu line", GOOD))

    def test_thresholds_are_inclusive_of_the_stated_limits(self) -> None:
        self.assertEqual(bench_pinned.noise_reasons(dict(CLEAN_META, cpu_over_wall=0.99, sib_busy_pct=10.0)), [])

    def test_multicore_run_skips_cpu_over_wall_and_scales_runq_budget(self) -> None:
        meta = dict(CLEAN_META, ncores=5, cpu_over_wall=4.2, runq_delay_ms=4000)
        self.assertEqual(bench_pinned.noise_reasons(meta), [])
        self.assertTrue(bench_pinned.noise_reasons(dict(meta, runq_delay_ms=5001)))


class CorePickTests(unittest.TestCase):
    def test_parse_cpulist(self) -> None:
        self.assertEqual(bench_pinned.parse_cpulist("0-2,24,30-31\n"), [0, 1, 2, 24, 30, 31])

    def test_parse_proc_stat_and_busy(self) -> None:
        a = bench_pinned.parse_proc_stat("cpu  9 9 9 9 9 9 9 9\ncpu0 100 0 0 100 0 0 0 0\ncpu33 0 0 0 50 0 0 0 0\n")
        b = bench_pinned.parse_proc_stat("cpu0 175 0 0 125 0 0 0 0\ncpu33 0 0 0 150 0 0 0 0\n")
        self.assertAlmostEqual(bench_pinned.busy_pct(a, b, 0), 75.0)
        self.assertAlmostEqual(bench_pinned.busy_pct(a, b, 33), 0.0)

    def test_busy_sibling_disqualifies_an_otherwise_idle_core(self) -> None:
        load = {c: 0.0 for c in range(48)}
        load[24] = 95.0  # sibling of core 0
        cores, worst = bench_pinned.pick_cores(load, SIBLINGS, L3, [0, 1], 1)
        self.assertEqual(cores, [1])
        self.assertEqual(worst, 0.0)

    def test_pair_stays_inside_one_l3_domain(self) -> None:
        load = {c: 50.0 for c in range(48)}
        for cpu in (0, 24, 6, 30, 7, 31):  # core 0 idle in L3 0; cores 6 and 7 idle in L3 6
            load[cpu] = 0.0
        cores, worst = bench_pinned.pick_cores(load, SIBLINGS, L3, list(range(12)), 2)
        self.assertEqual(cores, [6, 7])
        self.assertEqual(worst, 0.0)

    def test_no_domain_with_enough_cores_raises(self) -> None:
        with self.assertRaises(ValueError):
            bench_pinned.pick_cores({}, SIBLINGS, L3, [0, 6], 2)


class CompareTests(unittest.TestCase):
    def test_config_mismatch_blocks_cold_vs_other_setup(self) -> None:
        self.assertEqual(bench_pinned.config_mismatch(GOOD, dict(GOOD, cold_ms=1.0)), [])
        self.assertTrue(bench_pinned.config_mismatch(GOOD, dict(GOOD, jit=False)))
        self.assertTrue(bench_pinned.config_mismatch(GOOD, dict(GOOD, realistic_warm_gas=1)))
        self.assertTrue(bench_pinned.config_mismatch(GOOD, dict(GOOD, threads=5)))

    def test_summary_compares_each_metric_with_itself(self) -> None:
        pairs = [
            {"base": {"cold_ms": 10000.0, "realistic_warm_ms": 5000.0}, "cand": {"cold_ms": 9800.0, "realistic_warm_ms": 5050.0}},
            {"base": {"cold_ms": 10100.0, "realistic_warm_ms": 5000.0}, "cand": {"cold_ms": 9898.0, "realistic_warm_ms": 5050.0}},
            {"base": {"cold_ms": 10000.0, "realistic_warm_ms": 5100.0}, "cand": {"cold_ms": 9800.0, "realistic_warm_ms": 5151.0}},
        ]
        s = bench_pinned.summarize_pairs(pairs)
        self.assertEqual(s["clean_pairs"], 3)
        cold, warm = s["metrics"]["cold_ms"], s["metrics"]["realistic_warm_ms"]
        self.assertAlmostEqual(cold["median_delta_pct"], -2.0, places=2)
        self.assertEqual(cold["cand_wins"], 3)
        self.assertAlmostEqual(cold["min_delta_ms"], -200.0, places=2)
        self.assertAlmostEqual(warm["median_delta_pct"], 1.0, places=2)
        self.assertEqual(warm["cand_wins"], 0)

    def test_summary_of_no_pairs_is_empty(self) -> None:
        self.assertEqual(bench_pinned.summarize_pairs([]), {"clean_pairs": 0, "metrics": {}})


class CliTests(unittest.TestCase):
    def test_failed_rerun_cannot_reuse_an_old_ab_report(self) -> None:
        def simulate(cores, siblings, command, out, worst):
            out.write_text(json.dumps(GOOD))
            return {"rc": 0, "clean": True, "noise": []}

        with tempfile.TemporaryDirectory() as tmp, patch.object(bench_pinned.platform, "system", return_value="Linux"), \
                patch.object(bench_pinned, "setup", return_value=([], {}, {})), \
                patch.object(bench_pinned, "wait_for_idle", return_value=([0, 1], 0)), \
                patch.object(bench_pinned, "run_pinned", side_effect=simulate) as run:
            argv = ["ab", "--base", "a", "--cand", "b", "--rounds", "1", "--out-dir", tmp]
            path = Path(tmp) / "ab.json"
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(bench_pinned.main(argv), bench_pinned.EXIT_OK)
            self.assertEqual(json.loads(path.read_text())["clean_pairs"], 1)
            run.side_effect = None
            run.return_value = {"rc": 1}
            self.assertEqual(bench_pinned.main(argv), bench_pinned.EXIT_FAILED)
            self.assertFalse(path.exists())

    def test_non_linux_refuses_with_exit_4(self) -> None:
        import platform
        if platform.system() == "Linux":
            self.skipTest("refusal path is for hosts that cannot pin")
        self.assertEqual(bench_pinned.main(["run", "--out", "/tmp/x.json", "--", "/bin/true"]), 4)


if __name__ == "__main__":
    unittest.main()
