#!/usr/bin/env python3
"""Comment- and string-aware Lean 4 proof hygiene linter for verify/lean/.

Run from the repository root:

    python3 scripts/check-lean-hygiene.py
    python3 scripts/check-lean-hygiene.py --stats

Enforces the Trail of Bits `writing-lean-proofs` soundness & hygiene rules
across every tracked Lean 4 module:
  - Forbids `sorry`, `admit`, `axiom`, `native_decide`, `decide +native`,
    `bv_decide`, and `@[implemented_by]`.
  - Forbids unscoped `set_option` for resource/linter/debug options in
    hand-authored Lean files (`maxHeartbeats`, `maxRecDepth`, `linter.*`,
    `trace.*`, `pp.*`, `profiler`, `debug.*`, `exponentiation.threshold`).
  - Requires an adjacent `--` comment on any scoped `maxHeartbeats` or
    `maxRecDepth` override in hand-authored files.
  - Forbids stray `#check` / `#print` / `#eval` / `#reduce` / `#whnf`
    commands in library files.
  - Verifies that every `GuillotineVerify/*.lean` and `GuillotineSpec/*.lean`
    module is imported by `GuillotineLint/AxiomCheck.lean`, that `lakefile.toml`
    builds root audit modules (`GuillotineZean`, `GuillotineEthLib`,
    `GuillotineLint`), and that `.agents/skills/writing-lean-proofs` and
    `skills/writing-lean-proofs` remain byte-identical.
"""

from __future__ import annotations

import argparse
import dataclasses
import pathlib
import re
import sys
from typing import List, Sequence, Tuple

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent

SOUNDNESS_RULES: Sequence[Tuple[str, re.Pattern[str], str]] = (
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
        "decide_native",
        re.compile(r"\bdecide\s*\+\s*native\b"),
        "use kernel-checked `decide` instead of `decide +native`",
    ),
    (
        "bv_decide",
        re.compile(r"\bbv_decide\b"),
        "use pure kernel BitVec/omega proofs instead of `bv_decide` (avoids SAT/native axioms)",
    ),
    (
        "implemented_by",
        re.compile(r"\bimplemented_by\b"),
        "remove `@[implemented_by]` override from verified Lean modules",
    ),
)

UNSCOPED_OPTION_RE = re.compile(
    r"^\s*set_option\s+(maxHeartbeats|maxRecDepth|linter\.\S+|trace\.\S+|pp\.\S+|profiler|debug\.\S+|exponentiation\.threshold)\b"
)
SCOPED_IN_RE = re.compile(r"\bin\s*$")
SCOPED_BUDGET_RE = re.compile(
    r"^\s*set_option\s+(maxHeartbeats|maxRecDepth)\b.*\bin\s*$"
)
STRAY_HASH_RE = re.compile(r"^\s*#(?:check|check_failure|print|eval|reduce|whnf)\b")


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


def _has_adjacent_comment(raw_lines: Sequence[str], line_idx_0: int) -> bool:
    for neighbor in (line_idx_0 - 1, line_idx_0 + 1):
        if 0 <= neighbor < len(raw_lines):
            stripped = raw_lines[neighbor].strip()
            if stripped.startswith("--") or stripped.startswith("/--") or stripped.startswith("/-"):
                return True
    return False


def scan_lean_text(rel_posix: str, raw: str) -> List[Finding]:
    clean = strip_lean_comments_and_strings(raw)
    clean_lines = clean.splitlines()
    raw_lines = raw.splitlines()
    is_generated = rel_posix.endswith("/Generated.lean")
    is_lint_pkg = "/GuillotineLint/" in rel_posix or rel_posix.endswith("/GuillotineLint.lean")
    findings: List[Finding] = []

    for line_no, line in enumerate(clean_lines, 1):
        for rule, pat, advice in SOUNDNESS_RULES:
            if pat.search(line):
                findings.append(
                    Finding(
                        path=rel_posix,
                        line=line_no,
                        rule=rule,
                        message=f"{advice} (line: `{line.strip()}`)",
                    )
                )

        if not is_generated:
            m_opt = UNSCOPED_OPTION_RE.search(line)
            if m_opt and not SCOPED_IN_RE.search(line):
                findings.append(
                    Finding(
                        path=rel_posix,
                        line=line_no,
                        rule="unscoped_set_option",
                        message=(
                            f"unscoped `set_option {m_opt.group(1)}` is forbidden; "
                            f"remove it or scope with `in` on a single declaration "
                            f"(line: `{line.strip()}`)"
                        ),
                    )
                )
            elif SCOPED_BUDGET_RE.search(line):
                if not _has_adjacent_comment(raw_lines, line_no - 1):
                    findings.append(
                        Finding(
                            path=rel_posix,
                            line=line_no,
                            rule="undocumented_budget",
                            message=(
                                "scoped `maxHeartbeats` / `maxRecDepth` override requires an "
                                "adjacent `--` comment explaining why and the measured budget "
                                f"(line: `{line.strip()}`)"
                            ),
                        )
                    )

            if not is_lint_pkg and STRAY_HASH_RE.search(line):
                findings.append(
                    Finding(
                        path=rel_posix,
                        line=line_no,
                        rule="stray_hash_command",
                        message=f"remove stray debugging `#`-command from library module (line: `{line.strip()}`)",
                    )
                )

    return findings


def check_repo_structure(repo_root: pathlib.Path) -> List[Finding]:
    findings: List[Finding] = []
    lean_root = repo_root / "verify" / "lean"

    # 1. Verify AxiomCheck.lean imports every GuillotineVerify and GuillotineSpec module
    axiom_check = lean_root / "GuillotineLint" / "AxiomCheck.lean"
    if not axiom_check.exists():
        findings.append(
            Finding(
                path="verify/lean/GuillotineLint/AxiomCheck.lean",
                line=1,
                rule="axiom_check_missing",
                message="missing repository-wide kernel axiom audit module `GuillotineLint/AxiomCheck.lean`",
            )
        )
    else:
        ax_text = axiom_check.read_text(encoding="utf-8")
        imported = set(re.findall(r"^\s*import\s+([A-Za-z0-9_.]+)", ax_text, re.MULTILINE))
        for lib in ("GuillotineVerify", "GuillotineSpec"):
            lib_dir = lean_root / lib
            if not lib_dir.is_dir():
                continue
            for p in sorted(lib_dir.glob("*.lean")):
                mod = f"{lib}.{p.stem}"
                if mod not in imported:
                    findings.append(
                        Finding(
                            path="verify/lean/GuillotineLint/AxiomCheck.lean",
                            line=1,
                            rule="axiom_check_coverage",
                            message=f"module `{mod}` is not imported by `GuillotineLint/AxiomCheck.lean`",
                        )
                    )

    # 2. Verify lakefile.toml builds root audit modules (not just `.+` submodules)
    lakefile = lean_root / "lakefile.toml"
    if lakefile.exists():
        lf_text = lakefile.read_text(encoding="utf-8")
        for root_mod in ("GuillotineZean", "GuillotineEthLib", "GuillotineLint"):
            if f'"{root_mod}"' not in lf_text or f'"{root_mod}.+"' not in lf_text:
                findings.append(
                    Finding(
                        path="verify/lean/lakefile.toml",
                        line=1,
                        rule="root_glob_coverage",
                        message=(
                            f'lakefile.toml must include both `"{root_mod}"` and `"{root_mod}.+"` '
                            "in `globs` so root audit modules are built"
                        ),
                    )
                )

    # 3. Verify mirrored writing-lean-proofs skill directories stay identical
    skill_a = repo_root / ".agents" / "skills" / "writing-lean-proofs"
    skill_b = repo_root / "skills" / "writing-lean-proofs"
    if skill_a.is_dir() or skill_b.is_dir():
        if not (skill_a.is_dir() and skill_b.is_dir()):
            findings.append(
                Finding(
                    path=".agents/skills/writing-lean-proofs",
                    line=1,
                    rule="skill_mirror_parity",
                    message="`.agents/skills/writing-lean-proofs` and `skills/writing-lean-proofs` must both exist and match",
                )
            )
        else:
            files_a = {p.relative_to(skill_a).as_posix() for p in skill_a.rglob("*") if p.is_file()}
            files_b = {p.relative_to(skill_b).as_posix() for p in skill_b.rglob("*") if p.is_file()}
            if files_a != files_b:
                findings.append(
                    Finding(
                        path=".agents/skills/writing-lean-proofs",
                        line=1,
                        rule="skill_mirror_parity",
                        message=f"file list differs between `.agents/skills/` and `skills/` mirrors: {sorted(files_a ^ files_b)}",
                    )
                )
            else:
                for rel in sorted(files_a):
                    if (skill_a / rel).read_bytes() != (skill_b / rel).read_bytes():
                        findings.append(
                            Finding(
                                path=f".agents/skills/writing-lean-proofs/{rel}",
                                line=1,
                                rule="skill_mirror_parity",
                                message=f"`skills/writing-lean-proofs/{rel}` has drifted from `.agents/skills/writing-lean-proofs/{rel}`",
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
    findings.extend(check_repo_structure(repo_root))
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
        print(
            f"lean-hygiene: OK ({scanned} Lean files, 0 sorry/admit/axiom/native_decide/bv_decide/implemented_by/unscoped-set_option)"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
