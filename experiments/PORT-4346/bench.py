#!/usr/bin/env python3
"""Which method gives the right verdict? Same engine, same inputs, same core, known true answer.

  original   bench/compare/runners/rust-evm2 exactly as bench/compare/run.mjs calls it: run A, then
             run B, compare the two medians. The margin is applied to the ratio of the medians.
  improved   the same unmodified binary, alternated ABBA with 20x the sample cap and judged by the
             referee's interval and stopping rule (duel.py --kind runner).
  duel       both lanes alive at once (duel.py --kind lane).

Truth is known because A and B are the same engine: 0 (A/A), or a handicap of N permille on B. The
duel lane really executes the extra calls; the other two methods get their recorded times multiplied
by the same factor, which is exact and therefore favours them.

Noise "busy" pins a second process to the same core that spins and sleeps in random 5 to 120 ms bursts.

Usage: bench.py --runner BIN --lane BIN --core N --out FILE [--reps 10] [--workloads a,b] [--noise quiet,busy]
       bench.py --suite LANE_B ... runs every manifest workload once: the original A/A, then the duel
       between --lane and LANE_B.
Appends one JSON line per trial; `bench.py --report FILE` prints the table.
The original is tried --cheap times per repetition, because one of its answers takes milliseconds.
"""

from __future__ import annotations

import argparse
import collections
import json
import math
import os
import random
import signal
import statistics
import sys
import time
from pathlib import Path

import duel

WORKLOADS = Path(__file__).resolve().parent.parent.parent / "bench" / "compare" / "workloads"
MARGIN = 0.01
DEFAULTS = ["--mode", "warm", "--warmup", "20", "--min-samples", "15", "--max-samples", "150", "--target-ms", "1200"]  # run.mjs


def original(o, workload: str, factor: float) -> dict:
    start = time.monotonic()
    a, b = (duel.run_runner([o.runner], workload, DEFAULTS, o.core, 120)["median_ns"] for _ in "ab")
    ratio = b * factor / a
    x = math.log(ratio)
    return {"verdict": duel.judge(x, x, MARGIN), "ratio": ratio, "ns": [a, b], "seconds": round(time.monotonic() - start, 3)}


def improved(o, workload: str, factor: float) -> dict:
    rng = random.Random()

    def sample():
        return duel.runner_generation([o.runner], [o.runner], workload, o.core, 120, rng)["log_ratio"] + math.log(factor)

    return duel.sequential(sample, margin=MARGIN, alpha=0.05, budget_s=o.budget)


def paired(o, workload: str, factor: float) -> dict:
    handicap = round((factor - 1) * 1000)
    return duel.duel([o.lane], [o.lane, "--handicap-permille", str(handicap)], workload,
                     margin=MARGIN, budget_s=o.budget, core=o.core)


def busy(core: int) -> int:
    """Forks a bursty neighbour onto the same core and returns its process ID."""
    pid = os.fork()
    if pid:
        return pid
    os.sched_setaffinity(0, {core})
    rng = random.Random(7)
    parent = os.getppid()
    while os.getppid() == parent:
        until = time.monotonic() + rng.uniform(0.005, 0.12)
        while time.monotonic() < until:
            pass
        time.sleep(rng.uniform(0.005, 0.12))
    os._exit(0)


def measure(o) -> None:
    methods = {"original": original, "improved": improved, "duel": paired}
    with open(o.out, "a", encoding="utf-8") as out:
        for noise in o.noise.split(","):
            neighbour = busy(o.core) if noise == "busy" else None
            try:
                for name in o.workloads.split(","):
                    for permille in map(int, o.handicaps.split(",")):
                        for _ in range(o.reps):
                            plan = ["original"] * o.cheap + ["improved", "duel"]
                            for method in random.sample(plan, len(plan)):
                                r = methods[method](o, str(WORKLOADS / f"{name}.json"), 1 + permille / 1000)
                                row = {"noise": noise, "workload": name, "permille": permille, "method": method, **r}
                                out.write(json.dumps(row) + "\n")
                                out.flush()
            finally:
                if neighbour:
                    os.kill(neighbour, signal.SIGKILL)
                    os.waitpid(neighbour, 0)


def suite(o) -> None:
    manifest = json.loads((WORKLOADS / "manifest.json").read_text(encoding="utf-8"))
    print("| workload | original A/A: evm2 ratio to itself | B/A by duel | interval | verdict | generations | s |")
    print("| --- | ---: | ---: | --- | --- | ---: | ---: |")
    errors, claims = [], collections.Counter()
    with open(o.out, "a", encoding="utf-8") as out:
        for entry in manifest["workloads"]:
            path = str(WORKLOADS / entry["file"])
            same = original(o, path, 1.0)
            r = duel.duel([o.lane], [o.suite], path, margin=MARGIN, budget_s=o.budget, core=o.core, seed=4346)
            out.write(json.dumps({"suite": entry["name"], "original_aa": same, "duel": r}) + "\n")
            out.flush()
            errors.append(abs(same["ratio"] - 1) * 100)
            claims[r["verdict"]] += 1
            span = "none" if not r["interval"] else "{:.3f} to {:.3f}".format(*r["interval"])
            print(f"| {entry['name']} | {same['ratio']:.3f} | {r['ratio'] or math.nan:.3f} | {span} | {r['verdict']} | "
                  f"{r['samples']} | {r['seconds']:.1f} |", flush=True)
    print(f"\nOriginal A/A: {sum(e > MARGIN * 100 for e in errors)} of {len(errors)} workloads differ from themselves by more "
          f"than {MARGIN:.0%}; median {statistics.median(errors):.2f}%, worst {max(errors):.1f}%. Duel: {dict(claims)}")


def report(path: str) -> None:
    groups = collections.defaultdict(list)
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            r = json.loads(line)
            for name in (r["workload"], "ALL"):
                groups[r["noise"], r["permille"], name, r["method"]].append(r)
    print("| noise | true B/A | workload | method | n | right | wrong | no claim | median abs error | worst error | median s |")
    print("| --- | ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    rank = {"original": 0, "improved": 1, "duel": 2}
    for (noise, permille, name, method), rows in sorted(
            groups.items(), key=lambda g: (g[0][0] != "quiet", g[0][1], g[0][2] == "ALL", g[0][2], rank[g[0][3]])):
        want = "B_SLOWER" if permille else "EQUIVALENT"
        claims = [r["verdict"] if r["verdict"] in ("B_SLOWER", "B_FASTER", "EQUIVALENT") else None for r in rows]
        # Rows with no completed sample have no ratio; they still count as "no claim".
        errors = [abs(r["ratio"] / (1 + permille / 1000) - 1) * 100 for r in rows if r["ratio"]] or [math.nan]
        print(f"| {noise} | {1 + permille / 1000:.3f} | {name} | {method} | {len(rows)} | {claims.count(want)} | "
              f"{sum(c not in (want, None) for c in claims)} | {claims.count(None)} | {statistics.median(errors):.2f}% | "
              f"{max(errors):.2f}% | {statistics.median(r['seconds'] for r in rows):.2f} |")


def main() -> int:
    if sys.argv[1:2] == ["--report"] and len(sys.argv) == 3:
        report(sys.argv[2])
        return 0
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--runner", required=True)
    p.add_argument("--lane", required=True)
    p.add_argument("--core", type=int, required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--reps", type=int, default=10)
    p.add_argument("--budget", type=float, default=6.0)
    p.add_argument("--handicaps", default="0,30")
    p.add_argument("--noise", default="quiet,busy")
    p.add_argument("--workloads", default="counter,uniswap_v2_pair,weth,usdt,usdc_proxy")
    p.add_argument("--cheap", type=int, default=5)
    p.add_argument("--suite")
    o = p.parse_args()
    suite(o) if o.suite else measure(o)
    return 0


if __name__ == "__main__":
    sys.exit(main())
