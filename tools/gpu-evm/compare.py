#!/usr/bin/env python3
"""Compare two committed GPU engines on identical, serial-checked transaction batches."""
import argparse
import hashlib
import json
import math
import os
import subprocess
import sys
import tempfile
from contextlib import ExitStack, contextmanager
from pathlib import Path
from statistics import median

BASE = "4f5ac5543f34cd2e38f3f1ddca632cd25c09fbfc"
WORKLOADS = ("ether", "erc20")
SIZES = (256, 512, 4096, 16384)
CASES = [(w, n) for w in WORKLOADS for n in SIZES]
TARGET_SIZE = 4096
FLAGS = ["--engine", "gpu", "--workload", ",".join(WORKLOADS),
         "--txs", ",".join(map(str, SIZES)), "--warmup", "3", "--batches", "12",
         "--seed", "1", "--fork", "osaka", "--depth", "1", "--conflict", "0"]


def require(ok, message):
    if not ok:
        raise ValueError(message)


def read_run(path, revision):
    rows = {}
    for line in path.read_text().splitlines():
        r = json.loads(line)
        n = r["txs"]
        key = r["workload"], n
        require(key in CASES and key not in rows, f"{path}: unexpected or duplicate {key}")
        require(r["verified"] is True and r["gaps"] is False and isinstance(r["busy"], bool)
                and r["host"]["revision"] == revision and r["host"]["mode"] == "fast"
                and r["fork"] == "osaka" and r["engine"] == "gpu"
                and r["warmup"] == 3 and r["batches"] == 12
                and r["depth"] == 1 and r["conflict"] == 0 and r["options"]["seed"] == 1
                and r["options"]["txs"] == n and r["options"]["batches"] == 15
                and r["interpreted"] + r["compiled"] == n and r["launches"] >= 12,
                f"{path}: unverified or incompatible {key}")
        ns = r["total_ns"]["median"]
        require(0 < ns <= r["total_ns"]["p95"] < math.inf and 0 < r["device_ns"]["median"] < math.inf
                and ns == r["batch_ns"]["median"] and math.isclose(r["tx_per_s"], n * 1e9 / ns),
                f"{path}: invalid end-to-end time or rate for {key}")
        rows[key] = r
    require(len(rows) == len(CASES), f"{path}: incomplete run")
    return rows


def identity(row):
    host = {k: v for k, v in row["host"].items() if k not in ("date", "revision")}
    keys = ("options", "tuning", "threads", "accounts", "slots", "gas_per_tx", "model_groups")
    return host, tuple(row[k] for k in keys)


def summarize(pairs):
    require(len(pairs) >= 4 and len(pairs) % 2 == 0, "need at least four balanced pairs")
    busy = any(row["busy"] for pair in pairs for run in pair for row in run.values())
    rows = []
    for key in CASES:
        old, new = ([pair[i][key] for pair in pairs] for i in (0, 1))
        require(all(identity(r) == identity(old[0]) for r in old + new), f"settings changed for {key}")
        ratios = [a["total_ns"]["median"] / b["total_ns"]["median"] for a, b in zip(old, new)]
        row = dict(workload=key[0], txs=key[1], speedup=median(ratios),
                   low=min(ratios), high=max(ratios), paired_ratios=ratios)
        for name, samples in (("base", old), ("candidate", new)):
            row[name] = dict(
                tps=median(s["tx_per_s"] for s in samples),
                median_ms=median(s["total_ns"]["median"] for s in samples) / 1e6,
                p95_ms=median(s["total_ns"]["p95"] for s in samples) / 1e6,
                device_ms=median(s["device_ns"]["median"] for s in samples) / 1e6,
            )
        rows.append(row)
    primary = [r for r in rows if r["txs"] == TARGET_SIZE]
    return dict(busy=busy, pairs=len(pairs), rows=rows,
                target_met=not busy and all(r["speedup"] >= 10 for r in primary))


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


@contextmanager
def build(side, revision, directory, reference):
    # Use clean worktrees so the benchmark records the revision of the executable it actually ran.
    with tempfile.TemporaryDirectory(prefix="gpu-evm-") as tmp:
        root = Path(tmp) / side
        git("worktree", "add", "--quiet", "--detach", str(root), revision)
        try:
            cache = Path(tmp) / "cache"
            env = dict(os.environ, GE_CACHE=str(cache), GE_OPT="ReleaseFast", GE_LINK=str(reference))
            cmd = ["tools/gpu-evm/dev.sh", "build", "bench.zig",
                   "shaders/exec_interp.metal", "shaders/settle.metal"]
            with (directory / f"{side}-build.log").open("w") as log:
                subprocess.run(cmd, cwd=root, env=env, stdout=log, stderr=subprocess.STDOUT, check=True)
            yield root, cache / "ge/bench"
        finally:
            git("worktree", "remove", str(root))


def order(index):
    return ("candidate", "base") if index % 2 else ("base", "candidate")


def run(directory, builds, revisions, label, side, require_idle, lock):
    root, binary = builds[side]
    path = directory / f"{label}-{side}.jsonl"
    cmd = [str(binary), *FLAGS, "--lock", str(lock), "--json", str(path)]
    if require_idle:
        cmd.append("--require-idle")
    print(label, side, flush=True)
    with path.with_suffix(".log").open("w") as log:
        subprocess.run(cmd, cwd=root, stdout=log, stderr=subprocess.STDOUT, check=True)
    return read_run(path, revisions[side])


def table(result):
    yield "workload  count   base TPS   new TPS    paired gain [min, max]    new median/p95 ms   GPU ms"
    for r in result["rows"]:
        a, b = r["base"], r["candidate"]
        yield (f'{r["workload"]:8} {r["txs"]:6} {a["tps"]:10,.0f} {b["tps"]:10,.0f} '
               f'{r["speedup"]:6.2f}x [{r["low"]:.2f}, {r["high"]:.2f}]'
               f'       {b["median_ms"]:7.3f}/{b["p95_ms"]:.3f}      {b["device_ms"]:.3f}')
    if result["busy"]:
        yield "Busy host. Diagnostic results only."
    yield "10x at 4096 on both workloads: " + ("PASS" if result["target_met"] else "NOT ESTABLISHED")



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default=BASE)
    parser.add_argument("--candidate", default="HEAD")
    parser.add_argument("--output", type=Path, required=True, help="new directory for logs and raw results")
    parser.add_argument("--pairs", type=int, default=4)
    parser.add_argument("--require-idle", action="store_true")
    parser.add_argument("--require-target", action="store_true", help="exit 2 unless 10x is established")
    args = parser.parse_args()
    require(args.pairs >= 4 and args.pairs % 2 == 0, "use an even number of pairs >= 4")
    require(Path.cwd() == Path(git("rev-parse", "--show-toplevel")), "run at the repository root")
    reference = Path(".zig-cache/gpu-evm-ref/libguillotine_ref.dylib").resolve()
    require(reference.is_file(), "build the reference first with zig build gpu-evm-example")
    revisions = {side: git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}")
                 for side, ref in (("base", args.base), ("candidate", args.candidate))}
    # Changes in the measurement boundary or generator would invalidate this comparison.
    paths = ["bench*.zig", "workloads*", "ref*", "diff.zig", "dev.sh"]
    changed = git("diff", "--name-only", *revisions.values(), "--",
                  *("tools/gpu-evm/" + s for s in paths))
    require(not changed, f"benchmark or reference inputs changed in {changed}")
    directory = args.output.resolve()
    directory.mkdir(parents=True)
    lock = Path(".scratch").resolve()
    lock.mkdir(exist_ok=True)
    manifest = dict(revisions=revisions, flags=FLAGS, reference_sha256=digest(reference),
                    order=[order(i) for i in range(args.pairs)], require_idle=args.require_idle)
    with ExitStack() as stack:
        builds = {side: stack.enter_context(build(side, sha, directory, reference))
                  for side, sha in revisions.items()}
        manifest["binary_sha256"] = {side: digest(binary) for side, (_, binary) in builds.items()}
        (directory / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        pairs = []
        for i in range(args.pairs):
            runs = {side: run(directory, builds, revisions, i + 1, side, args.require_idle, lock)
                    for side in order(i)}
            pairs.append((runs["base"], runs["candidate"]))
        require(digest(reference) == manifest["reference_sha256"], "reference changed during measurement")
        result = summarize(pairs)
    (directory / "summary.json").write_text(json.dumps(result, indent=2) + "\n")
    report = "\n".join(table(result)) + "\n"
    (directory / "summary.txt").write_text(report)
    print(report, end="")
    return 2 if args.require_target and not result["target_met"] else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as exc:
        print(f"GPU comparison failed: {exc}", file=sys.stderr)
        sys.exit(1)
