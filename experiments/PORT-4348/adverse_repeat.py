#!/usr/bin/env python3
"""Repeats the shifting-input run with the arm order rotated, and adds a one-slice policy.

  adverse_repeat.py BINARY WORKLOAD_DIR [name,name,...]
"""
import json, pathlib, statistics as st, subprocess, sys

binary, folder = sys.argv[1], pathlib.Path(sys.argv[2])
names = (sys.argv[3] if len(sys.argv) > 3 else "weth,universal_router,usdt,uniswap_v3_pool").split(",")
ARMS = {
    "interp": ["--arm", "interp"],
    "full": ["--arm", "full"],
    "sliced x4": ["--arm", "sliced"],
    "sliced x1": ["--arm", "sliced", "--max-slices", "1"],
}
for w in names:
    runs = {a: [] for a in ARMS}
    for rep in range(3):
        order = list(ARMS)[rep:] + list(ARMS)[:rep]
        for a in order:
            cmd = [binary, "--workload", folder / f"{w}.json", *ARMS[a], "--sweep", "--ms", "10000", "--txs", "20000000"]
            p = subprocess.run(cmd, capture_output=True, text=True)
            r = json.loads(p.stdout)
            if r["status"] != "ok":
                sys.exit(f"{w} {a}: {p.stdout}")
            runs[a].append(r)
    full = st.median(r["txs"] for r in runs["full"])
    for a, v in runs.items():
        print(w, a, "txs", [r["txs"] for r in v], f"vs full {st.median(r['txs'] for r in v) / full:.2f}",
              "compile ms", [r["compile_ns"] // 10**6 for r in v], "deopts", [r["deopts"] for r in v], flush=True)
