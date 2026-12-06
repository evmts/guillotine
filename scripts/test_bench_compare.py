#!/usr/bin/env python3
"""Unit tests for scripts/bench-compare.py."""

from __future__ import annotations

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent / "bench-compare.py"
SPEC = importlib.util.spec_from_file_location("bench_compare", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
bench_compare = importlib.util.module_from_spec(SPEC)
import sys
sys.modules["bench_compare"] = bench_compare
SPEC.loader.exec_module(bench_compare)


class BenchCompareTests(unittest.TestCase):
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
