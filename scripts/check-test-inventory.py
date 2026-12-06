#!/usr/bin/env python3
"""Fail when any test/**/*.zig file is orphaned (not reachable from the build graph).

Companion to scripts/check-unit-test-inventory.py (which covers src/**/*.zig).
Walks active (non-commented) Zig imports and build.zig / bench/bench_step.zig
source references, plus the auto-discovered test/evm/opcodes/*.zig directory,
and fails if any .zig file under test/ is unreachable or if any active @import
inside test/ points to a missing file.

Usage:
    python3 scripts/check-test-inventory.py
    python3 scripts/check-test-inventory.py --stats
"""

from __future__ import annotations

import argparse
import pathlib
import re
import sys

BUILD_ROOT_FILES = ("build.zig", "bench/bench_step.zig")
AUTO_DISCOVERED_DIRS = ("test/evm/opcodes",)
# Keep empty: repair or delete rotted test files rather than parking them here.
ALLOWLIST: dict[str, str] = {}

IMPORT_RE = re.compile(r'@import\s*\(\s*"([^"\n]+\.zig)"\s*\)')
STRING_PATH_RE = re.compile(r'"((?:test|src|bench|specs)/[^"\n]+\.zig)"')


def strip_line_comments(text: str) -> str:
    """Strip Zig // line comments while preserving string literals."""
    out: list[str] = []
    for line in text.splitlines():
        in_str = False
        escaped = False
        cut = len(line)
        for idx, ch in enumerate(line):
            if escaped:
                escaped = False
                continue
            if ch == "\\" and in_str:
                escaped = True
                continue
            if ch == '"':
                in_str = not in_str
            elif not in_str and ch == "/" and idx + 1 < len(line) and line[idx + 1] == "/":
                cut = idx
                break
        out.append(line[:cut])
    return "\n".join(out)


def check_repo(root: pathlib.Path) -> tuple[int, int, list[str], list[str]]:
    """Return (total_files, reachable_files, orphans, broken_imports)."""
    root_resolved = root.resolve()
    test_dir = root_resolved / "test"
    if not test_dir.is_dir():
        return (0, 0, [], [])

    all_test_files = sorted(
        p.relative_to(root_resolved).as_posix()
        for p in test_dir.rglob("*.zig")
        if not any(part in (".zig-cache", "zig-out") for part in p.parts)
    )
    all_test_set = set(all_test_files)

    seeds: list[str] = []
    for rel in BUILD_ROOT_FILES:
        if (root_resolved / rel).is_file():
            seeds.append(rel)
    for rel_dir in AUTO_DISCOVERED_DIRS:
        d = root_resolved / rel_dir
        if d.is_dir():
            for p in sorted(d.glob("*.zig")):
                seeds.append(p.relative_to(root_resolved).as_posix())

    visited: set[str] = set()
    broken_imports: list[str] = []
    queue = list(seeds)

    while queue:
        cur = queue.pop()
        if cur in visited:
            continue
        visited.add(cur)
        cur_path = root_resolved / cur
        if not cur_path.is_file():
            continue
        cleaned = strip_line_comments(cur_path.read_text(encoding="utf-8", errors="replace"))

        for match in IMPORT_RE.finditer(cleaned):
            target = (cur_path.parent / match.group(1)).resolve()
            try:
                rel_target = target.relative_to(root_resolved).as_posix()
            except ValueError:
                continue
            if not target.is_file():
                if cur.startswith("test/"):
                    broken_imports.append(f"{cur}: broken @import({match.group(1)!r})")
                continue
            if rel_target not in visited:
                queue.append(rel_target)

        if cur in BUILD_ROOT_FILES:
            for match in STRING_PATH_RE.finditer(cleaned):
                rel_target = match.group(1)
                if (root_resolved / rel_target).is_file() and rel_target not in visited:
                    queue.append(rel_target)

    orphans = [f for f in all_test_files if f not in visited and f not in ALLOWLIST]
    reachable = len(all_test_set & visited)
    return (len(all_test_files), reachable, orphans, sorted(broken_imports))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify every test/**/*.zig file is wired into the build graph.")
    parser.add_argument("--root", type=pathlib.Path, default=pathlib.Path("."), help="Repository root directory")
    parser.add_argument("--stats", action="store_true", help="Print summary statistics on success")
    args = parser.parse_args(argv)

    total, reachable, orphans, broken = check_repo(args.root)
    if broken:
        for item in broken:
            print(f"error: {item}", file=sys.stderr)
    if orphans:
        print(f"error: {len(orphans)} orphaned test file(s) not wired into build.zig / test roots:", file=sys.stderr)
        for item in orphans:
            print(f"  - {item}", file=sys.stderr)
        print("Fix: wire into test/integration.zig (or a build.zig test step) or delete dead files.", file=sys.stderr)
    if broken or orphans:
        return 1
    if args.stats or True:
        print(f"test-inventory: OK ({reachable}/{total} test/**/*.zig files reachable from build graph, 0 orphans)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
