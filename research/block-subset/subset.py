#!/usr/bin/env python3
"""Pick the cheapest block set that still catches regressions, and test it on held-out slowdowns.

  subset.py cells   --design D --out cells.json --a A/*.jsonl --b B/*.jsonl     raw timings -> cells
  subset.py analyze --design D --cells cells.json --out results.json           cells -> verdict

A cell is one (block, arm) pair: the median and standard error of the paired percent change against
the baseline replay of the same repetition. Session A may only be read through its training columns,
to choose the subset. Every reported catch comes from session B.
"""
import argparse, json, math, random, statistics, sys

NULL = "null"


def read_raw(paths, classes):
    """JSON lines written by `subset-replay-FORK BUNDLE time` -> {block: {base_ns, arms}}."""
    blocks = {}
    for path in paths:
        with open(path) as lines:
            for line in lines:
                row = json.loads(line)
                if row["block"] in blocks:
                    raise ValueError(f"block {row['block']} appears twice")
                arms = {}
                for index, name in enumerate([NULL, *classes], 1):
                    change = [100 * (rep[index] / rep[0] - 1) for rep in row["ns"]]
                    arms[name] = [round(statistics.median(change), 3),
                                  round(statistics.stdev(change) / math.sqrt(len(change)), 3)]
                blocks[row["block"]] = {"fork": row["fork"], "base_ns": round(statistics.median(rep[0] for rep in row["ns"])),
                                        "reps": len(row["ns"]), "arms": arms}
    return {str(number): blocks[number] for number in sorted(blocks)}


def fires(cell, rule):
    median, error = cell
    return median >= rule["min_pct"] and median > rule["min_se"] * error


def matrix(session, rule):
    """{arm: set of blocks that fire on it}."""
    arms = next(iter(session.values()))["arms"]
    return {arm: {b for b, row in session.items() if fires(row["arms"][arm], rule)} for arm in arms}


def split(design):
    names = list(design["classes"])
    random.Random(design["split_seed"]).shuffle(names)
    return names[:design["train"]], names[design["train"]:]


def cover(hits, cost, k):
    """Exact minimum-cost block set with at least k firing blocks per slowdown (all of them if it
    has fewer than k). `hits` maps a slowdown to its firing blocks."""
    import numpy as np
    from scipy.optimize import Bounds, LinearConstraint, milp
    rows = [blocks for blocks in hits.values() if blocks]
    if not rows:
        return set()
    names = sorted(set().union(*rows))
    table = np.array([[float(b in blocks) for b in names] for blocks in rows])
    need = np.array([min(k, len(blocks)) for blocks in rows])
    price = np.array([cost[b] for b in names], dtype=float)
    found = milp(price / price.sum(), constraints=LinearConstraint(table, need, np.inf), integrality=np.ones(len(names)),
                 bounds=Bounds(0, 1), options={"mip_rel_gap": 0.0})
    if not found.success:
        raise RuntimeError(found.message)
    return {b for b, chosen in zip(names, found.x) if chosen > 0.5}


def select(hits, train, cost, cap):
    """Choose k by leave-one-slowdown-out recall inside the training columns, then cover them all."""
    best = None
    for k in range(1, 6):
        chosen = cover({s: hits[s] for s in train}, cost, k)
        if sum(cost[b] for b in chosen) > cap:
            break
        recall = sum(bool(hits[left] & cover({s: hits[s] for s in train if s != left}, cost, k)) for left in train)
        if best is None or recall > best["loo_recall"]:
            best = {"k": k, "loo_recall": recall, "blocks": chosen}
        if recall == len(train):
            break
    if best is None:
        raise ValueError("no cover fits the cost cap")
    return best


def random_subset(rng, cost, budget):
    names = sorted(cost)
    rng.shuffle(names)
    chosen, spent = set(), 0
    for name in names:
        if spent + cost[name] <= budget:
            chosen.add(name)
            spent += cost[name]
    return chosen


def caught(hits, blocks, arms):
    return [arm for arm in arms if hits[arm] & blocks]


def aggregate_catches(session, blocks, arms, rule):
    """The A/B gate's view: one total over the subset, with cell errors propagated."""
    total = sum(session[b]["base_ns"] for b in blocks)
    found = []
    for arm in arms:
        cells = [(session[b]["base_ns"], *session[b]["arms"][arm]) for b in blocks]
        change = sum(ns * pct for ns, pct, _ in cells) / total
        error = math.sqrt(sum((ns * se) ** 2 for ns, _, se in cells)) / total
        if fires((change, error), rule):
            found.append(arm)
    return found


def quantiles(values):
    ordered = sorted(values)
    pick = lambda q: ordered[min(len(ordered) - 1, int(q * len(ordered)))]
    return {"min": ordered[0], "p05": pick(.05), "median": statistics.median(ordered), "p95": pick(.95), "max": ordered[-1]}


def verdict(cost_pct, selected, median, go):
    if median >= selected:
        return "KILL"
    if cost_pct <= go["max_cost_pct"] and selected >= go["min_holdout"] and selected - median >= go["min_over_random_median"]:
        return "GO"
    return "NO-GO"


def score(design, sessions, train, hold, draws):
    """Select on session A's training columns, score on session B's held-out columns."""
    seen = matrix({b: {**row, "arms": {s: row["arms"][s] for s in train}} for b, row in sessions["A"].items()}, design["cell_rule"])
    truth = matrix(sessions["B"], design["cell_rule"])
    cost = {b: row["base_ns"] for b, row in sessions["A"].items()}
    full = sum(cost.values())
    chosen = select(seen, train, cost, full * design["go"]["max_cost_pct"] / 100)
    blocks = chosen["blocks"]
    budget = sum(cost[b] for b in blocks)
    paid = sum(sessions["B"][b]["base_ns"] for b in blocks) / sum(r["base_ns"] for r in sessions["B"].values())
    rng = random.Random(design["random"]["seed"])
    subsets = [random_subset(rng, cost, budget) for _ in range(draws)]
    counts = [len(caught(truth, s, hold)) for s in subsets]
    rule = design["aggregate_rule"]
    whole = [len(aggregate_catches(sessions["B"], s, hold, rule)) for s in subsets]
    mine = caught(truth, blocks, hold)
    return {
        "k": chosen["k"], "loo_recall": chosen["loo_recall"], "blocks": sorted(blocks, key=int),
        "cost_pct": round(100 * budget / full, 3), "cost_pct_session_b": round(100 * paid, 3),
        "holdout_caught": mine, "holdout_missed": [s for s in hold if s not in mine],
        "null_fires": bool(truth[NULL] & blocks),
        "random": {"draws": draws, "blocks": quantiles([len(s) for s in subsets]),
                   "cost_pct": quantiles([round(100 * sum(cost[b] for b in s) / full, 3) for s in subsets]),
                   "holdout_caught": quantiles(counts), "share_at_least_selected": round(sum(c >= len(mine) for c in counts) / draws, 3),
                   "null_fire_share": round(sum(bool(truth[NULL] & s) for s in subsets) / draws, 3)},
        "aggregate": {"holdout_caught": aggregate_catches(sessions["B"], blocks, hold, rule), "random": quantiles(whole),
                      "full_set": aggregate_catches(sessions["B"], set(cost), hold, rule),
                      "null_fires": bool(aggregate_catches(sessions["B"], blocks, [NULL], rule))},
        "verdict": verdict(100 * budget / full, len(mine), quantiles(counts)["median"], design["go"]),
        "aggregate_verdict": verdict(100 * budget / full, len(aggregate_catches(sessions["B"], blocks, hold, rule)),
                                     quantiles(whole)["median"], design["go"]),
    }


def random_curve(design, session, hold, draws=1000):
    """Held-out catches of random subsets at fixed budgets, independent of any selection."""
    truth, cost = matrix(session, design["cell_rule"]), {b: r["base_ns"] for b, r in session.items()}
    rows = []
    for pct in (0.5, 1, 2, 5, 10, 25):
        rng = random.Random(design["random"]["seed"])
        subsets = [random_subset(rng, cost, sum(cost.values()) * pct / 100) for _ in range(draws)]
        rows.append({"budget_pct": pct, **quantiles([len(caught(truth, s, hold)) for s in subsets])})
    return rows


def densest(hits, train, cost, budget):
    """Training-only knapsack: the affordable set with the most (block, training slowdown) firings."""
    import numpy as np
    from scipy.optimize import Bounds, LinearConstraint, milp
    names = sorted(cost)
    gain = np.array([sum(b in hits[s] for s in train) for b in names], dtype=float)
    price = np.array([cost[b] for b in names], dtype=float) / budget
    found = milp(-gain, constraints=LinearConstraint(price[None, :], -np.inf, 1), integrality=np.ones(len(names)), bounds=Bounds(0, 1))
    if not found.success:
        raise RuntimeError(found.message)
    return {b for b, chosen in zip(names, found.x) if chosen > 0.5}


def explore(design, sessions, train, hold):
    """Post-hoc checks, not part of the decision: could any other selector have reached GO?"""
    seen, truth = (matrix(sessions[name], design["cell_rule"]) for name in "AB")
    cost = {b: row["base_ns"] for b, row in sessions["A"].items()}
    total = sum(cost.values())
    pairs = [(b in seen[arm], b in truth[arm]) for arm in design["classes"] for b in cost]
    oracle = cover({s: truth[s] for s in hold}, cost, 1)
    budgets = []
    for row in random_curve(design, sessions["B"], hold):
        blocks = densest(seen, train, cost, total * row["budget_pct"] / 100)
        got = len(caught(truth, blocks, hold))
        need = max(design["go"]["min_holdout"], row["median"] + design["go"]["min_over_random_median"])
        budgets.append({"budget_pct": row["budget_pct"], "blocks": len(blocks), "densest_caught": got,
                        "random_median": row["median"], "needed_for_go": need, "go_possible": need <= len(hold)})
    # Does the best-looking budget hold up when the train/hold-out split changes?
    repeated = []
    for pct in (0.5, 1, 2):
        budget, wins, margins, catches = total * pct / 100, 0, [], []
        rng = random.Random(design["random"]["seed"])
        subsets = [random_subset(rng, cost, budget) for _ in range(300)]
        for seed in range(200):
            t, h = split({**design, "split_seed": 20_000 + seed})
            got = len(caught(truth, densest(seen, t, cost, budget), h))
            middle = statistics.median(len(caught(truth, s, h)) for s in subsets)
            catches.append(got)
            margins.append(got - middle)
            wins += got >= design["go"]["min_holdout"] and got - middle >= design["go"]["min_over_random_median"]
        repeated.append({"budget_pct": pct, "splits": 200, "meets_go": wins, "caught": quantiles(catches), "margin_over_random_median": quantiles(margins)})
    swapped = score(design, {"A": sessions["B"], "B": sessions["A"]}, train, hold, design["random"]["count"])
    return {"budgets": budgets, "densest_resplits": repeated,
            "oracle_cover_of_holdout": {"blocks": sorted(oracle, key=int), "cost_pct": round(100 * sum(cost[b] for b in oracle) / total, 3)},
            "cell_agreement": {"both": sum(a and b for a, b in pairs), "one": sum(a != b for a, b in pairs), "neither": sum(not a and not b for a, b in pairs)},
            "sessions_swapped": {k: swapped[k] for k in ("blocks", "cost_pct", "holdout_caught", "verdict")} | {"random_median": swapped["random"]["holdout_caught"]["median"]}}


def analyze(design, cells, resplits=200):
    sessions = cells["sessions"]
    if set(sessions["A"]) != set(sessions["B"]):
        raise ValueError("the sessions time different blocks")
    train, hold = split(design)
    draws = design["random"]["count"]
    truth = matrix(sessions["B"], design["cell_rule"])
    total = sum(row["base_ns"] for row in sessions["B"].values())
    result = {
        "blocks": len(sessions["B"]), "train": train, "holdout": hold,
        "full_set_vm_ms": round(total / 1e6, 1),
        "effect_pct": {arm: round(sum(r["base_ns"] * r["arms"][arm][0] for r in sessions["B"].values()) / total, 2) for arm in truth},
        "blocks_that_fire": {arm: len(found) for arm, found in truth.items()},
        "primary": score(design, sessions, train, hold, draws),
        "random_curve": random_curve(design, sessions["B"], hold),
    }
    real = {name: {b: r for b, r in s.items() if int(b) < 900000000} for name, s in sessions.items()}
    sensitivity = {"real_blocks_only": score(design, real, train, hold, draws)}
    for pct in (0.5, 2.0):
        sensitivity[f"cell_min_{pct}pct"] = score({**design, "cell_rule": {**design["cell_rule"], "min_pct": pct}}, sessions, train, hold, draws)
    result["sensitivity"] = sensitivity
    result["exploratory"] = explore(design, sessions, train, hold)
    rows = []
    for seed in range(resplits):
        t, h = split({**design, "split_seed": 10_000 + seed})
        r = score(design, sessions, t, h, 200)
        rows.append((len(r["holdout_caught"]), r["random"]["holdout_caught"]["median"], r["cost_pct"], r["verdict"]))
    result["resplits"] = {
        "count": resplits, "selected": quantiles([r[0] for r in rows]), "random_median": quantiles([r[1] for r in rows]),
        "cost_pct": quantiles([r[2] for r in rows]),
        "verdicts": {name: sum(r[3] == name for r in rows) for name in ("GO", "NO-GO", "KILL")},
    }
    return result


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    one = sub.add_parser("cells")
    one.add_argument("--design", required=True)
    one.add_argument("--out", required=True)
    one.add_argument("--a", nargs="+", required=True)
    one.add_argument("--b", nargs="+", required=True)
    two = sub.add_parser("analyze")
    two.add_argument("--design", required=True)
    two.add_argument("--cells", required=True)
    two.add_argument("--out", required=True)
    args = parser.parse_args(argv)
    with open(args.design) as file:
        design = json.load(file)
    if args.command == "cells":
        data = {"schema": "block-subset-cells-v1", "sessions": {n: read_raw(p, design["classes"]) for n, p in (("A", args.a), ("B", args.b))}}
        text = json.dumps(data, separators=(",", ":"))
    else:
        with open(args.cells) as file:
            data = analyze(design, json.load(file))
        text = json.dumps(data, indent=1)
        p = data["primary"]
        print(f"{p['verdict']}: {len(p['blocks'])} blocks, {p['cost_pct']}% of VM time, held-out {len(p['holdout_caught'])}/{len(data['holdout'])}, "
              f"random median {p['random']['holdout_caught']['median']}")
    with open(args.out, "w") as file:
        file.write(text + "\n")


if __name__ == "__main__":
    main(sys.argv[1:])
