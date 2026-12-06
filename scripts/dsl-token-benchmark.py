#!/usr/bin/env python3
"""
Measure exact o200k_base token counts and line counts comparing a baseline Git ref
(default: 2069753b9d731dd85c0d311c8f867c23d2fc52ec, origin/main) against the current
Guillotine Zig DSL working tree for every migrated file.

Separates production code (everything before the first `// === TESTS` banner or
top-level `test ` block) from test helpers/fixtures so inline test harnesses do
not dilute handler/kernel density measurements.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

HANDLER_FILES = [
    "src/instructions/handlers_arithmetic.zig",
    "src/instructions/handlers_comparison.zig",
    "src/instructions/handlers_bitwise.zig",
    "src/instructions/handlers_stack.zig",
    "src/instructions/handlers_jump.zig",
    "src/instructions/handlers_arithmetic_synthetic.zig",
    "src/instructions/handlers_bitwise_synthetic.zig",
    "src/instructions/handlers_jump_synthetic.zig",
    "src/instructions/handlers_memory_synthetic.zig",
    "src/instructions/handlers_advanced_synthetic.zig",
]

KERNEL_FILES = [
    "src/core/verified_ops.zig",
    "src/instructions/fused_limb_ops.zig",
]

SPLIT_RE = re.compile(r"^(?://\s*={3,}.*TESTS|test\b)", re.MULTILINE | re.IGNORECASE)


def prod_slice(src: str) -> str:
    m = SPLIT_RE.search(src)
    return src[: m.start()] if m else src


def code_only(src: str) -> str:
    return "\n".join(l for l in src.splitlines() if l.strip() and not l.lstrip().startswith("//"))


def git_show(ref: str, path: str) -> str:
    return subprocess.check_output(["git", "show", f"{ref}:{path}"], text=True)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", default="2069753b9d731dd85c0d311c8f867c23d2fc52ec")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    try:
        import tiktoken  # type: ignore
    except ImportError:
        sys.exit("tiktoken is required (`pip install tiktoken` or `uv run --with tiktoken`)")

    enc = tiktoken.get_encoding("o200k_base")

    def measure(files: list[str]) -> list[dict]:
        rows = []
        for rel in files:
            base_src = prod_slice(git_show(args.base, rel))
            dsl_src = prod_slice(Path(rel).read_text())
            bp = len(enc.encode(base_src, disallowed_special=()))
            dp = len(enc.encode(dsl_src, disallowed_special=()))
            cb = len(enc.encode(code_only(base_src), disallowed_special=()))
            cd = len(enc.encode(code_only(dsl_src), disallowed_special=()))
            rows.append(
                {
                    "file": rel,
                    "base_prod_tokens": bp,
                    "dsl_prod_tokens": dp,
                    "prod_delta_pct": round((dp - bp) * 100.0 / bp, 1) if bp else 0.0,
                    "base_code_tokens": cb,
                    "dsl_code_tokens": cd,
                    "code_delta_pct": round((cd - cb) * 100.0 / cb, 1) if cb else 0.0,
                    "base_prod_lines": base_src.count("\n"),
                    "dsl_prod_lines": dsl_src.count("\n"),
                }
            )
        return rows

    h_rows = measure(HANDLER_FILES)
    k_rows = measure(KERNEL_FILES)

    def subtotal(rows: list[dict]) -> dict:
        bp = sum(r["base_prod_tokens"] for r in rows)
        dp = sum(r["dsl_prod_tokens"] for r in rows)
        cb = sum(r["base_code_tokens"] for r in rows)
        cd = sum(r["dsl_code_tokens"] for r in rows)
        bl = sum(r["base_prod_lines"] for r in rows)
        dl = sum(r["dsl_prod_lines"] for r in rows)
        return {
            "base_prod_tokens": bp,
            "dsl_prod_tokens": dp,
            "prod_delta_pct": round((dp - bp) * 100.0 / bp, 1) if bp else 0.0,
            "base_code_tokens": cb,
            "dsl_code_tokens": cd,
            "code_delta_pct": round((cd - cb) * 100.0 / cb, 1) if cb else 0.0,
            "base_prod_lines": bl,
            "dsl_prod_lines": dl,
        }

    h_tot = subtotal(h_rows)
    k_tot = subtotal(k_rows)
    all_tot = subtotal(h_rows + k_rows)

    if args.json:
        print(
            json.dumps(
                {
                    "encoding": "o200k_base",
                    "base_ref": args.base,
                    "handlers_subtotal": h_tot,
                    "kernels_subtotal": k_tot,
                    "combined_total": all_tot,
                    "handlers": h_rows,
                    "kernels": k_rows,
                },
                indent=2,
            )
        )
        return

    print(f"{'File':<50} {'BaseProd':>8} {'DSLProd':>8} {'Delta':>7} {'CodeDelta':>9} {'Lines':>11}")
    print("-" * 100)
    for r in h_rows:
        print(
            f"{r['file']:<50} {r['base_prod_tokens']:>8,} {r['dsl_prod_tokens']:>8,} "
            f"{r['prod_delta_pct']:>+6.1f}% {r['code_delta_pct']:>+8.1f}% "
            f"{r['base_prod_lines']:>5}->{r['dsl_prod_lines']:<5}"
        )
    print("-" * 100)
    print(
        f"{'HANDLERS SUBTOTAL (10 files)':<50} {h_tot['base_prod_tokens']:>8,} {h_tot['dsl_prod_tokens']:>8,} "
        f"{h_tot['prod_delta_pct']:>+6.1f}% {h_tot['code_delta_pct']:>+8.1f}% "
        f"{h_tot['base_prod_lines']:>5}->{h_tot['dsl_prod_lines']:<5}"
    )
    print("-" * 100)
    for r in k_rows:
        print(
            f"{r['file']:<50} {r['base_prod_tokens']:>8,} {r['dsl_prod_tokens']:>8,} "
            f"{r['prod_delta_pct']:>+6.1f}% {r['code_delta_pct']:>+8.1f}% "
            f"{r['base_prod_lines']:>5}->{r['dsl_prod_lines']:<5}"
        )
    print("-" * 100)
    print(
        f"{'KERNELS SUBTOTAL (+118 SMT proofs & 4 brands)':<50} {k_tot['base_prod_tokens']:>8,} {k_tot['dsl_prod_tokens']:>8,} "
        f"{k_tot['prod_delta_pct']:>+6.1f}% {k_tot['code_delta_pct']:>+8.1f}% "
        f"{k_tot['base_prod_lines']:>5}->{k_tot['dsl_prod_lines']:<5}"
    )
    print("=" * 100)
    print(
        f"{'COMBINED TOTAL (12 files)':<50} {all_tot['base_prod_tokens']:>8,} {all_tot['dsl_prod_tokens']:>8,} "
        f"{all_tot['prod_delta_pct']:>+6.1f}% {all_tot['code_delta_pct']:>+8.1f}% "
        f"{all_tot['base_prod_lines']:>5}->{all_tot['dsl_prod_lines']:<5}"
    )


if __name__ == "__main__":
    main()
