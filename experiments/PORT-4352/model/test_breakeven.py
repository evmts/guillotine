"""Arithmetic, scoring and negative controls for the break-even tool."""
import contextlib
import io
import json
import pathlib
import random
import sys
import tempfile
import types
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import breakeven as b  # noqa: E402


def rows(engine, case, size, gas, extra, warm, trials=5, depth=8, load=0):
    first = extra + warm - load
    return [
        {
            "engine": engine, "case": case, "trial": t, "code_bytes": size, "gas": gas,
            "load_ns": load, "calls_ns": [first] + [warm] * (depth - 1),
        }
        for t in range(trials)
    ]


COSTS = {"bytes": 1, "instructions": 6, "jumpdests": 15}


def world(rng, count=20, link=True):
    """`eager` pays for every byte, instruction and JUMPDEST once and is fast later.
    `lazy` pays a flat 200 ns. With `link` off, the reported features are shuffled."""
    curves, features = {}, {}
    for index in range(count):
        size = rng.randrange(500, 24000)
        instructions = rng.randrange(size // 4, size)
        features[f"c{index}"] = {
            "bytes": size, "instructions": instructions, "jumpdests": rng.randrange(instructions),
            "gas": rng.randrange(30_000, 300_000),
        }
    for case, known in features.items():
        extra = 500 + sum(cost * known[key] for key, cost in COSTS.items())
        gas = known["gas"]
        curves[case] = {
            "eager": b.Curve(rows("eager", case, known["bytes"], gas, extra, (gas - 21_000) * 0.01)),
            "lazy": b.Curve(rows("lazy", case, known["bytes"], gas, 200, (gas - 21_000) * 0.05)),
        }
    if not link:
        features = dict(zip(features, rng.sample(list(features.values()), count)))
    return curves, features


class Curves(unittest.TestCase):
    def test_total_is_measured_then_extended(self):
        curve = b.Curve(rows("e", "c", 100, 21000, extra=90, warm=10, depth=4))
        self.assertEqual([curve.total(n) for n in (1, 2, 4, 10)], [100, 110, 130, 190])
        self.assertEqual((curve.first, curve.warm, curve.extra), (100, 10, 90))

    def test_code_object_time_counts_in_the_first_call(self):
        plain = b.Curve(rows("e", "c", 100, 21000, 90, 10))
        split = b.Curve(rows("e", "c", 100, 21000, 90, 10, load=60))
        self.assertEqual(plain.totals, split.totals)

    def test_one_slow_trial_does_not_move_the_median(self):
        noisy = rows("e", "c", 100, 21000, 90, 10)
        noisy[0]["calls_ns"] = [v * 50 for v in noisy[0]["calls_ns"]]
        self.assertEqual(b.Curve(noisy).totals, b.Curve(rows("e", "c", 100, 21000, 90, 10)).totals)


class Crossover(unittest.TestCase):
    def test_agrees_with_counting_calls(self):
        rng = random.Random(1)
        for _ in range(500):
            first = (rng.randrange(0, 5000), rng.randrange(1, 60))
            second = (rng.randrange(0, 5000), rng.randrange(1, 60))
            counted = next(
                (n for n in range(1, 6000) if second[0] + n * second[1] <= first[0] + n * first[1]), None
            )
            self.assertEqual(b.crossover(first, second), counted, (first, second))


class Fit(unittest.TestCase):
    def test_recovers_known_costs(self):
        model = b.fit(*world(random.Random(2)))
        for key, cost in COSTS.items():
            self.assertAlmostEqual(model["eager"][f"extra_ns_per_{key}"], cost, places=4)
            self.assertAlmostEqual(model["lazy"][f"extra_ns_per_{key}"], 0, places=6)
        self.assertAlmostEqual(model["eager"]["extra_ns"], 500, places=0)
        self.assertAlmostEqual(model["lazy"]["warm_ns_per_gas"], 0.05, places=9)

    def test_never_returns_a_negative_cost(self):
        rng = random.Random(7)
        for _ in range(50):
            inputs = [[rng.random(), rng.random(), rng.random()] for _ in range(12)]
            targets = [rng.uniform(-1, 1) for _ in inputs]
            self.assertGreaterEqual(min(b.nonnegative_fit(inputs, targets, [1.0] * 12)), 0)

    def test_one_unresolved_contract_does_not_flatten_the_fit(self):
        curves, features = world(random.Random(8))
        lost = curves["c0"]["eager"]
        lost.extra, lost.noise = -40_000.0, 400_000.0
        self.assertAlmostEqual(b.fit(curves, features)["eager"]["extra_ns_per_instructions"], 6, delta=0.3)

    def leave_one_out_error(self, curves, features):
        errors = []
        for case in curves:
            entry, curve = b.fit(curves, features, skip=(case,))["eager"], curves[case]["eager"]
            errors.append(abs(b.extra_cost(entry, features[case]) / curve.extra - 1))
        return sorted(errors)[len(errors) // 2]

    def test_negative_control_shuffled_features_break_the_model(self):
        self.assertLess(self.leave_one_out_error(*world(random.Random(3))), 0.01)
        self.assertGreater(self.leave_one_out_error(*world(random.Random(3), link=False)), 0.2)


class Code(unittest.TestCase):
    def test_scan_skips_push_data(self):
        self.assertEqual(b.code_stats(bytes.fromhex("5b605b7f" + "5b" * 32 + "5b")),
                         {"bytes": 37, "instructions": 4, "jumpdests": 2})
        self.assertEqual(b.code_stats(bytes.fromhex("5f61")), {"bytes": 2, "instructions": 2, "jumpdests": 0})
        self.assertEqual(b.code_stats(b""), {"bytes": 0, "instructions": 0, "jumpdests": 0})


class Scoring(unittest.TestCase):
    def test_truth_scores_zero_and_the_worst_pick_does_not(self):
        truth, _ = world(random.Random(4))
        best = b.score(truth, lambda c, n: b.pick({e: v.total(n) for e, v in truth[c].items()}))
        self.assertEqual(max(best.values()), 0)
        always = b.score(truth, lambda c, n: "eager")
        self.assertGreater(b.summary(always, (1,))["share_over_20pct"], 0.5)
        self.assertEqual(b.summary(always)["cells"], len(truth) * len(b.COUNTS))

    def test_warm_only_table_picks_the_eager_engine_for_one_call(self):
        truth, _ = world(random.Random(5))
        warm = b.score(truth, lambda c, n: b.pick({e: v.warm for e, v in truth[c].items()}))
        self.assertGreater(b.summary(warm, (1,))["median_regret"], 0.2)
        self.assertLess(b.summary(warm, (64,))["median_regret"], b.summary(warm, (1,))["median_regret"])


class Files(unittest.TestCase):
    def test_suite_report_maps_only_matching_rows(self):
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "suite.json"
            path.write_text(json.dumps({"results": [
                {"engine": "revm-v43-nocache", "workload": "w", "median_ns": 5},
                {"engine": "guillotine-t1-safe-nocache", "workload": "w", "median_ns": 1},
            ]}))
            self.assertEqual(b.load_suite(path), {"w": {"revm": 5}})

    def test_advise_changes_its_pick_with_the_call_count(self):
        model = b.fit(*world(random.Random(6)))
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            (root / "model.json").write_text(json.dumps(model))
            said = {}
            for calls in (1, 1000):
                (root / "p.csv").write_text(f"bytes,instructions,jumpdests,gas,calls\n20000,9000,300,60000,{calls}\n")
                buffer = io.StringIO()
                with contextlib.redirect_stdout(buffer):
                    b.advise(types.SimpleNamespace(model=root / "model.json", profile=root / "p.csv"))
                said[calls] = [line for line in buffer.getvalue().splitlines() if line.startswith("pick")][0]
            self.assertEqual(said, {1: "pick: lazy", 1000: "pick: eager"})


if __name__ == "__main__":
    unittest.main()
