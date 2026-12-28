#!/usr/bin/env python3
"""Unit tests for scripts/ab-perf-gate.py."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent / "ab-perf-gate.py"
SPEC = importlib.util.spec_from_file_location("ab_perf_gate", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
gate = importlib.util.module_from_spec(SPEC)
sys.modules["ab_perf_gate"] = gate
SPEC.loader.exec_module(gate)

REPO_LOG = SCRIPT_PATH.parent.parent / "docs" / "research" / "failed-experiments.md"


def metric(median: float, *, sd: float = 0.4, n: int = 6, base_min: float = 10926.0, wins: int | None = None) -> dict:
    return {
        "median_delta_pct": median, "mean_delta_pct": median, "pair_sd_pct": sd, "stderr_pct": round(sd / n**0.5, 3),
        "cand_wins": n if wins is None and median < 0 else (wins or 0), "base_min_ms": base_min,
        "cand_min_ms": round(base_min * (1 + median / 100.0), 2), "min_delta_ms": round(base_min * median / 100.0, 2),
        "min_delta_pct": median, "pair_deltas_pct": [median] * n,
    }


def report(cold: float, warm: float = 0.0, *, pairs: int = 6, **kw) -> dict:
    return {
        "parity": True, "expected_transactions": 298346, "host": "nyc-02", "clean_pairs": pairs, "rejected_pairs": 1,
        "metrics": {"cold_ms": metric(cold, n=pairs, **kw), "realistic_warm_ms": metric(warm, n=pairs, base_min=5000.0)},
    }


LOG = """# Failed Experiments

Intro.

---

## 1. First dead end (Team Astra — Killed Round 1, 2026-12-05)

- **Location:** `/tmp/x`
- **Hypothesis:** It is faster.
- **Measured Result:** It is not.
- **Root Cause:** Dispatch was never the bottleneck.
- **Lesson Learned:** Measure first.
"""


class DecideTests(unittest.TestCase):
    def test_requested_pair_count_is_a_lower_bound_on_both_reports(self) -> None:
        # Exhaust every completion boundary for both the control and experiment.
        for control in (False, True):
            minimum = 3 if control else 5
            for wanted in range(1, 12):
                for clean in range(1, wanted + 1):
                    trial = dict(report(0.0 if control else -3.0, pairs=clean), rounds_wanted=wanted)
                    d = gate.decide(report(-3.0), aa=trial) if control else gate.decide(trial)
                    expected = "KEEP" if clean == wanted and clean >= minimum else "INCONCLUSIVE"
                    self.assertEqual(d["verdict"], expected, (control, wanted, clean, d))

    def test_malformed_control_or_pair_counts_are_inconclusive(self) -> None:
        for invalid in [None, True, "6", [], {}, float("nan"), float("inf")]:
            aa = report(0.0)
            aa["metrics"]["cold_ms"]["median_delta_pct"] = invalid
            self.assertEqual(gate.decide(report(-3.0), aa=aa)["verdict"], "INCONCLUSIVE")
            for field in ("clean_pairs", "rounds_wanted"):
                self.assertEqual(gate.decide(dict(report(-3.0), **{field: invalid}))["verdict"], "INCONCLUSIVE")
        aa = report(0.0)
        del aa["metrics"]["cold_ms"]["median_delta_pct"]
        self.assertEqual(gate.decide(report(-3.0), aa=aa)["verdict"], "INCONCLUSIVE")

    def test_extra_guard_evidence_is_checked_before_display_rounding(self) -> None:
        ab = report(-3.0)
        for delta, verdict in [(0.5, "KEEP"), (0.5001, "DISCARD"), (float("nan"), "INCONCLUSIVE")]:
            ab["metrics"]["extra"] = {"median_delta_pct": delta}
            self.assertEqual(gate.decide(ab)["verdict"], verdict)

    def test_clear_win_is_kept(self) -> None:
        d = gate.decide(report(-2.5, -0.3))
        self.assertEqual(d["verdict"], "KEEP", d)
        self.assertEqual(d["primary"]["gain_pct"], 2.5)

    def test_slotstore_epoch_port_is_discarded_by_the_ms_gate(self) -> None:
        # 10,926 -> 10,697 ms (-2.1%) against a 350 ms gate: exact, faster, and still a discard.
        d = gate.decide(report(-2.1), min_gain_ms=350)
        self.assertEqual(d["verdict"], "DISCARD")
        self.assertTrue(any("350 ms gate" in r for r in d["reasons"]), d["reasons"])

    def test_gain_under_the_percentage_gate_is_discarded(self) -> None:
        self.assertEqual(gate.decide(report(-0.4))["verdict"], "DISCARD")

    def test_gain_inside_the_noise_is_discarded(self) -> None:
        d = gate.decide(report(-1.5, sd=2.5))
        self.assertEqual(d["verdict"], "DISCARD")
        self.assertTrue(any("standard error" in r for r in d["reasons"]), d["reasons"])

    def test_missing_guard_metric_or_nan_is_never_kept(self) -> None:
        rep = report(-2.5)
        del rep["metrics"]["realistic_warm_ms"]
        self.assertEqual(gate.decide(rep)["verdict"], "INCONCLUSIVE")
        rep = report(-2.5)
        rep["metrics"]["cold_ms"]["median_delta_pct"] = float("nan")
        self.assertEqual(gate.decide(rep)["verdict"], "INCONCLUSIVE")

    def test_outlier_pairs_that_carry_the_median_are_discarded(self) -> None:
        # Deltas [-5, -5, -5, +4.9, +4.9]: median -5%, mean -1.04%, standard error 2.4%.
        rep = report(-5.0, pairs=5)
        rep["metrics"]["cold_ms"].update(mean_delta_pct=-1.04, pair_sd_pct=5.42, stderr_pct=2.425)
        d = gate.decide(rep)
        self.assertEqual(d["verdict"], "DISCARD")
        self.assertTrue(any("standard error" in r for r in d["reasons"]), d["reasons"])

    def test_cold_win_that_costs_realistic_warm_is_discarded(self) -> None:
        d = gate.decide(report(-3.0, 0.9))
        self.assertEqual(d["verdict"], "DISCARD")
        self.assertTrue(any("Realistic Warm regresses" in r for r in d["reasons"]), d["reasons"])

    def test_metric_choice_swaps_primary_and_guard(self) -> None:
        d = gate.decide(report(0.2, -2.0), metric="realistic_warm_ms")
        self.assertEqual(d["verdict"], "KEEP", d)
        self.assertEqual(d["others"], {"cold_ms": 0.2})

    def test_too_few_clean_pairs_is_inconclusive_not_discard(self) -> None:
        self.assertEqual(gate.decide(report(-5.0, pairs=3))["verdict"], "INCONCLUSIVE")

    def test_parity_failure_discards_whatever_the_speed(self) -> None:
        d = gate.decide({"parity": False, "errors": ["exact_matches 298,345 != transactions 298,346"]})
        self.assertEqual(d["verdict"], "DISCARD")
        self.assertIn("298,345", d["reasons"][0])

    def test_drifting_aa_control_makes_the_result_inconclusive(self) -> None:
        self.assertEqual(gate.decide(report(-2.5), aa=report(-0.7))["verdict"], "INCONCLUSIVE")
        kept = gate.decide(report(-2.5), aa=report(0.1))
        self.assertEqual(kept["verdict"], "KEEP")
        self.assertEqual(kept["primary"]["aa_drift_pct"], 0.1)


class LogTests(unittest.TestCase):
    def test_repo_log_is_well_formed(self) -> None:
        entries, errors = gate.parse_log(REPO_LOG.read_text(encoding="utf-8"))
        self.assertEqual(errors, [])
        self.assertGreaterEqual(len(entries), 6)

    def test_missing_field_bad_heading_and_bad_numbering_are_reported(self) -> None:
        _, errors = gate.parse_log(LOG.replace("- **Lesson Learned:** Measure first.\n", ""))
        self.assertTrue(any("Lesson Learned" in e for e in errors), errors)
        _, errors = gate.parse_log(LOG.replace("## 1. First dead end (Team Astra — Killed Round 1, 2026-12-05)", "## First dead end"))
        self.assertTrue(any("heading" in e for e in errors), errors)
        _, errors = gate.parse_log(LOG.replace("## 1.", "## 4."))
        self.assertTrue(any("expected 1" in e for e in errors), errors)
        _, errors = gate.parse_log(LOG.replace("It is faster.", ""))
        self.assertTrue(any("empty" in e for e in errors), errors)

    def test_root_cause_heading_with_suffix_counts(self) -> None:
        _, errors = gate.parse_log(LOG.replace("**Root Cause:**", "**Root Cause & Portable Attribution:**"))
        self.assertEqual(errors, [])

    def run_cli(self, argv: list[str]) -> tuple[int, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = gate.main(argv)
        return rc, out.getvalue() + err.getvalue()

    def test_discard_appends_one_numbered_entry_and_is_idempotent(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "failed-experiments.md"
            log.write_text(LOG)
            ab = Path(tmp) / "ab.json"
            ab.write_text(json.dumps(report(-2.1)))
            argv = [
                "decide", "--ab", str(ab), "--log", str(log), "--title", "Epoch-stamped SlotStore entry", "--who", "Fable",
                "--date", "2026-12-06", "--hypothesis", "One 128-byte entry recovers 0.75 s.", "--min-gain-ms", "350",
            ]
            rc, text = self.run_cli(argv)
            self.assertEqual(rc, 2, text)
            self.assertIn("--root-cause and --lesson", text)
            self.assertEqual(log.read_text(), LOG)

            argv += ["--root-cause", "A warm SLOAD was already one probe.", "--lesson", "Split the state bucket first."]
            rc, text = self.run_cli(argv)
            self.assertEqual(rc, 1, text)
            entries, errors = gate.parse_log(log.read_text())
            self.assertEqual(errors, [])
            self.assertEqual([e["n"] for e in entries], [1, 2])
            body = log.read_text()
            self.assertIn("## 2. Epoch-stamped SlotStore entry (Fable — Discarded, 2026-12-06)", body)
            self.assertIn("`298,346/298,346`", body)
            self.assertIn("`10,926 → 10,697 ms`", body)
            self.assertIn("350 ms gate", body)

            rc, text = self.run_cli(argv)
            self.assertEqual(rc, 1)
            self.assertIn("already logged", text)
            self.assertEqual(len(gate.parse_log(log.read_text())[0]), 2)

    def test_keep_and_inconclusive_never_write_the_log(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "failed-experiments.md"
            log.write_text(LOG)
            for rep, want in ((report(-2.5), 0), (report(-2.5, pairs=2), 3)):
                ab = Path(tmp) / "ab.json"
                ab.write_text(json.dumps(rep))
                rc, _ = self.run_cli(["decide", "--ab", str(ab), "--log", str(log), "--title", "T", "--hypothesis", "H"])
                self.assertEqual(rc, want)
            self.assertEqual(log.read_text(), LOG)

    def test_incomplete_experiments_and_controls_never_issue_a_verdict(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ab, aa, log = (Path(tmp) / name for name in ("ab.json", "aa.json", "log.md"))
            log.write_text(LOG)
            argv = ["decide", "--ab", str(ab), "--aa", str(aa), "--log", str(log),
                    "--title", "T", "--hypothesis", "H", "--json"]
            for clean_ab, clean_aa in [(5, 4), (6, 3), (6, 4)]:
                ab.write_text(json.dumps(dict(report(-2.5, pairs=clean_ab), rounds_wanted=6)))
                aa.write_text(json.dumps(dict(report(0.1, pairs=clean_aa), rounds_wanted=4)))
                rc, text = self.run_cli(argv)
                complete = (clean_ab, clean_aa) == (6, 4)
                self.assertEqual(rc, 0 if complete else 3, text)
                self.assertEqual(json.loads(text)["verdict"], "KEEP" if complete else "INCONCLUSIVE")
            self.assertEqual(log.read_text(), LOG)

    def test_check_log_cli(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "failed-experiments.md"
            log.write_text(LOG)
            self.assertEqual(self.run_cli(["check-log", "--log", str(log)])[0], 0)
            log.write_text(LOG.replace("- **Hypothesis:** It is faster.\n", ""))
            self.assertEqual(self.run_cli(["check-log", "--log", str(log)])[0], 1)
            self.assertEqual(self.run_cli(["check-log", "--log", str(Path(tmp) / "absent.md")])[0], 1)


if __name__ == "__main__":
    unittest.main()
