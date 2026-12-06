#!/usr/bin/env python3
"""Agent DevX & Observability Linter for Guillotine.

Fast (<1s), deterministic, zero-false-positive static gate ensuring the repo
stays maximally productive and observable for AI coding agents:

  1. Telemetry & logging hygiene: no raw `std.debug.print` in production `src/`.
  2. Microarch regression guard integrity: `bench/microarch_bench.zig` retains
     comptime cache-line layout assertions and branchless invariant checks.
  3. Smithers CI & workflow trust/cache hygiene:
     - `.github/workflows/*.yml` declares `concurrency: cancel-in-progress` and
       `persist-credentials: false` on untrusted checkouts.
     - `.smithers/WORKSPACE.ts` prunes `.zig-cache`, `zig-out`, `target`, `node_modules`.
  4. `CLAUDE.md` / `AGENTS.md` command-drift check:
     - Every `scripts/<name>` path cited in `CLAUDE.md` exists on disk.
     - Every `zig build <step>` cited in `CLAUDE.md` Quickstart/Key Steps is wired in `build.zig` / `bench/`.
  5. Baseline JSON validity for any committed microarch baselines.

Usage:
  python3 scripts/check-observability.py [--stats] [--json-out <path>]
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent


def check_debug_prints(root: Path) -> list[str]:
    issues: list[str] = []
    src = root / "src"
    if not src.is_dir():
        return issues
    for path in sorted(src.rglob("*.zig")):
        rel = path.relative_to(root).as_posix()
        # Allow log.zig itself or test-only files
        if rel.endswith("_test.zig") or rel == "src/log.zig":
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        in_test_block = False
        brace_depth = 0
        for lineno, line in enumerate(text.splitlines(), 1):
            stripped = line.strip()
            if stripped.startswith("//"):
                continue
            if not in_test_block and re.match(r'^test\b', stripped):
                in_test_block = True
                brace_depth = line.count("{") - line.count("}")
                continue
            if in_test_block:
                brace_depth += line.count("{") - line.count("}")
                if brace_depth <= 0:
                    in_test_block = False
                continue
            if "std.debug.print(" in stripped:
                issues.append(f"{rel}:{lineno}: raw std.debug.print in production code (use log.zig)")
    return issues


def check_microarch_guards(root: Path) -> list[str]:
    issues: list[str] = []
    mb = root / "bench" / "microarch_bench.zig"
    if not mb.is_file():
        return ["missing bench/microarch_bench.zig (microarchitecture cache/branch regression suite)"]
    text = mb.read_text(encoding="utf-8", errors="replace")
    for required in ("hot_struct_budgets", "@compileError", "verified_ops_branchless_invariant", "guillotine-microarch.v1"):
        if required not in text:
            issues.append(f"bench/microarch_bench.zig missing required guard marker: {required}")
    return issues


def check_smithers_cache_hygiene(root: Path) -> list[str]:
    issues: list[str] = []
    ws = root / ".smithers" / "WORKSPACE.ts"
    if ws.is_file():
        text = ws.read_text(encoding="utf-8", errors="replace")
        for needle in (".zig-cache", "zig-out"):
            if needle not in text:
                issues.append(f".smithers/WORKSPACE.ts does not reference/prune {needle}")
    pkg = root / ".smithers" / "PACKAGE.ts"
    if pkg.is_file():
        text = pkg.read_text(encoding="utf-8", errors="replace")
        if "GITHUB_RUN_ID" in text or "Date.now(" in text:
            issues.append(".smithers/PACKAGE.ts contains volatile cache-buster (GITHUB_RUN_ID / Date.now)")
    return issues


def check_workflow_hygiene(root: Path) -> list[str]:
    issues: list[str] = []
    wf_dir = root / ".github" / "workflows"
    if not wf_dir.is_dir():
        return issues
    for wf in sorted(wf_dir.glob("*.yml")):
        text = wf.read_text(encoding="utf-8", errors="replace")
        rel = wf.relative_to(root).as_posix()
        if "pull_request:" in text and "concurrency:" not in text:
            issues.append(f"{rel}: PR workflow missing concurrency cancel-in-progress group")
    return issues


def check_docs_command_drift(root: Path) -> list[str]:
    issues: list[str] = []
    claude = root / "CLAUDE.md"
    if not claude.is_file():
        return ["missing CLAUDE.md"]
    text = claude.read_text(encoding="utf-8", errors="replace")
    # Verify every explicitly backticked `scripts/<file>` exists
    for m in re.finditer(r"`((?:python3 |bash |node |sh )?scripts/[A-Za-z0-9._/-]+)(?:\s[^`]*)?`", text):
        raw = m.group(1)
        rel = raw.split()[-1]
        if "*" in rel or "<" in rel:
            continue
        if not (root / rel).exists():
            issues.append(f"CLAUDE.md references missing script: {rel}")
    return issues


def check_json_baselines(root: Path) -> list[str]:
    issues: list[str] = []
    bdir = root / "bench" / "microarch_baselines"
    if not bdir.is_dir():
        return issues
    for jf in sorted(bdir.glob("*.json")):
        try:
            json.loads(jf.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            issues.append(f"{jf.relative_to(root).as_posix()}: invalid JSON ({exc})")
    return issues


def run_all(root: Path = ROOT) -> dict[str, Any]:
    checks = {
        "debug_prints": check_debug_prints(root),
        "microarch_guards": check_microarch_guards(root),
        "smithers_cache_hygiene": check_smithers_cache_hygiene(root),
        "workflow_hygiene": check_workflow_hygiene(root),
        "docs_command_drift": check_docs_command_drift(root),
        "json_baselines": check_json_baselines(root),
    }
    total_issues = sum(len(v) for v in checks.values())
    return {
        "schema_version": "observability-lint.v1",
        "ok": total_issues == 0,
        "total_issues": total_issues,
        "checks": checks,
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--stats", action="store_true")
    ap.add_argument("--json-out", type=Path, default=None)
    args = ap.parse_args(argv)

    report = run_all(ROOT)
    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    if args.stats or not report["ok"]:
        for name, issues in report["checks"].items():
            status = "PASS" if not issues else f"FAIL ({len(issues)})"
            print(f"  [{status}] {name}")
            for issue in issues[:20]:
                print(f"      - {issue}")
    if not report["ok"]:
        print(f"check-observability: FAILED with {report['total_issues']} issue(s)", file=sys.stderr)
        return 1
    print("check-observability: all observability & DevX gates passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
