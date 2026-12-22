#!/usr/bin/env python3
"""Portable performance engineering toolkit for profiling, cache analysis,
trace-bench pairing, and codegen inspection.

Subcommands:
  hotpath    Parse `perf report --stdio` output and rank hot symbols.
  cache      --mode hardware: parse `perf stat -x ';'` for cache-references
             and cache-misses.  --mode software: consume application-level
             JSON with name/definition/hits/misses counters.
  tracebench Run Guillotine sim, trace, and bench on the same bytecode;
             validate semantic parity and report paired overhead.
  codegen    Parse GNU objdump disassembly, cross-reference with hotpath,
             flag actionable codegen candidates.

Zero third-party Python dependencies (pure stdlib, Python >= 3.9.6).
"""
from __future__ import annotations

import argparse
import json
import math
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

FORMAT_VERSION = "perf-toolkit.v2"


def _die(msg: str) -> None:
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


# ── hotpath ────────────────────────────────────────────────────────────────

PERF_REPORT_RE = re.compile(
    r"^\s*"
    r"(\d+\.\d+)%\s+"
    r"(\S+)\s+"
    r"(\S+)\s+"
    r"\[([.\w])\]\s+"
    r"(.+?)\s*$"
)

PERF_REPORT_EVENT_HEADER_RE = re.compile(r"^#\s+Samples:\s+.*\s+of\s+event\s+'")


def parse_perf_report(lines: Sequence[str], dso_filter: Optional[str] = None) -> List[Dict[str, Any]]:
    rows: List[Dict[str, Any]] = []
    event_count = sum(1 for l in lines if PERF_REPORT_EVENT_HEADER_RE.match(l))
    if event_count > 1:
        _die(f"multi-event perf report ({event_count} events); re-run with a single event")
    for line in lines:
        m = PERF_REPORT_RE.match(line)
        if not m:
            continue
        overhead = float(m.group(1))
        command = m.group(2)
        dso = m.group(3)
        sym_type = m.group(4)
        symbol = m.group(5)
        if dso_filter is not None and dso != dso_filter:
            continue
        rows.append({
            "overhead_pct": overhead,
            "command": command,
            "dso": dso,
            "symbol_type": sym_type,
            "symbol": symbol,
        })
    rows.sort(key=lambda r: r["overhead_pct"], reverse=True)
    return rows


def cmd_hotpath(args: argparse.Namespace) -> Dict[str, Any]:
    path = Path(args.input)
    if not path.exists():
        _die(f"file not found: {path}")
    if args.top < 1:
        _die("--top must be >= 1")
    lines = path.read_text().splitlines()
    rows = parse_perf_report(lines, dso_filter=args.dso)
    if not rows:
        _die("no matching perf report symbols found")
    top_n = min(args.top, len(rows))
    result: Dict[str, Any] = {
        "format": FORMAT_VERSION,
        "subcommand": "hotpath",
        "input": str(path),
        "dso_filter": args.dso,
        "total_symbols": len(rows),
        "top_n": top_n,
        "symbols": rows[:top_n],
        "capture_command": (
            "LC_ALL=C perf record -e cycles:u -o /tmp/perf.data -- <command>\n"
            "LC_ALL=C perf report --stdio --no-children --no-call-graph "
            "--sort comm,dso,symbol -i /tmp/perf.data > /tmp/perf-report.txt"
        ),
        "limitations": [
            "Sampling profilers have statistical error; low-sample symbols may be noise.",
            "Inlined functions attributed to caller unless DWARF debug info is present.",
            "Kernel symbols require root or perf_event_paranoid <= 1.",
        ],
    }
    if args.output:
        Path(args.output).write_text(json.dumps(result, indent=2) + "\n")
    return result


# ── cache ──────────────────────────────────────────────────────────────────

def parse_perf_stat_semicolon(lines: Sequence[str]) -> List[Dict[str, Any]]:
    counters: List[Dict[str, Any]] = []
    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        parts = stripped.split(";")
        if len(parts) < 3:
            continue
        raw_val = parts[0].strip()
        event = parts[2].strip() if len(parts) > 2 else ""
        if not event:
            continue
        if "<not supported>" in raw_val:
            counters.append({"event": event, "value": None, "status": "not_supported"})
        elif "<not counted>" in raw_val:
            counters.append({"event": event, "value": None, "status": "not_counted"})
        else:
            try:
                val = int(raw_val)
            except ValueError:
                counters.append({"event": event, "value": None, "status": "malformed",
                                 "raw": raw_val})
                continue
            if val < 0:
                counters.append({"event": event, "value": None, "status": "malformed",
                                 "raw": raw_val})
                continue
            pct = None
            if len(parts) > 4 and parts[4].strip():
                try:
                    pct = float(parts[4].strip())
                    if math.isnan(pct) or math.isinf(pct):
                        pct = None
                except ValueError:
                    pass
            counters.append({"event": event, "value": val, "status": "ok",
                             "coverage_pct": pct})
    return counters


def _validate_sw_entry(entry: Any, idx: int) -> Dict[str, Any]:
    if not isinstance(entry, dict):
        _die(f"software counter[{idx}]: expected object, got {type(entry).__name__}")
    name = entry.get("name")
    if not isinstance(name, str) or not name.strip():
        _die(f"software counter[{idx}]: 'name' must be a non-blank string")
    definition = entry.get("definition")
    if not isinstance(definition, str) or not definition.strip():
        _die(f"software counter[{idx}]: 'definition' must be a non-blank string")
    hits = entry.get("hits")
    misses = entry.get("misses")
    if isinstance(hits, bool) or not isinstance(hits, int) or hits < 0:
        _die(f"software counter[{idx}]: 'hits' must be a non-negative integer (got {hits!r})")
    if isinstance(misses, bool) or not isinstance(misses, int) or misses < 0:
        _die(f"software counter[{idx}]: 'misses' must be a non-negative integer (got {misses!r})")
    total = hits + misses
    hit_rate = None  # type: Optional[float]
    miss_rate = None  # type: Optional[float]
    if total > 0:
        hit_rate = round(hits / total, 6)
        miss_rate = round(misses / total, 6)
    return {
        "name": name.strip(),
        "definition": definition.strip(),
        "hits": hits,
        "misses": misses,
        "total": total,
        "hit_rate": hit_rate,
        "miss_rate": miss_rate,
    }


def _cmd_cache_software(args: argparse.Namespace) -> Dict[str, Any]:
    path = Path(args.input)
    if not path.exists():
        _die(f"file not found: {path}")
    text = path.read_text()
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        _die("software mode requires a JSON file, not perf text output")
    if isinstance(data, dict):
        data = [data]
    if not isinstance(data, list):
        _die("software mode JSON must be an object or array of objects")
    entries = [_validate_sw_entry(e, i) for i, e in enumerate(data)]
    result: Dict[str, Any] = {
        "format": FORMAT_VERSION,
        "subcommand": "cache",
        "mode": "software",
        "input": str(path),
        "counters": entries,
        "limitations": [
            "Software counters are application-defined; semantics depend on the instrumentation.",
            "Rates are null when total (hits + misses) is zero.",
        ],
    }
    if args.output:
        Path(args.output).write_text(json.dumps(result, indent=2) + "\n")
    return result


def _cmd_cache_hardware(args: argparse.Namespace) -> Dict[str, Any]:
    path = Path(args.input)
    if not path.exists():
        _die(f"file not found: {path}")
    lines = path.read_text().splitlines()
    counters = parse_perf_stat_semicolon(lines)
    refs_entry = None
    misses_entry = None
    duplicates = False
    for c in counters:
        if c["event"] == "cache-references":
            if refs_entry is not None:
                duplicates = True
            refs_entry = c
        elif c["event"] == "cache-misses":
            if misses_entry is not None:
                duplicates = True
            misses_entry = c

    analysis = {}  # type: Dict[str, Any]
    warnings = []  # type: List[str]

    if refs_entry is None or misses_entry is None:
        analysis["miss_rate"] = None
        warnings.append("Both cache-references and cache-misses required; at least one missing.")
    elif refs_entry["status"] != "ok" or misses_entry["status"] != "ok":
        analysis["miss_rate"] = None
        warnings.append(
            f"cache-references status: {refs_entry['status']}, "
            f"cache-misses status: {misses_entry['status']}."
        )
    elif duplicates:
        analysis["miss_rate"] = None
        warnings.append("Duplicate events detected; cannot compute reliable ratio.")
    else:
        refs_val = refs_entry["value"]
        misses_val = misses_entry["value"]
        analysis["cache_references"] = refs_val
        analysis["cache_misses"] = misses_val
        refs_cov = refs_entry.get("coverage_pct")
        misses_cov = misses_entry.get("coverage_pct")
        coverage_ok = True
        if refs_cov != 100.0:
            warnings.append(f"cache-references coverage {refs_cov}% != 100%; multiplexing likely.")
            coverage_ok = False
        if misses_cov != 100.0:
            warnings.append(f"cache-misses coverage {misses_cov}% != 100%; multiplexing likely.")
            coverage_ok = False
        if not coverage_ok:
            analysis["miss_rate"] = None
        elif refs_val == 0:
            analysis["miss_rate"] = None
            warnings.append("Zero cache-references; miss rate is undefined.")
        elif misses_val > refs_val:
            analysis["miss_rate"] = None
            warnings.append(
                f"Misses ({misses_val}) > references ({refs_val}); counter mispair likely."
            )
        else:
            analysis["miss_rate"] = round(misses_val / refs_val, 6)
            analysis["misses_per_reference"] = f"{misses_val}/{refs_val}"

    result: Dict[str, Any] = {
        "format": FORMAT_VERSION,
        "subcommand": "cache",
        "mode": "hardware",
        "input": str(path),
        "raw_counters": list(counters),
        "analysis": analysis,
        "warnings": warnings,
        "capture_command": (
            "LC_ALL=C perf stat -x ';' --no-big-num "
            "-e '{cache-references,cache-misses}' -o /tmp/perf-stat.txt -- <command>"
        ),
        "limitations": [
            "cache-references and cache-misses are CPU-model specific.",
            "Multiplexing skews counts when more events are requested than HW PMU slots.",
            "Only misses per reference is calculated; hits are not independently measured by hardware.",
        ],
    }
    if args.output:
        Path(args.output).write_text(json.dumps(result, indent=2) + "\n")
    return result


def cmd_cache(args: argparse.Namespace) -> Dict[str, Any]:
    if args.mode == "software":
        return _cmd_cache_software(args)
    return _cmd_cache_hardware(args)


# ── tracebench ─────────────────────────────────────────────────────────────

PARITY_FIELDS_SIM_TRACE = ("success", "reverted", "output", "logs", "gas_used", "chain", "hardfork")
TRACE_REQUIRED = ("struct_logs", "total_steps", "truncated")
PARITY_FIELDS_BENCH = ("success", "chain", "hardfork", "gas_used")


def _run_guillotine(exe: str, subcmd_args: List[str], timeout: int, label: str) -> Tuple[Dict[str, Any], int]:
    cmd = [exe] + subcmd_args + ["--json"]
    try:
        start = time.perf_counter_ns()
        proc = subprocess.run(cmd, capture_output=True, timeout=timeout, check=False)
        wall_ns = time.perf_counter_ns() - start
    except subprocess.TimeoutExpired:
        _die(f"{label} timed out after {timeout}s")
        return {}, 0  # unreachable
    except OSError as e:
        _die(f"{label} could not start: {e}")
        return {}, 0
    if proc.returncode != 0:
        _die(f"{label} failed (rc={proc.returncode})")
    try:
        data = json.loads(proc.stdout)
    except (json.JSONDecodeError, ValueError):
        _die(f"{label} produced invalid JSON")
    if not isinstance(data, dict):
        _die(f"{label} JSON root is not an object")
    return data, wall_ns


def _require_fields(data: Dict[str, Any], fields: Sequence[str], label: str) -> None:
    for f in fields:
        if f not in data:
            _die(f"{label} missing required field '{f}'")


def _check_parity_safe(a: Dict[str, Any], b: Dict[str, Any],
                       fields: Sequence[str], label: str) -> None:
    for f in fields:
        if f not in a:
            _die(f"{label}: left side missing required field '{f}'")
        if f not in b:
            _die(f"{label}: right side missing required field '{f}'")
        if a[f] != b[f]:
            _die(f"Parity mismatch ({label}): field '{f}'")


def cmd_tracebench(args: argparse.Namespace) -> Dict[str, Any]:
    exe = args.executable
    code = args.code
    gas = str(args.gas)
    rounds = max(1, min(args.rounds, 256))
    timeout = args.timeout
    op_filter = args.op
    pc_filter = args.pc

    sim_args = ["sim", "--code", code, "--gas", gas]
    trace_args = ["trace", "--code", code, "--gas", gas,
                  "--tracer", "struct", "--stack-items", "0", "--max-steps", "256"]
    bench_args = ["bench", "--code", code, "--gas", gas,
                  "--warmup", "1", "--iters", "3"]

    paired_deltas = []  # type: List[int]
    last_sim = None  # type: Optional[Dict[str, Any]]
    last_trace = None  # type: Optional[Dict[str, Any]]
    prev_sim_parity = None  # type: Optional[Dict[str, Any]]

    for i in range(rounds):
        if i % 2 == 0:
            sim_data, sim_ns = _run_guillotine(exe, sim_args, timeout, f"sim[{i}]")
            trace_data, trace_ns = _run_guillotine(exe, trace_args, timeout, f"trace[{i}]")
        else:
            trace_data, trace_ns = _run_guillotine(exe, trace_args, timeout, f"trace[{i}]")
            sim_data, sim_ns = _run_guillotine(exe, sim_args, timeout, f"sim[{i}]")

        _require_fields(sim_data, PARITY_FIELDS_SIM_TRACE, f"sim[{i}]")
        _require_fields(trace_data, PARITY_FIELDS_SIM_TRACE, f"trace[{i}]")
        _require_fields(trace_data, TRACE_REQUIRED, f"trace[{i}]")
        _check_parity_safe(sim_data, trace_data, PARITY_FIELDS_SIM_TRACE, f"sim-vs-trace[{i}]")
        if prev_sim_parity is not None:
            _check_parity_safe(prev_sim_parity, sim_data, PARITY_FIELDS_SIM_TRACE,
                               f"sim cross-round[{i}]")
        prev_sim_parity = {f: sim_data[f] for f in PARITY_FIELDS_SIM_TRACE}

        paired_deltas.append(trace_ns - sim_ns)
        last_sim = sim_data
        last_trace = trace_data

    bench_data, _ = _run_guillotine(exe, bench_args, timeout, "bench")
    _require_fields(bench_data, ("median_ns_per_op",) + PARITY_FIELDS_BENCH, "bench")
    for f in PARITY_FIELDS_BENCH:
        bv = bench_data[f]
        sv = last_sim[f] if last_sim else None
        if bv != sv:
            _die(f"Bench parity mismatch: {f}: bench={bv!r} sim={sv!r}")
    if bench_data.get("deterministic_gas") is not True:
        _die(f"Bench deterministic_gas is {bench_data.get('deterministic_gas')!r}, expected true")

    struct_logs = last_trace.get("struct_logs", []) if last_trace else []
    filtered_steps = []  # type: List[Dict[str, Any]]
    for step in struct_logs:
        if op_filter and step.get("op") != op_filter:
            continue
        if pc_filter is not None and step.get("pc") != pc_filter:
            continue
        filtered_steps.append({
            k: step[k] for k in ("pc", "op", "depth", "gas", "gas_cost")
            if k in step
        })

    overhead_ns = int(statistics.median(paired_deltas))

    result: Dict[str, Any] = {
        "format": FORMAT_VERSION,
        "subcommand": "tracebench",
        "gas": args.gas,
        "rounds": rounds,
        "parity": True,
        "paired_deltas_ns": paired_deltas,
        "overhead_ns": overhead_ns,
        "trace": {
            "total_steps": last_trace.get("total_steps", 0) if last_trace else 0,
            "truncated": last_trace.get("truncated", False) if last_trace else False,
            "filtered_steps": filtered_steps,
            "op_filter": op_filter,
            "pc_filter": pc_filter,
        },
        "bench": {
            "median_ns_per_op": bench_data.get("median_ns_per_op"),
            "gas_used": bench_data.get("gas_used"),
            "deterministic_gas": bench_data.get("deterministic_gas"),
            "mgas_per_s": bench_data.get("mgas_per_s"),
            "chain": bench_data.get("chain"),
            "hardfork": bench_data.get("hardfork"),
        },
        "caveats": [
            "overhead_ns is the median of paired (trace - sim) wall-time deltas, not per-opcode cost.",
            "bench median_ns_per_op is per full EVM call, not per individual opcode.",
            "Gas is a protocol cost model; do not equate gas_cost with wall-clock opcode time.",
        ],
    }
    if args.output:
        Path(args.output).write_text(json.dumps(result, indent=2) + "\n")
    return result


# ── codegen ────────────────────────────────────────────────────────────────

OBJDUMP_FILE_FMT_RE = re.compile(r"file format (elf64-x86-64|elf32-i386)")
OBJDUMP_SYM_RE = re.compile(r"^([0-9a-fA-F]+)\s+<(.+?)>:\s*$")
OBJDUMP_SOURCE_RE = re.compile(
    r"^(?:;\s*)?(\S+?):(\d+)(?:\s|$)"
)
OBJDUMP_INSN_RE = re.compile(r"^\s*([0-9a-fA-F]+):\s+(.+)$")

X86_STACK_RE = re.compile(
    r"\b(?:push[qlw]?|pop[qlw]?)\s|"
    r"\bmov[qlw]?\s.*%[re]?sp\b|"
    r"\bsub[qlw]?\s.*%[re]?sp\b|"
    r"\badd[qlw]?\s.*%[re]?sp\b"
)
X86_INDIRECT_RE = re.compile(r"\b(?:callq?|calll|jmpq?|jmpl)\s+\*")


def detect_elf_format(lines: Sequence[str]) -> Optional[str]:
    for line in lines[:30]:
        m = OBJDUMP_FILE_FMT_RE.search(line)
        if m:
            return m.group(1)
    return None


def parse_objdump(lines: Sequence[str]) -> List[Dict[str, Any]]:
    syms = []  # type: List[Dict[str, Any]]
    cur = None  # type: Optional[Dict[str, Any]]
    insn_count = 0
    stack_ops = 0
    indirect_branches = 0
    source_refs = []  # type: List[Dict[str, Any]]
    cur_source = None  # type: Optional[str]

    def flush() -> None:
        nonlocal cur, insn_count, stack_ops, indirect_branches, source_refs, cur_source
        if cur and insn_count > 0:
            cur["insns"] = insn_count
            cur["stack_ops"] = stack_ops
            cur["indirect_branches"] = indirect_branches
            cur["source_refs"] = source_refs[:5]
            syms.append(cur)
        cur = None
        insn_count = 0
        stack_ops = 0
        indirect_branches = 0
        source_refs = []
        cur_source = None

    for line in lines:
        sm = OBJDUMP_SYM_RE.match(line)
        if sm:
            flush()
            cur = {"address": sm.group(1), "symbol": sm.group(2)}
            continue
        if cur is None:
            continue
        src_m = OBJDUMP_SOURCE_RE.match(line)
        if src_m and not OBJDUMP_INSN_RE.match(line):
            cur_source = f"{src_m.group(1)}:{src_m.group(2)}"
            continue
        im = OBJDUMP_INSN_RE.match(line)
        if im:
            insn_count += 1
            insn_text = im.group(2)
            addr = im.group(1)
            if X86_STACK_RE.search(insn_text):
                stack_ops += 1
                ref = {"address": addr, "insn": insn_text.strip()}
                if cur_source:
                    ref["source"] = cur_source
                if len(source_refs) < 5:
                    source_refs.append(ref)
            if X86_INDIRECT_RE.search(insn_text):
                indirect_branches += 1
                ref = {"address": addr, "insn": insn_text.strip()}
                if cur_source:
                    ref["source"] = cur_source
                if len(source_refs) < 5:
                    source_refs.append(ref)
    flush()
    return syms


def cmd_codegen(args: argparse.Namespace) -> Dict[str, Any]:
    path = Path(args.input)
    if not path.exists():
        _die(f"file not found: {path}")
    if args.hotpath and not args.require_dso:
        _die("--require-dso is required when using --hotpath")
    lines = path.read_text().splitlines()
    fmt = detect_elf_format(lines)
    if fmt is None:
        _die("not an ELF x86 objdump (expected 'file format elf64-x86-64' or 'elf32-i386')")

    syms = parse_objdump(lines)
    if not syms:
        _die("no symbols parsed from objdump output")

    hotpath_by_name = {}  # type: Dict[str, List[Tuple[float, str]]]
    if args.hotpath:
        hp_path = Path(args.hotpath)
        if not hp_path.exists():
            _die(f"hotpath file not found: {hp_path}")
        try:
            hp = json.loads(hp_path.read_text())
        except (json.JSONDecodeError, ValueError, OSError) as e:
            _die(f"cannot read hotpath file: {e}")
        require_dso = args.require_dso
        for s in hp.get("symbols", []):
            name = s.get("symbol", "")
            dso = s.get("dso", "")
            if dso != require_dso:
                continue
            hotpath_by_name.setdefault(name, []).append(
                (s.get("overhead_pct", 0.0), dso))
        if not hotpath_by_name:
            _die(f"no hotpath symbols match --require-dso '{require_dso}'")
        for name, entries in hotpath_by_name.items():
            if len(entries) > 1:
                _die(f"ambiguous: {len(entries)} hotpath rows for symbol '{name}' "
                     f"with dso '{require_dso}'")

    sym_lookup = {}  # type: Dict[str, List[Dict[str, Any]]]
    for sym in syms:
        sym_lookup.setdefault(sym["symbol"], []).append(sym)

    candidates = []  # type: List[Dict[str, Any]]
    seen_hot = set()  # type: set

    for hp_name, entries in hotpath_by_name.items():
        hp_overhead = entries[0][0]
        matches = sym_lookup.get(hp_name, [])
        if len(matches) > 1:
            _die(f"ambiguous: {len(matches)} assembly symbols named '{hp_name}'")
        for sym in matches:
            key = (sym["symbol"], sym["address"])
            seen_hot.add(key)
            entry = _build_codegen_entry(sym, hp_overhead, True)
            candidates.append(entry)

    if args.hotpath and not seen_hot:
        _die(f"no matching symbol found in assembly for hotpath entries")

    if not args.hotpath:
        for sym in syms:
            entry = _build_codegen_entry(sym, None, False)
            if entry["actionable"]:
                candidates.append(entry)

    candidates.sort(key=lambda c: c.get("overhead_pct", 0), reverse=True)

    result: Dict[str, Any] = {
        "format": FORMAT_VERSION,
        "subcommand": "codegen",
        "elf_format": fmt,
        "input": str(path),
        "total_symbols": len(syms),
        "candidates": candidates,
        "capture_command": "objdump -d -l --no-show-raw-insn <binary>",
        "limitations": [
            "Stack op counts are heuristic (regex on push/pop/sp-relative); may over/under-count.",
            "Indirect branch counts include intentional dispatch; not all are optimization targets.",
            "Only elf64-x86-64 and elf32-i386 are supported; ARM/other formats rejected.",
            "Source references require -l flag and debug info in the binary.",
            "Observations describe what the code does; hypotheses are unverified and require benchmarking.",
        ],
    }
    if args.output:
        Path(args.output).write_text(json.dumps(result, indent=2) + "\n")
    return result


def _build_codegen_entry(sym: Dict[str, Any], overhead: Optional[float],
                         is_hot: bool) -> Dict[str, Any]:
    entry: Dict[str, Any] = {
        "symbol": sym["symbol"],
        "address": sym["address"],
        "insns": sym["insns"],
        "stack_ops": sym["stack_ops"],
        "indirect_branches": sym["indirect_branches"],
        "source_refs": sym.get("source_refs", []),
    }
    if overhead is not None:
        entry["overhead_pct"] = overhead
        entry["hot"] = True

    observations = []  # type: List[str]
    hypotheses = []  # type: List[str]
    if sym["stack_ops"] > 3:
        observations.append(f"{sym['stack_ops']} stack-touching instructions (push/pop/sp-relative)")
        hypotheses.append("Register pressure may cause spills; verify with perf annotate or llvm-mca")
    elif is_hot and sym["stack_ops"] > 0:
        observations.append(f"{sym['stack_ops']} stack ops in hot symbol")
        hypotheses.append("Even small spill counts in hot paths can matter; profile to confirm")
    if sym["indirect_branches"] > 0:
        observations.append(f"{sym['indirect_branches']} indirect call/jmp instructions")
        hypotheses.append(
            "Indirect branch may cause BTB misprediction; "
            "benchmark a specialized direct-call dispatch for known target to verify"
        )

    actionable = bool(hypotheses)
    entry["actionable"] = actionable
    entry["observations"] = observations
    entry["hypotheses"] = hypotheses
    entry["verification"] = (
        "Benchmark before/after with scripts/jit-ab.py or zig build bench"
        if actionable else ""
    )
    return entry


# ── CLI ────────────────────────────────────────────────────────────────────

def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="perf-toolkit", description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="command", required=True)

    hp = sub.add_parser("hotpath", help="Parse perf report --stdio and rank hot symbols")
    hp.add_argument("input", help="Path to perf report --stdio output")
    hp.add_argument("--dso", help="Filter to exact DSO name")
    hp.add_argument("--top", type=int, default=20)
    hp.add_argument("--output", "-o")

    ca = sub.add_parser("cache", help="Analyze cache counters (hardware perf stat or software JSON)")
    ca.add_argument("input", help="HW: perf stat -x ';' file. SW: JSON with name/definition/hits/misses")
    ca.add_argument("--mode", choices=["software", "hardware"], required=True)
    ca.add_argument("--output", "-o")

    tb = sub.add_parser("tracebench", help="Run sim/trace/bench on same bytecode, validate parity")
    tb.add_argument("--executable", required=True, help="Path to trusted Guillotine CLI binary")
    tb.add_argument("--code", required=True, help="Bytecode hex (e.g. 0x600160020100)")
    tb.add_argument("--gas", type=int, default=100000)
    tb.add_argument("--rounds", type=int, default=3)
    tb.add_argument("--timeout", type=int, default=30)
    tb.add_argument("--op", help="Filter trace steps to this opcode name")
    tb.add_argument("--pc", type=int, help="Filter trace steps to this PC")
    tb.add_argument("--output", "-o")

    cg = sub.add_parser("codegen", help="Analyze GNU objdump disassembly for codegen candidates")
    cg.add_argument("input", help="Path to objdump -d -l --no-show-raw-insn output")
    cg.add_argument("--hotpath", help="Path to hotpath JSON for cross-reference")
    cg.add_argument("--require-dso", help="Required with --hotpath: exact DSO to match")
    cg.add_argument("--output", "-o")

    return p


def main() -> None:
    parser = build_parser()
    args = parser.parse_args()
    handlers = {"hotpath": cmd_hotpath, "cache": cmd_cache,
                "tracebench": cmd_tracebench, "codegen": cmd_codegen}
    try:
        result = handlers[args.command](args)
    except (OSError, ValueError, json.JSONDecodeError) as e:
        _die(str(e))
    json.dump(result, sys.stdout, indent=2)
    print()


if __name__ == "__main__":
    main()
