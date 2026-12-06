#!/usr/bin/env python3
"""Enforce TigerStyle safety invariants and opcode-handler tracing hooks in src/.

Run from the repository root:

    python3 scripts/check-tigerstyle.py             # exit 0 or 1
    python3 scripts/check-tigerstyle.py --stats     # print scanned counts

What this linter enforces
-------------------------
1. Lexically strips comments and string/char literals, then brace-skips EVERY
   `test ... { ... }` block (unlike naive scanners that stop at the first `test`
   line and miss `pub` production code declared later in the file).
2. Rejects forbidden crash / debug / error-swallowing patterns in production
   `src/**/*.zig`:
     - `@panic(...)` (except the audited Debug/ReleaseSafe-only `Stack.assert`)
     - `unreachable` / `catch unreachable`
     - `std.debug.assert` (use `tracer.assert()`)
     - `std.debug.print(` (use `log.zig`)
     - empty `catch {}` or `catch |_| {}` (single-line or multi-line)
     - `catch null`, `catch &.{}`, `catch undefined`
     - `error.NotImplemented` stubs
3. Verifies every `pub fn` opcode handler in `src/instructions/handlers_*.zig`
   (both `handler_abi.handler_cc` native handlers and `Error!` slow handlers)
   calls `N.before(...)`, `beforeInstruction(...)`, or delegates to an audited
   tracing wrapper so `MinimalEvm` differential sync is never silently bypassed.
"""

from __future__ import annotations

import argparse
import dataclasses
import pathlib
import re
import sys
from typing import Iterable, List, Sequence, Tuple

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent

EXCLUDED_BASENAMES = {
    "build.zig",
    "modules.build.zig",
    "test_root.zig",
}
EXCLUDED_SUFFIXES = (
    "_test.zig",
    "_tests.zig",
    "_bench.zig",
    "_benchmarks.zig",
)

# Narrow audited allowlist for genuinely Debug/ReleaseSafe-only internal traps.
# Keyed by (posix_rel_path, rule_name, exact_stripped_source_line).
ALLOWLIST = {
    (
        "src/stack/stack.zig",
        "panic",
        "@panic(message);",
    ): "Stack.assert compiles to a no-op in ReleaseFast/ReleaseSmall/embedded builds; Stack has no Tracer pointer",
}

FORBIDDEN_PATTERNS: Sequence[Tuple[str, re.Pattern[str], str]] = (
    (
        "panic",
        re.compile(r"@panic\s*\("),
        "replace @panic() with a typed error return (CLAUDE.md: crashes are severe security bugs)",
    ),
    (
        "unreachable",
        re.compile(r"\bunreachable\b"),
        "replace unreachable with explicit validation and a typed error return",
    ),
    (
        "std.debug.assert",
        re.compile(r"\bstd\.debug\.assert\b"),
        "use tracer.assert(cond, msg) instead of std.debug.assert in production modules",
    ),
    (
        "std.debug.print",
        re.compile(r"\bstd\.debug\.print\s*\("),
        "use log.debug/log.warn from src/log.zig instead of std.debug.print",
    ),
    (
        "empty_catch",
        re.compile(r"\bcatch\s*(?:\|\s*_\s*\|)?\s*\{\s*\}"),
        "handle or propagate the error explicitly instead of swallowing it with catch {}",
    ),
    (
        "catch_null",
        re.compile(r"\bcatch\s+null\b"),
        "propagate or handle the error explicitly instead of swallowing it with catch null",
    ),
    (
        "catch_empty_slice",
        re.compile(r"\bcatch\s+&\.\{\s*\}"),
        "propagate or handle the error explicitly instead of swallowing it with catch &.{}",
    ),
    (
        "catch_undefined",
        re.compile(r"\bcatch\s+undefined\b"),
        "propagate or handle the error explicitly instead of swallowing it with catch undefined",
    ),
    (
        "not_implemented",
        re.compile(r"\berror\.NotImplemented\b"),
        "implement the path completely or fail at comptime; placeholder error.NotImplemented stubs are forbidden",
    ),
)

TEST_DECL_RE = re.compile(
    r'(?<![\w@.])test\b[ \t\r\n]*'
    r'(?:"[^"\n]*"|@"[^"\n]*"|[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)?'
    r'[ \t\r\n]*\{'
)

NATIVE_HANDLER_RE = re.compile(
    r"\bpub\s+fn\s+([A-Za-z_]\w*)\s*\([^)]*\)\s*callconv\(handler_abi\.handler_cc\)\s*handler_abi\.ExitCode\s*\{",
    re.S,
)
SLOW_HANDLER_RE = re.compile(
    r"\bpub\s+fn\s+([A-Za-z_]\w*)\s*\(\s*self:\s*\*FrameType,\s*cursor:\s*\[\*\]const\s+(?:FrameType\.)?Dispatch\.Item\s*\)\s*Error![^\n{]*\{",
    re.S,
)

# Verified helper calls or intentional synthetic non-bytecode handlers that maintain tracer sync.
HANDLER_TRACE_TOKENS = (
    "N.before(",
    "beforeInstruction(",
    "enterBlock(",
    "callFamily(",
    "createFamily(",
    "logHandler(",
    "sstoreSlow(",
    "frameDataOp(",
    "txParamOp(",
    "haltFast(",
    "N.traced",
)
NON_BYTECODE_HANDLERS = {
    ("src/instructions/handlers_jump_synthetic.zig", "invalid_jump_target"),
}


@dataclasses.dataclass(frozen=True)
class Finding:
    path: str
    line: int
    rule: str
    message: str


def strip_comments_and_strings(text: str) -> str:
    """Replace comment/string/char bodies with spaces, preserving offsets and newlines."""
    out = list(text)
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        two = text[i : i + 2]
        if two == "//" or two == "\\\\":
            end = text.find("\n", i)
            end = n if end == -1 else end
            for k in range(i, end):
                out[k] = " "
            i = end
        elif c == '"' or c == "'":
            k = i + 1
            while k < n and text[k] != c and text[k] != "\n":
                k += 2 if text[k] == "\\" else 1
            for j in range(i + 1, min(k, n)):
                out[j] = " "
            i = min(k, n) + 1
        else:
            i += 1
    return "".join(out)


def find_matching_brace(code: str, open_brace: int) -> int:
    """Return index just past the closing `}` matching `code[open_brace]`."""
    depth = 0
    k = open_brace
    n = len(code)
    while k < n:
        ch = code[k]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return k + 1
        k += 1
    return n


def blank_test_blocks(code: str) -> str:
    """Blank every `test ... { ... }` block while keeping newlines and production code after it."""
    out = list(code)
    i = 0
    while True:
        m = TEST_DECL_RE.search(code, i)
        if not m:
            break
        end = find_matching_brace(code, m.end() - 1)
        for j in range(m.start(), end):
            if out[j] != "\n":
                out[j] = " "
        i = end
    return "".join(out)


def is_production_zig(rel_posix: str) -> bool:
    p = pathlib.PurePosixPath(rel_posix)
    if "/_test_utils/" in f"/{rel_posix}":
        return False
    if p.name in EXCLUDED_BASENAMES:
        return False
    if p.name.endswith(EXCLUDED_SUFFIXES):
        return False
    return p.suffix == ".zig"


def scan_production_text(rel_posix: str, raw: str) -> List[Finding]:
    findings: List[Finding] = []
    stripped = strip_comments_and_strings(raw)
    prod = blank_test_blocks(stripped)
    raw_lines = raw.splitlines()

    for rule, pat, advice in FORBIDDEN_PATTERNS:
        for m in pat.finditer(prod):
            line_no = prod.count("\n", 0, m.start()) + 1
            raw_line = raw_lines[line_no - 1].strip() if line_no <= len(raw_lines) else ""
            if (rel_posix, rule, raw_line) in ALLOWLIST:
                continue
            findings.append(
                Finding(
                    path=rel_posix,
                    line=line_no,
                    rule=rule,
                    message=f"{advice} (found `{raw_line}`)",
                )
            )

    if rel_posix.startswith("src/instructions/handlers_") and rel_posix.endswith(".zig"):
        for handler_re in (NATIVE_HANDLER_RE, SLOW_HANDLER_RE):
            for m in handler_re.finditer(prod):
                fn_name = m.group(1)
                if (rel_posix, fn_name) in NON_BYTECODE_HANDLERS:
                    continue
                brace = m.end() - 1
                end = find_matching_brace(prod, brace)
                body = prod[brace:end]
                if not any(tok in body for tok in HANDLER_TRACE_TOKENS):
                    line_no = prod.count("\n", 0, m.start()) + 1
                    findings.append(
                        Finding(
                            path=rel_posix,
                            line=line_no,
                            rule="missing_before_instruction",
                            message=(
                                f"opcode handler `{fn_name}` does not call N.before() or "
                                "beforeInstruction(); add tracer hook to keep MinimalEvm in sync"
                            ),
                        )
                    )

    return findings


def scan_repo(repo_root: pathlib.Path = REPO_ROOT) -> Tuple[int, List[Finding]]:
    src_dir = repo_root / "src"
    findings: List[Finding] = []
    scanned = 0
    for path in sorted(src_dir.rglob("*.zig")):
        rel_posix = path.relative_to(repo_root).as_posix()
        if not is_production_zig(rel_posix):
            continue
        scanned += 1
        raw = path.read_text(encoding="utf-8", errors="replace")
        findings.extend(scan_production_text(rel_posix, raw))
    return scanned, findings


def main(argv: Sequence[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="TigerStyle safety and handler-hook linter for src/")
    ap.add_argument("--stats", action="store_true", help="Print scan statistics")
    ap.add_argument("--root", type=pathlib.Path, default=REPO_ROOT, help="Repository root")
    args = ap.parse_args(argv)

    scanned, findings = scan_repo(args.root)
    if findings:
        for f in findings:
            print(f"{f.path}:{f.line}: [{f.rule}] {f.message}", file=sys.stderr)
        print(
            f"tigerstyle-check: FAILED ({len(findings)} violation(s) across {scanned} production Zig files)",
            file=sys.stderr,
        )
        return 1
    if args.stats:
        print(f"tigerstyle-check: OK ({scanned} production Zig files, {len(ALLOWLIST)} audited allowlist entry)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
