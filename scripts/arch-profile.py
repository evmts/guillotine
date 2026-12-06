#!/usr/bin/env python3
"""Architecture-aware microarchitectural profiler & regression gate.

Provides three high-signal modes for AI agents and performance engineers:

  1. `static`  — Cross-architecture disassembly + LLVM-MCA pipeline analyzer.
     Disassembles a native binary (x86_64 or AArch64) with `llvm-objdump` / `objdump`,
     measures per-symbol I-cache code footprint (bytes), instruction count, conditional
     branch density, indirect branch count (BTB pressure), stack spill/reload count,
     and optionally runs `llvm-mca --mcpu=<cpu>` for exact static IPC, RThroughput,
     and uOps/cycle on any target microarchitecture (`apple-m3`, `znver3`, `skylake`,
     `neoverse-n2`). Supports `--write-baseline` and `--baseline` regression gating.

  2. `xctrace` — Non-root Apple Silicon hardware PMU capture via `xcrun xctrace`
     (`CPU Counters` template) exporting structured JSON hardware telemetry.

  3. `compare` — Statistically gated A/B comparator (two-sided Mann-Whitney U +
     deterministic 95% percentile bootstrap CI) for `*-microarch.v1` JSON reports,
     comparing both raw probe latencies AND derived cache-knee / branch-penalty ratios.

Zero third-party Python dependencies (pure stdlib).
"""

from __future__ import annotations

import argparse
import json
import math
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

HEADER_RE = re.compile(r"^[0-9a-fA-F]+\s+<(.+)>:$")
INSN_ADDR_RE = re.compile(r"^\s*([0-9a-fA-F]+):\s+(.*)$")

# Architecture instruction classifiers
A64_COND_BR = re.compile(r"^(?:b\.(?:eq|ne|cs|hs|cc|lo|mi|pl|vs|vc|hi|ls|ge|lt|gt|le)|cbz|cbnz|tbz|tbnz)\b")
A64_INDIRECT_BR = re.compile(r"^(?:br|blr|braa|brab|blraa|blrab)\b")
A64_CALL = re.compile(r"^(?:bl|blr)\b")
A64_SPILL = re.compile(r"^(?:stp|str|ldp|ldr)\b.*\[\s*sp\b")

X86_COND_BR = re.compile(r"^j(?:e|ne|z|nz|g|ge|l|le|a|ae|b|be|s|ns|o|no|p|np|cxz|ecxz|rcxz)\b")
X86_INDIRECT_BR = re.compile(r"^(?:jmpq?|callq?)\s+\*")
X86_CALL = re.compile(r"^call[ql]?\b")
X86_SPILL = re.compile(r"^(?:push[ql]?|pop[ql]?)\b|\b(?:mov[ql]?|subq?)\b.*%rsp\b")

LLVM_TOOL_SEARCH_DIRS = (
    "/opt/homebrew/opt/llvm/bin",
    "/opt/homebrew/opt/llvm@20/bin",
    "/opt/homebrew/opt/llvm@22/bin",
    "/opt/homebrew/Cellar/llvm/23.1.6/bin",
    "/opt/homebrew/Cellar/llvm@20/20.1.8/bin",
    "/usr/lib/llvm-20/bin",
    "/usr/lib/llvm-19/bin",
    "/usr/lib/llvm-18/bin",
    "/usr/bin",
)

CPU_PRESETS: dict[str, dict[str, str]] = {
    "apple-m3": {"triple": "aarch64-apple-darwin", "mcpu": "apple-m3", "arch": "aarch64"},
    "apple-m2": {"triple": "aarch64-apple-darwin", "mcpu": "apple-m2", "arch": "aarch64"},
    "znver3": {"triple": "x86_64-unknown-linux-gnu", "mcpu": "znver3", "arch": "x86_64"},
    "znver4": {"triple": "x86_64-unknown-linux-gnu", "mcpu": "znver4", "arch": "x86_64"},
    "skylake": {"triple": "x86_64-unknown-linux-gnu", "mcpu": "skylake", "arch": "x86_64"},
    "neoverse-n2": {"triple": "aarch64-unknown-linux-gnu", "mcpu": "neoverse-n2", "arch": "aarch64"},
}


def find_tool(name: str) -> str | None:
    found = shutil.which(name)
    if found:
        return found
    for d in LLVM_TOOL_SEARCH_DIRS:
        cand = Path(d) / name
        if cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    return None


def detect_arch_from_lines(lines: list[str]) -> str:
    a64 = 0
    x86 = 0
    for ln in lines[:4000]:
        if re.search(r"\b(?:stp|ldp|adrp|cbz|cbnz|ret\b|br\b|blr\b)\b|,\s*sp\b|\b[xw](?:[0-9]|1[0-9]|2[0-9]|30)\b", ln):
            a64 += 1
        if re.search(r"%r(?:sp|bp|ax|bx|cx|dx|di|si|8|9|1[0-5])\b", ln):
            x86 += 1
        if a64 >= 20 or x86 >= 20:
            break
    return "aarch64" if a64 > x86 else "x86_64"


def parse_disassembly_metrics(
    lines: list[str],
    *,
    arch: str = "auto",
    symbol_regex: str = r"handlers_|SlotStore|JumpTable|AccessList|verified_ops|FlatDb|PathTrie|BlockCache",
    max_symbols: int = 80,
) -> tuple[str, list[dict[str, Any]]]:
    resolved_arch = detect_arch_from_lines(lines) if arch == "auto" else arch
    pat = re.compile(symbol_regex)
    symbols: list[dict[str, Any]] = []
    cur: dict[str, Any] | None = None

    for raw in lines:
        ln = raw.rstrip("\n")
        hm = HEADER_RE.match(ln)
        if hm:
            sym = hm.group(1).lstrip("_")
            if pat.search(sym):
                cur = {
                    "symbol": sym,
                    "short_name": sym.rsplit(".", 1)[-1][:64],
                    "start_addr": None,
                    "end_addr": None,
                    "insns": 0,
                    "cond_branches": 0,
                    "indirect_branches": 0,
                    "calls": 0,
                    "spills": 0,
                    "asm_lines": [],
                }
                symbols.append(cur)
            else:
                cur = None
            continue
        if cur is None:
            continue
        im = INSN_ADDR_RE.match(ln)
        if not im:
            continue
        addr = int(im.group(1), 16)
        rest = im.group(2)
        if "\t" in rest:
            parts = rest.split("\t")
            # Handle optional hex bytes column
            if len(parts) >= 2 and re.fullmatch(r"[0-9a-fA-F ]+", parts[0].strip()):
                text = " ".join(p.strip() for p in parts[1:] if p.strip())
            else:
                text = " ".join(p.strip() for p in parts if p.strip())
        else:
            text = rest.strip()
        text = re.sub(r"\s+", " ", text).strip()
        if not text:
            continue
        # Strip inline objdump comments like `<sym+0x10>` or `; ...` for llvm-mca cleanliness (keep ARM `#0x...` immediates!)
        asm_clean = re.sub(r"\s*(?:<[^>]+>|//.*|;.*$)", "", text).strip()

        if cur["start_addr"] is None:
            cur["start_addr"] = addr
        cur["end_addr"] = addr
        cur["insns"] += 1
        cur["asm_lines"].append(asm_clean)

        if resolved_arch == "aarch64":
            if A64_COND_BR.search(text):
                cur["cond_branches"] += 1
            if A64_INDIRECT_BR.search(text):
                cur["indirect_branches"] += 1
            if A64_CALL.search(text):
                cur["calls"] += 1
            if A64_SPILL.search(text):
                cur["spills"] += 1
        else:
            if X86_COND_BR.search(text):
                cur["cond_branches"] += 1
            if X86_INDIRECT_BR.search(text):
                cur["indirect_branches"] += 1
            if X86_CALL.search(text):
                cur["calls"] += 1
            if X86_SPILL.search(text):
                cur["spills"] += 1

    # Finalize I-cache byte footprints and branch density
    for s in symbols:
        if s["start_addr"] is not None and s["end_addr"] is not None:
            insn_tail = 4 if resolved_arch == "aarch64" else 3
            s["code_bytes"] = (s["end_addr"] - s["start_addr"]) + insn_tail
        else:
            s["code_bytes"] = s["insns"] * 4
        s["icache_lines_64b"] = (s["code_bytes"] + 63) // 64
        s["branch_density_pct"] = (
            ((s["cond_branches"] + s["indirect_branches"]) / s["insns"]) * 100.0 if s["insns"] else 0.0
        )

    symbols.sort(key=lambda r: (-r["code_bytes"], r["symbol"]))
    return resolved_arch, symbols[:max_symbols]


def run_llvm_mca_snippet(
    mca_bin: str,
    asm_lines: list[str],
    *,
    triple: str,
    mcpu: str,
) -> dict[str, float] | None:
    if not asm_lines:
        return None
    # Feed a bounded straight-line slice: strip objdump annotations/comments and skip
    # control-flow, PC-relative relocations, and system/PAC insns that llvm-mca cannot assemble standalone.
    filtered: list[str] = []
    skip_pat = re.compile(
        r"^(?:b(?:\.[a-z]+)?|bl|br|blr|braa|brab|blraa|blrab|cbz|cbnz|tbz|tbnz|"
        r"adr|adrp|brk|udf|hlt|pac[a-z0-9]*|aut[a-z0-9]*|xpaci|xpacd|mrs|msr|svc|nop|"
        r"j[a-z]+|call[ql]?|ret[ql]?|endbr64|ud2|int3|syscall)\b"
    )
    for raw_ln in asm_lines:
        ln = re.sub(r"<[^>]*>", "", raw_ln)
        ln = re.sub(r"(?:;.*$|//.*$)", "", ln).strip()
        if not ln:
            continue
        if skip_pat.match(ln):
            continue
        if "@PAGE" in ln or "@GOT" in ln or "%rip" in ln or "0x" in ln and re.search(r",\s*0x[0-9a-fA-F]{5,}", ln):
            continue
        filtered.append(ln)
        if len(filtered) >= 48:
            break
    if len(filtered) < 3:
        return None
    src = "\n".join(filtered) + "\n"
    proc = subprocess.run(
        [mca_bin, f"-mtriple={triple}", f"-mcpu={mcpu}", "-iterations=100", "--all-views=false", "--summary-view"],
        input=src,
        capture_output=True,
        text=True,
        check=False,
        timeout=15,
    )
    if proc.returncode != 0:
        # Retry with a conservative subset of pure ALU/mem lines if one obscure mnemonic failed
        pure = [ln for ln in filtered if re.match(r"^(?:add|adds|sub|subs|mul|madd|and|orr|eor|lsl|lsr|asr|mov|cmp|cmn|tst|csel|cset|ldr|str|ldp|stp|ldur|stur|mov[ql]?|add[ql]?|sub[ql]?|xor[ql]?|and[ql]?|or[ql]?|lea[ql]?|cmp[ql]?|test[ql]?|shl[ql]?|shr[ql]?|sar[ql]?|imul[ql]?)\b", ln)]
        if len(pure) < 3:
            return None
        proc = subprocess.run(
            [mca_bin, f"-mtriple={triple}", f"-mcpu={mcpu}", "-iterations=100", "--all-views=false", "--summary-view"],
            input="\n".join(pure) + "\n",
            capture_output=True,
            text=True,
            check=False,
            timeout=15,
        )
        if proc.returncode != 0:
            return None
    out = proc.stdout
    metrics: dict[str, float] = {}
    for key, pat in (
        ("ipc", r"IPC:\s+([0-9.]+)"),
        ("uops_per_cycle", r"uOps Per Cycle:\s+([0-9.]+)"),
        ("block_rthroughput", r"Block RThroughput:\s+([0-9.]+)"),
        ("total_cycles", r"Total Cycles:\s+([0-9.]+)"),
    ):
        m = re.search(pat, out)
        if m:
            metrics[key] = float(m.group(1))
    return metrics or None


def cmd_static(args: argparse.Namespace) -> int:
    objdump = find_tool("llvm-objdump") or find_tool("objdump")
    if not objdump:
        print("error: neither llvm-objdump nor objdump found on PATH", file=sys.stderr)
        return 2

    if args.disasm:
        lines = Path(args.disasm).read_text(encoding="utf-8", errors="replace").splitlines()
    else:
        proc = subprocess.run(
            [objdump, "-d", "--no-show-raw-insn", str(args.binary)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            print(f"error: objdump failed: {proc.stderr.strip()}", file=sys.stderr)
            return 2
        lines = proc.stdout.splitlines()

    arch, rows = parse_disassembly_metrics(
        lines,
        arch=args.arch,
        symbol_regex=args.symbol_regex,
        max_symbols=args.max_symbols,
    )

    mca_bin = None if args.no_mca else find_tool("llvm-mca")
    preset_key = args.cpu or ("apple-m3" if arch == "aarch64" else "znver3")
    preset = CPU_PRESETS.get(preset_key, CPU_PRESETS["apple-m3" if arch == "aarch64" else "znver3"])

    mca_analyzed = 0
    for row in rows:
        mca_res = None
        if mca_bin and preset["arch"] == arch and mca_analyzed < args.mca_limit:
            mca_res = run_llvm_mca_snippet(
                mca_bin,
                row["asm_lines"],
                triple=preset["triple"],
                mcpu=preset["mcpu"],
            )
            if mca_res:
                mca_analyzed += 1
        row["mca"] = mca_res
        del row["asm_lines"]

    total_code_bytes = sum(r["code_bytes"] for r in rows)
    total_insns = sum(r["insns"] for r in rows)
    total_spills = sum(r["spills"] for r in rows)
    total_indirect = sum(r["indirect_branches"] for r in rows)

    payload = {
        "schema_version": "arch-profile-static.v1",
        "arch": arch,
        "target_cpu": preset["mcpu"],
        "mca_enabled": bool(mca_bin and mca_analyzed > 0),
        "symbol_count": len(rows),
        "total_code_bytes": total_code_bytes,
        "total_icache_lines_64b": (total_code_bytes + 63) // 64,
        "total_insns": total_insns,
        "total_spills": total_spills,
        "total_indirect_branches": total_indirect,
        "symbols": rows,
    }

    print(
        f"arch-profile static: arch={arch} cpu={preset['mcpu']} symbols={len(rows)} "
        f"icache={total_code_bytes}B ({payload['total_icache_lines_64b']}x64B lines) "
        f"spills={total_spills} indirect_br={total_indirect} mca_analyzed={mca_analyzed}"
    )
    print(f"{'Symbol':<48} {'Bytes':>7} {'Insns':>6} {'CondBr':>6} {'IndBr':>5} {'Spills':>6} {'MCA IPC':>8}")
    print("-" * 92)
    for r in rows[:25]:
        ipc_s = f"{r['mca']['ipc']:.2f}" if r.get("mca") and "ipc" in r["mca"] else "n/a"
        print(
            f"{r['short_name']:<48} {r['code_bytes']:>7} {r['insns']:>6} "
            f"{r['cond_branches']:>6} {r['indirect_branches']:>5} {r['spills']:>6} {ipc_s:>8}"
        )

    if args.json_out:
        out_p = Path(args.json_out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    if args.write_baseline:
        bp = Path(args.write_baseline)
        bp.parent.mkdir(parents=True, exist_ok=True)
        bp.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
        print(f"wrote static profile baseline: {bp}")

    if args.baseline:
        base = json.loads(Path(args.baseline).read_text(encoding="utf-8"))
        regressions = check_static_baseline(payload, base, max_icache_growth_pct=args.max_icache_growth_pct)
        if regressions:
            print(f"\nSTATIC MICROARCH REGRESSIONS ({len(regressions)}):", file=sys.stderr)
            for reg in regressions:
                print(f"  - {reg}", file=sys.stderr)
            return 1
        print(f"static baseline gate PASSED ({args.baseline})")

    return 0


def check_static_baseline(
    current: dict[str, Any],
    baseline: dict[str, Any],
    *,
    max_icache_growth_pct: float = 10.0,
) -> list[str]:
    regressions: list[str] = []
    base_bytes = int(baseline.get("total_code_bytes", 0))
    cur_bytes = int(current.get("total_code_bytes", 0))
    if base_bytes > 0:
        growth_pct = ((cur_bytes - base_bytes) / base_bytes) * 100.0
        if growth_pct > max_icache_growth_pct:
            regressions.append(
                f"total I-cache footprint grew +{growth_pct:.1f}% ({base_bytes}B -> {cur_bytes}B, limit +{max_icache_growth_pct:.1f}%)"
            )
    base_map = {s["symbol"]: s for s in baseline.get("symbols", [])}
    for sym in current.get("symbols", []):
        prev = base_map.get(sym["symbol"])
        if not prev:
            continue
        if sym["spills"] > int(prev.get("spills", 0)) + 2:
            regressions.append(
                f"stack spill regression in {sym['short_name']}: {prev['spills']} -> {sym['spills']}"
            )
        if sym["indirect_branches"] > int(prev.get("indirect_branches", 0)):
            regressions.append(
                f"indirect branch regression in {sym['short_name']}: {prev['indirect_branches']} -> {sym['indirect_branches']}"
            )
    return regressions


def cmd_xctrace(args: argparse.Namespace) -> int:
    xcrun = find_tool("xcrun")
    if not xcrun:
        print("error: xcrun is only available on macOS", file=sys.stderr)
        return 2
    with tempfile.TemporaryDirectory(prefix="arch-profile-xctrace-") as td:
        trace_path = Path(td) / "capture.trace"
        cmd = [
            xcrun,
            "xctrace",
            "record",
            "--template",
            args.template,
            "--time-limit",
            args.time_limit,
            "--output",
            str(trace_path),
            "--launch",
            "--",
            *args.command,
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if proc.returncode != 0:
            print(f"error: xctrace record failed:\n{proc.stderr}", file=sys.stderr)
            return 2

        toc_proc = subprocess.run(
            [xcrun, "xctrace", "export", "--input", str(trace_path), "--toc"],
            capture_output=True,
            text=True,
            check=False,
        )
        schemas: list[str] = []
        if toc_proc.returncode == 0:
            try:
                root = ET.fromstring(toc_proc.stdout)
                for tbl in root.findall(".//table"):
                    sc = tbl.attrib.get("schema")
                    if sc:
                        schemas.append(sc)
            except ET.ParseError:
                pass

        exported: dict[str, Any] = {}
        for sc in ("counters-profile", "cpu-profile", "time-profile"):
            if sc not in schemas:
                continue
            xp = f'/trace-toc/run[@number="1"]/data/table[@schema="{sc}"]'
            ex = subprocess.run(
                [xcrun, "xctrace", "export", "--input", str(trace_path), "--xpath", xp],
                capture_output=True,
                text=True,
                check=False,
            )
            if ex.returncode == 0 and ex.stdout.strip():
                try:
                    eroot = ET.fromstring(ex.stdout)
                    rows = eroot.findall(".//row")
                    exported[sc] = {"row_count": len(rows)}
                except ET.ParseError:
                    exported[sc] = {"raw_bytes": len(ex.stdout)}

        report = {
            "schema_version": "arch-profile-xctrace.v1",
            "template": args.template,
            "command": args.command,
            "schemas": schemas,
            "tables": exported,
        }
        print(json.dumps(report, indent=2))
        if args.json_out:
            Path(args.json_out).write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return 0


def mann_whitney_u_pvalue(xs: tuple[float, ...], ys: tuple[float, ...]) -> float:
    n1, n2 = len(xs), len(ys)
    if n1 == 0 or n2 == 0:
        return 1.0
    combined = sorted([(v, 0) for v in xs] + [(v, 1) for v in ys], key=lambda item: item[0])
    n = n1 + n2
    rank_sum_x = 0.0
    tie_term = 0.0
    i = 0
    while i < n:
        j = i + 1
        while j < n and combined[j][0] == combined[i][0]:
            j += 1
        cnt = j - i
        avg_rank = 0.5 * ((i + 1) + j)
        rank_sum_x += sum(1 for k in range(i, j) if combined[k][1] == 0) * avg_rank
        if cnt > 1:
            tie_term += cnt * (cnt * cnt - 1)
        i = j
    u1 = rank_sum_x - (n1 * (n1 + 1)) / 2.0
    mean_u = (n1 * n2) / 2.0
    var_u = (n1 * n2 / 12.0) * ((n + 1.0) - (tie_term / (n * (n - 1.0)) if n > 1 else 0.0))
    if var_u <= 0.0:
        return 1.0
    z = max(0.0, abs(u1 - mean_u) - 0.5) / math.sqrt(var_u)
    return max(0.0, min(1.0, math.erfc(z / math.sqrt(2.0))))


def bootstrap_ci_pct(base: tuple[float, ...], cand: tuple[float, ...], seed: int = 0x5EED1234) -> tuple[float, float]:
    if not base or not cand:
        return (0.0, 0.0)
    rng = random.Random(seed)
    nb, nc = len(base), len(cand)
    deltas: list[float] = []
    for _ in range(1000):
        b = sorted(base[rng.randrange(nb)] for _ in range(nb))
        c = sorted(cand[rng.randrange(nc)] for _ in range(nc))
        bm = b[nb // 2] if nb % 2 else 0.5 * (b[nb // 2 - 1] + b[nb // 2])
        cm = c[nc // 2] if nc % 2 else 0.5 * (c[nc // 2 - 1] + c[nc // 2])
        deltas.append(((cm / bm) - 1.0) * 100.0 if bm > 0 else 0.0)
    deltas.sort()
    return (deltas[24], deltas[975])


def compare_microarch_reports(
    base: dict[str, Any],
    cand: dict[str, Any],
    *,
    max_regression_pct: float = 8.0,
    max_ratio_regression_pct: float = 15.0,
    alpha: float = 0.05,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]], list[str]]:
    base_res = {r["name"]: r for r in base.get("results", [])}
    cand_res = {r["name"]: r for r in cand.get("results", [])}
    case_rows: list[dict[str, Any]] = []
    regressions: list[str] = []

    for name in sorted(base_res.keys() & cand_res.keys()):
        br, cr = base_res[name], cand_res[name]
        bm = float(br["median_ns_per_op"])
        cm = float(cr["median_ns_per_op"])
        delta_pct = ((cm - bm) / bm) * 100.0 if bm > 0 else 0.0
        ops_b = float(br.get("ops_per_iter") or 1.0)
        ops_c = float(cr.get("ops_per_iter") or 1.0)
        bs = tuple(float(x) / ops_b for x in br.get("samples_ns") or [] if float(x) > 0)
        cs = tuple(float(x) / ops_c for x in cr.get("samples_ns") or [] if float(x) > 0)
        pval = mann_whitney_u_pvalue(bs, cs) if bs and cs else None
        ci_lo, ci_hi = bootstrap_ci_pct(bs, cs) if bs and cs else (None, None)

        confirmed_reg = (
            delta_pct > max_regression_pct
            and (pval is None or pval < alpha)
            and (ci_lo is None or ci_lo > 0.0)
        )
        confirmed_imp = (
            delta_pct < -3.0
            and (pval is None or pval < alpha)
            and (ci_hi is None or ci_hi < 0.0)
        )
        status = "REGRESSED" if confirmed_reg else ("IMPROVED" if confirmed_imp else "UNCHANGED")
        if confirmed_reg:
            regressions.append(f"{name}: {bm:.2f} -> {cm:.2f} ns/op ({delta_pct:+.1f}%, p={pval:.4f})")
        case_rows.append(
            {
                "name": name,
                "base_ns": bm,
                "cand_ns": cm,
                "delta_pct": delta_pct,
                "p_value": pval,
                "ci_low_pct": ci_lo,
                "ci_high_pct": ci_hi,
                "status": status,
            }
        )

    base_pairs = {p["name"]: p for p in base.get("derived_pairs", [])}
    cand_pairs = {p["name"]: p for p in cand.get("derived_pairs", [])}
    pair_rows: list[dict[str, Any]] = []
    for name in sorted(base_pairs.keys() & cand_pairs.keys()):
        bp, cp = base_pairs[name], cand_pairs[name]
        bratio = float(bp["ratio"])
        cratio = float(cp["ratio"])
        rdelta = ((cratio - bratio) / bratio) * 100.0 if bratio > 0 else 0.0
        reg = rdelta > max_ratio_regression_pct and cratio > 1.2
        if reg:
            regressions.append(f"derived {name}: ratio {bratio:.2f}x -> {cratio:.2f}x ({rdelta:+.1f}%)")
        pair_rows.append(
            {
                "name": name,
                "kind": cp["kind"],
                "base_ratio": bratio,
                "cand_ratio": cratio,
                "delta_pct": rdelta,
                "status": "REGRESSED" if reg else "OK",
            }
        )

    return case_rows, pair_rows, regressions


def cmd_compare(args: argparse.Namespace) -> int:
    base = json.loads(Path(args.baseline).read_text(encoding="utf-8"))
    cand = json.loads(Path(args.candidate).read_text(encoding="utf-8"))
    case_rows, pair_rows, regressions = compare_microarch_reports(
        base,
        cand,
        max_regression_pct=args.max_regression_pct,
        max_ratio_regression_pct=args.max_ratio_regression_pct,
    )
    print(f"{'Microarch Probe':<40} {'Base ns':>9} {'Cand ns':>9} {'Delta':>8} {'p-val':>8} {'Status':>10}")
    print("-" * 88)
    for r in case_rows:
        pv = f"{r['p_value']:.4f}" if r["p_value"] is not None else "n/a"
        print(
            f"{r['name']:<40} {r['base_ns']:>9.2f} {r['cand_ns']:>9.2f} "
            f"{r['delta_pct']:>+7.1f}% {pv:>8} {r['status']:>10}"
        )
    if pair_rows:
        print(f"\n{'Derived Cache/Branch Ratio':<42} {'Base':>7} {'Cand':>7} {'Delta':>8} {'Status':>10}")
        print("-" * 78)
        for p in pair_rows:
            print(
                f"{p['name']:<42} {p['base_ratio']:>6.2f}x {p['cand_ratio']:>6.2f}x "
                f"{p['delta_pct']:>+7.1f}% {p['status']:>10}"
            )
    if regressions:
        print(f"\nCONFIRMED MICROARCH REGRESSIONS ({len(regressions)}):", file=sys.stderr)
        for reg in regressions:
            print(f"  - {reg}", file=sys.stderr)
        return 1
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    sp = sub.add_parser("static", help="Cross-arch I-cache, branch density, spill, and LLVM-MCA analyzer")
    src_g = sp.add_mutually_exclusive_group(required=True)
    src_g.add_argument("--binary", type=Path, help="Compiled native binary to disassemble")
    src_g.add_argument("--disasm", type=Path, help="Pre-generated objdump disassembly text file")
    sp.add_argument("--arch", choices=("auto", "x86_64", "aarch64"), default="auto")
    sp.add_argument("--cpu", choices=tuple(CPU_PRESETS.keys()), default=None)
    sp.add_argument(
        "--symbol-regex",
        default=r"handlers_|SlotStore|JumpTable|AccessList|verified_ops|FlatDb|PathTrie|BlockCache",
    )
    sp.add_argument("--max-symbols", type=int, default=80)
    sp.add_argument("--mca-limit", type=int, default=15)
    sp.add_argument("--no-mca", action="store_true")
    sp.add_argument("--json-out", type=Path, default=None)
    sp.add_argument("--write-baseline", type=Path, default=None)
    sp.add_argument("--baseline", type=Path, default=None)
    sp.add_argument("--max-icache-growth-pct", type=float, default=10.0)
    sp.set_defaults(func=cmd_static)

    xp = sub.add_parser("xctrace", help="Capture Apple Silicon hardware PMU via xcrun xctrace")
    xp.add_argument("--template", default="CPU Counters")
    xp.add_argument("--time-limit", default="5s")
    xp.add_argument("--json-out", type=Path, default=None)
    xp.add_argument("command", nargs=argparse.REMAINDER)
    xp.set_defaults(func=cmd_xctrace)

    cp = sub.add_parser("compare", help="Statistical A/B comparison of microarch JSON reports")
    cp.add_argument("baseline", type=Path)
    cp.add_argument("candidate", type=Path)
    cp.add_argument("--max-regression-pct", type=float, default=8.0)
    cp.add_argument("--max-ratio-regression-pct", type=float, default=15.0)
    cp.set_defaults(func=cmd_compare)

    args = ap.parse_args(argv)
    if args.cmd == "xctrace" and args.command and args.command[0] == "--":
        args.command = args.command[1:]
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
