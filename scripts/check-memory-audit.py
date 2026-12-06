#!/usr/bin/env python3
"""Enforce complete, up-to-date memory safety audit coverage in MEMORY.md.

Run from the repository root:

    python3 scripts/check-memory-audit.py             # exit 0 or 1
    python3 scripts/check-memory-audit.py --stats     # coverage & proof-tier summary
    python3 scripts/check-memory-audit.py --dump-json # machine-readable scan output
    python3 scripts/check-memory-audit.py --self-test # run embedded regression tests

What this linter enforces
-------------------------
1. Every production Zig file under `src/`, `lib/foundry-compilers/compiler.zig`,
   and `lib/voltaire/src/precompiles/` is lexically scanned (comments, string
   literals, `test { ... }` blocks, and private test-only helpers that reference
   `std.testing` / `testing.allocator` / `testing.expect` are excluded).
2. Every allocation, reallocation, container growth/ownership transfer, OS
   virtual-memory mapping, thread spawn, allocator construction, and free/deinit/
   unmap operation is extracted and grouped by `(file_path, qualified_scope)`
   with an exact sorted operation-count signature (e.g. `alloc:2, free:1`).
3. Every scanned `(file_path, qualified_scope)` must appear in `MEMORY.md`
   between `<!-- MEMORY_AUDIT_REGISTRY_START -->` and
   `<!-- MEMORY_AUDIT_REGISTRY_END -->` with:
     - an exact matching operation signature (so adding even ONE new allocation
       or free inside an existing function fails CI immediately),
     - no stale or duplicate entries,
     - a substantive English safety argument (at least 25 non-placeholder chars),
     - valid on-disk paths for every referenced `[FV]`, `[FUZZ]`, and `[TEST]`
       proof artifact.
4. Every `pub ... extern "C" fn` exported by the Rust FFI crates (`lib/ark`,
   `lib/foundry-compilers`, `lib/voltaire/src/crypto/keccak_wrapper.rs`) must
   appear in `MEMORY.md` between `<!-- MEMORY_AUDIT_FFI_START -->` and
   `<!-- MEMORY_AUDIT_FFI_END -->` with a substantive safety argument and valid
   proof paths.
"""

from __future__ import annotations

import argparse
import collections
import json
import os
import pathlib
import re
import sys
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent

REGISTRY_START = "<!-- MEMORY_AUDIT_REGISTRY_START -->"
REGISTRY_END = "<!-- MEMORY_AUDIT_REGISTRY_END -->"
FFI_START = "<!-- MEMORY_AUDIT_FFI_START -->"
FFI_END = "<!-- MEMORY_AUDIT_FFI_END -->"

# Production Zig scan roots (relative to repo root).
ZIG_SCAN_DIRS = (
    "src",
    "lib/voltaire/src/precompiles",
)
ZIG_SCAN_FILES = (
    "lib/foundry-compilers/compiler.zig",
    "lib/nitro-brotli/encoder.zig",
)

# Rust FFI files whose `extern "C" fn` exports must be audited in MEMORY.md.
RUST_FFI_FILES = (
    "lib/ark/src/lib.rs",
    "lib/foundry-compilers/src/lib.rs",
    "lib/voltaire/src/crypto/bn254_wrapper.rs",
    "lib/voltaire/src/crypto/keccak_wrapper.rs",
    "lib/voltaire/src/crypto/p256_wrapper.rs",
)

EXCLUDED_BASENAMES = {
    "test_root.zig",
    "modules.build.zig",
    "build.zig",
}
EXCLUDED_SUFFIXES = (
    "_test.zig",
    "_tests.zig",
    "_bench.zig",
    "_benchmarks.zig",
    ".orig",
)

# Allocation, container-growth, OS-memory, allocator-init, and free primitives.
# Every call site matching `.name(` (or bare `name(`) is tracked with exact counts.
ALLOC_METHODS = (
    "alloc",
    "allocWithOptions",
    "allocSentinel",
    "alignedAlloc",
    "rawAlloc",
    "create",
    "dupe",
    "dupeZ",
    "realloc",
    "remap",
    "resize",
    "allocPrint",
    "allocPrintZ",
    "allocPrintSentinel",
    "parseFromSlice",
    "parseFromSliceLeaky",
    "valueAlloc",
    "readToEndAlloc",
    "readFileAlloc",
)

CONTAINER_METHODS = (
    "initCapacity",
    "ensureTotalCapacity",
    "ensureTotalCapacityPrecise",
    "ensureUnusedCapacity",
    "append",
    "appendSlice",
    "appendNTimes",
    "insert",
    "insertSlice",
    "toOwnedSlice",
    "toOwnedSliceSentinel",
    "put",
    "putNoClobber",
    "getOrPut",
    "getOrPutValue",
    "fetchPut",
    "clone",
    "cloneWithAllocator",
)

OS_AND_THREAD_METHODS = (
    "mmap",
    "VirtualAlloc",
    "malloc",
    "calloc",
    "spawn",
)

FREE_METHODS = (
    "free",
    "destroy",
    "rawFree",
    "deinit",
    "clearAndFree",
    "shrinkAndFree",
    "munmap",
    "VirtualFree",
)

ALL_CALL_OPS = set(ALLOC_METHODS + CONTAINER_METHODS + OS_AND_THREAD_METHODS + FREE_METHODS)

ALLOCATOR_CONSTRUCTORS = (
    "ArenaAllocator",
    "FixedBufferAllocator",
    "GrowingArenaAllocator",
    "SlabPool",
    "DebugAllocator",
    "GeneralPurposeAllocator",
    "page_allocator",
    "c_allocator",
    "raw_c_allocator",
    "smp_allocator",
    "wasm_allocator",
)

TEST_DECL_RE = re.compile(
    r'(?<![\w@.])test\b[ \t\r\n]*'
    r'(?:"[^"\n]*"|@"[^"\n]*"|[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)?'
    r'[ \t\r\n]*\{'
)

FN_DECL_RE = re.compile(
    r'(?<![\w@.])(?P<pub>pub[ \t]+)?'
    r'(?:(?:inline|noinline|export)[ \t]+|extern[ \t]+(?:"[^"]*"[ \t]+)?)*'
    r'fn[ \t]+(?P<name>@"[^"\n]*"|[A-Za-z_]\w*)[ \t]*\('
)

TYPE_DECL_RE = re.compile(
    r'(?<![\w@.])(?:pub[ \t]+)?const[ \t]+(?P<name>[A-Za-z_]\w*)[ \t]*=[ \t]*'
    r'(?:packed[ \t]+|extern[ \t]+)?(?:struct|union|enum)\b[^{;]*\{'
)

CALL_OP_RE = re.compile(
    r'(?P<dot>\.)?(?<![\w@])(?P<op>' + "|".join(sorted(ALL_CALL_OPS, key=len, reverse=True)) + r')[ \t]*\('
)

ALLOCATOR_TOKEN_RE = re.compile(
    r'(?<![\w@])(?P<tok>' + "|".join(sorted(ALLOCATOR_CONSTRUCTORS, key=len, reverse=True)) + r')(?![\w@])'
)

TEST_ONLY_MARKERS_RE = re.compile(
    r'\b(?:std\.testing|testing\.allocator|testing\.expect|testing\.FailingAllocator)\b'
)

RUST_EXTERN_FN_RE = re.compile(
    r'pub[ \t]+(?:unsafe[ \t]+)?extern[ \t]+"[^"]*"[ \t]+fn[ \t]+(?P<name>[A-Za-z_]\w*)[ \t]*\('
)

BACKTICK_PATH_RE = re.compile(r'`((?:src|test|verify|lib|scripts|docs)/[^`\s#]+)`')

WEAK_ARG_PATTERNS = (
    re.compile(r'\b(?:TODO|TBD|FIXME|XXX|PLACEHOLDER)\b', re.I),
    re.compile(r'^(?:n/?a|none|safe|ok|checked|\.+|-+)$', re.I),
)


def blank_noncode(text: str) -> str:
    """Replace comments and string/char literal bodies with spaces, preserving offsets/newlines."""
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
            # Keep @"identifier" intact so escaped Zig identifiers like @"return" still parse.
            if c == '"' and i > 0 and text[i - 1] == "@":
                k = i + 1
                while k < n and text[k] != '"' and text[k] != "\n":
                    k += 2 if text[k] == "\\" else 1
                i = min(k, n) + 1
                continue
            k = i + 1
            while k < n and text[k] != c and text[k] != "\n":
                k += 2 if text[k] == "\\" else 1
            for j in range(i + 1, min(k, n)):
                out[j] = " "
            i = min(k, n) + 1
        else:
            i += 1
    return "".join(out)


def blank_rust_noncode(text: str) -> str:
    """Replace Rust comments and string literals with spaces."""
    out = list(text)
    i = 0
    n = len(text)
    while i < n:
        two = text[i : i + 2]
        if two == "//":
            end = text.find("\n", i)
            end = n if end == -1 else end
            for k in range(i, end):
                out[k] = " "
            i = end
        elif two == "/*":
            depth = 1
            k = i + 2
            while k + 1 < n and depth > 0:
                if text[k : k + 2] == "/*":
                    depth += 1
                    k += 2
                elif text[k : k + 2] == "*/":
                    depth -= 1
                    k += 2
                else:
                    k += 1
            for j in range(i, min(k, n)):
                if out[j] != "\n":
                    out[j] = " "
            i = min(k, n)
        elif text[i] == '"':
            k = i + 1
            while k < n and text[k] != '"':
                k += 2 if text[k] == "\\" else 1
            for j in range(i + 1, min(k, n)):
                if out[j] != "\n":
                    out[j] = " "
            i = min(k, n) + 1
        else:
            i += 1
    return "".join(out)


def matching_close(code: str, open_pos: int, open_ch: str, close_ch: str) -> int:
    """Return index just past matching `close_ch` for `open_ch` at `open_pos`."""
    depth = 0
    for k in range(open_pos, len(code)):
        ch = code[k]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return k + 1
    return len(code)


def is_prod_zig(rel: str) -> bool:
    if "/_test_utils/" in rel or rel.startswith("_test_utils/"):
        return False
    base = os.path.basename(rel)
    if base in EXCLUDED_BASENAMES:
        return False
    if base.endswith(EXCLUDED_SUFFIXES):
        return False
    return base.endswith(".zig")


def collect_prod_zig_files(repo: pathlib.Path) -> list[str]:
    files: set[str] = set()
    for d in ZIG_SCAN_DIRS:
        base = repo / d
        if not base.exists():
            continue
        for p in base.rglob("*.zig"):
            rel = p.relative_to(repo).as_posix()
            if is_prod_zig(rel):
                files.add(rel)
    for f in ZIG_SCAN_FILES:
        if (repo / f).exists():
            files.add(f)
    return sorted(files)


def _find_fn_body(code: str, paren_pos: int) -> tuple[int, int] | None:
    """Given the `(` of a function declaration, return `(brace_start, brace_end)` or None."""
    k = matching_close(code, paren_pos, "(", ")")
    n = len(code)
    while k < n and code[k] not in "{;":
        if code[k] == "(":
            k = matching_close(code, k, "(", ")")
            continue
        k += 1
    # Skip inline `error{...}` return type braces before the function body `{`.
    while k < n and code[k] == "{" and code[max(0, k - 20) : k].rstrip().endswith("error"):
        k = matching_close(code, k, "{", "}")
        while k < n and code[k] not in "{;":
            if code[k] == "(":
                k = matching_close(code, k, "(", ")")
                continue
            k += 1
    if k < n and code[k] == "{":
        return (k, matching_close(code, k, "{", "}"))
    return None


def _blank_span(buf: list[str], start: int, end: int) -> None:
    for i in range(start, min(end, len(buf))):
        if buf[i] != "\n":
            buf[i] = " "


def scan_zig_source(text: str) -> dict[str, dict[str, int]]:
    """Return `{qualified_scope: {op_name: count}}` for every production memory op in `text`."""
    raw_code = blank_noncode(text)
    buf = list(raw_code)

    # 1. Blank all `test ... { ... }` blocks (including nested ones).
    for m in TEST_DECL_RE.finditer(raw_code):
        brace = m.end() - 1
        end = matching_close(raw_code, brace, "{", "}")
        _blank_span(buf, m.start(), end)

    code = "".join(buf)

    # 2. Collect all type containers (`const Foo = struct { ... }`) and function bodies.
    containers: list[tuple[int, int, str]] = []
    for m in TYPE_DECL_RE.finditer(code):
        brace = m.end() - 1
        end = matching_close(code, brace, "{", "}")
        containers.append((brace, end, m.group("name")))

    fn_spans: list[tuple[int, int, int, str, bool]] = []
    for m in FN_DECL_RE.finditer(code):
        body = _find_fn_body(code, m.end() - 1)
        if body is None:
            continue
        b_start, b_end = body
        is_pub = m.group("pub") is not None
        fn_spans.append((m.start(), b_start, b_end, m.group("name"), is_pub))

    # 3. Blank private test-only helper functions that directly reference `std.testing` / `testing.*`.
    #    (Production Zig functions never reference `std.testing`.)
    test_helper_ranges: list[tuple[int, int]] = []
    for decl_start, b_start, b_end, _name, is_pub in fn_spans:
        if not is_pub and TEST_ONLY_MARKERS_RE.search(code[b_start:b_end]):
            test_helper_ranges.append((decl_start, b_end))
            _blank_span(buf, decl_start, b_end)

    # Also blank private `const <Name> = struct { ... }` test-only mock types that use `std.testing`.
    for c_start, c_end, _cname in containers:
        prefix = code[max(0, c_start - 80) : c_start]
        if "pub const " not in prefix and TEST_ONLY_MARKERS_RE.search(code[c_start:c_end]):
            _blank_span(buf, c_start, c_end)

    code = "".join(buf)

    # 4. Rebuild surviving functions and containers on the cleaned code.
    containers = []
    for m in TYPE_DECL_RE.finditer(code):
        brace = m.end() - 1
        end = matching_close(code, brace, "{", "}")
        containers.append((brace, end, m.group("name")))

    live_fns: list[tuple[int, int, int, str]] = []
    fn_decl_name_spans: set[tuple[int, int]] = set()
    for m in FN_DECL_RE.finditer(code):
        fn_decl_name_spans.add((m.start("name"), m.end("name")))
        body = _find_fn_body(code, m.end() - 1)
        if body is None:
            continue
        live_fns.append((m.start(), body[0], body[1], m.group("name")))

    # Compute unique qualified names for every live function.
    fn_records: list[tuple[int, int, str]] = []
    seen_qnames: collections.Counter[str] = collections.Counter()
    for decl_start, b_start, b_end, fname in sorted(live_fns, key=lambda x: x[1]):
        enclosing: list[tuple[int, str]] = []
        for c_start, c_end, cname in containers:
            if c_start < decl_start and b_end <= c_end:
                enclosing.append((c_start, cname))
        for _o_decl, o_start, o_end, oname in live_fns:
            if o_start < decl_start and b_end <= o_end:
                enclosing.append((o_start, oname))
        enclosing.sort(key=lambda x: x[0])
        parts = [name for _, name in enclosing] + [fname]
        base_qname = ".".join(parts)
        seen_qnames[base_qname] += 1
        qname = base_qname if seen_qnames[base_qname] == 1 else f"{base_qname}#{seen_qnames[base_qname]}"
        fn_records.append((b_start, b_end, qname))

    def scope_at(pos: int) -> str:
        best: tuple[int, str] | None = None
        for b_start, b_end, qname in fn_records:
            if b_start <= pos < b_end:
                span = b_end - b_start
                if best is None or span < best[0]:
                    best = (span, qname)
        return best[1] if best is not None else "<module>"

    # 5. Extract every memory operation call and allocator constructor/reference.
    scope_ops: dict[str, collections.Counter[str]] = collections.defaultdict(collections.Counter)

    for m in CALL_OP_RE.finditer(code):
        op = m.group("op")
        op_start, op_end = m.start("op"), m.end("op")
        # Ignore function declarations `fn alloc(...)` / `fn free(...)` / `fn deinit(...)`.
        if (op_start, op_end) in fn_decl_name_spans:
            continue
        # Ignore struct field / function-pointer type declarations or `.free = free` vtable assignments
        # (only real calls have `(` immediately following, which CALL_OP_RE requires).
        # Ignore `extern fn ...` / `fn (` prototypes where `fn` precedes `op`.
        before = code[max(0, op_start - 16) : op_start].rstrip()
        if re.search(r'(?<![\w@])fn$', before):
            continue
        # Ignore `std.mem.Allocator.VTable` method pointers or `@field` / `errdefer` keywords? No, calls inside `errdefer` MUST be counted!
        # Exclude `append` on non-allocating `FixedBuffer`? No — conservatively count ALL matches so zero false negatives occur.
        scope = scope_at(op_start)
        scope_ops[scope][op] += 1

    for m in ALLOCATOR_TOKEN_RE.finditer(code):
        tok = m.group("tok")
        pos = m.start("tok")
        # Skip `const SlabPool = struct` / `const GrowingArenaAllocator = struct` self-declarations,
        # and skip type annotations (`: SlabPool`, `*SlabPool`, `?*SlabPool`) unless followed by `.init` or `(`.
        after = code[m.end("tok") : m.end("tok") + 16].lstrip()
        before = code[max(0, pos - 24) : pos].rstrip()
        if tok in ("ArenaAllocator", "FixedBufferAllocator", "GrowingArenaAllocator", "SlabPool", "DebugAllocator", "GeneralPurposeAllocator"):
            if not (after.startswith(".init(") or after.startswith("(") or after.startswith(".{")):
                continue
            if re.search(r'\bconst\s+$', before):
                continue
        scope = scope_at(pos)
        scope_ops[scope][tok] += 1

    return {scope: dict(sorted(counts.items())) for scope, counts in sorted(scope_ops.items()) if counts}


def format_op_sig(counts: dict[str, int]) -> str:
    return ", ".join(f"{op}:{counts[op]}" for op in sorted(counts))


def parse_op_sig(sig: str) -> dict[str, int] | None:
    sig = sig.strip().strip("`").strip()
    if not sig:
        return None
    out: dict[str, int] = {}
    for part in sig.split(","):
        part = part.strip()
        if not part:
            continue
        if ":" not in part:
            return None
        name, num = part.split(":", 1)
        name = name.strip()
        try:
            cnt = int(num.strip())
        except ValueError:
            return None
        if not name or cnt <= 0 or name in out:
            return None
        out[name] = cnt
    return out


def scan_rust_ffi_exports(repo: pathlib.Path) -> dict[str, list[str]]:
    exports: dict[str, list[str]] = {}
    for rel in RUST_FFI_FILES:
        p = repo / rel
        if not p.exists():
            continue
        code = blank_rust_noncode(p.read_text())
        names = [m.group("name") for m in RUST_EXTERN_FN_RE.finditer(code)]
        exports[rel] = sorted(set(names))
    return exports


def extract_delimited_section(text: str, start_marker: str, end_marker: str) -> str | None:
    s = text.find(start_marker)
    if s == -1:
        return None
    e = text.find(end_marker, s + len(start_marker))
    if e == -1:
        return None
    return text[s + len(start_marker) : e]


def parse_markdown_table_rows(section: str) -> list[list[str]]:
    rows: list[list[str]] = []
    for raw_line in section.splitlines():
        line = raw_line.strip()
        if not line.startswith("|") or not line.endswith("|"):
            continue
        cells = [c.replace(r"\|", "|").strip() for c in re.split(r"(?<!\\)\|", line[1:-1])]
        # Skip header separator rows (`| --- | --- |`) and header label rows.
        if all(re.fullmatch(r":?-{2,}:?", c) for c in cells):
            continue
        if cells and cells[0].lower() in ("file", "`file`"):
            continue
        rows.append(cells)
    return rows


def check_argument_quality(arg: str) -> str | None:
    cleaned = arg.strip()
    if len(cleaned) < 25:
        return f"safety argument too short ({len(cleaned)} chars < 25)"
    for pat in WEAK_ARG_PATTERNS:
        if pat.search(cleaned):
            return f"placeholder/weak safety argument matched {pat.pattern!r}"
    return None


def scan_repo(repo: pathlib.Path) -> dict[tuple[str, str], dict[str, int]]:
    inventory: dict[tuple[str, str], dict[str, int]] = {}
    for rel in collect_prod_zig_files(repo):
        text = (repo / rel).read_text()
        file_ops = scan_zig_source(text)
        for scope, counts in file_ops.items():
            inventory[(rel, scope)] = counts
    return inventory


def check_memory_md(repo: pathlib.Path, memory_md_path: pathlib.Path) -> tuple[list[str], dict[str, int]]:
    errors: list[str] = []
    stats = {
        "zig_files_scanned": len(collect_prod_zig_files(repo)),
        "zig_scopes": 0,
        "zig_ops_total": 0,
        "ffi_exports": 0,
        "tier_fv": 0,
        "tier_fuzz": 0,
        "tier_test": 0,
        "tier_arg": 0,
    }

    if not memory_md_path.exists():
        return [f"missing {memory_md_path.relative_to(repo)}"], stats

    md_text = memory_md_path.read_text()
    reg_section = extract_delimited_section(md_text, REGISTRY_START, REGISTRY_END)
    if reg_section is None:
        return [f"MEMORY.md missing {REGISTRY_START} .. {REGISTRY_END} section"], stats

    expected = scan_repo(repo)
    stats["zig_scopes"] = len(expected)
    stats["zig_ops_total"] = sum(sum(c.values()) for c in expected.values())

    documented: dict[tuple[str, str], tuple[dict[str, int], str, str]] = {}
    for row in parse_markdown_table_rows(reg_section):
        if len(row) != 5:
            errors.append(f"MEMORY.md registry row expected 5 columns, got {len(row)}: {row[:2]}")
            continue
        file_cell, scope_cell, ops_cell, proofs_cell, arg_cell = row
        rel = file_cell.strip("`").strip()
        scope = scope_cell.strip("`").strip()
        key = (rel, scope)
        if key in documented:
            errors.append(f"DUPLICATE entry in MEMORY.md: {rel} :: {scope}")
            continue
        parsed_ops = parse_op_sig(ops_cell)
        if parsed_ops is None:
            errors.append(f"MALFORMED op signature in MEMORY.md for {rel} :: {scope}: {ops_cell!r}")
            continue
        documented[key] = (parsed_ops, proofs_cell, arg_cell)

        arg_err = check_argument_quality(arg_cell)
        if arg_err:
            errors.append(f"WEAK ARGUMENT in MEMORY.md for {rel} :: {scope}: {arg_err}")
        else:
            stats["tier_arg"] += 1

        if "[FV]" in proofs_cell:
            stats["tier_fv"] += 1
        if "[FUZZ]" in proofs_cell:
            stats["tier_fuzz"] += 1
        if "[TEST]" in proofs_cell:
            stats["tier_test"] += 1

        for ref in BACKTICK_PATH_RE.findall(proofs_cell):
            if not (repo / ref).exists():
                errors.append(f"BROKEN PROOF LINK in MEMORY.md for {rel} :: {scope}: `{ref}` does not exist")

    for key, exp_ops in sorted(expected.items()):
        rel, scope = key
        if key not in documented:
            errors.append(
                f"MISSING in MEMORY.md: {rel} :: {scope}  [{format_op_sig(exp_ops)}] "
                f"(add this allocation/free with its safety argument & proof links to MEMORY.md)"
            )
            continue
        doc_ops, _proofs, _arg = documented[key]
        if doc_ops != exp_ops:
            errors.append(
                f"DRIFT in MEMORY.md: {rel} :: {scope}\n"
                f"    source has:    {format_op_sig(exp_ops)}\n"
                f"    MEMORY.md has: {format_op_sig(doc_ops)}"
            )

    for key in sorted(documented):
        if key not in expected:
            rel, scope = key
            errors.append(f"STALE entry in MEMORY.md: {rel} :: {scope} (no longer has tracked alloc/free ops in source)")

    # Check Rust FFI export coverage.
    ffi_expected = scan_rust_ffi_exports(repo)
    ffi_flat = {(rel, fn) for rel, fns in ffi_expected.items() for fn in fns}
    stats["ffi_exports"] = len(ffi_flat)
    ffi_section = extract_delimited_section(md_text, FFI_START, FFI_END)
    if ffi_section is None:
        errors.append(f"MEMORY.md missing {FFI_START} .. {FFI_END} section")
    else:
        ffi_doc: set[tuple[str, str]] = set()
        for row in parse_markdown_table_rows(ffi_section):
            if len(row) != 4:
                errors.append(f"MEMORY.md FFI row expected 4 columns, got {len(row)}: {row[:2]}")
                continue
            rel = row[0].strip("`").strip()
            fn_name = row[1].strip("`").strip()
            proofs_cell, arg_cell = row[2], row[3]
            key = (rel, fn_name)
            if key in ffi_doc:
                errors.append(f"DUPLICATE FFI entry in MEMORY.md: {rel} :: {fn_name}")
                continue
            ffi_doc.add(key)
            arg_err = check_argument_quality(arg_cell)
            if arg_err:
                errors.append(f"WEAK FFI ARGUMENT in MEMORY.md for {rel} :: {fn_name}: {arg_err}")
            for ref in BACKTICK_PATH_RE.findall(proofs_cell):
                if not (repo / ref).exists():
                    errors.append(f"BROKEN FFI PROOF LINK in MEMORY.md for {rel} :: {fn_name}: `{ref}` does not exist")
        for rel, fn_name in sorted(ffi_flat - ffi_doc):
            errors.append(f"MISSING FFI export in MEMORY.md: {rel} :: {fn_name}")
        for rel, fn_name in sorted(ffi_doc - ffi_flat):
            errors.append(f"STALE FFI export in MEMORY.md: {rel} :: {fn_name}")

    return errors, stats


class SelfTests(unittest.TestCase):
    def test_detects_alloc_free_and_ignores_tests_and_comments(self):
        src = """
const std = @import("std");
pub const Foo = struct {
    // allocator.alloc(u8, 10) in comment must be ignored
    pub fn make(a: std.mem.Allocator) ![]u8 {
        const s = "allocator.free(x) in string must be ignored";
        _ = s;
        const buf = try a.alloc(u8, 16);
        errdefer a.free(buf);
        return buf;
    }
    pub fn drop(a: std.mem.Allocator, buf: []u8) void {
        a.free(buf);
    }
};
fn testHelper() !void {
    const x = try std.testing.allocator.alloc(u8, 8);
    std.testing.allocator.free(x);
}
test "ignored" {
    const y = try std.testing.allocator.alloc(u8, 4);
    std.testing.allocator.free(y);
}
"""
        ops = scan_zig_source(src)
        self.assertEqual(
            ops,
            {
                "Foo.make": {"alloc": 1, "free": 1},
                "Foo.drop": {"free": 1},
            },
        )

    def test_detects_drift_missing_stale_weak_arg_and_broken_proof(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "src").mkdir()
            (root / "test").mkdir()
            (root / "test/ok.zig").write_text("")
            (root / "src/a.zig").write_text(
                "pub fn f(a: std.mem.Allocator) ![]u8 { return try a.alloc(u8, 4); }\n"
                "pub fn g(a: std.mem.Allocator, b: []u8) void { a.free(b); }\n"
            )
            md = root / "MEMORY.md"
            md.write_text(
                f"{REGISTRY_START}\n"
                "| File | Scope | Ops | Proofs | Safety Argument |\n"
                "| --- | --- | --- | --- | --- |\n"
                "| `src/a.zig` | `f` | `alloc:1` | `[TEST]` `test/ok.zig` | Caller owns returned 4-byte slice and frees it via `g` with matching allocator. |\n"
                "| `src/a.zig` | `g` | `free:1` | `[TEST]` `test/ok.zig` | Frees non-null slice owned exclusively by caller; no aliasing or double-free. |\n"
                f"{REGISTRY_END}\n"
                f"{FFI_START}\n"
                "| File | Export | Proofs | Safety Argument |\n"
                "| --- | --- | --- | --- |\n"
                f"{FFI_END}\n"
            )
            errs, _ = check_memory_md(root, md)
            self.assertEqual(errs, [])

            # Add an undocumented second allocation inside `f` -> must fail with DRIFT.
            (root / "src/a.zig").write_text(
                "pub fn f(a: std.mem.Allocator) ![]u8 { _ = try a.dupe(u8, \"hi\"); return try a.alloc(u8, 4); }\n"
                "pub fn g(a: std.mem.Allocator, b: []u8) void { a.free(b); }\n"
            )
            errs, _ = check_memory_md(root, md)
            self.assertTrue(any("DRIFT" in e and "src/a.zig :: f" in e for e in errs), errs)

            # Weak argument & broken proof link must fail.
            md.write_text(
                f"{REGISTRY_START}\n"
                "| File | Scope | Ops | Proofs | Safety Argument |\n"
                "| --- | --- | --- | --- | --- |\n"
                "| `src/a.zig` | `f` | `alloc:1, dupe:1` | `[TEST]` `test/missing.zig` | TODO |\n"
                "| `src/a.zig` | `g` | `free:1` | `[TEST]` `test/ok.zig` | Frees non-null slice owned exclusively by caller; no aliasing or double-free. |\n"
                f"{REGISTRY_END}\n"
                f"{FFI_START}\n"
                "| File | Export | Proofs | Safety Argument |\n"
                "| --- | --- | --- | --- |\n"
                f"{FFI_END}\n"
            )
            errs, _ = check_memory_md(root, md)
            self.assertTrue(any("WEAK ARGUMENT" in e for e in errs), errs)
            self.assertTrue(any("BROKEN PROOF LINK" in e for e in errs), errs)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--memory-md", default="MEMORY.md", help="Path to MEMORY.md relative to repo root")
    ap.add_argument("--stats", action="store_true", help="Print coverage and proof-tier statistics")
    ap.add_argument("--dump-json", action="store_true", help="Dump scanned inventory as JSON and exit 0")
    ap.add_argument("--self-test", action="store_true", help="Run embedded unit tests")
    args = ap.parse_args()

    if args.self_test:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(SelfTests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if result.wasSuccessful() else 1

    if args.dump_json:
        inv = scan_repo(REPO_ROOT)
        ffi = scan_rust_ffi_exports(REPO_ROOT)
        payload = {
            "zig": [
                {"file": rel, "scope": scope, "ops": counts, "sig": format_op_sig(counts)}
                for (rel, scope), counts in sorted(inv.items())
            ],
            "ffi": [
                {"file": rel, "export": fn}
                for rel, fns in sorted(ffi.items())
                for fn in fns
            ],
        }
        print(json.dumps(payload, indent=2))
        return 0

    errors, stats = check_memory_md(REPO_ROOT, REPO_ROOT / args.memory_md)
    if args.stats or not errors:
        print(
            f"memory-audit: {stats['zig_files_scanned']} Zig files scanned, "
            f"{stats['zig_scopes']} audited scopes ({stats['zig_ops_total']} alloc/free ops), "
            f"{stats['ffi_exports']} Rust FFI exports | "
            f"proof tiers: FV={stats['tier_fv']} FUZZ={stats['tier_fuzz']} "
            f"TEST={stats['tier_test']} ARG={stats['tier_arg']}/{stats['zig_scopes']}"
        )
    if errors:
        print(f"memory-audit FAILED with {len(errors)} issue(s):", file=sys.stderr)
        for err in errors[:50]:
            print(f"  - {err}", file=sys.stderr)
        if len(errors) > 50:
            print(f"  ... and {len(errors) - 50} more.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
