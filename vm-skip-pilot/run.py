"""Count and time every commit that changed the program.

usage: run.py LEDGER BUNDLES OUT [CORE]
LEDGER is JSON lines, newest commit first: {"sha", "binary_sha256", "code_sha256", "binary"}, as `ledger.py` prints.
A commit with the code digest of its parent needs no counters and no timings. Finished work in OUT is reused.
"""
import json
import sys
from pathlib import Path

import measure
import score


def changes(ledger):
    """(parent, child) for each commit whose program differs from the commit before it, oldest first."""
    for row in ledger:
        if not row.get("code_sha256"):
            raise SystemExit(f"{row['sha']}: no binary; every commit needs a build")
    rows = ledger[::-1]
    return [(p, c) for p, c in zip(rows, rows[1:]) if p["code_sha256"] != c["code_sha256"]]


def cached(path, make):
    if not path.exists():
        path.write_text(json.dumps(make()) + "\n")
    return json.loads(path.read_text())


def main():
    ledger = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines()]
    bundles, out, core = sorted(Path(sys.argv[2]).glob("*.json")), Path(sys.argv[3]), int((sys.argv[4:] or ["0"])[0])
    out.mkdir(parents=True, exist_ok=True)

    def attempt(call, *args):
        try:
            return call(*args)
        except (RuntimeError, ValueError) as error:
            return {"error": str(error)}

    def counts(row):
        return cached(out / f"count-{row['binary_sha256'][:16]}.json",
                      lambda: {b.stem: attempt(measure.count, row["binary"], b, out) for b in bundles})

    pairs = []
    for parent, child in changes(ledger):
        tag = f"{parent['binary_sha256'][:16]}-{child['binary_sha256'][:16]}"
        session = lambda blocks, rounds: {b.stem: attempt(measure.pair, parent["binary"], child["binary"], b, core,
                                                          rounds, 15) for b in blocks}
        first = cached(out / f"first-{tag}.json", lambda: session(bundles, 6))
        # Both directions get a second session, so speed-ups are confirmed by the same test.
        suspects = [b for b in bundles if "error" not in first[b.stem] and abs(score.slowdown(first[b.stem])) >= 0.02]
        second = cached(out / f"second-{tag}.json", lambda: session(suspects, 10))
        pairs.append({"parent": parent["sha"], "child": child["sha"], "parent_counts": counts(parent),
                      "child_counts": counts(child), "first": first, "second": second})
        print(child["sha"][:9], "skip" if score.skip(counts(parent), counts(child)) else "run",
              {k: round(v, 3) for k, v in score.regressions(pairs[-1]).items()}, flush=True)
    (out / "pairs.json").write_text(json.dumps(pairs) + "\n")


if __name__ == "__main__":
    main()
