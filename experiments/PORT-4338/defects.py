#!/usr/bin/env python3
"""Which comparator notices which seeded defect?

    python3 defects.py LIBRARY PORT_4338_BINARY ORIGINAL_BINARY [CASES]

LIBRARY comes from a tree made with `prepare.py --defects`. Each defect is run through
the original comparator, the hand-written fixture list, and the generated search with
three seeds. Defect 0 (none) and the last entry (an equivalent rewrite) must pass all of them.
"""

import json
import os
import re
import subprocess
import sys
import tempfile
import time

from prepare import DEFECTS

library, ours, original = (os.path.abspath(p) for p in sys.argv[1:4])
cases = sys.argv[4] if len(sys.argv) > 4 else "2000"
SEEDS = (1, 2, 3)


def run(defect, *command):
    env = dict(os.environ, GUILLOTINE_WORLDCHAIN_LIB=library, PORT_4338_DEFECT=str(defect))
    t0 = time.monotonic()
    p = subprocess.run(command, env=env, capture_output=True, text=True, timeout=900)
    return p, time.monotonic() - t0


def main():
    names = ["none"] + [d[0] for d in DEFECTS]
    rows, bad = [], []
    print("| # | seeded defect | original | fixtures | generated: seeds | blocks to find | reduced to |")
    print("| --: | :-- | :-- | :-- | :-- | --: | --: |")
    for n, name in enumerate(names):
        o, o_s = run(n, original)
        if o.returncode not in (0, -6, 101):
            sys.exit(f"original comparator failed for another reason: {o.stderr[-400:]}")
        if o.returncode and "mismatch" not in o.stderr:
            sys.exit(f"original comparator crashed without a parity message: {o.stderr[-400:]}")
        f, _ = run(n, ours, "fixtures")
        found, blocks, sizes = 0, [], []
        with tempfile.TemporaryDirectory() as tmp:
            for seed in SEEDS:
                out = f"{tmp}/{seed}.json"
                g, _ = run(n, ours, "verify", "--seed", str(seed), "--cases", cases, "--out", out)
                if g.returncode not in (0, 1):
                    sys.exit(f"verify failed: {g.stderr[-400:]}")
                if g.returncode == 0:
                    continue
                found += 1
                hit = re.search(r"found after (\d+)", g.stdout)
                blocks.append(int(hit[1]) if hit else 0)
                txs, size = re.search(r"to (\d+) and (\d+) in", g.stdout).groups()
                sizes.append(f"{txs} tx, {size} B")
                again, _ = run(n, ours, "replay", out)
                clean, _ = run(0, ours, "replay", out)
                if again.returncode != 1 or clean.returncode != 0:
                    bad.append(f"defect {n} seed {seed}: replay {again.returncode}, replay without defect {clean.returncode}")
        row = dict(defect=n, name=name, original=o.returncode != 0, original_seconds=round(o_s, 2),
                   fixtures=f.returncode == 1, generated=found, blocks=blocks, reduced=sizes)
        rows.append(row)
        mark = lambda hit: "found" if hit else "missed"
        if name == "none" or name.startswith("control"):
            mark = lambda hit: "FALSE ALARM" if hit else "clean"
        print(f"| {n} | {name} | {mark(row['original'])} | {mark(row['fixtures'])} | {found}/{len(SEEDS)} | "
              f"{', '.join(map(str, blocks)) or '-'} | {'; '.join(sizes) or '-'} |", flush=True)
    print(json.dumps(rows), file=sys.stderr)
    for b in bad:
        print("REPLAY PROBLEM", b)
    sys.exit(bool(bad))


if __name__ == "__main__":
    main()
