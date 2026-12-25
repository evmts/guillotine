#!/usr/bin/env python3
"""Drive the per-fork replay binaries.

  run.py check     --bin DIR --bundles DIR --out DIR              gas check and event counts
  run.py calibrate --design D --check DIR --out delays.json [--previous delays.json --measured DIR]
  run.py time      --design D --bin DIR --bundles DIR --delays delays.json --seed N --out DIR [--reps N] [--cpus 1,2,3]
"""
import argparse, concurrent.futures, glob, json, os, queue, statistics, subprocess


def rows(folder):
    return [json.loads(line) for path in sorted(glob.glob(os.path.join(folder, "*.jsonl"))) for line in open(path)]


def launch(args, tail):
    """One process per fork, each pinned to a CPU that nothing else of ours uses."""
    os.makedirs(args.out)
    cpus = queue.Queue()
    for cpu in args.cpus.split(","):
        cpus.put(cpu)
    bundles = sorted(glob.glob(os.path.join(args.bundles, "*.bin")), key=os.path.getsize, reverse=True)

    def one(path):
        fork, cpu = os.path.basename(path)[:-4], cpus.get()
        try:
            with open(os.path.join(args.out, fork + ".jsonl"), "w") as out:
                subprocess.run(["taskset", "-c", cpu, os.path.join(args.bin, "subset-replay-" + fork), path, *tail], stdout=out, check=True)
        finally:
            cpus.put(cpu)

    with concurrent.futures.ThreadPoolExecutor(cpus.qsize()) as pool:
        list(pool.map(one, bundles))


def calibrate(args):
    """Delay turns per event so that each class slows the whole corpus by `full_corpus_effect_pct`.
    A measured pass, when given, corrects for the real cost of a turn."""
    design = json.load(open(args.design))
    checked = rows(args.check)
    want = design["full_corpus_effect_pct"] / 100
    if args.previous:
        previous, timed = json.load(open(args.previous)), rows(args.measured)
        base = sum(statistics.median(rep[0] for rep in row["ns"]) for row in timed)
    else:
        previous, base = None, sum(row["ns"] for row in checked)
    delays = {}
    for index, name in enumerate(design["classes"]):
        events = sum(row["events"][index] for row in checked)
        if events == 0:
            raise SystemExit(f"no event of class {name} in the corpus")
        if previous:
            extra = sum(statistics.median(rep[2 + index] - rep[0] for rep in row["ns"]) for row in timed)
            delays[name] = max(1, round(previous[name] * want * base / max(extra, 1)))
        else:
            delays[name] = max(1, round(want * base * 2.3 / events))
    with open(args.out, "w") as file:
        file.write(json.dumps(delays, indent=1) + "\n")
    print(json.dumps(delays))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["check", "calibrate", "time"])
    for name in ("design", "bin", "bundles", "delays", "check", "previous", "measured", "out"):
        parser.add_argument("--" + name)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--reps", type=int)
    parser.add_argument("--cpus", default="1,2,3")
    args = parser.parse_args()
    if args.command == "calibrate":
        return calibrate(args)
    if args.command == "check":
        launch(args, ["check"])
        bad = [row for row in rows(args.out) if row["gas"] != row["header_gas"]]
        print(f"{len(rows(args.out))} blocks, {sum(r['txs'] for r in rows(args.out))} transactions, {len(bad)} gas mismatches")
        for row in bad:
            print({k: row[k] for k in ("fork", "block", "gas", "header_gas", "failed")})
        return
    design, delays = json.load(open(args.design)), json.load(open(args.delays))
    launch(args, ["time", str(args.reps or design["reps_per_session"]), str(args.seed), ",".join(str(delays[c]) for c in design["classes"])])


if __name__ == "__main__":
    main()
