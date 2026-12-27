"""Regression tests for paired MEV output validation."""
import copy
import unittest

from mev_compare import compare, validate


def run():
    def record(scenario):
        return {
            "scenario": scenario, "fork": "osaka", "verified": True,
            "candidates": 2, "busy": True,
            "host": {"cpu": "M4", "revision": "a", "date": "then"},
            "config": {"seed": 10, "markets": 1, "sizes": 1,
                       "rounds": 2, "reuse_input": True, "blocking_wait": True},
            "samples": [
                {"seed": 10 + i, "profitable": 0, "winner": None,
                 "compiled": 2, "interpreted": 0, "reused_input": i == 1,
                 "gpu_ns": 100 - 50 * i, "device_ns": 10, "serial_ns": 200,
                 "encode_ns": 50 - 50 * i, "execute_ns": 30,
                 "submit_thread_ns": 10, "rank_ns": 10, "decode_ns": 10}
                for i in range(2)
            ],
        }
    return [record(s) for s in ("dislocated", "balanced")]


class Paired(unittest.TestCase):
    def test_summary_includes_the_first_encode_and_every_pair(self):
        a = run()
        b = copy.deepcopy(a)
        b[0]["host"].update(revision="b", date="now")
        for s in b[0]["samples"]:
            s["gpu_ns"] -= 5
            s["rank_ns"] -= 5
        rows = list(compare([(a, b), (a, b)]))
        self.assertEqual(len(rows), 4)
        self.assertEqual(rows[0]["base_gpu_ns"], 75)
        self.assertEqual(rows[0]["new_gpu_ns"], 70)
        self.assertEqual(rows[0]["new_total_ns"], 140)
        self.assertEqual(rows[0]["base_rank_ns"], 10)

    def test_reject_incomplete_or_unverified(self):
        for key, value in (("verified", False), ("candidates", 3),
                           ("samples", []), ("scenario", "balanced")):
            r = run()
            r[0][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                validate(r)

    def test_reject_missing_work_or_extra_time(self):
        for key, value in (("seed", 9), ("reused_input", True), ("compiled", 1),
                           ("gpu_ns", 101), ("device_ns", 0), ("profitable", 1)):
            r = run()
            r[0]["samples"][0][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                validate(r)

    def test_drift_between_pairs_is_an_error(self):
        for key, value in (("host", {"cpu": "M1"}), ("config", {"blocking_wait": False})):
            a, b = run(), run()
            for row in b:
                row[key].update(value)
            with self.subTest(key=key), self.assertRaises(ValueError):
                list(compare([(a, a), (b, b)]))
        a, b = run(), run()
        b[0]["samples"][0].update(profitable=1, winner={"market": 0})
        with self.assertRaises(ValueError):
            list(compare([(a, b)]))


if __name__ == "__main__":
    unittest.main()
