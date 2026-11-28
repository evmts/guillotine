#!/usr/bin/env python3
"""Fail when a src/**/*.zig file has `test` declarations that no test binary runs.

Run from the repository root:

    python3 scripts/check-unit-test-inventory.py            # exit 0 or 1
    python3 scripts/check-unit-test-inventory.py --list     # per-file table
    python3 scripts/check-unit-test-inventory.py --self-test

What "covered" means
--------------------
Zig compiles a test binary from one root source file. A `test` declaration runs
in that binary only when (a) its file belongs to the root module, and (b) the
compiler analyzes the file, which happens when an `@import` of the file is
itself analyzed. Container-level declarations are lazy: `const x =
@import("x.zig");` is analyzed only if some analyzed code refers to `x`. The
bodies of `test` declarations and of container-level `comptime` blocks of an
analyzed file are always analyzed in a test build.

The check therefore accepts only the chain that is certain:

  1. A test root is covered. Test roots are the root source files of every
     `b.addTest` call in build.zig that lie under src/ (`zig build test-unit`
     uses src/root.zig; `test-jit` uses src/jit/root.zig; and so on).
  2. A file is covered when a covered file names it in an `@import("....zig")`
     that sits either inside a top-level `test` declaration or `comptime`
     block of that file, or in the initializer of a top-level `const` that
     such a block mentions by name (directly, or through other top-level
     `const` initializers). `test { _ = jit_mem; }` pins
     `pub const jit_mem = @import("jit_mem.zig");` this way.
  3. `std.testing.refAllDecls(@This())` in such a block mentions every `pub`
     constant of its file, and `refAllDecls(@import("x.zig"))` covers x.zig and
     mentions every `pub` constant of x.zig.

A file that has tests and is not covered is reported in one of two classes:

  lazy      some covered file imports it, but only through a declaration no
            test names or inside a function body. Its tests run only if that
            code happens to be analyzed, so nothing pins them.
  excluded  no covered file imports it at all. Its tests never run.

Both classes fail the check. The repair for either is one line in an
aggregating `test { _ = @import("path.zig"); }` block, normally the one at the
end of src/root.zig.

Checked against the compiler
----------------------------
The definition was compared with the test names the Zig 0.17.1 test binaries
print (`<file path with dots>.test.<name>`): every file the check calls covered
ran all its tests, and no file it calls excluded ran any. Two probes confirm
the two edges of the rule. A failing test added to a file that src/root.zig
reaches only through a constant named in a test (rule 2) failed `zig build
test-unit`. A failing test added to a file that src/root.zig reaches only
through an unused `pub const` (class "lazy") did not run at all, and the build
stayed green.

Limits
------
* The check reads source text. It does not run the compiler, so it cannot see
  that an import sits behind a comptime condition that is false on some target.
* Rule 2 is deliberately narrower than the compiler: a file that only a
  function body imports may well run its tests today, and is still reported
  as lazy, because an unrelated refactor can drop it without any signal.
* An `addTest` whose root source file is computed at build time (a loop over
  test/ files, for example) cannot be resolved and is ignored. That can only
  make the check stricter, never more lenient.
* It does not prove that a covered file compiles or that its tests pass; the
  test steps do that.
* Tests declared inside a generic function's returned struct run once per
  analyzed instantiation. They are counted as declarations of their file.
* Imports by module name (`@import("voltaire")`) are other modules. Zig runs
  tests of the root module only, so those are never followed.
* A root.zig that is the root of two modules is checked once.

The check also fails when a covered file imports a `.zig` path that does not
exist, which catches a root.zig entry left behind after a file is deleted.
"""

import argparse
import os
import re
import sys
import unittest

SRC_DIR = "src"
BUILD_FILES = ("build.zig", "src/modules.build.zig")

# Files with `test` declarations that are deliberately not run by any test
# binary. Each entry needs a reason. Keep this empty: a rotted test is repaired
# or deleted, never parked here.
ALLOWLIST = {}

TEST_DECL = re.compile(
    r'(?<![\w@.])test\b[ \t\r\n]*'
    r'(?:"[^"\n]*"|@"[^"\n]*"|[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)?'
    r'[ \t\r\n]*\{'
)
COMPTIME_BLOCK = re.compile(r'(?<![\w@.])comptime[ \t\r\n]*\{')
IMPORT_CALL = re.compile(r'@import[ \t\r\n]*\([ \t\r\n]*"([^"\n]*)"[ \t\r\n]*\)')
CONST_DECL = re.compile(r'(?<![\w@.])(pub[ \t]+)?const[ \t]+([A-Za-z_]\w*)[ \t\r\n]*(?::[^=;]*)?=(?!=)')
REF_ALL_DECLS = re.compile(
    r'\brefAllDecls(?:Recursive)?[ \t\r\n]*\([ \t\r\n]*'
    r'(?:@This[ \t\r\n]*\([ \t\r\n]*\)|@import[ \t\r\n]*\([ \t\r\n]*"([^"\n]*)"[ \t\r\n]*\))'
)
IDENTIFIER = re.compile(r'(?<![\w@.])[A-Za-z_]\w*')
FN_KEYWORD = re.compile(r'(?<![\w@.])fn\b')
ADD_TEST = re.compile(r'\baddTest[ \t\r\n]*\(')
ROOT_SOURCE = re.compile(r'\.root_source_file[ \t\r\n]*=[ \t\r\n]*b\.path[ \t\r\n]*\([ \t\r\n]*"([^"\n]*)"')
ROOT_MODULE_REF = re.compile(r'\.root_module[ \t\r\n]*=[ \t\r\n]*(?:modules\.)?([A-Za-z_]\w*)[ \t\r\n]*[,}]')


def blank_noncode(text):
    """Return `text` with comments and literal contents replaced by spaces.

    Offsets and newlines are preserved, and string delimiters are kept, so a
    regex match on the result maps back onto the original text.
    """
    out = list(text)
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        two = text[i:i + 2]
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


def block_end(code, open_brace):
    """Offset just past the brace that closes the one at `open_brace`."""
    depth = 0
    for k in range(open_brace, len(code)):
        if code[k] == "{":
            depth += 1
        elif code[k] == "}":
            depth -= 1
            if depth == 0:
                return k + 1
    return len(code)


def brace_depths(code):
    depths = [0] * (len(code) + 1)
    depth = 0
    for k, ch in enumerate(code):
        depths[k] = depth
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
    depths[len(code)] = depth
    return depths


def function_bodies(code):
    """Spans of every function body: analyzed only when the function is used."""
    spans = []
    for match in FN_KEYWORD.finditer(code):
        k = code.find("(", match.end())
        if k == -1:
            continue
        k = call_argument(code, k)
        while k < len(code) and code[k] not in "{;":
            k += 1
        while k < len(code) and code[k] == "{" and code[max(0, k - 16):k].rstrip().endswith("error"):
            k = block_end(code, k)
            while k < len(code) and code[k] not in "{;":
                k += 1
        if k < len(code) and code[k] == "{":
            spans.append((k, block_end(code, k)))
    return spans


class Source:
    """Test declarations and file imports of one Zig source text.

    `forced_imports` are the imports a test build is certain to analyze once
    the file itself is analyzed. `pub_imports` are the further imports that
    become certain when another file calls `refAllDecls` on this one.
    `ref_all_imports` are the files this one calls `refAllDecls` on.
    `lazy_imports` are all imports that are not in `forced_imports`.
    """

    def __init__(self, text):
        code = blank_noncode(text)
        depths = brace_depths(code)
        self.test_count = 0
        forcing = []
        for match in TEST_DECL.finditer(code):
            self.test_count += 1
            if depths[match.start()] == 0:
                forcing.append((match.start(), block_end(code, match.end() - 1)))
        for match in COMPTIME_BLOCK.finditer(code):
            if depths[match.start()] == 0:
                forcing.append((match.start(), block_end(code, match.end() - 1)))
        chars = list(code)
        for start, end in function_bodies(code):
            for k in range(start, end):
                if chars[k] != "\n":
                    chars[k] = " "
        for start, end in forcing:
            chars[start:end] = code[start:end]
        live = "".join(chars)

        decls, public = self._const_decls(live, depths)
        self.ref_all_imports = []
        refs_self = False
        for start, end in forcing:
            for match in REF_ALL_DECLS.finditer(code, start, end):
                if match.group(1) is None:
                    refs_self = True
                else:
                    self.ref_all_imports.append(text[match.start(1):match.end(1)])
        named = []
        for start, end in forcing:
            named.extend(m.group(0) for m in IDENTIFIER.finditer(live, start, end))
        if refs_self:
            named.extend(public)
        forced_spans = forcing + self._closure(live, decls, named)
        pub_spans = forced_spans + self._closure(live, decls, named + public)

        self.forced_imports = []
        self.pub_imports = []
        self.lazy_imports = []
        for match in IMPORT_CALL.finditer(code):
            path = text[match.start(1):match.end(1)]
            if not path.endswith(".zig") or live[match.start()] != "@":
                if path.endswith(".zig"):
                    self.lazy_imports.append(path)
                continue
            if any(start <= match.start() < end for start, end in forced_spans):
                self.forced_imports.append(path)
                continue
            self.lazy_imports.append(path)
            if any(start <= match.start() < end for start, end in pub_spans):
                self.pub_imports.append(path)

    @staticmethod
    def _const_decls(live, depths):
        """Top-level `const` initializer spans by name, and the `pub` names."""
        decls = {}
        public = []
        for match in CONST_DECL.finditer(live):
            if depths[match.start()] != 0:
                continue
            end = match.end()
            while end < len(live) and not (live[end] == ";" and depths[end] == 0):
                end += 1
            decls[match.group(2)] = (match.end(), end)
            if match.group(1):
                public.append(match.group(2))
        return decls, public

    @staticmethod
    def _closure(live, decls, names):
        """Initializer spans of the constants in `names` and of every constant they mention.

        A test body that mentions a top-level constant makes the compiler
        analyze its initializer, and so every constant that initializer
        mentions. `live` has function bodies outside the forcing blocks
        blanked: a function body is analyzed only when the function is used.
        """
        pending = list(names)
        spans = []
        seen = set()
        while pending:
            name = pending.pop()
            if name in seen or name not in decls:
                continue
            seen.add(name)
            start, end = decls[name]
            spans.append((start, end))
            pending.extend(m.group(0) for m in IDENTIFIER.finditer(live, start, end))
        return spans


def call_argument(code, open_paren):
    depth = 0
    for k in range(open_paren, len(code)):
        if code[k] == "(":
            depth += 1
        elif code[k] == ")":
            depth -= 1
            if depth == 0:
                return k + 1
    return len(code)


def module_root(name, build_texts):
    """Root source file of `const <name> = b.addModule/createModule(...)`."""
    decl = re.compile(
        r'\bconst[ \t]+' + re.escape(name) + r'[ \t]*=[ \t\r\n]*b\.(?:addModule|createModule)[ \t\r\n]*\('
    )
    for text in build_texts:
        code = blank_noncode(text)
        match = decl.search(code)
        if match is None:
            continue
        end = call_argument(code, match.end() - 1)
        found = ROOT_SOURCE.search(code[match.start():end])
        if found is None:
            continue
        return text[match.start() + found.start(1):match.start() + found.end(1)]
    return None


def test_roots(build_texts):
    """Root source files of every resolvable `addTest` call, without duplicates."""
    roots = []
    for text in build_texts:
        code = blank_noncode(text)
        for match in ADD_TEST.finditer(code):
            end = call_argument(code, match.end() - 1)
            span = code[match.start():end]
            found = ROOT_SOURCE.search(span)
            path = None
            if found is not None:
                path = text[match.start() + found.start(1):match.start() + found.end(1)]
            if path is None:
                ref = ROOT_MODULE_REF.search(span)
                if ref is not None:
                    path = module_root(ref.group(1), build_texts)
            if path is None:
                continue
            if path not in roots:
                roots.append(path)
    return roots


def resolve(importer, path):
    return os.path.normpath(os.path.join(os.path.dirname(importer), path)).replace(os.sep, "/")


class Inventory:
    def __init__(self, sources, roots):
        """`sources` maps repo-relative path -> Source; `roots` are test roots."""
        self.sources = sources
        self.roots = [r for r in roots if r in sources]
        self.missing = []
        self.covered = {}
        self._walk_forced()
        self.lazy = self._walk_lazy()

    def _walk_forced(self):
        # A file is visited at most twice: once as analyzed, and once more if a
        # `refAllDecls` on it also forces its public declarations.
        expanded = set()
        for root in self.roots:
            stack = [(root, False)]
            while stack:
                path, all_public = stack.pop()
                if (path, all_public) in expanded:
                    continue
                expanded.add((path, all_public))
                self.covered.setdefault(path, root)
                source = self.sources[path]
                edges = [(p, False) for p in source.forced_imports]
                edges += [(p, True) for p in source.ref_all_imports]
                if all_public:
                    edges += [(p, False) for p in source.pub_imports]
                for imported, public in edges:
                    target = resolve(path, imported)
                    if target not in self.sources:
                        self.missing.append((path, imported))
                        continue
                    stack.append((target, public))

    def _walk_lazy(self):
        seen = set(self.covered)
        stack = list(self.covered)
        while stack:
            path = stack.pop()
            source = self.sources[path]
            for imported in source.forced_imports + source.lazy_imports + source.ref_all_imports:
                target = resolve(path, imported)
                if target in self.sources and target not in seen:
                    seen.add(target)
                    stack.append(target)
        return seen - set(self.covered)

    def status(self, path):
        if path in self.covered:
            return "covered"
        if path in ALLOWLIST:
            return "allowed"
        return "lazy" if path in self.lazy else "excluded"

    def with_tests(self):
        return sorted(p for p, s in self.sources.items() if s.test_count > 0)

    def failures(self):
        return [p for p in self.with_tests() if self.status(p) in ("lazy", "excluded")]


def load_sources(repo):
    sources = {}
    for folder, _, names in os.walk(os.path.join(repo, SRC_DIR)):
        for name in names:
            if not name.endswith(".zig"):
                continue
            full = os.path.join(folder, name)
            relative = os.path.relpath(full, repo).replace(os.sep, "/")
            with open(full, encoding="utf-8") as handle:
                sources[relative] = Source(handle.read())
    return sources


def load_build_texts(repo):
    texts = []
    for name in BUILD_FILES:
        full = os.path.join(repo, name)
        if os.path.isfile(full):
            with open(full, encoding="utf-8") as handle:
                texts.append(handle.read())
    return texts


def print_list(inventory):
    total = {"covered": 0, "allowed": 0, "lazy": 0, "excluded": 0}
    files = {"covered": 0, "allowed": 0, "lazy": 0, "excluded": 0}
    for path in inventory.with_tests():
        status = inventory.status(path)
        count = inventory.sources[path].test_count
        total[status] += count
        files[status] += 1
        root = inventory.covered.get(path, "-")
        print("%-8s %5d  %-60s %s" % (status, count, path, root))
    for status in ("covered", "allowed", "lazy", "excluded"):
        print("total %-8s %4d files %6d test declarations" % (status, files[status], total[status]))
    for root in inventory.roots:
        count = sum(inventory.sources[p].test_count for p, r in inventory.covered.items() if r == root)
        print("root %-40s %6d test declarations" % (root, count))


def check(repo, show_list):
    build_texts = load_build_texts(repo)
    roots = test_roots(build_texts)
    problems = []
    roots = [r for r in roots if r.startswith(SRC_DIR + "/")]
    sources = load_sources(repo)
    for root in roots:
        if root not in sources:
            problems.append("build test root %s does not exist" % root)
    if SRC_DIR + "/root.zig" not in roots:
        problems.append("no addTest in %s resolves to src/root.zig" % ", ".join(BUILD_FILES))
    inventory = Inventory(sources, roots)
    for importer, imported in inventory.missing:
        problems.append('%s imports "%s", which does not exist' % (importer, imported))
    for path in sorted(ALLOWLIST):
        if path not in sources or sources[path].test_count == 0:
            problems.append("allowlist entry %s has no test declarations; remove it" % path)
        elif path in inventory.covered:
            problems.append("allowlist entry %s is covered; remove it" % path)
    if show_list:
        print_list(inventory)
    for path in inventory.failures():
        count = inventory.sources[path].test_count
        if inventory.status(path) == "lazy":
            why = "is imported only through lazy declarations, so nothing pins its tests"
        else:
            why = "is not imported by any test root"
        problems.append("%s has %d test declaration(s) and %s" % (path, count, why))
    if problems:
        for problem in problems:
            print("FAIL: " + problem, file=sys.stderr)
        print(
            "\n%d problem(s). Import each file from the `test {}` block at the end of "
            "src/root.zig (or from the test root of its own build step)." % len(problems),
            file=sys.stderr,
        )
        return 1
    covered = [p for p in inventory.with_tests() if p in inventory.covered]
    print(
        "ok: %d files with %d test declarations are covered by %d test roots"
        % (len(covered), sum(sources[p].test_count for p in covered), len(inventory.roots))
    )
    return 0


def self_test():
    here = os.path.dirname(os.path.abspath(__file__))
    suite = unittest.defaultTestLoader.discover(here, pattern="test_check_unit_test_inventory.py")
    result = unittest.TextTestRunner(verbosity=1).run(suite)
    return 0 if result.wasSuccessful() and result.testsRun > 0 else 1


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--list", action="store_true", help="print every file with tests and its status")
    parser.add_argument("--self-test", action="store_true", help="run the parser and reachability unit tests")
    parser.add_argument("--repo", default=".", help="repository root (default: current directory)")
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    if not os.path.isfile(os.path.join(args.repo, "build.zig")):
        print("FAIL: run from the repository root (no build.zig in %s)" % args.repo, file=sys.stderr)
        return 1
    return check(args.repo, args.list)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
