#!/usr/bin/env python3
"""Pinned, noise-rejecting benchmark runner for the 1,000-block mainnet replay (Linux bare metal).

One runner replaces the ad-hoc `one.sh` / `run1.py` / `csweep.py` kits of the December 2026
performance campaign. It encodes what that campaign paid to learn on `nyc-01` / `nyc-02`:

  * A cron job (`~/lanes/bin/cpu-slices.sh`) rewrites every process's affinity each 1-2 minutes, so
    a plain `taskset` is undone mid-run. A keeper re-pins every thread each 0.2 s and counts resets.
  * A busy SMT sibling slows a run 15-20% while CPU/wall still reads 1.00. The runner picks a
    physical core whose two hardware threads are both idle and records the sibling's busy share.
  * Runs that fail the clean rule are rejected, never averaged in:
        cpu/wall < 0.99 (1-core runs)   or   sibling busy > 10%   or   run-queue delay > 1 s/core
    cpu/wall is taken over the timed Cold pass when the benchmark prints its CPU time (the bundle
    load waits on I/O and is not part of any reported number), else over the whole process.
  * Parity is a hard gate: transactions == exact == status == gas matches, total gas equals the
    mainnet total, and the canonical bundle 26498000-26498999 must report 298,346/298,346.
  * A/B compares like with like: Cold against Cold and Realistic Warm against Realistic Warm, on the
    same block range, thread count and JIT setting, with base and candidate running concurrently on
    two idle cores of one L3 domain and swapping cores every round.

Usage:
  scripts/bench-pinned.sh run --out /tmp/r.json [--retries 3] -- <bench-binary> --bundle B [args]
  scripts/bench-pinned.sh ab --base BIN --cand BIN --out-dir DIR [--rounds 6] -- --bundle B [args]
  scripts/bench-pinned.sh ab --base BIN --cand BIN ...   (pass the same binary twice for an A/A control)
  scripts/bench-pinned.sh --self-test

The runner appends `--json <out>` to the benchmark command. Exit codes: 0 clean and exact,
1 benchmark process failed, 2 parity failure, 3 no clean run inside the retry budget,
4 unsupported host (not Linux).
"""

from __future__ import annotations

import argparse
import json
import math
import os
import platform
import re
import shutil
import socket
import statistics
import subprocess
import sys
import threading
import time
from pathlib import Path

CANONICAL_RANGE = (26498000, 26498999)
CANONICAL_TXS = 298346
CANONICAL_GAS = 30287119142
MIN_CPU_OVER_WALL = 0.99
MAX_SIB_BUSY_PCT = 10.0
MAX_RUNQ_MS_PER_CORE = 1000
IDLE_PCT = 3.0
KEEPER_PERIOD_S = 0.2
AB_METRICS = ("cold_ms", "realistic_warm_ms")
CONFIG_KEYS = ("start_block", "end_block", "blocks", "transactions", "threads", "jit", "realistic_warm_gas")

# Physical cores each host leaves for measurement. nyc-01: the one L3 domain (0-5) that lies wholly
# inside the cron's QUIET set 0-7 (enter it through `systemd-run --slice=measure.slice`, which
# --measure-slice does). Cores 6-7 are quiet too, but share their L3 with lane cores 8-11: on
# 2026-12-07 one binary replayed 100 blocks in 1,330 ms on cores 6 and 7 and in 1,205 ms on cores
# 3 and 5. nyc-02: one whole L3 domain that stayed clean with the keeper (22 of 22 pairs on 2026-12-06).
HOST_PRESETS = {"nyc-01": "0-5", "nyc1": "0-5", "nyc-02": "12-17", "nyc2": "12-17"}

EXIT_OK, EXIT_FAILED, EXIT_PARITY, EXIT_NOISY, EXIT_UNSUPPORTED = 0, 1, 2, 3, 4


# ---- pure logic (unit-tested on any OS) ------------------------------------------------------------


def parse_cpulist(spec: str) -> list[int]:
    cpus: set[int] = set()
    for part in spec.strip().split(","):
        if not part:
            continue
        lo, _, hi = part.partition("-")
        cpus.update(range(int(lo), int(hi or lo) + 1))
    return sorted(cpus)


def parse_proc_stat(text: str) -> dict[int, tuple[int, int]]:
    """Per-cpu (busy, idle) jiffies from /proc/stat text."""
    out: dict[int, tuple[int, int]] = {}
    for line in text.splitlines():
        f = line.split()
        if f and f[0].startswith("cpu") and f[0] != "cpu":
            v = list(map(int, f[1:9]))
            idle = v[3] + v[4]
            out[int(f[0][3:])] = (sum(v) - idle, idle)
    return out


def busy_pct(a: dict[int, tuple[int, int]], b: dict[int, tuple[int, int]], cpu: int) -> float:
    db = b[cpu][0] - a[cpu][0]
    di = b[cpu][1] - a[cpu][1]
    return 100.0 * db / max(1, db + di)


def pick_cores(
    load: dict[int, float], siblings: dict[int, list[int]], l3: dict[int, int], candidates: list[int], n: int
) -> tuple[list[int], float]:
    """Choose the n idlest physical cores inside one L3 domain.

    `load` maps a logical cpu to its busy percentage. A core's cost is the busier of its hardware
    threads. Returns (cores, worst cost among them); raises ValueError when no L3 holds n candidates.
    """

    def cost(core: int) -> float:
        return max(load.get(t, 100.0) for t in siblings.get(core, [core]))

    groups: dict[int, list[int]] = {}
    for core in candidates:
        groups.setdefault(l3.get(core, 0), []).append(core)
    best: tuple[float, list[int]] | None = None
    for members in groups.values():
        if len(members) < n:
            continue
        chosen = sorted(members, key=lambda c: (cost(c), c))[:n]
        worst = max(cost(c) for c in chosen)
        if best is None or worst < best[0]:
            best = (worst, sorted(chosen))
    if best is None:
        raise ValueError(f"no L3 domain holds {n} of the candidate cores {candidates}")
    return best[1], best[0]


def timed_cpu_over_wall(log_text: str, result: dict) -> float | None:
    """CPU/wall of the timed Cold pass, from the benchmark's own `CPU time: cold N ms` line.

    The process-level ratio also counts the 800 MB bundle load, which waits on I/O and reads 0.98
    on a clean core. The timed pass is the region the reported number covers, so prefer it.
    """
    match = re.search(r"CPU time:\s+cold ([\d.]+) ms", log_text)
    cold = result.get("cold_ms")
    if not match or not isinstance(cold, (int, float)) or cold <= 0:
        return None
    return round(float(match.group(1)) / float(cold), 4)


def noise_reasons(meta: dict) -> list[str]:
    """Why a finished run must be rejected. An empty list means clean."""
    reasons: list[str] = []
    ncores = int(meta.get("ncores", 1))
    ratio = meta.get("timed_cpu_over_wall")
    if ratio is None:
        ratio = meta["cpu_over_wall"]
    if ncores == 1 and ratio < MIN_CPU_OVER_WALL:
        reasons.append(f"cpu/wall {ratio:.4f} < {MIN_CPU_OVER_WALL}")
    if meta["sib_busy_pct"] > MAX_SIB_BUSY_PCT:
        reasons.append(f"SMT sibling {meta['sib_busy_pct']:.1f}% busy > {MAX_SIB_BUSY_PCT:.0f}%")
    if meta["runq_delay_ms"] > MAX_RUNQ_MS_PER_CORE * ncores:
        reasons.append(f"run-queue delay {meta['runq_delay_ms']} ms > {MAX_RUNQ_MS_PER_CORE * ncores} ms")
    return reasons


def parity_errors(result: dict, expect_txs: int | None = None) -> list[str]:
    """Why a replay result is not exact. An empty list means exact parity."""
    errors: list[str] = []
    for key in ("transactions", "exact_matches", "status_matches", "gas_matches", "actual_gas_total", "expected_gas_total"):
        if key not in result:
            errors.append(f"result has no `{key}` field")
    if errors:
        return errors
    txs = result["transactions"]
    for key in ("exact_matches", "status_matches", "gas_matches"):
        if result[key] != txs:
            errors.append(f"{key} {result[key]:,} != transactions {txs:,}")
    if result["actual_gas_total"] != result["expected_gas_total"]:
        errors.append(f"gas {result['actual_gas_total']:,} != expected {result['expected_gas_total']:,}")
    canonical = (result.get("start_block"), result.get("end_block")) == CANONICAL_RANGE
    if expect_txs is None:
        if not canonical:
            errors.append(
                f"block range {result.get('start_block')}..{result.get('end_block')} is not the canonical "
                f"{CANONICAL_RANGE[0]}..{CANONICAL_RANGE[1]}; pass --expect-txs for another bundle"
            )
            return errors
        expect_txs = CANONICAL_TXS
    if txs != expect_txs:
        errors.append(f"transactions {txs:,} != expected {expect_txs:,}")
    if canonical and result["actual_gas_total"] != CANONICAL_GAS:
        errors.append(f"gas {result['actual_gas_total']:,} != canonical {CANONICAL_GAS:,}")
    return errors


def config_mismatch(base: dict, cand: dict) -> list[str]:
    """Fields that must agree before two results may be compared."""
    return [f"{k}: base {base.get(k)!r} != candidate {cand.get(k)!r}" for k in CONFIG_KEYS if base.get(k) != cand.get(k)]


def summarize_pairs(pairs: list[dict]) -> dict:
    """Per-metric statistics over clean (base, candidate) pairs. Negative delta = candidate faster."""
    summary: dict = {"clean_pairs": len(pairs), "metrics": {}}
    for metric in AB_METRICS:
        deltas = [100.0 * (p["cand"][metric] - p["base"][metric]) / p["base"][metric] for p in pairs]
        if not deltas:
            continue
        base_min = min(p["base"][metric] for p in pairs)
        cand_min = min(p["cand"][metric] for p in pairs)
        sd = statistics.stdev(deltas) if len(deltas) > 1 else 0.0
        summary["metrics"][metric] = {
            "median_delta_pct": round(statistics.median(deltas), 3),
            "mean_delta_pct": round(statistics.fmean(deltas), 3),
            "pair_sd_pct": round(sd, 3),
            "stderr_pct": round(sd / math.sqrt(len(deltas)), 3),
            "cand_wins": sum(1 for d in deltas if d < 0),
            "base_min_ms": round(base_min, 2),
            "cand_min_ms": round(cand_min, 2),
            "min_delta_ms": round(cand_min - base_min, 2),
            "min_delta_pct": round(100.0 * (cand_min - base_min) / base_min, 3),
            "pair_deltas_pct": [round(d, 3) for d in deltas],
        }
    return summary


# ---- Linux host plumbing ---------------------------------------------------------------------------


def read_topology() -> tuple[dict[int, list[int]], dict[int, int]]:
    """(physical core -> its hardware threads, logical cpu -> L3 domain id)."""
    siblings: dict[int, list[int]] = {}
    l3: dict[int, int] = {}
    base = Path("/sys/devices/system/cpu")
    for d in sorted(base.glob("cpu[0-9]*")):
        cpu = int(d.name[3:])
        try:
            threads = parse_cpulist((d / "topology/thread_siblings_list").read_text())
        except OSError:
            continue
        siblings.setdefault(threads[0], threads)
        try:
            l3[cpu] = parse_cpulist((d / "cache/index3/shared_cpu_list").read_text())[0]
        except OSError:
            l3[cpu] = 0
    return siblings, l3


def snapshot() -> dict[int, tuple[int, int]]:
    return parse_proc_stat(Path("/proc/stat").read_text())


def default_candidates(siblings: dict[int, list[int]]) -> list[int]:
    host = socket.gethostname().split(".")[0]
    for name, spec in HOST_PRESETS.items():
        if host.startswith(name) or host.endswith(name):
            return [c for c in parse_cpulist(spec) if c in siblings]
    return sorted(siblings)


def pin_helper(candidates: list[int], siblings: dict[int, list[int]]) -> None:
    """Keep this process off every measured hardware thread."""
    measured = {t for c in candidates for t in siblings.get(c, [c])}
    spare = sorted(set(range(os.cpu_count() or 1)) - measured)
    if spare:
        try:
            os.sched_setaffinity(0, set(spare[-2:]))
        except OSError:
            pass


def wait_for_idle(candidates, siblings, l3, n, wait_s, log) -> tuple[list[int], float]:
    deadline = time.time() + wait_s
    while True:
        a = snapshot()
        time.sleep(3.0)
        b = snapshot()
        load = {cpu: busy_pct(a, b, cpu) for cpu in b if cpu in a}
        cores, worst = pick_cores(load, siblings, l3, candidates, n)
        if worst < IDLE_PCT or time.time() > deadline:
            if worst >= IDLE_PCT:
                log(f"no idle window in {wait_s}s; proceeding on cores {cores} at {worst:.1f}% busy")
            return cores, worst
        time.sleep(2.0)


def run_pinned(cores: list[int], siblings: dict[int, list[int]], cmd: list[str], out: Path, pre_busy: float) -> dict:
    """Run `cmd --json out` pinned to `cores`, re-pinning every thread each 0.2 s. Returns the meta."""
    want = set(cores)
    # A result left by an earlier run must never certify a command that wrote nothing.
    Path(out).unlink(missing_ok=True)
    sibs = sorted({t for c in cores for t in siblings.get(c, [c])} - want)
    s0 = snapshot()
    t0 = time.time()
    with open(f"{out}.log", "w") as log:
        proc = subprocess.Popen(
            ["taskset", "-c", ",".join(map(str, cores)), *cmd, "--json", str(out)], stdout=log, stderr=subprocess.STDOUT
        )
    # A blocking waiter stamps the exit time; the 0.2 s keeper period must not round the wall time.
    done: dict = {}

    def reap() -> None:
        _, done["status"], done["ru"] = os.wait4(proc.pid, 0)
        done["t1"] = time.time()

    waiter = threading.Thread(target=reap)
    waiter.start()
    delay = repins = threads = 0
    while waiter.is_alive():
        total = 0
        try:
            tids = os.listdir(f"/proc/{proc.pid}/task")
        except OSError:
            tids = []
        threads = max(threads, len(tids))
        for tid in tids:
            try:
                if os.sched_getaffinity(int(tid)) != want:
                    os.sched_setaffinity(int(tid), want)
                    repins += 1
                total += int(Path(f"/proc/{proc.pid}/task/{tid}/schedstat").read_text().split()[1])
            except (OSError, ValueError, IndexError):
                continue
        delay = max(delay, total)
        waiter.join(KEEPER_PERIOD_S)
    status, ru = done["status"], done["ru"]
    proc.returncode = os.waitstatus_to_exitcode(status)
    wall = done["t1"] - t0
    s1 = snapshot()
    cpu = ru.ru_utime + ru.ru_stime
    meta = {
        "rc": proc.returncode,
        "cores": cores,
        "ncores": len(cores),
        "wall_s": round(wall, 3),
        "cpu_s": round(cpu, 3),
        "cpu_over_wall": round(cpu / max(wall, 1e-9), 4),
        "rss_mib": round(ru.ru_maxrss / 1024.0, 1),
        "runq_delay_ms": delay // 1_000_000,
        "repins": repins,
        "max_threads": threads,
        "sib_busy_pct": round(max([busy_pct(s0, s1, t) for t in sibs] or [0.0]), 2),
        "pre_busy_pct": round(pre_busy, 2),
        "loadavg": Path("/proc/loadavg").read_text().split()[0],
        "host": socket.gethostname(),
        "cmd": cmd,
        "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t0)),
    }
    try:
        meta["timed_cpu_over_wall"] = timed_cpu_over_wall(Path(f"{out}.log").read_text(), load_result(out))
    except (OSError, ValueError):
        meta["timed_cpu_over_wall"] = None
    meta["noise"] = noise_reasons(meta)
    meta["clean"] = meta["rc"] == 0 and not meta["noise"]
    Path(f"{out}.meta").write_text(json.dumps(meta) + "\n")
    return meta


def load_result(out: Path) -> dict:
    return json.loads(out.read_text())


def enter_measure_slice(argv: list[str]) -> None:
    """Re-exec inside the cgroup the nyc-01 cron leaves on the quiet cores."""
    if os.environ.get("BENCH_PINNED_IN_SLICE") or "measure.slice" in Path("/proc/self/cgroup").read_text():
        return
    if not shutil.which("systemd-run"):
        return
    env = dict(os.environ, BENCH_PINNED_IN_SLICE="1")
    os.execvpe(
        "systemd-run",
        ["systemd-run", "--user", "--scope", "--slice=measure.slice", "-q", "-E", "BENCH_PINNED_IN_SLICE=1", "--", sys.executable, *argv],
        env,
    )


# ---- subcommands -----------------------------------------------------------------------------------


def say(msg: str) -> None:
    print(f"bench-pinned: {msg}", file=sys.stderr, flush=True)


def setup(args) -> tuple[list[int], dict[int, list[int]], dict[int, int]]:
    siblings, l3 = read_topology()
    candidates = parse_cpulist(args.cores) if args.cores else default_candidates(siblings)
    unknown = [c for c in candidates if c not in siblings]
    if unknown:
        raise SystemExit(f"bench-pinned: --cores names cpus that are not the first thread of a core: {unknown}")
    pin_helper(candidates, siblings)
    return candidates, siblings, l3


def cmd_run(args) -> int:
    candidates, siblings, l3 = setup(args)
    out = Path(args.out)
    for attempt in range(1, args.retries + 2):
        cores, worst = wait_for_idle(candidates, siblings, l3, args.threads, args.wait_idle, say)
        meta = run_pinned(cores, siblings, args.command, out, worst)
        if meta["rc"] != 0 or not out.is_file():
            say(f"benchmark exited {meta['rc']} and wrote {'a' if out.is_file() else 'no'} result; see {out}.log")
            return EXIT_FAILED
        errors = parity_errors(load_result(out), args.expect_txs)
        if errors:
            say("PARITY FAILURE: " + "; ".join(errors))
            return EXIT_PARITY
        if meta["clean"]:
            result = load_result(out)
            say(
                f"clean on core {cores} (attempt {attempt}): cold {result.get('cold_ms')} ms, realistic warm "
                f"{result.get('realistic_warm_ms')} ms, parity {result['exact_matches']:,}/{result['transactions']:,}, "
                f"cpu/wall {meta['timed_cpu_over_wall'] or meta['cpu_over_wall']}, sibling {meta['sib_busy_pct']}%, repins {meta['repins']}"
            )
            print(json.dumps({"result": result, "meta": meta}))
            return EXIT_OK
        say(f"attempt {attempt} rejected as noisy: {'; '.join(meta['noise'])}")
    return EXIT_NOISY


def cmd_ab(args) -> int:
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    # A failed rerun must never leave the previous aggregate available to the gate.
    aggregate = out_dir / "ab.json"
    aggregate.unlink(missing_ok=True)
    candidates, siblings, l3 = setup(args)
    binaries = {"base": args.base, "cand": args.cand}
    pairs: list[dict] = []
    rejected: list[dict] = []
    max_rounds = args.max_rounds or 2 * args.rounds
    for rnd in range(max_rounds):
        if len(pairs) >= args.rounds:
            break
        cores, worst = wait_for_idle(candidates, siblings, l3, 2, args.wait_idle, say)
        order = cores if rnd % 2 == 0 else cores[::-1]
        metas: dict[str, dict] = {}

        def one(label: str, core: int) -> None:
            out = out_dir / f"r{rnd:02d}.{label}.json"
            metas[label] = run_pinned([core], siblings, [binaries[label], *args.command], out, worst)

        workers = [threading.Thread(target=one, args=(label, core)) for label, core in zip(("base", "cand"), order)]
        for w in workers:
            w.start()
        for w in workers:
            w.join()
        if any(m["rc"] != 0 for m in metas.values()) or not all((out_dir / f"r{rnd:02d}.{label}.json").is_file() for label in binaries):
            say(f"round {rnd}: a benchmark process failed; see {out_dir}/r{rnd:02d}.*.log")
            return EXIT_FAILED
        results = {label: load_result(out_dir / f"r{rnd:02d}.{label}.json") for label in binaries}
        for label, result in results.items():
            errors = parity_errors(result, args.expect_txs)
            if errors:
                say(f"PARITY FAILURE ({label}, round {rnd}): " + "; ".join(errors))
                aggregate.write_text(json.dumps({"parity": False, "failed": label, "errors": errors}) + "\n")
                return EXIT_PARITY
        mismatch = config_mismatch(results["base"], results["cand"])
        if mismatch:
            say("NOT APPLES TO APPLES: " + "; ".join(mismatch))
            return EXIT_PARITY
        row = {
            "round": rnd,
            "cores": {"base": order[0], "cand": order[1]},
            "base": {m: results["base"][m] for m in AB_METRICS},
            "cand": {m: results["cand"][m] for m in AB_METRICS},
            "noise": {label: metas[label]["noise"] for label in binaries},
        }
        if all(m["clean"] for m in metas.values()):
            pairs.append(row)
            say(f"round {rnd} clean: cold {row['base']['cold_ms']} -> {row['cand']['cold_ms']} ms on cores {order}")
        else:
            rejected.append(row)
            say(f"round {rnd} rejected: {row['noise']}")
    report = {
        "parity": True,
        "expected_transactions": args.expect_txs or CANONICAL_TXS,
        "base": args.base,
        "cand": args.cand,
        "args": args.command,
        "host": socket.gethostname(),
        "rounds_wanted": args.rounds,
        "rounds_run": len(pairs) + len(rejected),
        "rejected_pairs": len(rejected),
        "pairs": pairs,
        "rejected": rejected,
        **summarize_pairs(pairs),
    }
    aggregate.write_text(json.dumps(report, indent=1) + "\n")
    print(json.dumps({k: v for k, v in report.items() if k not in ("pairs", "rejected")}, indent=1))
    if len(pairs) < args.rounds:
        say(f"only {len(pairs)} of {args.rounds} clean pairs after {max_rounds} rounds; the host is too busy to measure")
        return EXIT_NOISY
    return EXIT_OK


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="mode", required=True)
    for name in ("run", "ab"):
        p = sub.add_parser(name)
        p.add_argument("--cores", help="candidate physical cores, e.g. 0-7 (default: host preset or all cores)")
        p.add_argument("--wait-idle", type=int, default=150, help="seconds to wait for idle cores before each run")
        p.add_argument("--expect-txs", type=int, default=None, help="exact transaction count for a non-canonical bundle")
        p.add_argument("--measure-slice", action="store_true", help="re-exec inside systemd measure.slice (nyc-01)")
        if name == "run":
            p.add_argument("--out", required=True)
            p.add_argument("--threads", type=int, default=1, help="cores to pin (benchmark worker threads)")
            p.add_argument("--retries", type=int, default=3)
        else:
            p.add_argument("--base", required=True)
            p.add_argument("--cand", required=True)
            p.add_argument("--out-dir", required=True)
            p.add_argument("--rounds", type=int, default=6, help="clean pairs required")
            p.add_argument("--max-rounds", type=int, default=0, help="rounds to attempt (default 2 x rounds)")
        p.add_argument("command", nargs=argparse.REMAINDER, help="-- <binary and args> (run) or -- <shared args> (ab)")
    args = ap.parse_args(argv)
    args.command = [c for i, c in enumerate(args.command) if not (i == 0 and c == "--")]
    if args.mode == "run" and not args.command:
        ap.error("run needs -- <binary> [args]")
    if platform.system() != "Linux":
        say("pinning needs Linux /proc and sched_setaffinity; route through `scripts/factory-host-guard.sh offload`")
        return EXIT_UNSUPPORTED
    if args.measure_slice:
        enter_measure_slice([os.path.abspath(__file__), *(argv if argv is not None else sys.argv[1:])])
    return cmd_run(args) if args.mode == "run" else cmd_ab(args)


if __name__ == "__main__":
    raise SystemExit(main())
