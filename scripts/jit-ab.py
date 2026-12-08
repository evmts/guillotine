#!/usr/bin/env python3
"""Receipt-checked A/B runner for the JIT benchmarks (macOS and Linux).

Replaces the ad-hoc `ab.py` / `blocks_ab.py` of the first Tier 2 session. An audit of those found:
they kept the gas and output of the final run only, compared the first 32 output bytes, ignored the
exit status of every benchmark process, and read a result file an earlier run could have left behind.

This runner refuses to report a number it cannot tie to a source revision and a clean run:

  PROVENANCE  each binary carries `<binary>.build.json` (written by `stamp`): source revision, source
              tree digest, optimize mode, target and the binary's SHA-256. `stamp` writes it only for
              a clean jj checkout of the revision, or for a synced copy whose tree digest equals the
              digest computed where the revision is checked out. A missing receipt, or a binary whose
              SHA-256 differs from its receipt, stops the run before it starts.
  FRESH       `--out-dir` must not exist or must be empty. Every run writes to a path this
              invocation created, so no result of an earlier run can be read back.
  EXIT        a run counts only when its process exits 0 inside the timeout and prints (or writes)
              one valid result. A failed run is recorded with its reason and fails the report.
  EQUALITY    in EVERY round, base and candidate must agree on gas and on the full output (every
              byte; the receipt keeps its SHA-256). Each label must also repeat its own gas and
              output across rounds. `blocks` compares gas totals, parity counts and `state_digest`.
              `compile` compares the SHA-256 of the emitted machine code when `--same-code` is set.

Usage:
  scripts/jit-ab.py tree-digest [--root DIR]
  scripts/jit-ab.py stamp --bin BIN --rev COMMIT --optimize MODE [--root DIR] [--expect-tree-digest D]
                          [--build-cmd TEXT] [--target TRIPLE]
  scripts/jit-ab.py suite --out-dir DIR --base NAME=BIN --cand NAME=BIN [--rounds 4] [--only a,b]
                          [--target-ms 400] [--allow-interpreted]
  scripts/jit-ab.py blocks --out-dir DIR --base NAME=BIN --cand NAME=BIN --bundle B --expect-txs N
                          [--rounds 6] [--pinned --pin-cores 0-5] [--require-digest] [-- extra benchmark args]
  Every mode takes --measure-slice (nyc-01: run inside the systemd slice on the quiet cores).
  scripts/jit-ab.py compile --out-dir DIR --base NAME=BIN --cand NAME=BIN [--code-hex F] [--workload a,b]
                          [--isa a64|x64] [--compiles 2000] [--arena] [--same-code] [--rounds 3]
                          [--require-instructions]

Pass one binary under two names for an A/A control. Exit codes: 0 valid report, 1 a run failed,
2 gas, output or digest mismatch, 3 provenance failure, 4 usage error or stale output directory.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import platform
import re
import resource
import shutil
import socket
import statistics
import subprocess
import sys
import time
from pathlib import Path

SCHEMA = 1
EXIT_OK, EXIT_FAILED, EXIT_MISMATCH, EXIT_PROVENANCE, EXIT_USAGE = 0, 1, 2, 3, 4
ROOT = Path(__file__).resolve().parent.parent
# The names `scripts/factory-host-guard.sh offload` leaves out of its rsync, plus interpreter caches.
TREE_EXCLUDES = frozenset(
    (".jj", ".git", ".zig-cache", "zig-out", "zig-cache", "target", "node_modules", ".cache", ".fuzz-crashes")
) | frozenset(("__pycache__", ".DS_Store"))
# Native archives and objects are build output wherever they sit: `zig build` rewrites the vendored
# `libblst.a` inside the source tree for the host it runs on. No such file is tracked.
TREE_EXCLUDE_SUFFIXES = (".a", ".o", ".so", ".dylib", ".rlib")
REV_RE = re.compile(r"^[0-9a-f]{40}$")
BLOCK_COUNTS = ("transactions", "exact_matches", "status_matches", "gas_matches")
BLOCK_CONFIG = ("threads", "jit", "start_block", "end_block", "blocks")
BLOCK_METRICS = ("cold_ms", "realistic_warm_ms", "warm_median_ms", "warm_min_ms")


class Refusal(Exception):
    """A condition that stops the run. `code` is the process exit code."""

    def __init__(self, code: int, message: str):
        super().__init__(message)
        self.code = code


def say(message: str) -> None:
    print(f"jit-ab: {message}", file=sys.stderr, flush=True)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


# ---- provenance ----------------------------------------------------------------------------------


def tree_digest(root: Path) -> str:
    """SHA-256 over the sorted (path, content hash) of every file under `root`, minus build output."""
    lines = []
    for directory, names, files in os.walk(root):
        kept = []
        for name in sorted(names):
            path = Path(directory) / name
            if name in TREE_EXCLUDES:
                continue
            if path.is_symlink():
                lines.append(f"{path.relative_to(root).as_posix()}\0L:{os.readlink(path)}\n")
            else:
                kept.append(name)
        names[:] = kept
        for name in files:
            path = Path(directory) / name
            if name in TREE_EXCLUDES or name.endswith(TREE_EXCLUDE_SUFFIXES):
                continue
            rel = path.relative_to(root).as_posix()
            lines.append(f"{rel}\0L:{os.readlink(path)}\n" if path.is_symlink() else f"{rel}\0{sha256_file(path)}\n")
    lines.sort()
    return "sha256:" + hashlib.sha256("".join(lines).encode()).hexdigest()


def cpu_model() -> str:
    if platform.system() == "Darwin":
        out = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True)
        return out.stdout.strip() or platform.processor()
    try:
        for line in Path("/proc/cpuinfo").read_text().splitlines():
            if line.startswith("model name"):
                return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return platform.processor()


def host_facts() -> dict:
    return {
        "host": socket.gethostname(),
        "system": platform.system(),
        "release": platform.release(),
        "machine": platform.machine(),
        "cpu": cpu_model(),
        "ncpu": os.cpu_count(),
        "loadavg": [round(x, 2) for x in os.getloadavg()],
    }


def checkout_revision(root: Path) -> str | None:
    """The commit a jj workspace at `root` has checked out, or None when its working copy has changes."""
    if not (root / ".jj").exists() or not shutil.which("jj"):
        return None
    jj = lambda *argv: subprocess.run(["jj", "--no-pager", *argv], cwd=root, capture_output=True, text=True)
    parent, changes = jj("log", "--no-graph", "-r", "@-", "-T", "commit_id"), jj("diff", "--summary", "-r", "@")
    if parent.returncode != 0 or changes.returncode != 0 or changes.stdout.strip():
        return None
    return parent.stdout.strip()


def receipt_path(binary: Path) -> Path:
    return binary.with_name(binary.name + ".build.json")


def cmd_stamp(args) -> int:
    binary = Path(args.bin).resolve()
    if not binary.is_file():
        raise Refusal(EXIT_USAGE, f"no binary at {binary}")
    if not REV_RE.match(args.rev):
        raise Refusal(EXIT_USAGE, "--rev must be a full 40-hex commit id (`jj log -r @ -T commit_id`)")
    root = Path(args.root).resolve()
    digest = tree_digest(root)
    if args.expect_tree_digest:
        # A synced copy with no history: the caller computed the digest where the revision is checked out.
        if digest != args.expect_tree_digest:
            raise Refusal(EXIT_PROVENANCE, f"source tree is {digest}, expected {args.expect_tree_digest}: this is not revision {args.rev}")
        proof = "tree-digest"
    elif checkout_revision(root) == args.rev:
        proof = "jj-checkout"
    else:
        raise Refusal(EXIT_PROVENANCE, f"{root} is not a clean jj checkout of {args.rev}; pass --expect-tree-digest for a synced copy")
    zig = subprocess.run(["zig", "version"], capture_output=True, text=True) if shutil.which("zig") else None
    receipt = {
        "schema": SCHEMA,
        "binary": str(binary),
        "binary_sha256": sha256_file(binary),
        "binary_bytes": binary.stat().st_size,
        "source_rev": args.rev,
        "tree_digest": digest,
        "revision_proof": proof,
        "optimize": args.optimize,
        "target": args.target or f"{platform.machine()}-{platform.system().lower()}",
        "zig_version": zig.stdout.strip() if zig else None,
        "build_cmd": args.build_cmd,
        "stamped_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        **{k: v for k, v in host_facts().items() if k in ("host", "cpu")},
    }
    receipt_path(binary).write_text(json.dumps(receipt, indent=1) + "\n")
    print(json.dumps(receipt, indent=1))
    return EXIT_OK


def load_binary(spec: str) -> dict:
    """`NAME=PATH` -> {"name", "path", "receipt"}, refusing a binary with no matching build receipt."""
    name, sep, path = spec.partition("=")
    if not sep or not name or not path:
        raise Refusal(EXIT_USAGE, f"expected NAME=BINARY, got {spec!r}")
    binary = Path(path).resolve()
    if not binary.is_file():
        raise Refusal(EXIT_USAGE, f"{name}: no binary at {binary}")
    stamp = receipt_path(binary)
    if not stamp.is_file():
        raise Refusal(EXIT_PROVENANCE, f"{name}: {binary} has no build receipt; run `jit-ab.py stamp` when you build it")
    try:
        receipt = json.loads(stamp.read_text())
    except ValueError as err:
        raise Refusal(EXIT_PROVENANCE, f"{name}: unreadable build receipt {stamp}: {err}") from err
    actual = sha256_file(binary)
    if receipt.get("binary_sha256") != actual or not REV_RE.match(str(receipt.get("source_rev", ""))):
        raise Refusal(EXIT_PROVENANCE, f"{name}: {binary} is not the binary its receipt describes (stale receipt or rebuilt binary)")
    return {"name": name, "path": str(binary), "receipt": receipt}


def enter_measure_slice(argv: list[str]) -> None:
    """Re-exec inside the systemd slice that the nyc-01 cron leaves on its quiet cores."""
    if platform.system() != "Linux" or os.environ.get("JIT_AB_IN_SLICE") or not shutil.which("systemd-run"):
        return
    env = dict(os.environ, JIT_AB_IN_SLICE="1", BENCH_PINNED_IN_SLICE="1")
    scope = ["systemd-run", "--user", "--scope", "--slice=measure.slice", "-q", "-E", "JIT_AB_IN_SLICE=1", "-E", "BENCH_PINNED_IN_SLICE=1"]
    os.execvpe("systemd-run", [*scope, "--", sys.executable, os.path.abspath(__file__), *argv], env)


def fresh_out_dir(path: str) -> Path:
    out = Path(path).resolve()
    if out.exists() and (not out.is_dir() or any(out.iterdir())):
        raise Refusal(EXIT_USAGE, f"--out-dir {out} already holds files; results of an earlier run are never reused")
    (out / "raw").mkdir(parents=True, exist_ok=True)
    return out


# ---- one process ---------------------------------------------------------------------------------


def execute(cmd: list[str], timeout: float, cwd: Path, count_instructions: bool = False) -> dict:
    """Run one benchmark process. Never raises for a failing child: the record carries the reason."""
    counter: Path | None = None
    full = list(cmd)
    if count_instructions and platform.system() == "Darwin":
        full = ["/usr/bin/time", "-l", *cmd]
    elif count_instructions:
        counter = Path(cwd) / f".perf-{os.getpid()}-{time.monotonic_ns()}.txt"
        full = ["perf", "stat", "-x", ",", "-e", "instructions:u", "-o", str(counter), "--", *cmd]
    record = {"cmd": cmd, "started_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "rc": None, "error": None}
    begin = time.monotonic()
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    stdout = stderr = b""
    try:
        proc = subprocess.run(full, cwd=cwd, capture_output=True, timeout=timeout)
        stdout, stderr, record["rc"] = proc.stdout, proc.stderr, proc.returncode
        if proc.returncode != 0:
            record["error"] = f"exit status {proc.returncode}"
    except subprocess.TimeoutExpired as err:
        stdout, stderr = err.stdout or b"", err.stderr or b""
        record["error"] = f"timed out after {timeout:.0f} s"
    except OSError as err:
        record["error"] = f"could not start: {err}"
    record["wall_s"] = round(time.monotonic() - begin, 3)
    spent = resource.getrusage(resource.RUSAGE_CHILDREN)
    # CPU time of the child. Far below the wall time means the host took the core away mid-run.
    record["cpu_s"] = round(spent.ru_utime - usage.ru_utime + spent.ru_stime - usage.ru_stime, 3)
    record["stdout_sha256"] = hashlib.sha256(stdout).hexdigest()
    record["stderr_tail"] = stderr.decode(errors="replace")[-400:]
    if count_instructions and record["error"] is None:
        record["instructions"] = read_instructions(stderr.decode(errors="replace"), counter)
        if record["instructions"] is None:
            record["error"] = "instruction counter printed no count"
    if counter is not None:
        counter.unlink(missing_ok=True)
    record["stdout"] = stdout
    return record


def instruction_counter() -> tuple[str | None, str]:
    """The retired-instruction counter this host offers, and why when it offers none."""
    if platform.system() == "Darwin":
        return ("time -l", "") if os.access("/usr/bin/time", os.X_OK) else (None, "/usr/bin/time is missing")
    if not shutil.which("perf"):
        return None, "no perf binary on PATH"
    try:
        level = int(Path("/proc/sys/kernel/perf_event_paranoid").read_text())
    except (OSError, ValueError):
        return None, "cannot read kernel.perf_event_paranoid"
    return ("perf stat", "") if level <= 2 else (None, f"kernel.perf_event_paranoid is {level}")


def read_instructions(time_stderr: str, perf_file: Path | None) -> int | None:
    if perf_file is None:
        match = re.search(r"(\d+)\s+instructions retired", time_stderr)
        return int(match.group(1)) if match else None
    try:
        for line in perf_file.read_text().splitlines():
            fields = line.split(",")
            if len(fields) > 2 and fields[2].startswith("instructions") and fields[0].isdigit():
                return int(fields[0])
    except OSError:
        pass
    return None


def one_json(stdout: bytes) -> dict:
    lines = [line for line in stdout.decode(errors="replace").splitlines() if line.strip()]
    if len(lines) != 1:
        raise ValueError(f"expected one JSON line on stdout, found {len(lines)}")
    value = json.loads(lines[0])
    if not isinstance(value, dict):
        raise ValueError("stdout is not a JSON object")
    return value


def finish(record: dict, raw_path: Path, parse) -> dict:
    """Save the raw stdout beside the report and fold the parsed result into the run record."""
    stdout = record.pop("stdout")
    raw_path.write_bytes(stdout)
    record["raw"] = raw_path.name
    if record["error"] is None:
        try:
            record["result"] = parse(stdout)
        except (ValueError, KeyError, TypeError) as err:
            record["error"] = f"invalid result: {err}"
    record["ok"] = record["error"] is None
    return record


# ---- suite ---------------------------------------------------------------------------------------


def parse_suite(stdout: bytes, want: dict, require_native: bool) -> dict:
    data = one_json(stdout)
    if data.get("status") != "ok" or data.get("success") is not True:
        raise ValueError(f"status {data.get('status')!r}: {data.get('reason', 'no reason given')}")
    for key, value in want.items():
        if data.get(key) != value:
            raise ValueError(f"{key} is {data.get(key)!r}, asked for {value!r}")
    output_hex = data["output_hex"]
    if not isinstance(output_hex, str) or not output_hex.startswith("0x"):
        raise ValueError("output_hex is not a 0x string")
    output = bytes.fromhex(output_hex[2:])
    native = bool(data.get("jit_compiled")) and data.get("jit_interpreted_frames", 0) == 0
    if require_native and not native:
        raise ValueError("not fully native (jit_compiled false or interpreted frames present)")
    if not isinstance(data["gas_used"], int) or data["sample_count"] < 1:
        raise ValueError("gas_used or sample_count missing")
    return {
        "gas_used": data["gas_used"],
        "output_bytes": len(output),
        "output_sha256": hashlib.sha256(output).hexdigest(),
        "fully_native": native,
        "run_ns": float(data["median_ns"]),
        "run_min_ns": float(data["min_ns"]),
        "compile_ns": data.get("compile_ns"),
        "compile_cold_ns": data.get("compile_cold_ns"),
        "sample_count": data["sample_count"],
    }


def answer_of(result: dict, keys: tuple[str, ...]) -> tuple:
    return tuple(result.get(key) for key in keys)


def compare_runs(runs: dict[str, dict], keys: tuple[str, ...]) -> list[str]:
    """Reasons the two runs of one pair disagree. A failed run is a reason too: it proves nothing."""
    names = list(runs)
    failed = [f"{name} run failed: {runs[name]['error']}" for name in names if not runs[name]["ok"]]
    if failed:
        return failed
    first, second = (runs[name]["result"] for name in names)
    return [f"{key}: {names[0]} {first.get(key)!r} != {names[1]} {second.get(key)!r}" for key in keys if first.get(key) != second.get(key)]


def drift(rows: list[dict], names: list[str], keys: tuple[str, ...]) -> list[str]:
    """A label must repeat its own answer in every round of one unit of work."""
    out = []
    for name in names:
        seen = {answer_of(row["runs"][name]["result"], keys) for row in rows if row["runs"][name]["ok"]}
        if len(seen) > 1:
            out.append(f"{name} gave {len(seen)} different answers across rounds")
    return out


def geomean(values: list[float]) -> float | None:
    values = [v for v in values if v and v > 0 and not math.isnan(v)]
    return round(math.exp(sum(math.log(v) for v in values) / len(values)), 5) if values else None


def ratio_stats(rows: list[dict], names: list[str], metric: str) -> dict | None:
    base, cand = names
    ratios = []
    for row in rows:
        a, b = row["runs"][base]["result"].get(metric), row["runs"][cand]["result"].get(metric)
        if a and b:
            ratios.append(b / a)
    if not ratios:
        return None
    med = lambda name: statistics.median(row["runs"][name]["result"][metric] for row in rows if row["runs"][name]["result"].get(metric))
    return {
        base: med(base),
        cand: med(cand),
        "ratio_median": round(statistics.median(ratios), 5),
        "ratio_min": round(min(ratios), 5),
        "ratio_max": round(max(ratios), 5),
        "pairs": len(ratios),
    }


def summarize(units: dict[str, list[dict]], names: list[str], metrics: tuple[str, ...], keys: tuple[str, ...]) -> tuple[dict, list[str], list[str]]:
    """Per-unit paired ratios (cand / base), plus the failed and mismatched pairs."""
    table, failures, mismatches = {}, [], []
    for unit, rows in units.items():
        for row in rows:
            target = failures if any(not run["ok"] for run in row["runs"].values()) else mismatches
            target.extend(f"{unit} round {row['round']}: {why}" for why in row["differs"])
        mismatches.extend(f"{unit}: {why}" for why in drift(rows, names, keys))
        clean = [row for row in rows if not row["differs"]]
        if len(clean) == len(rows) and rows:
            table[unit] = {metric: ratio_stats(clean, names, metric) for metric in metrics}
    return table, failures, mismatches


def write_report(out: Path, kind: str, args, binaries: list[dict], units: dict, names, metrics, keys, config: dict) -> int:
    table, failures, mismatches = summarize(units, names, metrics, keys)
    report = {
        "schema": SCHEMA,
        "kind": kind,
        "valid": not failures and not mismatches,
        "failures": failures,
        "mismatches": mismatches,
        "binaries": binaries,
        "config": config,
        "host": host_facts(),
        "finished_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "ratio_is": f"{names[1]} / {names[0]}",
        "geomean": {m: geomean([row[m]["ratio_median"] for row in table.values() if row.get(m)]) for m in metrics},
        "units_compared": len(table),
        "units_total": len(units),
        "summary": table,
        "pairs": units,
    }
    (out / "ab.json").write_text(json.dumps(report, indent=1) + "\n")
    print_table(report, names, metrics)
    for line in failures:
        say(f"FAILED RUN: {line}")
    for line in mismatches:
        say(f"MISMATCH: {line}")
    if mismatches:
        return EXIT_MISMATCH
    return EXIT_FAILED if failures else EXIT_OK


def print_table(report: dict, names: list[str], metrics: tuple[str, ...]) -> None:
    for binary in report["binaries"]:
        r = binary["receipt"]
        print(f"{binary['name']:>10s}  rev {r['source_rev'][:12]}  {r['optimize']}  {r['target']}  sha256 {r['binary_sha256'][:12]}")
    print(f"{'unit':28s}" + "".join(f"{m + ' ' + names[0]:>22s}{names[1]:>14s}{'ratio':>8s}" for m in metrics))
    for unit, row in report["summary"].items():
        cells = ""
        for metric in metrics:
            s = row.get(metric)
            cells += f"{s[names[0]]:22.1f}{s[names[1]]:14.1f}{s['ratio_median']:8.3f}" if s else f"{'-':>22s}{'-':>14s}{'-':>8s}"
        print(f"{unit:28s}{cells}")
    verdict = "VALID" if report["valid"] else "INVALID"
    print(f"{verdict}: {report['units_compared']} of {report['units_total']} units compared; geomean {report['ratio_is']}: {report['geomean']}")


def ordered(names: list[str], rnd: int) -> list[str]:
    return names if rnd % 2 == 0 else names[::-1]


def cmd_suite(args) -> int:
    binaries = [load_binary(args.base), load_binary(args.cand)]
    names = [b["name"] for b in binaries]
    paths = {b["name"]: b["path"] for b in binaries}
    if names[0] == names[1]:
        raise Refusal(EXIT_USAGE, "base and cand need different names")
    workloads_dir = Path(args.workloads_dir).resolve()
    workloads = sorted(p.stem for p in workloads_dir.glob("*.json") if p.name != "manifest.json" and not p.name.startswith("precompile_"))
    if args.only:
        missing = sorted(set(args.only.split(",")) - set(workloads))
        if missing:
            raise Refusal(EXIT_USAGE, f"unknown workloads: {missing}")
        workloads = [w for w in workloads if w in args.only.split(",")]
    out = fresh_out_dir(args.out_dir)
    keys = ("gas_used", "output_bytes", "output_sha256")
    units: dict[str, list[dict]] = {w: [] for w in workloads}
    for rnd in range(args.rounds):
        for workload in workloads:
            runs = {}
            for name in ordered(names, rnd):
                spec = str(workloads_dir / f"{workload}.json")
                cmd = [paths[name], "--workload", spec, "--engine", args.engine, "--mode", args.mode, "--target-ms", str(args.target_ms)]
                want = {"engine": args.engine, "workload": workload, "mode": args.mode}
                record = execute(cmd, args.timeout, workloads_dir.parent.parent.parent)
                runs[name] = finish(record, out / "raw" / f"r{rnd:02d}.{workload}.{name}.json", lambda s: parse_suite(s, want, not args.allow_interpreted))
            runs = {name: runs[name] for name in names}
            units[workload].append({"round": rnd, "runs": runs, "differs": compare_runs(runs, keys)})
        say(f"round {rnd + 1}/{args.rounds} done")
    config = {k: getattr(args, k) for k in ("rounds", "engine", "mode", "target_ms", "only", "allow_interpreted", "timeout")}
    return write_report(out, "suite", args, binaries, units, names, ("run_ns", "compile_ns"), keys, config)


# ---- blocks --------------------------------------------------------------------------------------


def parse_blocks(path: Path, expect_txs: int, require_digest: bool) -> dict:
    data = json.loads(path.read_text())
    counts = {key: data[key] for key in BLOCK_COUNTS}
    if set(counts.values()) != {expect_txs}:
        raise ValueError(f"parity {counts}, expected {expect_txs} for every count")
    if data["actual_gas_total"] != data["expected_gas_total"]:
        raise ValueError(f"gas {data['actual_gas_total']} != mainnet {data['expected_gas_total']}")
    if require_digest and not data.get("state_digest"):
        raise ValueError("no state_digest in the result (build predates the digest field)")
    keep = (*BLOCK_COUNTS, *BLOCK_CONFIG, *BLOCK_METRICS, "actual_gas_total", "state_digest")
    return {key: data.get(key) for key in keep}


def parse_core_list(spec: str) -> list[int]:
    """`0-5` or `0,2,4-5` -> [0, 1, ...]."""
    cores: list[int] = []
    for part in spec.split(","):
        low, _, high = part.partition("-")
        if not low.isdigit() or (high and not high.isdigit()):
            raise Refusal(EXIT_USAGE, f"--pin-cores: cannot read {spec!r}")
        cores.extend(range(int(low), int(high or low) + 1))
    if not cores:
        raise Refusal(EXIT_USAGE, "--pin-cores names no core")
    return cores


def core_conflict(runs: dict[str, dict]) -> str | None:
    """Why the pinned runs of one pair cannot be compared: they ran on different cores.

    Measured on nyc-01 (2026-12-07): one binary replayed 100 blocks in 1,330 ms on cores 6 and 7 and in
    1,205 ms on cores 3 and 5. Cores 6-7 share their L3 with lane cores 8-11.
    """
    cores = {name: run["pinned"].get("cores") for name, run in runs.items() if run["ok"] and "pinned" in run}
    if len(cores) == 2:
        (first, a), (second, b) = cores.items()
        if a != b:
            return f"pair ran on different cores: {first} {a}, {second} {b}"
    return None


def cmd_blocks(args) -> int:
    binaries = [load_binary(args.base), load_binary(args.cand)]
    names = [b["name"] for b in binaries]
    paths = {b["name"]: b["path"] for b in binaries}
    bundle = Path(args.bundle).resolve()
    if not bundle.is_file():
        raise Refusal(EXIT_USAGE, f"no bundle at {bundle}")
    if args.pinned and platform.system() != "Linux":
        raise Refusal(EXIT_USAGE, "--pinned needs Linux (scripts/bench-pinned.py)")
    if bool(args.pinned) != bool(args.pin_cores):
        raise Refusal(EXIT_USAGE, "--pinned and --pin-cores go together: both runs of a pair must share one core")
    pin_cores = parse_core_list(args.pin_cores) if args.pin_cores else []
    out = fresh_out_dir(args.out_dir)
    keys = (*BLOCK_COUNTS, *BLOCK_CONFIG, "actual_gas_total", "state_digest")
    rows = []
    for rnd in range(args.rounds):
        runs = {}
        for name in ordered(names, rnd):
            result = out / "raw" / f"r{rnd:02d}.{name}.result.json"
            bench = [paths[name], "--bundle", str(bundle), *args.extra]
            if args.pinned:
                cmd = [sys.executable, str(ROOT / "scripts" / "bench-pinned.py"), "run"]
                cmd += ["--cores", str(pin_cores[rnd % len(pin_cores)])]
                cmd += ["--out", str(result), "--expect-txs", str(args.expect_txs), "--", *bench]
            else:
                cmd = [*bench, "--json", str(result)]
            record = execute(cmd, args.timeout, ROOT)
            if record["error"] is None and not result.is_file():
                record["error"] = "process exited 0 but wrote no result file"
            runs[name] = finish(record, out / "raw" / f"r{rnd:02d}.{name}.stdout", lambda _s: parse_blocks(result, args.expect_txs, args.require_digest))
            meta = Path(f"{result}.meta")
            if runs[name]["ok"] and meta.is_file():
                runs[name]["pinned"] = json.loads(meta.read_text())
        runs = {name: runs[name] for name in names}
        conflict = core_conflict(runs)
        if conflict:
            for run in runs.values():
                run["ok"], run["error"] = False, conflict
        rows.append({"round": rnd, "runs": runs, "differs": compare_runs(runs, keys)})
        say(f"round {rnd + 1}/{args.rounds} done")
    config = {"bundle": str(bundle), "bundle_sha256": sha256_file(bundle), "extra": args.extra, "pinned": args.pinned}
    config["pin_cores"] = pin_cores
    config.update({k: getattr(args, k) for k in ("rounds", "expect_txs", "require_digest", "timeout")})
    return write_report(out, "blocks", args, binaries, {bundle.name: rows}, names, BLOCK_METRICS, keys, config)


# ---- compile -------------------------------------------------------------------------------------


def parse_compile(stdout: bytes, want: dict) -> dict:
    data = one_json(stdout)
    for key, value in want.items():
        if data.get(key) != value:
            raise ValueError(f"{key} is {data.get(key)!r}, asked for {value!r}")
    if data["compiles"] < 1 or not re.fullmatch(r"[0-9a-f]{64}", data["native_sha256"]):
        raise ValueError("compiles or native_sha256 missing")
    return {key: data[key] for key in ("isa", "arena", "code_bytes", "native_bytes", "native_sha256", "compiles", "median_ns", "min_ns")}


def workload_contract(workloads_dir: Path, name: str, out: Path) -> Path:
    """Write the code of the contract a `bench/compare` workload calls to `out/<name>.hex`."""
    try:
        workload = json.loads((workloads_dir / f"{name}.json").read_text())
        target = workload["tx"]["to"].lower()
        code = next(a["code"] for a in workload["accounts"] if a["address"].lower() == target)
    except (OSError, ValueError, KeyError, AttributeError, StopIteration) as err:
        raise Refusal(EXIT_USAGE, f"workload {name!r} names no target contract: {err!r}") from err
    if len(code) <= 2:
        raise Refusal(EXIT_USAGE, f"workload {name!r} calls an account with no code")
    path = out / f"{name}.hex"
    path.write_text(code + "\n")
    return path


def cmd_compile(args) -> int:
    binaries = [load_binary(args.base), load_binary(args.cand)]
    names = [b["name"] for b in binaries]
    paths = {b["name"]: b["path"] for b in binaries}
    contracts = [Path(p).resolve() for p in args.code_hex or []]
    for contract in contracts:
        if not contract.is_file():
            raise Refusal(EXIT_USAGE, f"no contract at {contract}")
    wanted = [name for group in args.workload or [] for name in group.split(",") if name]
    if not contracts and not wanted:
        raise Refusal(EXIT_USAGE, "compile needs --code-hex FILE or --workload NAME")
    counter, why_not = instruction_counter()
    if counter is None and args.require_instructions:
        raise Refusal(EXIT_USAGE, f"this host cannot count retired instructions: {why_not}")
    out = fresh_out_dir(args.out_dir)
    (out / "contracts").mkdir()
    contracts += [workload_contract(Path(args.workloads_dir).resolve(), name, out / "contracts") for name in wanted]
    if len({c.stem for c in contracts}) != len(contracts):
        raise Refusal(EXIT_USAGE, "two contracts share a name")
    keys = ("code_bytes", "native_bytes", "native_sha256") if args.same_code else ("code_bytes",)
    units: dict[str, list[dict]] = {c.stem: [] for c in contracts}
    for rnd in range(args.rounds):
        for contract in contracts:
            runs = {}
            for name in ordered(names, rnd):
                cmd = [paths[name], "--code-hex", str(contract), "--isa", args.isa, "--compiles", str(args.compiles), "--json"]
                cmd += ["--arena"] if args.arena else []
                want = {"isa": args.isa, "arena": args.arena, "compiles": args.compiles}
                record = execute(cmd, args.timeout, out, count_instructions=counter is not None)
                runs[name] = finish(record, out / "raw" / f"r{rnd:02d}.{contract.stem}.{name}.json", lambda s: parse_compile(s, want))
                if runs[name]["ok"] and counter is not None:
                    result = runs[name]["result"]
                    result["instructions_per_compile"] = round(runs[name]["instructions"] / result["compiles"], 1)
            runs = {name: runs[name] for name in names}
            units[contract.stem].append({"round": rnd, "runs": runs, "differs": compare_runs(runs, keys)})
        say(f"round {rnd + 1}/{args.rounds} done")
    config = {"contracts": {c.stem: sha256_file(c) for c in contracts}}
    config.update({"instruction_counter": counter, "no_instruction_counter_because": why_not or None})
    config.update({k: getattr(args, k) for k in ("rounds", "isa", "compiles", "arena", "same_code", "timeout")})
    # Latency (median_ns, min_ns) and work (retired instructions) are separate columns: the first moves
    # with host load and frequency, the second does not.
    metrics = (*(("instructions_per_compile",) if counter else ()), "median_ns", "min_ns")
    return write_report(out, "compile", args, binaries, units, names, metrics, keys, config)


# ---- entry ---------------------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="command", required=True)
    p = sub.add_parser("tree-digest")
    p.add_argument("--root", default=str(ROOT))
    p = sub.add_parser("stamp")
    p.add_argument("--bin", required=True)
    p.add_argument("--rev", required=True)
    p.add_argument("--optimize", required=True)
    p.add_argument("--root", default=str(ROOT))
    p.add_argument("--expect-tree-digest")
    p.add_argument("--target", help="target triple of a cross-compiled binary (default: this host)")
    p.add_argument("--build-cmd")
    for name in ("suite", "blocks", "compile"):
        p = sub.add_parser(name)
        p.add_argument("--out-dir", required=True)
        p.add_argument("--base", required=True, help="NAME=BINARY")
        p.add_argument("--cand", required=True, help="NAME=BINARY")
        p.add_argument("--timeout", type=float, default=900.0, help="seconds per benchmark process")
        p.add_argument("--measure-slice", action="store_true", help="Linux: re-exec inside systemd measure.slice (nyc-01 quiet cores)")
        if name == "suite":
            p.add_argument("--rounds", type=int, default=4)
            p.add_argument("--only")
            p.add_argument("--engine", default="guillotine-jit")
            p.add_argument("--mode", default="jit")
            p.add_argument("--target-ms", type=int, default=400)
            p.add_argument("--allow-interpreted", action="store_true", help="accept runs that are not fully native")
            p.add_argument("--workloads-dir", default=str(ROOT / "bench" / "compare" / "workloads"))
        elif name == "blocks":
            p.add_argument("--rounds", type=int, default=6)
            p.add_argument("--bundle", required=True)
            p.add_argument("--expect-txs", type=int, required=True)
            p.add_argument("--pinned", action="store_true", help="run each process through scripts/bench-pinned.py (Linux)")
            p.add_argument("--pin-cores", help="with --pinned: cores of one quiet L3 domain, e.g. 0-5; round N pins both runs to core N mod count")
            p.add_argument("--require-digest", action="store_true", help="fail a run whose result has no state_digest")
            p.add_argument("extra", nargs=argparse.REMAINDER, help="-- extra benchmark arguments, e.g. -- --jit")
        else:
            p.add_argument("--rounds", type=int, default=3)
            p.add_argument("--code-hex", action="append", help="file of contract bytecode as hex")
            p.add_argument("--workload", action="append", help="bench/compare workload whose target contract to compile; a,b or repeated")
            p.add_argument("--workloads-dir", default=str(ROOT / "bench" / "compare" / "workloads"))
            p.add_argument("--isa", choices=("a64", "x64"), default="a64" if platform.machine() in ("arm64", "aarch64") else "x64")
            p.add_argument("--compiles", type=int, default=2000)
            p.add_argument("--arena", action="store_true")
            p.add_argument("--same-code", action="store_true", help="require byte-identical machine code from both binaries")
            p.add_argument("--require-instructions", action="store_true", help="refuse a host that cannot count retired instructions")
    return ap


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if getattr(args, "extra", None) is not None:
        args.extra = [a for i, a in enumerate(args.extra) if not (i == 0 and a == "--")]
    try:
        if args.command == "tree-digest":
            print(tree_digest(Path(args.root).resolve()))
            return EXIT_OK
        if getattr(args, "rounds", 1) < 1:
            raise Refusal(EXIT_USAGE, "--rounds must be at least 1")
        if getattr(args, "measure_slice", False):
            enter_measure_slice(list(sys.argv[1:] if argv is None else argv))
        return {"stamp": cmd_stamp, "suite": cmd_suite, "blocks": cmd_blocks, "compile": cmd_compile}[args.command](args)
    except Refusal as refusal:
        say(f"REFUSED: {refusal}")
        return refusal.code


if __name__ == "__main__":
    raise SystemExit(main())
