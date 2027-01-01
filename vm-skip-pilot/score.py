"""Score the skip rule against paired timings.

The rule reads only the callgrind totals. The timings only say whether it was right.
"""
import json
import statistics
import sys
from pathlib import Path

WORK_LIMIT = 0.01  # fixed before any commit pair was timed
REGRESSION, SEVERE = 0.03, 0.05
MIN_REGRESSIONS = 5


def cost(row):
    """KCachegrind's cycle estimate with branch misses: Ir + 10 Bm + 10 L1m + 100 LLm."""
    total = lambda *names: sum(row[name] for name in names)
    return row["Ir"] + 10 * total("Bcm", "Bim", "I1mr", "D1mr", "D1mw") + 100 * total("ILmr", "DLmr", "DLmw")


def growth(parent, child):
    """Largest rise of instructions or estimated cost on one block."""
    return max(child["Ir"] / parent["Ir"], cost(child) / cost(parent)) - 1


def skip(parent, child, limit=WORK_LIMIT):
    """True when the VM run may be left out. Any missing or failed count means run."""
    if not parent or set(parent) != set(child):
        return False
    if any("error" in row for rows in (parent, child) for row in rows.values()):
        return False
    return all(growth(parent[name], child[name]) < limit for name in parent)


def slowdown(sample):
    """Median over rounds of child time / parent time - 1."""
    return statistics.median(c / p for p, c in zip(sample["parent_ms"], sample["child_ms"], strict=True)) - 1


def confirmed(first, second):
    """The slowdown two separate sessions agree on: the smaller one, or None without a second session."""
    return None if second is None else min(slowdown(first), slowdown(second))


def regressions(pair):
    """{block: agreed slowdown} for blocks at or above 3% in both sessions."""
    found = {}
    for name, first in pair["first"].items():
        if "error" in first:
            continue
        agreed = confirmed(first, pair["second"].get(name))
        if agreed is not None and agreed >= REGRESSION:
            found[name] = agreed
    return found


def evaluate(pairs, limit=WORK_LIMIT):
    """Score `pairs`: dicts with parent_counts, child_counts, first and second timing sessions."""
    rows = []
    for pair in pairs:
        found = regressions(pair)
        rows.append({"parent": pair["parent"], "child": pair["child"],
                     "skip": skip(pair["parent_counts"], pair["child_counts"], limit), "regressions": found,
                     "worst": max(found.values(), default=0.0)})
    skipped = [row for row in rows if row["skip"]]
    missed = [row for row in skipped if row["worst"] >= REGRESSION]
    severe = [row for row in skipped if row["worst"] >= SEVERE]
    seen = sum(row["worst"] >= REGRESSION for row in rows)
    avoided = len(skipped) / len(rows) if rows else 0.0
    if severe or avoided < 0.25:
        verdict = "KILL"
    elif missed or avoided < 0.5:
        verdict = "NO-GO"
    elif seen < MIN_REGRESSIONS:
        verdict = "INCONCLUSIVE"
    else:
        verdict = "GO"
    return {"limit": limit, "pairs": len(rows), "avoided": avoided, "regressed_pairs": seen, "missed": len(missed),
            "missed_severe": len(severe), "verdict": verdict, "rows": rows}


def mirrored(pairs):
    """The same pairs with parent and child swapped, so each speed-up becomes a slow-down."""
    swap = lambda rows: {name: row if "error" in row else {"parent_ms": row["child_ms"], "child_ms": row["parent_ms"]}
                         for name, row in rows.items()}
    return [{"parent": p["child"], "child": p["parent"], "parent_counts": p["child_counts"],
             "child_counts": p["parent_counts"], "first": swap(p["first"]), "second": swap(p["second"])} for p in pairs]


if __name__ == "__main__":
    data = json.loads(Path(sys.argv[1]).read_text())
    for label, pairs in (("commit order", data), ("mirrored (derived, not commits)", mirrored(data))):
        for limit in (0.001, 0.0025, 0.005, WORK_LIMIT, 0.02, 0.03):
            result = evaluate(pairs, limit)
            print(f"{label}: limit={limit:.2%} pairs={result['pairs']} avoided={result['avoided']:.1%} "
                  f"regressed={result['regressed_pairs']} missed>=3%={result['missed']} "
                  f"missed>=5%={result['missed_severe']} {result['verdict']}")
