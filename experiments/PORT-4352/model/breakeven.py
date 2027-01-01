#!/usr/bin/env python3
"""Turns first-seen call curves into the decision a reader actually makes.

  T(engine, contract, n) = time for the first n calls to a contract the process has
                           never seen = code object + call 1 + ... + call n

  features cases + gas -> features.json   what a reader knows without running anything
  fit      curve.jsonl -> model.json      per engine: first-call extra cost from code features
  compare  scores three ways to pick an engine against an independent run
  stream   scores predicted totals against measured mixed traffic
  advise   prints the pick and the crossover for your own call profile

Standard library only.
"""
import argparse
import collections
import csv
import itertools
import json
import math
import pathlib
import statistics
import sys

# Rows of the current suite that have the same configuration here.
SUITE_ROWS = {
    "guillotine-t0-fast-nocache": "guillotine-adaptive",
    "guillotine-t1-fast-nocache": "guillotine-eager",
    "evm2-nightly-tco-nocache": "evm2",
    "revm-v43-nocache": "revm",
    "ethrex-levm": "ethrex-levm",
}
COUNTS = (1, 2, 4, 8, 16, 32, 64)
# Static properties of code that an analysis pass has to walk over.
STATIC = ("bytes", "instructions", "jumpdests")
# Calls over which the first-call extra is collected. Tiering settles within this window.
SETTLE = 8
# Charged to every transaction before any code runs, so no engine spends time on it.
INTRINSIC_GAS = 21_000


class Curve:
    """Median behaviour of one engine on one contract across trials."""

    def __init__(self, rows):
        self.code_bytes = rows[0]["code_bytes"]
        self.gas = rows[0]["gas"]
        depth = min(len(r["calls_ns"]) for r in rows)
        # The code object is built once, so its time belongs to the first call.
        calls = [[r["load_ns"] + r["calls_ns"][0], *r["calls_ns"][1:depth]] for r in rows]
        self.totals = [statistics.median(c) for c in zip(*(itertools.accumulate(row) for row in calls))]
        self.warm = statistics.median(v for r in rows for v in r["calls_ns"][len(r["calls_ns"]) // 2:])
        self.first = self.totals[0]
        # Typical cost of call 1, call 2, ... so one interrupted call cannot shift the sum.
        window = [sorted(column) for column in zip(*calls)][:SETTLE]
        self.extra = sum(statistics.median(column) - self.warm for column in window)
        self.noise = math.sqrt(sum((quartiles(c)[1] - quartiles(c)[0]) ** 2 for c in window) / len(rows))

    def total(self, n):
        """Measured while the run went that deep, then extended at the warm rate."""
        if n <= len(self.totals):
            return self.totals[n - 1]
        return self.totals[-1] + (n - len(self.totals)) * self.warm


def quartiles(values):
    ordered = sorted(values)
    return ordered[len(ordered) // 4], ordered[(3 * len(ordered)) // 4]


def quantile(values, q):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, max(0, math.ceil(q * len(ordered)) - 1))]


def read_jsonl(path):
    with open(path, encoding="utf-8") as handle:
        return [json.loads(line) for line in handle if line.strip()]


def load_curves(path):
    grouped = collections.defaultdict(list)
    for row in read_jsonl(path):
        grouped[row["case"], row["engine"]].append(row)
    curves = collections.defaultdict(dict)
    for (case, engine), rows in grouped.items():
        curves[case][engine] = Curve(rows)
    return dict(curves)


def load_suite(path):
    """Warm medians in nanoseconds from the current suite's own report."""
    table = collections.defaultdict(dict)
    for row in json.loads(pathlib.Path(path).read_text())["results"]:
        if row["engine"] in SUITE_ROWS:
            table[row["workload"]][SUITE_ROWS[row["engine"]]] = row["median_ns"]
    return dict(table)


def solve(matrix, right):
    """Gaussian elimination with partial pivoting. None when the system is singular."""
    size = len(right)
    rows = [list(row) + [value] for row, value in zip(matrix, right)]
    for column in range(size):
        lead = max(range(column, size), key=lambda r: abs(rows[r][column]))
        if abs(rows[lead][column]) < 1e-12:
            return None
        rows[column], rows[lead] = rows[lead], rows[column]
        for row in range(size):
            if row != column:
                factor = rows[row][column] / rows[column][column]
                rows[row] = [x - factor * y for x, y in zip(rows[row], rows[column])]
    return [rows[i][size] / rows[i][i] for i in range(size)]


def nonnegative_fit(inputs, targets, weights):
    """Weighted least squares with an intercept and no negative cost.

    Tries every subset of terms and keeps the best one whose costs are all >= 0. With
    four terms that is 15 small systems, and it is exact.
    """
    table = [[1.0, *row] for row in inputs]
    width = len(table[0])
    scale = [max(abs(row[i]) for row in table) or 1.0 for i in range(width)]
    table = [[value / scale[i] for i, value in enumerate(row)] for row in table]
    best, chosen = math.inf, [0.0] * width
    for count in range(1, width + 1):
        for terms in itertools.combinations(range(width), count):
            matrix = [[sum(w * r[i] * r[j] for w, r in zip(weights, table)) for j in terms] for i in terms]
            right = [sum(w * r[i] * y for w, r, y in zip(weights, table, targets)) for i in terms]
            found = solve(matrix, right)
            if found is None or min(found) < 0:
                continue
            cost = [0.0] * width
            for index, value in zip(terms, found):
                cost[index] = value
            loss = sum(w * (sum(c * v for c, v in zip(cost, r)) - y) ** 2 for w, r, y in zip(weights, table, targets))
            if loss < best * (1 - 1e-9):
                best, chosen = loss, cost
    return [c / s for c, s in zip(chosen, scale)]


def fit(curves, features, skip=()):
    """Per engine: extra = a + costs * static features, warm = c + d * execution gas."""
    model = {}
    for engine in sorted({e for by_engine in curves.values() for e in by_engine}):
        seen = [(case, by[engine]) for case, by in curves.items() if engine in by and case not in skip]
        inputs = [[features[case][key] for key in STATIC] for case, _ in seen]
        targets = [curve.extra for _, curve in seen]
        # A point counts by how well it was measured: its own spread plus 10 % of its size.
        weights = [1 / (c.noise**2 + (0.1 * c.extra) ** 2 + 50.0**2) for _, c in seen]
        base, *costs = nonnegative_fit(inputs, targets, weights)
        warm_base, warm_gas = nonnegative_fit(
            [[execution_gas(c.gas)] for _, c in seen], [c.warm for _, c in seen], [1 / c.warm**2 for _, c in seen]
        )
        model[engine] = {
            "extra_ns": base, **{f"extra_ns_per_{key}": cost for key, cost in zip(STATIC, costs)},
            "warm_ns": warm_base, "warm_ns_per_gas": warm_gas,
        }
    return model


def execution_gas(gas):
    return max(gas - INTRINSIC_GAS, 0)


def extra_cost(entry, features):
    return entry["extra_ns"] + sum(entry[f"extra_ns_per_{key}"] * features[key] for key in STATIC)


def predict(entry, features, calls, warm=None):
    if warm is None:
        warm = entry["warm_ns"] + entry["warm_ns_per_gas"] * execution_gas(features["gas"])
    return extra_cost(entry, features) + warm * calls


def code_stats(code):
    """Bytes, instructions and JUMPDESTs met by one linear scan."""
    pc = instructions = jumpdests = 0
    while pc < len(code):
        op = code[pc]
        instructions += 1
        jumpdests += op == 0x5B
        pc += op - 0x5E if 0x60 <= op <= 0x7F else 1
    return {"bytes": len(code), "instructions": instructions, "jumpdests": jumpdests}


def read_features(directories, gas_from):
    """Static features come from the case files. Gas comes from any run, as from a receipt."""
    gas = {row["case"]: row["gas"] for row in read_jsonl(gas_from)}
    found = {}
    for directory in directories:
        for path in sorted(pathlib.Path(directory).glob("*.json")):
            case = json.loads(path.read_text())
            if not isinstance(case, dict) or case["name"] not in gas:
                continue
            stats = [code_stats(bytes.fromhex(a["code"][2:])) for a in case["accounts"]]
            found[case["name"]] = {key: sum(s[key] for s in stats) for key in STATIC} | {"gas": gas[case["name"]]}
    return found


def crossover(first, second):
    """Calls after which `second` (dearer first, cheaper later) is ahead of `first`.

    Each argument is (extra, warm). Returns None when it never catches up.
    """
    (extra_a, warm_a), (extra_b, warm_b) = first, second
    if extra_b + warm_b <= extra_a + warm_a:
        return 1
    if warm_b >= warm_a:
        return None
    return max(1, math.ceil((extra_b - extra_a) / (warm_a - warm_b)))


def pick(costs):
    return min(costs, key=lambda engine: (costs[engine], engine))


def score(truth, choose, counts=COUNTS):
    """Regret of `choose(case, n)` against the measured best, one value per cell."""
    cells = {}
    for case, by_engine in truth.items():
        for n in counts:
            engine = choose(case, n)
            if engine is None:
                continue
            best = min(curve.total(n) for curve in by_engine.values())
            cells[case, n] = by_engine[engine].total(n) / best - 1
    return cells


def summary(cells, counts=COUNTS):
    values = [v for (_, n), v in cells.items() if n in counts]
    return {
        "cells": len(values),
        "median_regret": statistics.median(values),
        "p95_regret": quantile(values, 0.95),
        "worst_regret": max(values),
        "share_over_20pct": sum(v >= 0.20 for v in values) / len(values),
    }


def show(title, cells):
    print(f"\n{title}")
    print(f"  {'calls':>6} {'cells':>5} {'median':>8} {'p95':>8} {'worst':>8} {'>=20% slower':>13}")
    for label, counts in [(str(n), (n,)) for n in COUNTS] + [("1-8", (1, 2, 4, 8)), ("all", COUNTS)]:
        s = summary(cells, counts)
        print(
            f"  {label:>6} {s['cells']:>5} {s['median_regret']:>8.1%} {s['p95_regret']:>8.1%}"
            f" {s['worst_regret']:>8.1%} {s['share_over_20pct']:>13.1%}"
        )


def compare(args):
    fitted, truth, suite = load_curves(args.fit), load_curves(args.truth), load_suite(args.suite)
    features = json.loads(pathlib.Path(args.features).read_text())
    cases = [case for case in truth if case in suite and case in fitted]
    truth = {case: truth[case] for case in cases}
    report = {}

    def by_table(case, _):
        return pick({e: ns for e, ns in suite[case].items() if e in truth[case]})

    def by_two_numbers(case, n):
        return pick({e: c.first + (n - 1) * c.warm for e, c in fitted[case].items()})

    def by_curve(case, n):
        return pick({e: c.total(n) for e, c in fitted[case].items()})

    left_out = {case: fit(fitted, features, skip=(case,)) for case in cases}

    def by_code_model(case, n):
        return pick({e: predict(left_out[case][e], features[case], n, warm=c.warm) for e, c in fitted[case].items()})

    for key, title, choose in (
        ("table", "A. today: lowest median in the uncached table", by_table),
        ("two_numbers", "B. simplest fix: first-seen call + warm call per contract", by_two_numbers),
        ("curve", "C. measured first-seen curve", by_curve),
        ("code_model", "D. warm call + first-call cost predicted from code, contract left out of the fit", by_code_model),
    ):
        cells = score(truth, choose)
        show(title, cells)
        report[key] = {"low": summary(cells, (1, 2, 4, 8)), "all": summary(cells)}

    print("\nFirst-call extra, contract left out of the fit: median absolute error")
    print("  (resolved = extra is at least 3x its own measurement noise in the truth run)")
    report["loo_error"] = {}
    for engine in sorted(SUITE_ROWS.values()):
        every, resolved = [], []
        for case in cases:
            curve = truth[case][engine]
            error = abs(extra_cost(left_out[case][engine], features[case]) - curve.extra) / max(abs(curve.extra), 1.0)
            every.append(error)
            if curve.extra >= 3 * curve.noise:
                resolved.append(error)
        report["loo_error"][engine] = {
            "all": statistics.median(every), "resolved": statistics.median(resolved) if resolved else None,
            "resolved_cases": len(resolved), "cases": len(every),
        }
        shown = f"{statistics.median(resolved):>7.1%}" if resolved else "      -"
        print(f"  {engine:<20} all {statistics.median(every):>7.1%} (n={len(every)})  resolved {shown} (n={len(resolved)})")

    print("\nWarm tail here / median in the current suite's report (1.00 = same speed):")
    report["agreement"] = {}
    for engine in sorted(SUITE_ROWS.values()):
        ratios = [truth[c][engine].warm / suite[c][engine] for c in cases if engine in suite[c] and engine in truth[c]]
        if ratios:
            report["agreement"][engine] = statistics.median(ratios)
            print(f"  {engine:<20} median {statistics.median(ratios):.2f}  range {min(ratios):.2f}..{max(ratios):.2f}")
    if args.json:
        pathlib.Path(args.json).write_text(json.dumps(report, indent=2) + "\n")


def stream(args):
    model = json.loads(pathlib.Path(args.model).read_text())
    plan = json.loads(pathlib.Path(args.plan).read_text())
    features = json.loads(pathlib.Path(args.features).read_text())
    calls = collections.Counter(plan["order"])
    measured = collections.defaultdict(list)
    for row in read_jsonl(args.measured):
        measured[row["engine"]].append(row["total_ns"])
    truth = {engine: statistics.median(values) for engine, values in measured.items()}
    guess = {
        engine: sum(
            predict(model[engine], features[name], calls[index])
            for index, name in enumerate(plan["contracts"])
        )
        for engine in truth
    }
    best, chosen = min(truth.values()), pick(guess)
    print(f"{len(plan['contracts'])} new contracts, {len(plan['order'])} calls")
    print(f"  {'engine':<20} {'measured us':>12} {'spread':>8} {'predicted us':>13} {'error':>8} {'regret':>8}")
    for engine in sorted(truth, key=truth.get):
        low, high = quartiles(measured[engine])
        print(
            f"  {engine:<20} {truth[engine] / 1e3:>12.1f} {(high - low) / truth[engine]:>8.1%}"
            f" {guess[engine] / 1e3:>13.1f} {guess[engine] / truth[engine] - 1:>+8.1%} {truth[engine] / best - 1:>8.1%}"
        )
    print(f"  model picks {chosen}: regret {truth[chosen] / best - 1:.1%}")
    winner = table_winner(load_suite(args.suite), sorted(truth))
    print(f"  the uncached table's overall winner is {winner}: regret {truth[winner] / best - 1:.1%}")


def table_winner(suite, engines):
    """The headline a reader takes from the current table: best geometric mean."""
    shared = [row for row in suite.values() if all(e in row for e in engines)]
    return pick({e: statistics.fmean(math.log(row[e]) for row in shared) for e in engines})


def advise(args):
    """Reads one row per distinct contract: bytes,instructions,jumpdests,gas,calls."""
    model = json.loads(pathlib.Path(args.model).read_text())
    with open(args.profile, newline="", encoding="utf-8") as handle:
        rows = [{key: float(value) for key, value in row.items()} for row in csv.DictReader(handle)]
    if not rows:
        raise SystemExit("the profile has no rows")
    totals = {e: sum(predict(entry, r, r["calls"]) for r in rows) for e, entry in model.items()}
    ranked = sorted(totals, key=totals.get)
    print(f"{len(rows)} contracts, {int(sum(r['calls'] for r in rows))} calls")
    for engine in ranked:
        print(f"  {engine:<20} {totals[engine] / 1e3:>12.1f} us  {totals[engine] / totals[ranked[0]]:>6.2f}x")
    print(f"pick: {ranked[0]}")
    middle = {key: statistics.median(r[key] for r in rows) for key in (*STATIC, "gas")}
    parts = {e: (predict(model[e], middle, 0), predict(model[e], middle, 1) - predict(model[e], middle, 0)) for e in ranked}
    print(f"median contract ({middle['bytes']:.0f} bytes, {middle['gas']:.0f} gas): calls needed to overtake the pick")
    for engine in ranked[1:]:
        when = crossover(parts[ranked[0]], parts[engine])
        print(f"  {engine:<20} {'never' if when is None else when}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("features")
    p.add_argument("--cases", required=True, help="case directories, comma-separated")
    p.add_argument("--gas-from", required=True, help="any curve run; only its gas is read")
    p.add_argument("--out", required=True)
    p = commands.add_parser("fit")
    p.add_argument("--curve", required=True)
    p.add_argument("--features", required=True)
    p.add_argument("--only", default="", help="case name prefixes to fit on, comma-separated")
    p.add_argument("--out", required=True)
    p = commands.add_parser("compare")
    p.add_argument("--suite", required=True, help="results-uncached.json from bench-uncached")
    p.add_argument("--fit", required=True)
    p.add_argument("--truth", required=True, help="a second curve run, other seed, other process")
    p.add_argument("--features", required=True)
    p.add_argument("--json")
    p = commands.add_parser("stream")
    for name in ("--model", "--plan", "--features", "--measured", "--suite"):
        p.add_argument(name, required=True)
    p = commands.add_parser("advise")
    p.add_argument("--model", required=True)
    p.add_argument("--profile", required=True)
    args = parser.parse_args()
    if args.command == "features":
        found = read_features(args.cases.split(","), args.gas_from)
        pathlib.Path(args.out).write_text(json.dumps(found, indent=2) + "\n")
    elif args.command == "fit":
        curves = {k: v for k, v in load_curves(args.curve).items() if k.startswith(tuple(args.only.split(",")))}
        features = json.loads(pathlib.Path(args.features).read_text())
        pathlib.Path(args.out).write_text(json.dumps(fit(curves, features), indent=2) + "\n")
    else:
        {"compare": compare, "stream": stream, "advise": advise}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
