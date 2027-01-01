"""Collect the two halves of the comparison for replay binaries.

count: deterministic callgrind totals of the replay function, per synthetic block.
pair:  paired timings of a parent and a child binary. This stands in for the VM run.
"""
import argparse
import json
import os
import re
import subprocess
from pathlib import Path

REPLAY = "main.replayAllBlocksWithMode*"
CPU = re.compile(r"^CPU time:.*\(min: ([\d.]+) ms\)", re.M)


def parse_callgrind(text):
    """Return {event: total} from one callgrind output file."""
    events = re.search(r"^events: (.+)$", text, re.M)
    totals = re.search(r"^totals: (.+)$", text, re.M)
    if not events or not totals:
        raise ValueError("callgrind output has no events or totals line")
    # Callgrind leaves trailing zero columns out of the totals line.
    values = [int(v) for v in totals[1].split()]
    names = events[1].split()
    result = dict(zip(names, values + [0] * (len(names) - len(values))))
    if not result.get("Ir"):
        raise ValueError("no instructions were collected: the replay function was not found")
    return result


def count(binary, bundle, scratch):
    """Totals over one cold and one warm replay of `bundle`."""
    out = scratch / f"callgrind.{os.getpid()}"
    command = ["valgrind", "--tool=callgrind", f"--callgrind-out-file={out}", "--cache-sim=yes", "--branch-sim=yes",
               f"--toggle-collect={REPLAY}", str(binary), "--bundle", str(bundle), "--iterations", "1", "--warmup", "1"]
    run = subprocess.run(command, capture_output=True, text=True, timeout=900)
    if run.returncode:
        raise RuntimeError(f"{binary} {bundle.name}: exit {run.returncode}: {run.stderr[-400:]}")
    return parse_callgrind(out.read_text())


def parse_time(stdout):
    found = CPU.search(stdout)
    if not found:
        raise ValueError("the runner printed no CPU time")
    return float(found[1])


def once(binary, bundle, core, iterations):
    """Fastest warm replay of one process, in CPU milliseconds."""
    command = ["taskset", "-c", str(core), str(binary), "--bundle", str(bundle), "--iterations", str(iterations),
               "--warmup", "1"]
    run = subprocess.run(command, capture_output=True, text=True, timeout=300)
    if run.returncode:
        raise RuntimeError(f"{binary} {bundle.name}: exit {run.returncode}: {run.stderr[-400:]}")
    return parse_time(run.stdout)


def pair(parent, child, bundle, core, rounds, iterations):
    """`rounds` interleaved samples of both binaries; the order flips every round."""
    base, cand = [], []
    for index in range(rounds):
        for side in ("pc", "cp")[index % 2]:
            sample = once(parent if side == "p" else child, bundle, core, iterations)
            (base if side == "p" else cand).append(sample)
    return {"parent_ms": base, "child_ms": cand}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["count", "pair"])
    parser.add_argument("--binary", type=Path, required=True, help="binary to count, or the child of a pair")
    parser.add_argument("--parent", type=Path)
    parser.add_argument("--bundles", type=Path, required=True)
    parser.add_argument("--blocks", help="comma-separated subset")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--core", type=int, default=0)
    parser.add_argument("--rounds", type=int, default=8)
    parser.add_argument("--iterations", type=int, default=15)
    args = parser.parse_args()
    if args.mode == "pair" and args.parent is None:
        parser.error("pair needs --parent")
    names = args.blocks.split(",") if args.blocks else sorted(p.stem for p in args.bundles.glob("*.json"))
    rows = {}
    for name in names:
        bundle = args.bundles / f"{name}.json"
        try:
            if args.mode == "count":
                rows[name] = count(args.binary, bundle, args.out.parent)
            else:
                rows[name] = pair(args.parent, args.binary, bundle, args.core, args.rounds, args.iterations)
        except (RuntimeError, ValueError) as error:
            rows[name] = {"error": str(error)}
    args.out.write_text(json.dumps(rows, indent=1) + "\n")


if __name__ == "__main__":
    main()
