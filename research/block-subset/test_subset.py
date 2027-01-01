"""Offline tests: python3 -m unittest test_subset (needs numpy and scipy)."""
import itertools, json, os, random, tempfile, unittest

import subset

HERE = os.path.dirname(os.path.abspath(__file__))
RULE = {"min_pct": 1.0, "min_se": 4.0}


def session(pattern, cost):
    """pattern: {arm: blocks that slow by 10%}."""
    return {b: {"base_ns": ns, "arms": {arm: [10.0 if b in on else 0.0, 0.1] for arm, on in pattern.items()}} for b, ns in cost.items()}


class Rules(unittest.TestCase):
    def test_cell_needs_size_and_significance(self):
        self.assertTrue(subset.fires((1.0, 0.2), RULE))
        self.assertFalse(subset.fires((0.99, 0.01), RULE))
        self.assertFalse(subset.fires((2.0, 0.5), RULE))
        self.assertFalse(subset.fires((-5.0, 0.1), RULE))

    def test_verdict_boundaries(self):
        go = {"max_cost_pct": 25.0, "min_holdout": 7, "min_over_random_median": 2}
        self.assertEqual(subset.verdict(25.0, 7, 5, go), "GO")
        self.assertEqual(subset.verdict(25.1, 7, 5, go), "NO-GO")
        self.assertEqual(subset.verdict(10, 6, 4, go), "NO-GO")
        self.assertEqual(subset.verdict(10, 8, 6.5, go), "NO-GO")
        self.assertEqual(subset.verdict(10, 8, 8, go), "KILL")


class Selection(unittest.TestCase):
    def test_cover_is_minimal(self):
        rng = random.Random(7)
        for _ in range(40):
            cost = {str(b): rng.randint(1, 30) for b in range(9)}
            hits = {s: {b for b in cost if rng.random() < .35} for s in "abcde"}
            k = rng.randint(1, 3)
            ok = lambda pick: all(len(hits[s] & pick) >= min(k, len(hits[s])) for s in hits)
            best = min(sum(cost[b] for b in pick) for n in range(10) for pick in map(set, itertools.combinations(cost, n)) if ok(pick))
            got = subset.cover(hits, cost, k)
            self.assertTrue(ok(got))
            self.assertEqual(sum(cost[b] for b in got), best)

    def test_densest_set_is_optimal_within_budget(self):
        rng = random.Random(3)
        for _ in range(20):
            cost = {str(b): rng.randint(1, 30) for b in range(9)}
            hits = {s: {b for b in cost if rng.random() < .4} for s in "abc"}
            gain = lambda pick: sum(len(hits[s] & pick) for s in hits)
            best = max(gain(set(pick)) for n in range(10) for pick in itertools.combinations(cost, n) if sum(cost[b] for b in pick) <= 40)
            got = subset.densest(hits, "abc", cost, 40)
            self.assertLessEqual(sum(cost[b] for b in got), 40)
            self.assertEqual(gain(got), best)

    def test_random_subset_never_exceeds_budget(self):
        rng = random.Random(1)
        cost = {str(b): rng.randint(1, 50) for b in range(60)}
        for _ in range(200):
            pick = subset.random_subset(rng, cost, 300)
            self.assertLessEqual(sum(cost[b] for b in pick), 300)
            self.assertTrue(all(sum(cost[b] for b in pick) + cost[b] > 300 for b in cost if b not in pick))


class Holdout(unittest.TestCase):
    design = {"classes": list("abcd"), "split_seed": 0, "train": 2, "cell_rule": RULE, "aggregate_rule": {"min_pct": 1, "min_se": 2},
              "random": {"seed": 1, "count": 50}, "go": {"max_cost_pct": 25, "min_holdout": 2, "min_over_random_median": 1}}

    def test_selection_cannot_see_holdout_or_session_b(self):
        cost = {str(b): 10 for b in range(20)}
        base = {"a": {"1"}, "b": {"2"}, "c": {"3"}, "d": {"4"}, "null": set()}
        a, b = session(base, cost), session(base, cost)
        first = subset.score(self.design, {"A": a, "B": b}, ["a", "b"], ["c", "d"], 50)
        changed = {**base, "c": {"9"}, "d": {"8"}}
        second = subset.score(self.design, {"A": session(changed, cost), "B": session({**changed, "a": {"7"}}, cost)}, ["a", "b"], ["c", "d"], 50)
        self.assertEqual(first["blocks"], ["1", "2"])
        self.assertEqual(second["blocks"], ["1", "2"])
        self.assertEqual(first["holdout_caught"], [])

    def test_subset_that_generalizes_beats_random(self):
        cost = {str(b): 10 for b in range(40)}
        same = {arm: {"5"} for arm in "abcd"} | {"null": set()}
        got = subset.score(self.design, {"A": session(same, cost), "B": session(same, cost)}, ["a", "b"], ["c", "d"], 200)
        self.assertEqual((got["blocks"], got["holdout_caught"], got["verdict"]), (["5"], ["c", "d"], "GO"))

    def test_aggregate_dilutes_what_one_block_sees(self):
        cost = {"1": 10, "2": 990}
        only = session({"a": {"1"}}, cost)
        self.assertEqual(subset.aggregate_catches(only, {"1"}, ["a"], {"min_pct": 1, "min_se": 2}), ["a"])
        self.assertEqual(subset.aggregate_catches(only, {"1", "2"}, ["a"], {"min_pct": 1, "min_se": 2}), [])


class Files(unittest.TestCase):
    def test_raw_rows_become_paired_changes(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "x.jsonl")
            with open(path, "w") as file:
                file.write(json.dumps({"fork": "LONDON", "block": 9, "ns": [[100, 100, 110], [200, 200, 220], [400, 404, 440]]}) + "\n")
            row = subset.read_raw([path], ["a"])["9"]
            self.assertEqual(row["arms"]["a"], [10.0, 0.0])
            self.assertEqual(row["base_ns"], 200)
            with self.assertRaises(ValueError):
                subset.read_raw([path, path], ["a"])

    def test_committed_design_and_result(self):
        with open(os.path.join(HERE, "design.json")) as file:
            design = json.load(file)
        train, hold = subset.split(design)
        self.assertEqual((len(design["classes"]), len(train), len(hold)), (20, 12, 8))
        self.assertEqual(sorted(train + hold), sorted(design["classes"]))
        with open(os.path.join(HERE, "cells.json")) as file:
            cells = json.load(file)
        with open(os.path.join(HERE, "results.json")) as file:
            saved = json.load(file)
        self.assertEqual({n: len(s) for n, s in cells["sessions"].items()}, {"A": 100, "B": 100})
        self.assertEqual(json.loads(json.dumps(subset.score(design, cells["sessions"], train, hold, design["random"]["count"]))), saved["primary"])


if __name__ == "__main__":
    unittest.main()
