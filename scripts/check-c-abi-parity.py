#!/usr/bin/env python3
"""Verify 1-to-1 symbol parity between Zig C ABI exports and public C headers.

Run from the repository root:

    python3 scripts/check-c-abi-parity.py
    python3 scripts/check-c-abi-parity.py --stats

Prevents ABI drift where a Zig `export fn` is added, renamed, or deleted without
updating `sdks/c/include/guillotine.h` or `sdks/c/include/evmc_guillotine.h`.
"""

from __future__ import annotations

import argparse
import pathlib
import re
import sys
from typing import Dict, List, Sequence, Set, Tuple

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent

EXPORT_FN_RE = re.compile(r"^\s*(?:pub\s+)?export\s+fn\s+([A-Za-z_]\w*)\s*\(", re.M)

HEADER_GROUPS: Sequence[Tuple[str, Sequence[str], str]] = (
    (
        "guillotine_ffi",
        (
            "src/evm_c_api.zig",
            "src/evm_c_api_block.zig",
            "src/evm_c_api_chains.zig",
            "src/bytecode/bytecode_c.zig",
        ),
        "sdks/c/include/guillotine.h",
    ),
    (
        "guillotine_evmc",
        ("src/evmc_c_api.zig",),
        "sdks/c/include/evmc_guillotine.h",
    ),
)


def strip_c_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S)
    text = re.sub(r"//[^\n]*", " ", text)
    return text


def extract_zig_exports(text: str) -> Set[str]:
    return set(EXPORT_FN_RE.findall(text))


def extract_header_functions(text: str, prefixes: Sequence[str]) -> Set[str]:
    clean = strip_c_comments(text)
    found: Set[str] = set()
    for m in re.finditer(r"\b([A-Za-z_]\w*)\s*\(", clean):
        name = m.group(1)
        if any(name.startswith(p) for p in prefixes):
            found.add(name)
    return found


def check_pair(
    zig_texts: Dict[str, str],
    header_path: str,
    header_text: str,
    prefixes: Sequence[str],
) -> Tuple[int, List[str]]:
    exported: Set[str] = set()
    for text in zig_texts.values():
        exported |= extract_zig_exports(text)

    declared = extract_header_functions(header_text, prefixes)
    errors: List[str] = []
    for sym in sorted(exported - declared):
        errors.append(
            f"{header_path}: missing declaration for Zig `export fn {sym}`; "
            "declare it in the header or make the Zig function non-exported"
        )
    for sym in sorted(declared - exported):
        errors.append(
            f"{header_path}: declared C symbol `{sym}` has no matching Zig `export fn` implementation"
        )
    return len(exported), errors


def check_repo(repo_root: pathlib.Path = REPO_ROOT) -> Tuple[Dict[str, int], List[str]]:
    counts: Dict[str, int] = {}
    errors: List[str] = []
    prefix_map = {
        "guillotine_ffi": ("guillotine_", "evm_bytecode_", "evm_dispatch_"),
        "guillotine_evmc": ("evmc_create_guillotine", "guillotine_evmc_"),
    }
    for group, zig_files, header_rel in HEADER_GROUPS:
        zig_texts = {
            rel: (repo_root / rel).read_text(encoding="utf-8")
            for rel in zig_files
        }
        header_text = (repo_root / header_rel).read_text(encoding="utf-8")
        n, group_errors = check_pair(zig_texts, header_rel, header_text, prefix_map[group])
        counts[group] = n
        errors.extend(group_errors)
    return counts, errors


def main(argv: Sequence[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Check Zig export fn <-> C header parity")
    ap.add_argument("--stats", action="store_true", help="Print verified symbol counts")
    ap.add_argument("--root", type=pathlib.Path, default=REPO_ROOT, help="Repository root")
    args = ap.parse_args(argv)

    counts, errors = check_repo(args.root)
    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        print(f"c-abi-parity: FAILED ({len(errors)} mismatch(es))", file=sys.stderr)
        return 1
    if args.stats:
        summary = ", ".join(f"{k}={v}" for k, v in counts.items())
        print(f"c-abi-parity: OK ({summary} exported C symbols matched)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
