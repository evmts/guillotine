import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import mock

import bundle
import measure
import run
import score


def row(instructions, mispredicts=0):
    names = ("Bim", "I1mr", "D1mr", "D1mw", "ILmr", "DLmr", "DLmw")
    return {"Ir": instructions, "Bcm": mispredicts, **dict.fromkeys(names, 0)}


def timed(parent, child):
    return {"parent_ms": [parent] * 3, "child_ms": [child] * 3}


def pair(work, first, second=None):
    return {"parent": "a", "child": "b", "parent_counts": {"x": row(10_000)}, "child_counts": {"x": row(work)},
            "first": {"x": timed(100, first)}, "second": {} if second is None else {"x": timed(100, second)}}


class Skip(unittest.TestCase):
    def test_limit_is_exclusive_and_falling_work_skips(self):
        base = {"x": row(10_000)}
        self.assertTrue(score.skip(base, {"x": row(10_099)}))
        self.assertFalse(score.skip(base, {"x": row(10_100)}))
        self.assertTrue(score.skip(base, {"x": row(5_000)}))

    def test_mispredicts_alone_can_force_a_run(self):
        self.assertFalse(score.skip({"x": row(10_000)}, {"x": row(10_000, mispredicts=10)}))

    def test_one_bad_block_forces_a_run(self):
        base = {"x": row(10_000), "y": row(10_000)}
        self.assertFalse(score.skip(base, {"x": row(9_000), "y": row(11_000)}))

    def test_missing_or_failed_counts_run(self):
        good = {"x": row(10)}
        for parent, child in (({}, {}), (good, {}), (good, {"x": {"error": "crash"}}), ({"x": {"error": "crash"}}, good)):
            self.assertFalse(score.skip(parent, child))


class Verdict(unittest.TestCase):
    def test_regression_needs_both_sessions(self):
        self.assertEqual(score.regressions(pair(10_000, 104, 101)), {})
        self.assertEqual(score.regressions(pair(10_000, 104)), {})
        self.assertAlmostEqual(score.regressions(pair(10_000, 104, 106))["x"], 0.04)

    def test_go_needs_five_seen_regressions(self):
        quiet, caught = pair(10_000, 100), pair(12_000, 110, 110)
        self.assertEqual(score.evaluate([quiet] * 5 + [caught] * 5)["verdict"], "GO")
        self.assertEqual(score.evaluate([quiet] * 5 + [caught] * 4)["verdict"], "INCONCLUSIVE")

    def test_skipped_regressions_and_low_yield(self):
        quiet, caught = pair(10_000, 100), pair(12_000, 110, 110)
        self.assertEqual(score.evaluate([quiet] * 5 + [caught] * 5 + [pair(10_000, 104, 104)])["verdict"], "NO-GO")
        self.assertEqual(score.evaluate([quiet] * 5 + [caught] * 5 + [pair(10_000, 105, 106)])["verdict"], "KILL")
        self.assertEqual(score.evaluate([quiet] + [caught] * 5)["verdict"], "KILL")
        self.assertEqual(score.evaluate([quiet] * 2 + [caught] * 5)["verdict"], "NO-GO")
        self.assertEqual(score.evaluate([])["verdict"], "KILL")

    def test_mirror_turns_a_speedup_into_a_regression(self):
        faster = pair(8_000, 80, 80)
        self.assertEqual(score.regressions(faster), {})
        swapped = score.evaluate(score.mirrored([faster]))["rows"][0]
        self.assertFalse(swapped["skip"])
        self.assertAlmostEqual(swapped["worst"], 0.25)


class Parsing(unittest.TestCase):
    def test_callgrind_totals_pad_dropped_columns(self):
        self.assertEqual(measure.parse_callgrind("events: Ir Dr Bim\ntotals: 7 2\n"), {"Ir": 7, "Dr": 2, "Bim": 0})
        for text in ("events: Ir\ntotals: 0\n", "events: Ir\n"):
            with self.assertRaises(ValueError):
                measure.parse_callgrind(text)

    def test_cpu_time_uses_the_warm_minimum(self):
        line = "Warm mean:    9.00 ms (min: 8.00 ms)\nCPU time:     cold 5.10 ms, warm median 4.20 ms (min: 4.13 ms)\n"
        self.assertEqual(measure.parse_time(line), 4.13)
        with self.assertRaises(ValueError):
            measure.parse_time("ReceiptMismatch")

    def test_pair_flips_order_each_round(self):
        order = []
        with mock.patch.object(measure, "once", side_effect=lambda binary, *_: order.append(binary) or 1.0):
            measure.pair("p", "c", None, 0, 3, 1)
        self.assertEqual("".join(order), "pccppc")


class Changes(unittest.TestCase):
    def test_only_a_new_program_makes_a_pair(self):
        ledger = [{"sha": s, "code_sha256": d} for s, d in (("e", "B"), ("d", "B"), ("c", "A"), ("b", "B"), ("a", "A"))]
        self.assertEqual([(p["sha"], c["sha"]) for p, c in run.changes(ledger)], [("a", "b"), ("b", "c"), ("c", "d")])

    def test_a_commit_without_a_binary_stops_the_run(self):
        with self.assertRaises(SystemExit):
            run.changes([{"sha": "a", "code_sha256": None}])


class Bundles(unittest.TestCase):
    def test_same_seed_same_bytes(self):
        for name in bundle.BLOCKS:
            self.assertEqual(json.dumps(bundle.build(name)), json.dumps(bundle.build(name)))
        self.assertNotEqual(bundle.build("mixed", 1), bundle.build("mixed", 2))

    def test_calibration_rejects_a_failed_transaction(self):
        text = "  mismatch block=1 tx=0 type=0 status=false/true gas=16777216/0 diff=1\n"
        with TemporaryDirectory() as scratch, mock.patch.object(
                bundle.subprocess, "run", return_value=mock.Mock(stderr=text)), self.assertRaises(SystemExit):
            built = {"blocks": [{"transactions": [{}]}]}
            bundle.calibrate(built, "runner", Path(scratch) / "x.json")


if __name__ == "__main__":
    unittest.main()
