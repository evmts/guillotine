#!/usr/bin/env python3
"""Compare the current geth runner with the capsule referee on equal input.

usage: bench.py CAPSULES BLOCKS_GETH BLOCKS_GEVM WORK_DIR [mixed] [latency] [faults] [hot]

Without a stage it runs all of them; latency and faults reuse the mixed files.

The faults replace an opcode by one of equal gas cost and arity in every
contract, so an unmodified engine behaves like one with a wrong handler.
"""
import json
import pathlib
import statistics
import subprocess
import sys
import time

caps, old_geth, old_gevm = (str(pathlib.Path(p).resolve()) for p in sys.argv[1:4])
work = pathlib.Path(sys.argv[4]).resolve()
work.mkdir(parents=True, exist_ok=True)

FAULTS = """SAR=SHR SDIV=DIV SMOD=MOD SLT=LT SIGNEXTEND=MUL MULMOD=ADDMOD XOR=OR AND=OR BYTE=SHR SHL=SHR
ADD=SUB GT=LT NUMBER=TIMESTAMP TIMESTAMP=NUMBER CALLER=ORIGIN ORIGIN=CALLER DIFFICULTY=GASLIMIT BASEFEE=GASPRICE""".split()


def run(*args, ok=(0,)):
    start = time.perf_counter()
    p = subprocess.run([str(a) for a in args], capture_output=True, text=True)
    wall = (time.perf_counter() - start) * 1000
    if p.returncode not in ok:
        sys.exit(f"{' '.join(map(str, args))}\nexit {p.returncode}\n{p.stdout}{p.stderr}")
    return p, wall


def old(binary, bundle, *extra, ok=(0,)):
    out = work / "old.json"
    p, wall = run(binary, "--bundle", bundle, "--json", out, *extra, ok=ok)
    return p, wall, json.loads(out.read_text()) if p.returncode == 0 else None


def verify(archive, *extra):
    out = work / "verify.json"
    p, wall = run(caps, "verify", "--archive", archive, "--limit", 0, "--out", out, *extra, ok=(0, 1))
    return json.loads(out.read_text()), wall


def times(profile, blocks, txs):
    bundle, archive = work / f"{profile}.json", work / f"{profile}.caps"
    print(f"\n== {profile}")
    print(run(caps, "gen", "--profile", profile, "--blocks", blocks, "--txs", txs, "--out", bundle)[0].stdout.strip())
    print(run(caps, "record", "--bundle", bundle, "--out", archive)[0].stdout.strip())
    print(run(caps, "audit", "--archive", archive)[0].stdout.strip())
    print(f"{'design':44}{'engine':8}{'median ms':>10}{'divergent':>10}")
    for engine, binary in (("geth", old_geth), ("gevm", old_gevm)):
        _, _, r = old(binary, bundle, "--iterations", 5)
        print(f"{'today: status and gas, serial':44}{engine:8}{r['warm_median_ms']:10.0f}{0:10}")
        r, _ = verify(archive, "--engine", engine, "--chain", "--iterations", 5)
        print(f"{'today improved: full effects, serial':44}{engine:8}{r['verify_median_ms']:10.0f}{r['divergent']:10}")
        for workers in (1, 2, 4):
            r, _ = verify(archive, "--engine", engine, "--workers", workers, "--iterations", 5)
            print(f"{f'capsules: full effects, {workers} workers':44}{engine:8}{r['verify_median_ms']:10.0f}{r['divergent']:10}")
    return bundle, archive


def latency(bundle, archive):
    last = last_transaction(bundle)
    print("\n== wall time of one process, median of 7 (current runner: 1 replay, no warmup)")
    whole = statistics.median(old(old_geth, bundle, "--iterations", 1, "--warmup", 0)[1] for _ in range(7))
    print(f"{'today, any transaction':44}{whole:10.1f} ms")
    for name, extra in ((f"capsule {last}", ["--step", last]), ("capsules that run SAR", ["--opcode", "SAR"]),
                        ("capsules that run CREATE2", ["--opcode", "CREATE2"]), ("all capsules", [])):
        runs = [verify(archive, *extra) for _ in range(7)]
        print(f"{name:44}{statistics.median(w for _, w in runs):10.1f} ms  {runs[0][0]['checked']} of {runs[0][0]['total']} steps")


def last_transaction(bundle):
    """The transaction the current runner needs the whole replay to reach."""
    data = json.loads(bundle.read_text())
    block = data["blocks"][-1]
    return f"{block['number']}:{len(block['transactions']) - 1}"


def faults(bundle, archive):
    print("\n== faults: what each design reports")
    print(f"{'fault':22}{'today':34}{'capsules':>9}{'receipt':>9}{'chained':>9}{'cascade':>9}{'by opcode':>11}")
    seen = caught = 0
    for f in FAULTS:
        bad = work / "fault.json"
        run(caps, "fault", "--bundle", bundle, "--fault", f, "--out", bad)
        p, _, _ = old(old_geth, bad, "--iterations", 1, "--warmup", 0, ok=(0, 1))
        today = "PASS, all receipts exact" if p.returncode == 0 else "stops: " + p.stderr.strip().split(":")[0][:25]
        one, _ = verify(archive, "--fault", f)
        many, _ = verify(archive, "--fault", f, "--chain")
        some, _ = verify(archive, "--fault", f, "--opcode", f.split("=")[0])
        names = lambda r: {x["step"] for x in r["findings"] or []}
        assert names(one) == names(some), f"{f}: --opcode misses divergent steps"
        extra = len(names(many) - names(one))
        seen += p.returncode != 0
        caught += one["divergent"] > 0
        print(f"{f:22}{today:34}{one['divergent']:9}{one['divergent_visible_in_receipt']:9}{many['divergent']:9}{extra:9}{some['checked']:11}")
    print(f"faults noticed: today {seen} of {len(FAULTS)}, capsules {caught} of {len(FAULTS)}")


stages = sys.argv[5:] or ["mixed", "latency", "faults", "hot"]
mixed = work / "mixed.json", work / "mixed.caps"
if "mixed" in stages:
    times("mixed", 100, 200)
if "latency" in stages:
    latency(*mixed)
if "faults" in stages:
    faults(*mixed)
if "hot" in stages:
    times("hot", 50, 200)
