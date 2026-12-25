#!/usr/bin/env python3
"""Drives the PORT-4348 comparison. Standard library only.

  bench.py correct  --bin B --workloads DIR --out F     every non-precompile workload, input sweeps, controls
  bench.py time     --bin B --orig O --workloads DIR --out F [--reps 3] [--only a,b]
  bench.py adverse  --bin B --workloads DIR --out F --ms 10000 [--only a,b]
  bench.py report   F...                                 Markdown tables from the JSON files
"""
import argparse, json, math, pathlib, statistics as st, subprocess, sys


def call(cmd, limit=300):
    try:
        p = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, timeout=limit)
    except subprocess.TimeoutExpired:
        return {"status": "timeout"}
    lines = p.stdout.strip().splitlines()
    try:
        r = json.loads(lines[-1])
    except (IndexError, ValueError):
        r = {"status": "crashed", "stderr": p.stderr[-400:]}
    r["exit"] = p.returncode
    return r


def workloads(d, only):
    for f in sorted(pathlib.Path(d).glob("*.json")):
        w = json.loads(f.read_text())
        # The original suite skips precompiles in JIT mode too.
        if "accounts" in w and w["category"] != "precompile" and (not only or w["name"] in only):
            yield w["name"], f


CHECKS = {
    # Slice of the first call only; every input outside it must be caught by the guard.
    "frozen slice, all inputs": ["--arm", "sliced", "--sweep", "--frozen", "--blocking"],
    # Widening and then full compilation, as shipped.
    "widening policy, all inputs": ["--arm", "sliced", "--sweep", "--blocking"],
    "tiered full, all inputs": ["--arm", "full", "--sweep", "--blocking"],
    # Must FAIL somewhere: same slice with the guard removed.
    "CONTROL guard removed": ["--arm", "sliced", "--sweep", "--frozen", "--blocking", "--no-guard"],
}


def correct(a):
    out = {}
    for name, f in workloads(a.workloads, a.only):
        n = call([a.bin, "--workload", f, "--arm", "interp", "--sweep", "--txs", 1])["inputs"]
        out[name] = {}
        for label, flags in CHECKS.items():
            r = call([a.bin, "--workload", f, *flags, "--verify-all", "--txs", 2 * n, "--ms", 60000])
            r.pop("output", None)
            r["wanted_txs"] = 2 * n
            out[name][label] = r
            print(name, label, r["status"], r.get("checked"), "deopts", r.get("deopts"), "mismatch", r.get("mismatches"), "load diffs", r.get("load_diffs"), flush=True)
    a.out.write_text(json.dumps({"kind": "correct", "rows": out}))


def timing(a):
    out = {}
    arms = ["interp", "eager", "full", "sliced"]
    for name, f in workloads(a.workloads, a.only):
        row = {x: [] for x in [*arms, "original"]}
        for rep in range(a.reps):
            for x in arms[rep % 4:] + arms[:rep % 4]:
                row[x].append(call([a.bin, "--workload", f, "--arm", x, "--ms", 1000 if x == "interp" else a.ms, "--settle-ms", 400, "--txs", 20_000_000]))
            if a.orig:
                r = call([a.orig, "--workload", f, "--target-ms", 200])
                r.pop("samples_ns", None)
                row["original"].append(r)
        out[name] = row
        print(name, {x: [r.get("status") for r in v] for x, v in row.items()}, flush=True)
    a.out.write_text(json.dumps({"kind": "time", "rows": out}))


def adverse(a):
    """Inputs shift on every transaction, so slices keep meeting code they left out."""
    out = {}
    for name, f in workloads(a.workloads, a.only):
        out[name] = {x: call([a.bin, "--workload", f, "--arm", x, "--sweep", "--ms", a.ms, "--txs", 20_000_000]) for x in ("interp", "full", "sliced")}
        print(name, {x: (r["status"], r.get("txs"), r.get("deopts")) for x, r in out[name].items()}, flush=True)
    a.out.write_text(json.dumps({"kind": "adverse", "ms": a.ms, "rows": out}))


def med(runs, key):
    v = [r.get(key) for r in runs]
    return None if not v or any(x is None for x in v) else st.median(v)


def ms(ns):
    return "—" if ns is None else f"{ns / 1e6:.3g}"


def us(ns):
    return "—" if ns is None else f"{ns / 1e3:.4g}"


def geo(v):
    return math.exp(sum(map(math.log, v)) / len(v)) if v else float("nan")


def report(a):
    for f in a.files:
        d = json.loads(pathlib.Path(f).read_text())
        rows = d["rows"]
        if d["kind"] == "adverse":
            print(f"Transactions completed in {d['ms'] / 1000:g} s, inputs shifting every transaction\n\n| Workload | inputs | interp | full | sliced | sliced / full | compile ms: full / sliced | slowest tx, ms: full / sliced | deopts |\n|---|--:|--:|--:|--:|--:|--:|--:|--:|")
            v = []
            for n, r in rows.items():
                i, u, s = r["interp"], r["full"], r["sliced"]
                v.append(s["txs"] / u["txs"])
                print(f"| {n} | {s['inputs']} | {i['txs']:,} | {u['txs']:,} | {s['txs']:,} | {v[-1]:.2f}x | {ms(u['compile_ns'])} / {ms(s['compile_ns'])} | {ms(u['max_ns'])} / {ms(s['max_ns'])} | {s['deopts']} |")
            print(f"\nsliced / full: geomean {geo(v):.2f}x, min {min(v):.2f}x, max {max(v):.2f}x, n={len(v)}")
            continue
        if d["kind"] == "correct":
            print("| Check | Workloads | Transactions checked | Deopts | Mismatches | Loaded-set diffs (outside halts) | Workloads not ok |\n|---|--:|--:|--:|--:|--:|---|")
            for label in CHECKS:
                r = {n: x[label] for n, x in rows.items()}
                tot = lambda k: sum(x.get(k) or 0 for x in r.values())
                bad = [f"{n} ({x['status']})" for n, x in r.items() if x["status"] != "ok"]
                short = [n for n, x in r.items() if x.get("checked", 0) < x["wanted_txs"]]
                print(f"| {label} | {len(r)} | {tot('checked')} | {tot('deopts')} | {tot('mismatches')} | {tot('load_diffs')} ({tot('load_diffs_not_halted')}) | {len(bad)}{': ' + ', '.join(bad[:4]) if bad else ''} |")
                if short:
                    print(f"\nTime-capped before all inputs: {', '.join(short)}\n")
            continue
        print("| Workload | first tx done, ms: today / full / sliced | native after, ms: today / full / sliced | total compile, ms: today / full / sliced | per tx, µs: interp / today / sliced | bytes kept |\n|---|--:|--:|--:|--:|--:|")
        gain, gain_cpu, steady, vs_today, beat = [], [], [], [], []
        even = []
        for n, r in rows.items():
            T = lambda x, k: med(r[x], k)
            s = r["sliced"][0]
            kept = sum(c["kept"] for c in s.get("compiles", [])[:]) 
            tot = sum(c["bytes"] for c in s.get("compiles", []))
            # Eager compiles everything before the first transaction.
            print(f"| {n} | " + " / ".join(ms(T(x, "first_tx_done_ns")) for x in ("eager", "full", "sliced")) + " | "
                  + " / ".join(ms(T(x, "native_after_ns")) for x in ("eager", "full", "sliced")) + " | "
                  + " / ".join(ms(T(x, "compile_ns")) for x in ("eager", "full", "sliced")) + " | "
                  + " / ".join(us(T(x, "steady_ns")) for x in ("interp", "eager", "sliced")) + f" | {kept}/{tot} |")
            saved = [(T("interp", "steady_ns") or 0) - (T(x, "steady_ns") or math.inf) for x in ("eager", "sliced")]
            even.append((n, *[(T(x, "compile_ns") or math.nan) / d if d > 0 else math.inf for x, d in zip(("eager", "sliced"), saved)]))
            for acc, x, y, k in ((gain, "full", "sliced", "native_after_ns"), (gain_cpu, "full", "sliced", "compile_ns"),
                                 (vs_today, "eager", "sliced", "native_after_ns"), (steady, "eager", "sliced", "steady_ns"),
                                 (beat, "interp", "sliced", "steady_ns")):
                p, q = T(x, k), T(y, k)
                if p and q:
                    acc.append(p / q)
        for label, v in (("time to native, sliced vs tiered full", gain), ("compile CPU, sliced vs tiered full", gain_cpu),
                         ("time to native, sliced vs today", vs_today), ("steady speed, sliced vs today", steady),
                         ("steady speed, sliced vs interpreter", beat)):
            print(f"\n{label}: geomean {geo(v):.2f}x, min {min(v):.2f}x, max {max(v):.2f}x, n={len(v)}")
        print("\nTransactions before compiling pays for itself, compile charged to the same core\n\n| Workload | today | sliced |\n|---|--:|--:|")
        for n, x, y in even:
            print(f"| {n} | " + " | ".join("never" if math.isinf(v) else f"{v:,.0f}" for v in (x, y)) + " |")
        if any(r["original"] for r in rows.values()):
            print("\nOriginal runner vs this harness's eager arm\n\n| Workload | gas equal | output equal | compile ms: original / eager | µs per tx: original / eager |\n|---|---|---|--:|--:|")
            for n, r in rows.items():
                o, e = r["original"][0], r["eager"][0]
                if o.get("status") != "ok":
                    print(f"| {n} | original: {o.get('status')} {o.get('reason', o.get('stderr', ''))[-80:]!r}; eager base status {e.get('base_status')} | | | |")
                    continue
                print(f"| {n} | {o['gas_used'] == e.get('gas')} | {o['output_hex'][2:] == e.get('output')} | {ms(med(r['original'], 'compile_ns'))} / {ms(med(r['eager'], 'compile_ns'))} | {us(med(r['original'], 'median_ns'))} / {us(med(r['eager'], 'steady_ns'))} |")


p = argparse.ArgumentParser()
q = p.add_subparsers(dest="cmd", required=True)
for c in ("correct", "time", "adverse"):
    s = q.add_parser(c)
    s.add_argument("--bin", required=True)
    s.add_argument("--workloads", required=True)
    s.add_argument("--out", required=True, type=pathlib.Path)
    s.add_argument("--only", type=lambda x: set(x.split(",")), default=set())
    s.add_argument("--orig")
    s.add_argument("--reps", type=int, default=3)
    s.add_argument("--ms", type=int, default=60000, help="cap per run")
q.add_parser("report").add_argument("files", nargs="+")
a = p.parse_args()
{"correct": correct, "time": timing, "adverse": adverse, "report": report}[a.cmd](a)
