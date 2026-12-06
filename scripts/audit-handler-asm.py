#!/usr/bin/env python3
"""Audit native dispatch handlers in a disassembled x86_64 or AArch64 binary.

`preserve_none` has no callee-saved registers, so a non-tail call inside a
handler forces LLVM to spill live handler arguments (frame, cursor, sp, gas,
t0..t3) around it. This script counts per-handler non-tail calls and stack
frame/spill instructions, and can gate regressions against a JSON baseline.

Usage:
    objdump -d --no-show-raw-insn zig-out/bin/guillotine-compare > /tmp/d.txt
    scripts/audit-handler-asm.py /tmp/d.txt [--arch auto|x86_64|aarch64] \
        [--all] [--tsv] [--write-baseline <path>] [--baseline <path>] [--max-dirty <N>]

Without --all only handlers that have a non-tail call or a stack frame are listed.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any

MODULES = (
    "handlers_arithmetic_synthetic",
    "handlers_arithmetic",
    "handlers_bitwise_synthetic",
    "handlers_bitwise",
    "handlers_comparison",
    "handlers_jump_synthetic",
    "handlers_jump",
    "handlers_memory_synthetic",
    "handlers_memory",
    "handlers_stack",
)

HEADER = re.compile(r"^[0-9a-fA-F]+\s+<(.+)>:$")

# x86_64 instruction patterns (AT&T and Intel syntax tolerant)
X86_CALL = re.compile(r"\bcall[ql]?\b\s+(.*)$")
X86_PUSH = re.compile(r"^push[ql]?\b")
X86_POP = re.compile(r"^pop[ql]?\b")
X86_SUB_RSP = re.compile(r"\bsubq?\s+(?:\$0x[0-9a-fA-F]+,\s*%rsp|rsp,\s*(?:0x)?[0-9a-fA-F]+)")

# AArch64 instruction patterns (non-tail bl/blr; tail calls b/br are clean)
A64_CALL = re.compile(r"\b(?:bl|blr)\b\s+(.*)$")
A64_SUB_SP = re.compile(r"\bsub\s+sp,\s*sp,\s*#")
A64_SPILL_STORE = re.compile(r"^(?:stp|str)\b.*\[\s*sp\b")
A64_SPILL_LOAD = re.compile(r"^(?:ldp|ldr)\b.*\[\s*sp\b")

TARGET = re.compile(r"<(.+)>")

A64_HINT = re.compile(r"\b(?:arm64|aarch64)\b|\b(?:stp|ldp|adrp|cbz|cbnz|blr)\b|,\s*sp\b")
X86_HINT = re.compile(r"\b(?:x86-64|x86_64)\b|%r(?:sp|bp|ax|bx|cx|dx|di|si|8|9|1[0-5])\b")


def module_of(symbol: str) -> str | None:
    for module in MODULES:
        if "instructions." + module + ".Handlers(" in symbol:
            return module
    return None


def short(symbol: str) -> str:
    """`a.b.Handlers(Frame(...)).name` -> `name`, keeping any trailing hash suffix."""
    return symbol.rsplit(").", 1)[-1]


def frame_kind(symbol: str) -> str:
    """Tell the fusion-on and fusion-off instantiations apart when both exist."""
    match = re.search(r"Frame\(([^)]*)", symbol)
    return match.group(1)[:24] if match else ""


def detect_arch(lines: list[str]) -> str:
    a64_score = 0
    x86_score = 0
    for line in lines[:4000]:
        if A64_HINT.search(line):
            a64_score += 1
        if X86_HINT.search(line):
            x86_score += 1
        if a64_score >= 20 or x86_score >= 20:
            break
    return "aarch64" if a64_score > x86_score else "x86_64"


def parse_disassembly(lines: list[str], arch: str = "auto") -> tuple[str, list[dict[str, Any]]]:
    resolved_arch = detect_arch(lines) if arch == "auto" else arch
    rows: list[dict[str, Any]] = []
    current: dict[str, Any] | None = None

    for raw in lines:
        line = raw.rstrip("\n")
        header = HEADER.match(line)
        if header:
            symbol = header.group(1).lstrip("_")
            module = module_of(symbol)
            current = None
            if module:
                current = {
                    "module": module,
                    "name": short(symbol),
                    "symbol": symbol,
                    "calls": 0,
                    "push": 0,
                    "pop": 0,
                    "sub": 0,
                    "insns": 0,
                    "targets": [],
                }
                rows.append(current)
            continue
        if current is None or "\t" not in line:
            continue
        # Strip leading address prefix (`  401000:\t...`) and optional raw-hex bytes column
        # (`d10103ff \tsub\tsp, sp, #0x40`), preserving mnemonic + operands even when tab-separated.
        after_addr = line.split("\t", 1)[1]
        if "\t" in after_addr:
            first, rest = after_addr.split("\t", 1)
            if re.fullmatch(r"[0-9a-fA-F ]+", first.strip()):
                after_addr = rest
        text = re.sub(r"\s+", " ", after_addr).strip()
        if not text:
            continue
        current["insns"] += 1

        if resolved_arch == "aarch64":
            call = A64_CALL.search(text)
            if call:
                current["calls"] += 1
                target = TARGET.search(call.group(1))
                current["targets"].append(target.group(1) if target else call.group(1))
            elif A64_SUB_SP.search(text):
                current["sub"] += 1
            elif A64_SPILL_STORE.search(text):
                current["push"] += 1
            elif A64_SPILL_LOAD.search(text):
                current["pop"] += 1
        else:
            call = X86_CALL.search(text)
            if call:
                current["calls"] += 1
                target = TARGET.search(call.group(1))
                current["targets"].append(target.group(1) if target else call.group(1))
            elif X86_PUSH.match(text):
                current["push"] += 1
            elif X86_POP.match(text):
                current["pop"] += 1
            elif X86_SUB_RSP.search(text):
                current["sub"] += 1

    rows.sort(key=lambda r: (r["module"], r["name"], r["symbol"]))
    return resolved_arch, rows


def row_key(row: dict[str, Any]) -> str:
    return f"{row['module']}::{row['name']}"


def build_baseline(arch: str, rows: list[dict[str, Any]]) -> dict[str, Any]:
    handlers: dict[str, dict[str, Any]] = {}
    for row in rows:
        key = row_key(row)
        spills = row["push"] + row["pop"] + row["sub"]
        entry = {
            "calls": row["calls"],
            "spills": spills,
            "dirty": bool(row["calls"] or spills),
        }
        # If multiple instantiations share module::name, record the max budget.
        prev = handlers.get(key)
        if prev is None:
            handlers[key] = entry
        else:
            handlers[key] = {
                "calls": max(prev["calls"], entry["calls"]),
                "spills": max(prev["spills"], entry["spills"]),
                "dirty": prev["dirty"] or entry["dirty"],
            }
    return {
        "schema_version": 1,
        "arch": arch,
        "dirty_handlers": sum(1 for v in handlers.values() if v["dirty"]),
        "handlers": handlers,
    }


def check_baseline(rows: list[dict[str, Any]], baseline: dict[str, Any]) -> list[str]:
    base_handlers: dict[str, dict[str, Any]] = baseline.get("handlers", {})
    regressions: list[str] = []
    for row in rows:
        key = row_key(row)
        spills = row["push"] + row["pop"] + row["sub"]
        dirty = bool(row["calls"] or spills)
        base = base_handlers.get(key)
        if base is None:
            if dirty:
                regressions.append(
                    f"NEW dirty handler {key}: calls={row['calls']} spills={spills}"
                )
            continue
        if not base.get("dirty", False) and dirty:
            regressions.append(
                f"REGRESSED clean->dirty {key}: calls={row['calls']} spills={spills}"
            )
        elif row["calls"] > int(base.get("calls", 0)):
            regressions.append(
                f"REGRESSED calls {key}: {base.get('calls', 0)} -> {row['calls']}"
            )
        elif spills > int(base.get("spills", 0)):
            regressions.append(
                f"REGRESSED spills {key}: {base.get('spills', 0)} -> {spills}"
            )
    return regressions


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("disasm", type=Path, help="Disassembly file from objdump -d --no-show-raw-insn")
    ap.add_argument("--arch", choices=("auto", "x86_64", "aarch64"), default="auto")
    ap.add_argument("--all", action="store_true", help="List clean handlers too")
    ap.add_argument("--tsv", action="store_true", help="Tab-separated output")
    ap.add_argument("--write-baseline", type=Path, default=None, help="Write JSON spill baseline")
    ap.add_argument("--baseline", type=Path, default=None, help="Fail if spills/calls regress vs JSON baseline")
    ap.add_argument("--max-dirty", type=int, default=None, help="Fail if total dirty handlers exceeds N")
    args = ap.parse_args(argv)

    lines = args.disasm.read_text(encoding="utf-8", errors="replace").splitlines()
    arch, rows = parse_disassembly(lines, arch=args.arch)

    total = {"handlers": 0, "calls": 0, "push": 0, "pop": 0, "sub": 0, "dirty": 0}
    for row in rows:
        total["handlers"] += 1
        for key in ("calls", "push", "pop", "sub"):
            total[key] += row[key]
        dirty = bool(row["calls"] or row["push"] or row["pop"] or row["sub"])
        if dirty:
            total["dirty"] += 1
        if not (dirty or args.all):
            continue
        targets = sorted(set(t.rsplit(".", 1)[-1][:40] for t in row["targets"]))
        if args.tsv:
            print(
                "\t".join(
                    [
                        row["module"],
                        row["name"],
                        str(row["calls"]),
                        str(row["push"]),
                        str(row["pop"]),
                        str(row["sub"]),
                        str(row["insns"]),
                        ",".join(targets),
                    ]
                )
            )
        else:
            spill_lbl = "stsp" if arch == "aarch64" else "push"
            reload_lbl = "ldsp" if arch == "aarch64" else "pop"
            sub_lbl = "subsp" if arch == "aarch64" else "subrsp"
            print(
                "%-30s %-34s call=%-2d %s=%-2d %s=%-2d %s=%-2d insns=%-4d %s"
                % (
                    row["module"],
                    row["name"][:34],
                    row["calls"],
                    spill_lbl,
                    row["push"],
                    reload_lbl,
                    row["pop"],
                    sub_lbl,
                    row["sub"],
                    row["insns"],
                    ",".join(targets),
                )
            )

    print(
        "TOTAL arch=%(arch)s handlers=%(handlers)d with_call_or_frame=%(dirty)d call=%(calls)d push=%(push)d pop=%(pop)d sub=%(sub)d"
        % {"arch": arch, **total}
    )

    if args.write_baseline is not None:
        args.write_baseline.parent.mkdir(parents=True, exist_ok=True)
        args.write_baseline.write_text(
            json.dumps(build_baseline(arch, rows), indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )

    exit_code = 0
    if args.max_dirty is not None and total["dirty"] > args.max_dirty:
        sys.stderr.write(
            f"audit-handler-asm: dirty handler count {total['dirty']} exceeds --max-dirty={args.max_dirty}\n"
        )
        exit_code = 1

    if args.baseline is not None:
        base_data = json.loads(args.baseline.read_text(encoding="utf-8"))
        regressions = check_baseline(rows, base_data)
        for msg in regressions:
            sys.stderr.write(f"audit-handler-asm: {msg}\n")
        if regressions:
            exit_code = 1

    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
