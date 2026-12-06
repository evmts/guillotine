#!/usr/bin/env python3
"""Guillotine Deterministic Review-Gate Linter (`scripts/check-review-gates.py`).

Turns recurring human and multi-AI code-review catches from Guillotine development
into fast (<300ms), deterministic, content-addressed CI gates:

  1. `fuzz_allocator_safety`: Exported `pub fn fuzz*` campaign entrypoints under
     `test/fuzz/**/*.zig` must use `fuzz_alloc.get()`, never `std.testing.allocator`.
  2. `chain_pattern_conformance`: Every `src/chains/<slug>/` implementation must
     provide `README.md`, `mod.zig`, `host.zig`, inline `test` blocks, and zero
     `error.NotImplemented` or empty `catch {}`.
  3. `workflow_security_and_cache`: Every `.github/workflows/*.yml` checkout uses
     `persist-credentials: false`, PR workflows define `concurrency:`, write cache
     tokens stay gated to `refs/heads/main`, and `scripts/smthrs` must not export
     ambient macOS `SDKROOT` (which silently disables Smithers target caching).
  4. `handler_sync_and_asm_audit`: `scripts/audit-handler-asm.py` stays valid and
     `src/instructions/handlers_*.zig` stays free of debug prints/asserts/stubs.
  5. `vibelang_and_factory_quickjs`: Every `.smithers/workflows/*.{vibe,ts}` uses
     only QuickJS-safe imports (`@smthrs/*`, `effect`) with literal `Flow.make`
     tag matching its basename, and every trigger in `.smithers/FACTORY.ts` points
     to an existing workflow file.
  6. `eval_baseline_parity`: Every `evals/*.eval.ts` Smithers eval suite has a
     valid committed baseline JSON under `evals/`, and every checker in
     `evals/suite.jsonl` exists.

Usage:
  python3 scripts/check-review-gates.py [--stats] [--json-out <path>] [--root <dir>]
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent

EXPORTED_FUZZ_FN_RE = re.compile(r"^\s*pub\s+fn\s+fuzz\w*\s*\(")
FLOW_MAKE_TAG_RE = re.compile(r'export\s+default\s+Flow\.make\(\s*["\']([^"\']+)["\']')
IMPORT_FROM_RE = re.compile(r"""from\s+["']([^"']+)["']""")
TRIGGER_FLOW_RE = re.compile(r'_tag:\s*["\']TriggerBinding["\'][\s\S]{0,240}?flow:\s*["\']([^"\']+)["\']')


def _strip_zig_line_comment(line: str) -> str:
    idx = line.find("//")
    return line if idx < 0 else line[:idx]


def check_fuzz_allocator_safety(root: Path) -> list[str]:
    """Ensure exported `pub fn fuzz*` functions never call `std.testing.allocator`."""
    issues: list[str] = []
    fuzz_dir = root / "test" / "fuzz"
    if not fuzz_dir.is_dir():
        return issues

    for path in sorted(fuzz_dir.rglob("*.zig")):
        rel = path.relative_to(root).as_posix()
        text = path.read_text(encoding="utf-8", errors="replace")
        in_fuzz_fn = False
        brace_depth = 0
        seen_open_brace = False
        for lineno, raw_line in enumerate(text.splitlines(), 1):
            code = _strip_zig_line_comment(raw_line)
            if not in_fuzz_fn:
                if EXPORTED_FUZZ_FN_RE.match(code):
                    in_fuzz_fn = True
                    brace_depth = code.count("{") - code.count("}")
                    seen_open_brace = "{" in code
                    if "std.testing.allocator" in code:
                        issues.append(
                            f"{rel}:{lineno}: exported fuzz entrypoint uses std.testing.allocator "
                            f"(use fuzz_alloc.get() for ReleaseSafe/ReleaseFast campaign compatibility)"
                        )
                    if seen_open_brace and brace_depth <= 0:
                        in_fuzz_fn = False
                continue

            if "std.testing.allocator" in code:
                issues.append(
                    f"{rel}:{lineno}: exported fuzz entrypoint uses std.testing.allocator "
                    f"(use fuzz_alloc.get() for ReleaseSafe/ReleaseFast campaign compatibility)"
                )
            if "{" in code:
                seen_open_brace = True
            brace_depth += code.count("{") - code.count("}")
            if seen_open_brace and brace_depth <= 0:
                in_fuzz_fn = False

    return issues


def check_chain_pattern_conformance(root: Path) -> list[str]:
    """Enforce docs/dev/CHAINS-PATTERN.md structure across src/chains/<slug>/."""
    issues: list[str] = []
    chains_dir = root / "src" / "chains"
    if not chains_dir.is_dir():
        return issues

    for child in sorted(chains_dir.iterdir()):
        if not child.is_dir() or child.name.startswith("."):
            continue
        rel_dir = child.relative_to(root).as_posix()
        for required in ("README.md", "mod.zig", "host.zig"):
            if not (child / required).is_file():
                issues.append(
                    f"{rel_dir}: missing required {required} "
                    f"(see docs/dev/CHAINS-PATTERN.md)"
                )

        has_inline_test = False
        for zf in sorted(child.glob("*.zig")):
            rel_f = zf.relative_to(root).as_posix()
            text = zf.read_text(encoding="utf-8", errors="replace")
            if re.search(r"^\s*test\b", text, re.MULTILINE):
                has_inline_test = True
            for lineno, raw_line in enumerate(text.splitlines(), 1):
                code = _strip_zig_line_comment(raw_line)
                if "error.NotImplemented" in code:
                    issues.append(
                        f"{rel_f}:{lineno}: forbidden error.NotImplemented stub in chain module"
                    )
                if re.search(r"\bcatch\s*\{\s*\}", code):
                    issues.append(
                        f"{rel_f}:{lineno}: swallowed error with empty `catch {{}}` in chain module"
                    )
        if not has_inline_test:
            issues.append(f"{rel_dir}: no inline `test` blocks found in {rel_dir}/*.zig")

    return issues


def check_workflow_security_and_cache(root: Path) -> list[str]:
    """Audit GitHub workflows and scripts/smthrs for security and cache busters."""
    issues: list[str] = []
    wf_dir = root / ".github" / "workflows"
    if wf_dir.is_dir():
        for wf in sorted(wf_dir.glob("*.yml")):
            rel = wf.relative_to(root).as_posix()
            lines = wf.read_text(encoding="utf-8", errors="replace").splitlines()
            text = "\n".join(lines)

            if re.search(r"^\s*pull_request\b", text, re.MULTILINE) and "concurrency:" not in text:
                issues.append(
                    f"{rel}: pull_request workflow missing `concurrency:` cancel-in-progress block"
                )

            # Every actions/checkout step must set persist-credentials: false within next 10 lines.
            for idx, line in enumerate(lines):
                if "uses: actions/checkout@" in line:
                    window = "\n".join(lines[idx : idx + 12])
                    if "persist-credentials: false" not in window:
                        issues.append(
                            f"{rel}:{idx + 1}: actions/checkout missing `persist-credentials: false`"
                        )

            # Never expose SMITHERS_CACHE_WRITE_TOKEN to pull_request runs.
            for idx, line in enumerate(lines, 1):
                stripped = line.strip()
                if stripped.startswith("#") or "SMITHERS_CACHE_WRITE_TOKEN" not in line:
                    continue
                if "secrets.SMITHERS_CACHE_WRITE_TOKEN" in line:
                    if not (
                        "github.event_name == 'push'" in line
                        and "refs/heads/main" in line
                    ):
                        issues.append(
                            f"{rel}:{idx}: SMITHERS_CACHE_WRITE_TOKEN must be strictly gated to push on refs/heads/main"
                        )

    smthrs_wrapper = root / "scripts" / "smthrs"
    if smthrs_wrapper.is_file():
        wrapper_text = smthrs_wrapper.read_text(encoding="utf-8", errors="replace")
        if "xcrun --show-sdk-path" in wrapper_text and "export SDKROOT" in wrapper_text:
            issues.append(
                "scripts/smthrs: exports macOS xcrun SDKROOT, which breaks Smithers SdkIdentity caching "
                "(unset SDKROOT unless SMTHRS_KEEP_SDKROOT=1)"
            )

    return issues


def check_handler_sync_and_asm_audit(root: Path) -> list[str]:
    """Verify opcode handlers stay clean and scripts/audit-handler-asm.py exists."""
    issues: list[str] = []
    audit_script = root / "scripts" / "audit-handler-asm.py"
    if not audit_script.is_file():
        issues.append("missing scripts/audit-handler-asm.py for preserve_none spill auditing")

    instr_dir = root / "src" / "instructions"
    if instr_dir.is_dir():
        for hf in sorted(instr_dir.glob("handlers_*.zig")):
            rel = hf.relative_to(root).as_posix()
            text = hf.read_text(encoding="utf-8", errors="replace")
            in_test = False
            depth = 0
            for lineno, raw_line in enumerate(text.splitlines(), 1):
                code = _strip_zig_line_comment(raw_line)
                if not in_test and re.match(r"^\s*test\b", code):
                    in_test = True
                    depth = code.count("{") - code.count("}")
                    continue
                if in_test:
                    depth += code.count("{") - code.count("}")
                    if depth <= 0:
                        in_test = False
                    continue
                for forbidden in ("std.debug.print(", "std.debug.assert(", "error.NotImplemented"):
                    if forbidden in code:
                        issues.append(f"{rel}:{lineno}: forbidden `{forbidden}` in opcode handler")

    return issues


def check_vibelang_and_factory_quickjs(root: Path) -> list[str]:
    """Verify .smithers/workflows/*.{vibe,ts} QuickJS safety and FACTORY.ts trigger bindings."""
    issues: list[str] = []
    wf_dir = root / ".smithers" / "workflows"
    known_workflows: set[str] = set()

    if wf_dir.is_dir():
        for wf in sorted(wf_dir.iterdir()):
            if not wf.is_file() or wf.suffix not in (".ts", ".vibe"):
                continue
            if wf.name.endswith(".d.ts") or wf.name.endswith(".d.vibe.ts") or ".test." in wf.name:
                continue
            rel = wf.relative_to(root).as_posix()
            stem = wf.stem
            known_workflows.add(stem)
            text = wf.read_text(encoding="utf-8", errors="replace")

            for m in IMPORT_FROM_RE.finditer(text):
                mod = m.group(1)
                if not (mod.startswith("@smthrs/") or mod == "effect" or mod.startswith("effect/")):
                    issues.append(
                        f"{rel}: non-QuickJS workflow import {mod!r} (only @smthrs/* and effect are permitted)"
                    )

            tag_match = FLOW_MAKE_TAG_RE.search(text)
            if not tag_match:
                issues.append(
                    f"{rel}: missing literal `export default Flow.make({stem!r}, ...)` declaration"
                )
            elif tag_match.group(1) != stem:
                issues.append(
                    f"{rel}: Flow.make tag {tag_match.group(1)!r} must match filename stem {stem!r}"
                )

            if not re.search(r"\bdescription\s*:", text):
                issues.append(f"{rel}: workflow missing literal `description:` metadata")

    factory_ts = root / ".smithers" / "FACTORY.ts"
    if factory_ts.is_file() and known_workflows:
        ftext = factory_ts.read_text(encoding="utf-8", errors="replace")
        for m in TRIGGER_FLOW_RE.finditer(ftext):
            flow_name = m.group(1)
            if flow_name not in known_workflows:
                issues.append(
                    f".smithers/FACTORY.ts: trigger binds workflow {flow_name!r}, "
                    f"which is missing under .smithers/workflows/"
                )

    return issues


def check_eval_baseline_parity(root: Path) -> list[str]:
    """Verify Smithers eval suites have committed baselines and suite.jsonl checkers exist."""
    issues: list[str] = []
    evals_dir = root / "evals"
    if not evals_dir.is_dir():
        return issues

    for eval_file in sorted(evals_dir.rglob("*.eval.ts")):
        rel = eval_file.relative_to(root).as_posix()
        suite_stem = eval_file.name[: -len(".eval.ts")]
        baseline_file = eval_file.with_name(f"{suite_stem}.baseline.json")
        if not baseline_file.is_file():
            issues.append(
                f"{rel}: missing committed Smithers eval baseline {baseline_file.relative_to(root).as_posix()} "
                f"(run `scripts/smthrs eval run {suite_stem}` then `scripts/smthrs eval baseline <run-id>`)"
            )
            continue
        try:
            data = json.loads(baseline_file.read_text(encoding="utf-8"))
            if not isinstance(data, dict) or not data:
                issues.append(f"{baseline_file.relative_to(root).as_posix()}: empty or invalid baseline object")
        except json.JSONDecodeError as exc:
            issues.append(f"{baseline_file.relative_to(root).as_posix()}: malformed JSON ({exc})")

    suite_jsonl = evals_dir / "suite.jsonl"
    if suite_jsonl.is_file():
        for lineno, raw_line in enumerate(suite_jsonl.read_text(encoding="utf-8").splitlines(), 1):
            line = raw_line.strip()
            if not line:
                continue
            try:
                row = json.loads(line)
            except json.JSONDecodeError as exc:
                issues.append(f"evals/suite.jsonl:{lineno}: invalid JSON ({exc})")
                continue
            checker = row.get("checker")
            if not isinstance(checker, str) or not (evals_dir / checker).is_file():
                issues.append(f"evals/suite.jsonl:{lineno}: missing checker {checker!r}")

    return issues


def run_all(root: Path = ROOT) -> dict[str, Any]:
    gates = {
        "fuzz_allocator_safety": check_fuzz_allocator_safety(root),
        "chain_pattern_conformance": check_chain_pattern_conformance(root),
        "workflow_security_and_cache": check_workflow_security_and_cache(root),
        "handler_sync_and_asm_audit": check_handler_sync_and_asm_audit(root),
        "vibelang_and_factory_quickjs": check_vibelang_and_factory_quickjs(root),
        "eval_baseline_parity": check_eval_baseline_parity(root),
    }
    total_issues = sum(len(v) for v in gates.values())
    return {
        "schema_version": "guillotine-review-gates.v1",
        "ok": total_issues == 0,
        "gate_count": len(gates),
        "total_issues": total_issues,
        "gates": gates,
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--stats", action="store_true")
    ap.add_argument("--json-out", type=Path, default=None)
    ap.add_argument("--root", type=Path, default=ROOT)
    args = ap.parse_args(argv)

    report = run_all(args.root.resolve())
    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    if args.stats or not report["ok"]:
        for name, issues in report["gates"].items():
            status = "PASS" if not issues else f"FAIL ({len(issues)})"
            print(f"  [{status}] {name}")
            for issue in issues[:25]:
                print(f"      - {issue}")
    if not report["ok"]:
        print(f"check-review-gates: FAILED ({report['total_issues']} issue(s))", file=sys.stderr)
        return 1
    print(f"check-review-gates: OK ({report['gate_count']} deterministic review gates passed)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
