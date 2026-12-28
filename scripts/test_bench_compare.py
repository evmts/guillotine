#!/usr/bin/env python3
"""Unit tests for scripts/bench-compare.py."""

from __future__ import annotations

import importlib.util
import json
import math
import random
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent / "bench-compare.py"
SPEC = importlib.util.spec_from_file_location("bench_compare", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
bench_compare = importlib.util.module_from_spec(SPEC)
sys.modules["bench_compare"] = bench_compare
SPEC.loader.exec_module(bench_compare)


class BenchCompareTests(unittest.TestCase):
    def test_partial_compare_report_keeps_the_regressed_mode(self) -> None:
        fused = {"name": "opcode/ADD", "mode": "tailcall+fusions", "hardfork": "OSAKA",
                 "status": "ok", "statistics": {"median_ns": 100}}
        loop = dict(fused, mode="loop")
        control = dict(fused, name="opcode/CLZ")
        with tempfile.TemporaryDirectory() as tmp:
            base, cand, summary = (Path(tmp) / name for name in ("base.json", "cand.json", "summary.json"))
            base.write_text(json.dumps({"schema_version": 1, "results": [fused, loop, control]}))
            cand.write_text(json.dumps({"schema_version": 1, "results": [
                control, dict(loop, status="unavailable", statistics=None), dict(fused, statistics={"median_ns": 200})
            ]}))
            command = [sys.executable, str(SCRIPT_PATH), str(base), str(cand), "--json-out", str(summary)]
            result = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            report = json.loads(summary.read_text())
            self.assertEqual(report["matched"], 2)
            self.assertEqual(report["regressed"], 1)
            self.assertEqual([row["name"] for row in report["rows"]],
                             ["opcode/ADD [tailcall+fusions/OSAKA]", "opcode/CLZ"])
            filtered = subprocess.run(command + ["--filter", "FUSIONS/OSAKA"], capture_output=True, text=True)
            self.assertEqual(filtered.returncode, 1, filtered.stdout + filtered.stderr)
            self.assertEqual(json.loads(summary.read_text())["matched"], 1)

    def test_single_rows_with_different_modes_or_hardforks_do_not_match(self) -> None:
        row = {"name": "opcode/ADD", "mode": "loop", "hardfork": "OSAKA",
               "status": "ok", "statistics": {"median_ns": 100}}
        base = bench_compare._extract_series({"results": [row]})
        for different in (dict(row, mode="tailcall+fusions"), dict(row, hardfork="PRAGUE")):
            cand = bench_compare._extract_series({"results": [different]})
            self.assertEqual(bench_compare.compare_series(base, cand), ([], 1.0))

    def test_duplicate_identity_is_invalid_input(self) -> None:
        row = {"name": "opcode/ADD", "mode": "loop", "hardfork": "OSAKA",
               "status": "ok", "statistics": {"median_ns": 100}}
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "report.json"
            path.write_text(json.dumps({"results": [row, dict(row, statistics={"median_ns": 50})]}))
            result = subprocess.run([sys.executable, str(SCRIPT_PATH), str(path), str(path)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn("duplicate", result.stderr.lower())
            self.assertIn("opcode/ADD", result.stderr)
        micro = {"name": "slot_hash/hash_52b", "median_ns_per_op": 2}
        with self.assertRaisesRegex(ValueError, "duplicate.*slot_hash"):
            bench_compare._extract_series({"kind": "micro-bench", "results": [micro, micro]})

    def test_report_variants_match_exactly_the_shared_successful_rows(self) -> None:
        rng = random.Random(0xB3C4)
        variants = [(name, mode, fork) for name in ("ADD", "CLZ")
                    for mode in ("loop", "tailcall+fusions") for fork in ("PRAGUE", "OSAKA")]
        for trial in range(100):
            reports = []
            successes = []
            for side in (0, 1):
                rows = []
                timings = {}
                for index, (name, mode, fork) in enumerate(variants):
                    status = rng.choice(("ok", "ok", "failed", "unavailable"))
                    stats = None
                    if status == "ok":
                        timings[index] = 100 + 10 * index + side
                        stats = {"median_ns": timings[index]}
                    rows.append(dict(name=name, mode=mode, hardfork=fork, status=status, statistics=stats))
                rng.shuffle(rows)
                reports.append(bench_compare._extract_series({"results": rows}))
                successes.append(timings)
            matched, _ = bench_compare.compare_series(*reports)
            expected = [(successes[0][i], successes[1][i]) for i in successes[0] if i in successes[1]]
            self.assertCountEqual([(row.base_median, row.cand_median) for row in matched], expected, trial)

    def test_percent_gates_are_strict_with_and_without_samples(self) -> None:
        # Each neighbor is one representable float from its exact threshold.
        for count in (0, 10):
            base = bench_compare.BenchSeries("bench", "ns/op", 100, 100, samples=(100,) * count)
            for median, status in (
                (math.nextafter(105, math.inf), "REGRESSED"),
                (105, "UNCHANGED"),
                (math.nextafter(105, 0), "UNCHANGED"),
                (math.nextafter(97, math.inf), "UNCHANGED"),
                (97, "UNCHANGED"),
                (math.nextafter(97, 0), "IMPROVED"),
            ):
                with self.subTest(samples=count, median=median):
                    cand = bench_compare.BenchSeries("bench", "ns/op", median, median, samples=(median,) * count)
                    rows, _ = bench_compare.compare_series({"bench": base}, {"bench": cand}, bootstrap_resamples=20)
                    self.assertEqual(rows[0].status, status)

    def test_normalizing_per_call_medians_preserves_percent_boundaries(self) -> None:
        for calls, median, expected in ((9, 105, 5.0), (11, 97, -3.0)):
            row = {"name": "opcode/ADD", "mode": "loop", "hardfork": "OSAKA", "status": "ok",
                   "operations_per_call": calls, "statistics": {"median_ns": 100}}
            base = bench_compare._extract_series({"results": [row]})
            cand = bench_compare._extract_series({"results": [dict(row, statistics={"median_ns": median})]})
            rows, _ = bench_compare.compare_series(base, cand)
            self.assertEqual(rows[0].status, "UNCHANGED")
            self.assertEqual(rows[0].delta_pct, expected)

    def test_different_batch_sizes_preserve_percent_gates(self) -> None:
        # 47c058ba: changing batch size must not turn a tie into a regression.
        # Both times are per seven operations, with one tick on either side.
        def report(batch: int, ticks: int):
            row = {"name": "ADD", "status": "ok", "operations_per_call": 7 * batch,
                   "statistics": {"median_ns": ticks}}
            return bench_compare._extract_series({"results": [row]})

        rng = random.Random(0x47C058BA)
        for _ in range(100):
            left, right = rng.sample(range(1, 32), 2)
            base = report(left, 100 * left)
            for rate, offset, expected in ((97, -1, "IMPROVED"), (97, 0, "UNCHANGED"),
                                           (97, 1, "UNCHANGED"), (105, -1, "UNCHANGED"),
                                           (105, 0, "UNCHANGED"), (105, 1, "REGRESSED")):
                candidate = report(right, rate * right + offset)
                rows, _ = bench_compare.compare_series(base, candidate)
                self.assertEqual(rows[0].status, expected, (left, right, rate, offset))
                if offset == 0:
                    self.assertEqual(rows[0].delta_pct, rate - 100)

    def test_cli_reports_only_strict_regressions_across_batch_sizes(self) -> None:
        def write(path: Path, size: int, times: list[int]) -> None:
            rows = [{"name": name, "status": "ok", "operations_per_call": size,
                     "statistics": {"median_ns": ticks}}
                    for name, ticks in zip(("ADD", "SUB", "MUL"), times, strict=True)]
            path.write_text(json.dumps({"results": rows}))

        with tempfile.TemporaryDirectory() as tmp:
            base, cand, out = (Path(tmp) / name for name in ("base.json", "cand.json", "report.json"))
            write(base, 14, [200, 200, 200])
            for extra in (0, 1):
                write(cand, 21, [315, 291, 315 + extra])
                result = subprocess.run([sys.executable, str(SCRIPT_PATH), str(base), str(cand),
                                         "--json-out", str(out)], capture_output=True, text=True)
                self.assertEqual(result.returncode, extra, result.stdout + result.stderr)
                payload = json.loads(out.read_text())
                self.assertEqual(payload["matched"], 3)
                self.assertEqual(payload["regressed"], extra)
                self.assertEqual(payload["improved"], 0)
                self.assertIn(f"unchanged={3 - extra}", result.stdout)
                out.unlink()

    def test_block_percent_boundaries_exit_zero(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base, cand = Path(tmp) / "base.json", Path(tmp) / "cand.json"
            base.write_text('{"blocks":1,"warm_median_ms":1.0,"cold_ms":100.0}')
            cand.write_text('{"blocks":1,"warm_median_ms":1.05,"cold_ms":97.0}')
            result = subprocess.run([sys.executable, str(SCRIPT_PATH), str(base), str(cand)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("unchanged=2", result.stdout)

    def test_mann_whitney_distinguishes_shifted_vs_identical(self) -> None:
        base = tuple(100.0 + i for i in range(20))
        same = tuple(100.0 + i for i in range(20))
        regressed = tuple(120.0 + i for i in range(20))
        self.assertGreater(bench_compare.mann_whitney_u_pvalue(base, same), 0.9)
        self.assertLess(bench_compare.mann_whitney_u_pvalue(base, regressed), 1e-5)

    def test_micro_bench_schema_flags_regression_and_improvement(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base_path = Path(tmp) / "base.json"
            cand_path = Path(tmp) / "cand.json"
            base_payload = {
                "kind": "micro-bench",
                "results": [
                    {
                        "name": "barrett_mulmod/cached",
                        "ops_per_iter": 100,
                        "median_ns_per_op": 10.0,
                        "mean_ns_per_op": 10.0,
                        "p95_ns_per_op": 10.5,
                        "mad_ns_per_op": 0.1,
                        "cv_pct": 1.0,
                        "samples_ns": [1000, 1005, 995, 1002, 998, 1001, 999, 1004, 996, 1000],
                    },
                    {
                        "name": "keccak_fast/hash_32b",
                        "ops_per_iter": 100,
                        "median_ns_per_op": 20.0,
                        "mean_ns_per_op": 20.0,
                        "p95_ns_per_op": 20.5,
                        "mad_ns_per_op": 0.2,
                        "cv_pct": 1.0,
                        "samples_ns": [2000, 2005, 1995, 2002, 1998, 2001, 1999, 2004, 1996, 2000],
                    },
                    {
                        "name": "noisy_kernel",
                        "ops_per_iter": 100,
                        "median_ns_per_op": 10.0,
                        "mean_ns_per_op": 12.0,
                        "cv_pct": 30.0,
                        "samples_ns": [700, 1500, 800, 1400, 950, 1050, 750, 1450, 1000, 1000],
                    },
                ],
            }
            cand_payload = {
                "kind": "micro-bench",
                "results": [
                    {
                        "name": "barrett_mulmod/cached",
                        "ops_per_iter": 100,
                        "median_ns_per_op": 8.0,
                        "mean_ns_per_op": 8.0,
                        "p95_ns_per_op": 8.4,
                        "mad_ns_per_op": 0.1,
                        "cv_pct": 1.0,
                        "samples_ns": [800, 805, 795, 802, 798, 801, 799, 804, 796, 800],
                    },
                    {
                        "name": "keccak_fast/hash_32b",
                        "ops_per_iter": 100,
                        "median_ns_per_op": 24.0,
                        "mean_ns_per_op": 24.0,
                        "p95_ns_per_op": 24.5,
                        "mad_ns_per_op": 0.2,
                        "cv_pct": 1.0,
                        "samples_ns": [2400, 2405, 2395, 2402, 2398, 2401, 2399, 2404, 2396, 2400],
                    },
                    {
                        "name": "noisy_kernel",
                        "ops_per_iter": 100,
                        "median_ns_per_op": 11.2,
                        "mean_ns_per_op": 12.5,
                        "cv_pct": 32.0,
                        "samples_ns": [720, 1550, 820, 1480, 1100, 1140, 740, 1500, 1120, 1120],
                    },
                ],
            }
            base_path.write_text(json.dumps(base_payload), encoding="utf-8")
            cand_path.write_text(json.dumps(cand_payload), encoding="utf-8")

            b = bench_compare.load_report(base_path)
            c = bench_compare.load_report(cand_path)
            rows, geomean = bench_compare.compare_series(b, c, bootstrap_resamples=300)
            by_name = {r.name: r for r in rows}
            self.assertEqual(by_name["barrett_mulmod/cached"].status, "IMPROVED")
            self.assertEqual(by_name["keccak_fast/hash_32b"].status, "REGRESSED")
            # Noisy bimodal samples should NOT trigger a false-positive REGRESSED.
            self.assertEqual(by_name["noisy_kernel"].status, "NOISY")
            self.assertGreater(geomean, 0.9)

            # CLI must exit 1 because keccak_fast/hash_32b regressed.
            out_json = Path(tmp) / "summary.json"
            rc = bench_compare.main([str(base_path), str(cand_path), "--bootstrap", "200", "--json-out", str(out_json)])
            self.assertEqual(rc, 1)
            summary = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual(summary["regressed"], 1)
            self.assertEqual(summary["improved"], 1)

    def test_report_v1_and_blocks_schemas_supported(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p1 = Path(tmp) / "r1.json"
            p2 = Path(tmp) / "r2.json"
            r1 = {
                "schema_version": 1,
                "results": [
                    {
                        "name": "opcode/ADD",
                        "mode": "tailcall+fusions",
                        "hardfork": "OSAKA",
                        "status": "ok",
                        "operations_per_call": 100,
                        "statistics": {"median_ns": 500.0, "mean_ns": 505.0, "p95_ns": 520, "cv_pct": 1.2},
                    }
                ],
            }
            r2 = {
                "schema_version": 1,
                "results": [
                    {
                        "name": "opcode/ADD",
                        "mode": "tailcall+fusions",
                        "hardfork": "OSAKA",
                        "status": "ok",
                        "operations_per_call": 100,
                        "statistics": {"median_ns": 450.0, "mean_ns": 455.0, "p95_ns": 470, "cv_pct": 1.1},
                    }
                ],
            }
            p1.write_text(json.dumps(r1), encoding="utf-8")
            p2.write_text(json.dumps(r2), encoding="utf-8")
            self.assertEqual(bench_compare.main([str(p1), str(p2)]), 0)

            b1 = Path(tmp) / "blocks1.json"
            b2 = Path(tmp) / "blocks2.json"
            b1.write_text('{"blocks":100,"warm_median_ms":120.0,"cold_ms":200.0}\n', encoding="utf-8")
            b2.write_text('{"blocks":100,"warm_median_ms":100.0,"cold_ms":195.0}\n', encoding="utf-8")
            rows, geomean = bench_compare.compare_series(
                bench_compare.load_report(b1), bench_compare.load_report(b2)
            )
            self.assertEqual(len(rows), 2)
            self.assertGreater(geomean, 1.05)


if __name__ == "__main__":
    unittest.main()
