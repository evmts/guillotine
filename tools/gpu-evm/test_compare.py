"""Run from the repository root with python3 tools/gpu-evm/test_compare.py."""
import json
import random
import tempfile
import unittest
from pathlib import Path

import compare


def example(workload, txs, ns):
    return dict(workload=workload, engine="gpu", txs=txs, depth=1, verified=True,
                warmup=3, batches=12, fork="osaka", conflict=0, gaps=False, busy=False,
                host=dict(machine="Mac", mode="fast", revision="a", date="date"),
                options=dict(seed=1, txs=txs, batches=15), tuning={}, threads=1,
                gas_per_tx=21000, accounts=txs, slots=1, steps=0, model_groups={},
                launches=12, interpreted=txs, compiled=0, device_ns=dict(median=ns // 2),
                total_ns=dict(median=ns, p95=ns + 10), batch_ns=dict(median=ns),
                tx_per_s=txs * 1e9 / ns)


class Comparison(unittest.TestCase):
    def samples(self, ns):
        return [example(w, n, ns) for w, n in compare.CASES]

    def read(self, rows):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "run.jsonl"
            path.write_text("".join(json.dumps(row) + "\n" for row in rows))
            return compare.read_run(path, "a")

    def test_invalid_runs(self):
        rows = self.samples(1000)
        for broken in ([], rows[1:], rows + rows[:1], rows[1:] + rows[1:2]):
            with self.assertRaises(ValueError):
                self.read(broken)
        for field, value in (("verified", False), ("engine", "serial"), ("fork", "prague"),
                             ("batches", 11), ("gaps", True), ("launches", 0),
                             ("interpreted", 0), ("tx_per_s", 1), ("busy", None),
                             ("total_ns", dict(median=0, p95=100)),
                             ("device_ns", dict(median=0))):
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.read([dict(rows[0], **{field: value})] + rows[1:])

    def test_provenance(self):
        for field, value in (("mode", "debug"), ("revision", "a+changes")):
            rows = self.samples(1000)
            rows[-1]["host"][field] = value
            with self.assertRaises(ValueError):
                self.read(rows)

    def test_pairs(self):
        self.assertEqual([compare.order(i) for i in range(4)],
                         [("base", "candidate"), ("candidate", "base")] * 2)
        before = self.read(self.samples(1000))
        pairs = [(before, self.read(self.samples(n))) for n in (50, 200, 400, 100)]
        row = compare.summarize(pairs)["rows"][0]
        self.assertEqual(row["paired_ratios"], [20, 5, 2.5, 10])
        self.assertEqual(row["speedup"], 7.5)
        for n in (0, 2, 3, 5):
            with self.assertRaises(ValueError):
                compare.summarize([pairs[0]] * n)

    def test_identity(self):
        a = self.read(self.samples(1000))
        for field, value in (("accounts", 0), ("gas_per_tx", 12), ("tuning", dict(lanes=32)),
                             ("host", dict(machine="Other", mode="fast", revision="a"))):
            rows = self.samples(100)
            rows[0][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                compare.summarize([(a, self.read(rows))] * 4)

    def test_target_and_load(self):
        before = self.read(self.samples(1000))
        after = self.read(self.samples(100))
        self.assertTrue(compare.summarize([(before, after)] * 4)["target_met"])
        after["erc20", 4096]["busy"] = True
        self.assertFalse(compare.summarize([(before, after)] * 4)["target_met"])
        after["erc20", 4096] = example("erc20", 4096, 101)
        self.assertFalse(compare.summarize([(before, after)] * 4)["target_met"])

    def test_order_and_ratio(self):
        rng = random.Random(0x901)
        for _ in range(64):
            b, c = rng.randint(100, 10000), rng.randint(100, 10000)
            base = self.samples(b)
            rng.shuffle(base)
            pair = self.read(base), self.read(self.samples(c))
            result = compare.summarize([pair] * 4)
            for row in result["rows"]:
                self.assertAlmostEqual(row["speedup"], b / c)
            self.assertEqual(result["target_met"], b >= c * 10)


if __name__ == "__main__":
    unittest.main()
