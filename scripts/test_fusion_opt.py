#!/usr/bin/env python3
"""Unit tests for scripts/fusion-opt.py (Resolution IV design, OOS guard, ridge analysis)."""
import json
import runpy
import tempfile
import unittest
from pathlib import Path

mod = runpy.run_path(str(Path(__file__).with_name("fusion-opt.py")))


class FusionOptTests(unittest.TestCase):
    def test_clusters_partition_all_66_fusions(self):
        self.assertEqual(len(mod["CLUSTERS"]), 16)
        self.assertEqual(len(mod["ALL_FUSIONS"]), 66)
        self.assertEqual(len(set(mod["ALL_FUSIONS"])), 66)

    def test_resolution_iv_factorial_is_balanced_and_orthogonal(self):
        runs = mod["hadamard_res4_design"]()
        self.assertEqual(len(runs), 32)
        for j in range(16):
            self.assertEqual(sum(r[j] for r in runs), 16)
            for k in range(j + 1, 16):
                self.assertEqual(sum(1 for r in runs if r[j] == 1 and r[k] == 1), 8)
        # Foldover property: second half is exact complement of first half
        for i in range(16):
            self.assertEqual(runs[i + 16], [1 - v for v in runs[i]])

    def test_design_deduplicates_all_and_none(self):
        specs = mod["generate_screening_design"]()
        names = [s["name"] for s in specs]
        self.assertIn("anchor_full_66", names)
        self.assertIn("anchor_empty_t0on", names)
        # 8 anchors + 30 non-trivial factorial rows = 38 distinct builds
        self.assertEqual(len(specs), 38)

    def test_oos_guard_rejects_canonical_overlap(self):
        with tempfile.TemporaryDirectory() as d:
            bad = Path(d) / "leak.json"
            bad.write_text(json.dumps({"chain_id": 1, "blocks": [{"number": 26498500}]}))
            with self.assertRaises(SystemExit):
                mod["check_out_of_sample"]([bad])

            good = Path(d) / "clean.json"
            good.write_text(json.dumps({"chain_id": 1, "blocks": [{"number": 26575000}]}))
            res = mod["check_out_of_sample"]([good])
            self.assertEqual(res[0]["start_block"], 26575000)

    def test_ridge_recovers_synthetic_cluster_effects(self):
        specs = mod["generate_screening_design"]()
        records = []
        # True synthetic model: C01 saves 4%, C07 saves 3%, C16 HURTS by 2%
        for s in specs:
            if not s["tier0_jumps"] or not s["prefer_add_dup1"]:
                continue
            mset = set(mod["ALL_FUSIONS"]) if s["mask"] == "all" else (set() if s["mask"] == "none" else set(s["mask"].split(",")))
            gain = 0.0
            if "PUSH_ADD_INLINE" in mset:
                gain += 0.04
            if "ISZERO_JUMPI" in mset:
                gain += 0.03
            if "PUSH_ADD_LIMBS4" in mset:
                gain -= 0.02
            ms = 1000.0 * (2.718281828 ** (-gain))
            records.append({**s, "cold_ms": ms})
        out = mod["analyze_factorial"](records, metric="cold_ms")
        by_name = {e["cluster"]: e for e in out["cluster_effects"]}
        self.assertGreater(by_name["C01_PUSH_ARITH_INLINE"]["contrast_pct"], 3.5)
        self.assertGreater(by_name["C07_CMP_JUMPI"]["contrast_pct"], 2.5)
        self.assertLess(by_name["C16_WIDE_LIMBS34"]["contrast_pct"], -1.5)
        self.assertGreater(out["loocv_r2"], 0.95)


if __name__ == "__main__":
    unittest.main()
