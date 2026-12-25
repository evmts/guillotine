"""python3 -m unittest experiments/PORT-4346/test_duel.py   (from the repository root)

Runs without Rust: a small scripted lane stands in for an engine. With LANES=<build.sh output dir>
the engine tests run too; without it they are reported as skipped.
"""

import json
import math
import os
import random
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import duel  # noqa: E402

WORKLOADS = HERE.parent.parent / "bench" / "compare" / "workloads"
LANES = os.environ.get("LANES")

SCRIPTED = r'''
import json, random, sys
ns, noise, gas, fault = float(sys.argv[2]), float(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
if fault == "refuse":
    print(json.dumps({"error": "unsupported hardfork X"}), flush=True); sys.exit(1)
print(json.dumps({"ready": True, "engine": "scripted", "success": True, "gas": gas, "output": "0x"}), flush=True)
bias = random.gauss(0, noise)
seen = 0
for line in sys.stdin:
    calls = int(line.split()[1]); seen += 1
    if fault == "die" and seen > 4: sys.exit(7)
    if fault == "hang" and seen > 4: import time; time.sleep(60)
    if fault == "lie" and seen > 4: calls += 1
    t = max(1, int(calls * ns * (1 + bias + random.gauss(0, noise))))
    print(json.dumps({"calls": calls, "wall_ns": t, "cpu_ns": t}), flush=True)
'''


class Statistics(unittest.TestCase):
    def test_interval_boundaries(self):
        xs = [float(i) for i in range(8)]
        self.assertEqual(duel.median_interval(xs, 2 / 256), (0.0, 7.0))
        self.assertEqual(duel.median_interval(xs, 1.99 / 256), (-math.inf, math.inf))
        self.assertEqual(duel.median_interval(xs, 18 / 256), (1.0, 6.0))
        self.assertEqual(duel.median_interval([], 0.05), (-math.inf, math.inf))

    def test_first_look_can_already_decide_at_the_default_alpha(self):
        self.assertNotEqual(duel.median_interval([0.0] * duel.LOOKS[0], 0.05 / len(duel.LOOKS))[0], -math.inf)

    def test_judge_needs_the_whole_interval(self):
        m = 0.01
        self.assertEqual(duel.judge(0.02, 0.03, m), "B_SLOWER")
        self.assertEqual(duel.judge(-0.03, -0.02, m), "B_FASTER")
        self.assertEqual(duel.judge(-0.005, 0.005, m), "EQUIVALENT")
        self.assertIsNone(duel.judge(0.005, 0.03, m))
        self.assertIsNone(duel.judge(-math.inf, math.inf, m))

    def test_false_claims_stay_below_alpha_under_heavy_tails(self):
        # The hardest honest case: the truth sits exactly on the margin, so either claim is wrong.
        rng, wrong, trials = random.Random(4346), 0, 1500
        edge = math.log1p(0.01)
        for _ in range(trials):
            draw = lambda: edge + 0.004 * math.tan(math.pi * (rng.random() - 0.5))  # Cauchy
            verdict = duel.sequential(draw, margin=0.01, alpha=0.05, budget_s=60)["verdict"]
            wrong += verdict != "INCONCLUSIVE"
        self.assertLessEqual(wrong / trials, 0.05)


class Referee(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.script = os.path.join(self.dir.name, "scripted.py")
        Path(self.script).write_text(SCRIPTED, encoding="utf-8")

    def lane(self, ns=1000.0, noise=0.002, gas=21000, fault="none"):
        return [sys.executable, str(ns), str(noise), str(gas), fault]

    def run_duel(self, a, b, **kw):
        # Lane inserts the workload path after the executable, so python runs the script as "workload".
        pad = lambda c: [c[0], "workload", *c[1:]]
        return duel.duel(pad(a), pad(b), self.script, seed=1, **{"budget_s": 60, **kw})

    def test_equal_lanes_are_equivalent(self):
        self.assertEqual(self.run_duel(self.lane(), self.lane())["verdict"], "EQUIVALENT")

    def test_direction_is_not_swapped(self):
        self.assertEqual(self.run_duel(self.lane(1000), self.lane(1050))["verdict"], "B_SLOWER")
        self.assertEqual(self.run_duel(self.lane(1050), self.lane(1000))["verdict"], "B_FASTER")

    def test_noise_without_budget_claims_nothing(self):
        r = self.run_duel(self.lane(noise=0.3), self.lane(noise=0.3), budget_s=0.5)
        self.assertEqual(r["verdict"], "INCONCLUSIVE")

    def test_gas_mismatch_is_never_timed(self):
        r = self.run_duel(self.lane(gas=21000), self.lane(ns=10, gas=21001))
        self.assertEqual((r["verdict"], r["differs"], r["ratio"]), ("MISMATCH", ["gas"], None))

    def test_faulty_lanes_raise(self):
        for fault, text in (("die", "status 7"), ("hang", "no answer"), ("lie", "bad block"), ("refuse", "unsupported")):
            with self.subTest(fault), self.assertRaisesRegex(duel.LaneError, text):
                self.run_duel(self.lane(), self.lane(fault=fault), timeout=1.0)

    def runner(self, **row):
        path = os.path.join(self.dir.name, f"runner{len(os.listdir(self.dir.name))}.py")
        good = {"engine": "r", "status": "ok", "success": True, "gas_used": 5, "output_hex": "0x", "median_ns": 100.0}
        row = {k: v for k, v in {**good, **row}.items() if v is not None}
        Path(path).write_text(f"print({json.dumps(json.dumps(row))})", encoding="utf-8")
        return [sys.executable, path]

    def test_unmodified_runner_protocol(self):
        ask = lambda a, b: duel.duel(a, b, "w.json", kind="runner", budget_s=60, seed=1)
        self.assertEqual(ask(self.runner(), self.runner(median_ns=110.0))["verdict"], "B_SLOWER")
        self.assertEqual(ask(self.runner(), self.runner())["verdict"], "EQUIVALENT")
        self.assertEqual(ask(self.runner(), self.runner(output_hex="0x01"))["differs"], ["output_hex"])
        self.assertEqual(ask(self.runner(), self.runner(output_hex=None))["verdict"], "EQUIVALENT")
        for bad in (self.runner(status="failed", reason="reverted"), [sys.executable, "-c", "pass"]):
            with self.subTest(bad), self.assertRaises(duel.LaneError):
                ask(self.runner(), bad)

    def test_command_line_rejects_bad_input(self):
        good = ["--a", "x", "--b", "x"]
        for extra in ([], ["--workload", "w", "--code", "c"], ["--workload", "w", "--margin", "0"], ["--code", "/nope"]):
            with self.subTest(extra), self.assertRaises(SystemExit) as caught, open(os.devnull, "w") as null:
                stderr, sys.stderr = sys.stderr, null
                try:
                    duel.main(good + extra)
                finally:
                    sys.stderr = stderr
            self.assertEqual(caught.exception.code, 2)


@unittest.skipUnless(LANES, "set LANES to the build.sh output directory")
class Engines(unittest.TestCase):
    def ask(self, engine, workload, *args, requests=b"run 3 1\nquit\n"):
        p = subprocess.run([f"{LANES}/lane-{engine}", str(workload), *args], input=requests, capture_output=True, timeout=120)
        return p.returncode, [json.loads(line) for line in p.stdout.splitlines()]

    def test_every_workload_agrees_across_engines(self):
        manifest = json.loads((WORKLOADS / "manifest.json").read_text(encoding="utf-8"))
        for entry in manifest["workloads"]:
            with self.subTest(entry["name"]):
                seen = []
                for engine in ("evm2", "revm"):
                    code, lines = self.ask(engine, WORKLOADS / entry["file"], requests=b"run 1 1\n")
                    self.assertEqual((code, len(lines), lines[0]["success"]), (0, 2, True), lines)
                    seen.append((lines[0]["gas"], lines[0]["output"]))
                self.assertEqual(seen[0], seen[1])

    def test_bad_input_is_an_error_and_not_a_crash(self):
        good = json.loads((WORKLOADS / "counter.json").read_text(encoding="utf-8"))
        cases = {
            "hardfork": {**good, "hardfork": "NOPE"},
            "hex": {**good, "tx": {**good["tx"], "input": "0xzz"}},
            "wide": {**good, "tx": {**good["tx"], "gas_limit": "0x" + "f" * 17}},
            "shape": {},
        }
        with tempfile.TemporaryDirectory() as d:
            for name, body in cases.items():
                path = Path(d) / f"{name}.json"
                path.write_text(json.dumps(body), encoding="utf-8")
                for engine in ("evm2", "revm"):
                    with self.subTest(f"{engine} {name}"):
                        code, lines = self.ask(engine, path)
                        self.assertEqual(code, 1)
                        self.assertIn("error", lines[-1])

    def test_ad_hoc_contract_and_injected_disagreement(self):
        # PUSH1 2a PUSH1 0 MSTORE PUSH1 20 PUSH1 0 RETURN; the negative control returns 2b instead.
        with tempfile.TemporaryDirectory() as d:
            answers = []
            for value in ("2a", "2b"):
                path = Path(d) / f"{value}.json"
                path.write_text(json.dumps(duel.workload_for(f"60{value}60005260206000f3", "0x", "OSAKA")), encoding="utf-8")
                answers += [self.ask(e, path)[1][0]["output"] for e in ("evm2", "revm")]
            self.assertEqual(answers, ["0x" + "00" * 31 + v for v in ("2a", "2a", "2b", "2b")])


if __name__ == "__main__":
    unittest.main()
