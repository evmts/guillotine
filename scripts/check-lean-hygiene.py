#!/usr/bin/env python3
"""Comment- and string-aware Lean 4 proof hygiene linter for verify/lean/.

Run from the repository root:

    python3 scripts/check-lean-hygiene.py
    python3 scripts/check-lean-hygiene.py --stats

Replaces fragile `grep -rnw sorry` checks (which broke on doc comments) while
blocking real proof-soundness bypasses across every tracked Lean 4 module:
`sorry`, `admit`, `axiom`, `native_decide`, and `implemented_by`.
"""

from __future__ import annotations

import argparse
import dataclasses
import pathlib
import re
import sys
from typing import List, Sequence, Tuple

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent

RULES: Sequence[Tuple[str, re.Pattern[str], str]] = (
    ("sorry", re.compile(r"\bsorry\b"), "close the proof; `sorry` is forbidden"),
    ("admit", re.compile(r"\badmit\b"), "close the proof; `admit` is forbidden"),
    (
        "axiom",
        re.compile(r"^\s*(?:private\s+|protected\s+)?axiom\b"),
        "prove the claim instead of declaring an unproved `axiom`",
    ),
    (
        "native_decide",
        re.compile(r"\bnative_decide\b"),
        "use kernel-checked `decide` instead of trusting compiler execution via `native_decide`",
    ),
    (
        "implemented_by",
        re.compile(r"\bimplemented_by\b"),
        "remove `@[implemented_by]` override from verified Lean modules",
    ),
)


@dataclasses.dataclass(frozen=True)
class Finding:
    path: str
    line: int
    rule: str
    message: str


def strip_lean_comments_and_strings(text: str) -> str:
    """Strip nested `/- ... -/` block comments, `--` line comments, and strings while keeping newlines."""
    out: List[str] = []
    i = 0
    n = len(text)
    depth = 0
    while i < n:
        c = text[i]
        two = text[i : i + 2]
        if depth == 0 and two == "--":
            end = text.find("\n", i)
            end = n if end == -1 else end
            out.append(" " * (end - i))
            i = end
        elif two == "/-":
            depth += 1
            out.append("  ")
            i += 2
        elif depth > 0 and two == "-/":
            depth -= 1
            out.append("  ")
            i += 2
        elif depth > 0:
            out.append("\n" if c == "\n" else " ")
            i += 1
        elif c == '"':
            out.append('"')
            i += 1
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                else:
                    out.append("\n" if text[i] == "\n" else " ")
                    i += 1
            if i < n:
                out.append('"')
                i += 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def scan_lean_text(rel_posix: str, raw: str) -> List[Finding]:
    clean = strip_lean_comments_and_strings(raw)
    findings: List[Finding] = []
    for line_no, line in enumerate(clean.splitlines(), 1):
        for rule, pat, advice in RULES:
            if pat.search(line):
                findings.append(
                    Finding(
                        path=rel_posix,
                        line=line_no,
                        rule=rule,
                        message=f"{advice} (line: `{line.strip()}`)",
                    )
                )
    return findings


def scan_repo(repo_root: pathlib.Path = REPO_ROOT) -> Tuple[int, List[Finding]]:
    lean_root = repo_root / "verify" / "lean"
    findings: List[Finding] = []
    scanned = 0
    for path in sorted(lean_root.rglob("*.lean")):
        if ".lake" in path.parts:
            continue
        scanned += 1
        rel_posix = path.relative_to(repo_root).as_posix()
        raw = path.read_text(encoding="utf-8")
        findings.extend(scan_lean_text(rel_posix, raw))
    return scanned, findings


def main(argv: Sequence[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Comment-aware Lean 4 proof hygiene linter")
    ap.add_argument("--stats", action="store_true", help="Print scan statistics")
    ap.add_argument("--root", type=pathlib.Path, default=REPO_ROOT, help="Repository root")
    args = ap.parse_args(argv)

    scanned, findings = scan_repo(args.root)
    if findings:
        for f in findings:
            print(f"{f.path}:{f.line}: [{f.rule}] {f.message}", file=sys.stderr)
        print(
            f"lean-hygiene: FAILED ({len(findings)} violation(s) across {scanned} Lean files)",
            file=sys.stderr,
        )
        return 1
    if args.stats:
        print(f"lean-hygiene: OK ({scanned} Lean files, 0 sorry/admit/axiom/native_decide/implemented_by)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
