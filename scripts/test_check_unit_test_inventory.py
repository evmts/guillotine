"""Unit tests for check-unit-test-inventory.py.

Run from the repository root:

    python3 -m unittest scripts/test_check_unit_test_inventory.py
    python3 scripts/check-unit-test-inventory.py --self-test
"""

import importlib.util
import io
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location(
    "check_unit_test_inventory", os.path.join(HERE, "check-unit-test-inventory.py")
)
inventory = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(inventory)

BUILD_ZIG = """
const unit = b.addTest(.{ .name = "unit", .root_module = modules.evm_mod });
const jit = b.addTest(.{
    .root_module = b.createModule(.{ .root_source_file = b.path("src/jit/root.zig") }),
});
// const dead = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/dead.zig") }) });
const each = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path(file_path) }) });
"""
MODULES_ZIG = """
const evm_mod = b.addModule("evm", .{
    .root_source_file = b.path("src/root.zig"),
});
"""


def run_check(files, build=BUILD_ZIG, modules=MODULES_ZIG, show_list=False):
    """Write `files` (path -> text) into a scratch repo and run the check."""
    with tempfile.TemporaryDirectory() as repo:
        os.makedirs(os.path.join(repo, "src"))
        tree = {"build.zig": build, "src/modules.build.zig": modules}
        tree.update(files)
        for path, text in tree.items():
            full = os.path.join(repo, path)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as handle:
                handle.write(text)
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = inventory.check(repo, show_list)
        return code, out.getvalue(), err.getvalue()


class TestDeclCounting(unittest.TestCase):
    def count(self, text):
        return inventory.Source(text).test_count

    def test_named_decltest_and_anonymous_forms(self):
        text = 'test "a" {}\ntest named {}\ntest {}\n    test "indented" {\n    }\n'
        self.assertEqual(4, self.count(text))

    def test_name_and_brace_on_later_lines(self):
        self.assertEqual(1, self.count('test "split"\n{\n}\n'))

    def test_comments_do_not_count(self):
        text = '// test "a" {}\n/// test "b" {}\n//! test {}\nconst x = 1; // test {\n'
        self.assertEqual(0, self.count(text))

    def test_string_literals_do_not_count(self):
        text = 'const a = "test \\"x\\" {";\nconst b =\n    \\\\test "y" {\n    \\\\}\n;\nconst c = \'{\';\n'
        self.assertEqual(0, self.count(text))

    def test_identifiers_containing_test_do_not_count(self):
        text = "const testing = std.testing;\nfn my_test() void {}\nconst x = .{ .test_count = 1 };\n"
        self.assertEqual(0, self.count(text))

    def test_quoted_identifier_named_test_does_not_count(self):
        self.assertEqual(0, self.count('const x = @"test" {};\nconst y = a.@"test";\n'))

    def test_string_with_escaped_quote_does_not_hide_a_following_test(self):
        text = 'const s = "a\\"b";\ntest "real" {}\nconst t = "\\\\";\ntest "also real" {}\n'
        self.assertEqual(2, self.count(text))

    def test_nested_tests_are_counted(self):
        text = 'pub const S = struct {\n    test "inner" {}\n};\ntest "outer" {}\n'
        self.assertEqual(2, self.count(text))


class TestImports(unittest.TestCase):
    def test_import_in_a_test_block_is_forced(self):
        source = inventory.Source('test {\n    _ = @import("a.zig");\n}\n')
        self.assertEqual(["a.zig"], source.forced_imports)
        self.assertEqual([], source.lazy_imports)

    def test_top_level_import_is_lazy(self):
        source = inventory.Source('const a = @import("a.zig");\npub const b = @import("b.zig").B;\n')
        self.assertEqual([], source.forced_imports)
        self.assertEqual(["a.zig", "b.zig"], source.lazy_imports)

    def test_import_in_a_comptime_block_is_forced(self):
        source = inventory.Source('comptime {\n    _ = @import("a.zig");\n}\n')
        self.assertEqual(["a.zig"], source.forced_imports)

    def test_constant_named_by_a_test_is_forced(self):
        source = inventory.Source('const a = @import("a.zig");\nconst b = @import("b.zig");\ntest { _ = a; }\n')
        self.assertEqual(["a.zig"], source.forced_imports)
        self.assertEqual(["b.zig"], source.lazy_imports)

    def test_constants_are_followed_through_other_constants(self):
        text = 'const a = @import("a.zig");\nconst T = a.T;\nconst U = T;\ntest { var u: U = undefined; _ = &u; }\n'
        self.assertEqual(["a.zig"], inventory.Source(text).forced_imports)

    def test_field_access_with_the_same_name_does_not_force(self):
        text = 'const a = @import("a.zig");\ntest { const s = .{ .a = 1 }; _ = s.a; }\n'
        self.assertEqual([], inventory.Source(text).forced_imports)

    def test_import_inside_a_function_body_is_lazy(self):
        text = 'pub const S = struct {\n    fn f() error{A}!void {\n        _ = @import("a.zig");\n    }\n};\ntest { _ = S; }\n'
        source = inventory.Source(text)
        self.assertEqual([], source.forced_imports)
        self.assertEqual(["a.zig"], source.lazy_imports)

    def test_field_default_in_a_named_struct_is_forced(self):
        text = 'pub const S = struct {\n    x: @import("a.zig").T = .{},\n};\ntest { _ = S; }\n'
        self.assertEqual(["a.zig"], inventory.Source(text).forced_imports)

    def test_module_imports_and_commented_imports_are_ignored(self):
        text = 'test {\n    _ = @import("std");\n    // _ = @import("gone.zig");\n    _ = "@import(\\"s.zig\\")";\n}\n'
        source = inventory.Source(text)
        self.assertEqual([], source.forced_imports)
        self.assertEqual([], source.lazy_imports)

    def test_ref_all_decls_on_this_file_forces_public_constants_only(self):
        text = (
            'pub const a = @import("a.zig");\nconst b = @import("b.zig");\n'
            "test { std.testing.refAllDecls(@This()); }\n"
        )
        source = inventory.Source(text)
        self.assertEqual(["a.zig"], source.forced_imports)
        self.assertEqual(["b.zig"], source.lazy_imports)

    def test_ref_all_decls_on_an_import_is_recorded(self):
        source = inventory.Source('test { @import("std").testing.refAllDecls(@import("mod.zig")); }\n')
        self.assertEqual(["mod.zig"], source.ref_all_imports)
        mod = inventory.Source('pub const a = @import("a.zig");\nconst b = @import("b.zig");\n')
        self.assertEqual(["a.zig"], mod.pub_imports)


class TestBuildRoots(unittest.TestCase):
    def test_roots_come_from_add_test_calls(self):
        roots = inventory.test_roots([BUILD_ZIG, MODULES_ZIG])
        self.assertEqual(["src/root.zig", "src/jit/root.zig"], roots)

    def test_module_root_is_resolved_by_name(self):
        self.assertEqual("src/root.zig", inventory.module_root("evm_mod", [BUILD_ZIG, MODULES_ZIG]))
        self.assertIsNone(inventory.module_root("missing_mod", [BUILD_ZIG, MODULES_ZIG]))


class TestCheck(unittest.TestCase):
    def test_passes_when_every_file_with_tests_is_pinned(self):
        code, out, err = run_check({
            "src/root.zig": 'test {\n    _ = @import("a.zig");\n    _ = @import("dir/b.zig");\n}\n',
            "src/a.zig": 'test "a" {}\n',
            "src/dir/b.zig": 'test { _ = @import("../c.zig"); }\n',
            "src/c.zig": 'test "c" {}\ntest "c2" {}\n',
            "src/no_tests.zig": "pub const x = 1;\n",
            "src/jit/root.zig": 'test "jit" {}\n',
        })
        self.assertEqual((0, ""), (code, err))
        self.assertIn("5 files with 6 test declarations", out)

    def test_fails_on_a_file_nothing_imports(self):
        code, _, err = run_check({
            "src/root.zig": "test {}\n",
            "src/jit/root.zig": "",
            "src/orphan.zig": 'test "never runs" {}\n',
        })
        self.assertEqual(1, code)
        self.assertIn("src/orphan.zig has 1 test declaration(s) and is not imported by any test root", err)

    def test_fails_on_a_file_only_a_lazy_declaration_imports(self):
        code, _, err = run_check({
            "src/root.zig": 'pub const a = @import("a.zig");\ntest {}\n',
            "src/jit/root.zig": "",
            "src/a.zig": 'test "runs only if someone uses root.a" {}\n',
        })
        self.assertEqual(1, code)
        self.assertIn("src/a.zig has 1 test declaration(s) and is imported only through lazy", err)

    def test_fails_on_an_import_of_a_missing_file(self):
        code, _, err = run_check({
            "src/root.zig": 'test { _ = @import("deleted.zig"); }\n',
            "src/jit/root.zig": "",
        })
        self.assertEqual(1, code)
        self.assertIn('src/root.zig imports "deleted.zig", which does not exist', err)

    def test_fails_when_a_build_test_root_is_missing(self):
        code, _, err = run_check({"src/root.zig": "test {}\n"})
        self.assertEqual(1, code)
        self.assertIn("build test root src/jit/root.zig does not exist", err)

    def test_fails_when_no_add_test_roots_src_root(self):
        code, _, err = run_check({"src/root.zig": "test {}\n", "src/jit/root.zig": ""}, modules="")
        self.assertEqual(1, code)
        self.assertIn("resolves to src/root.zig", err)

    def test_second_build_root_covers_its_own_files(self):
        code, _, err = run_check({
            "src/root.zig": "test {}\n",
            "src/jit/root.zig": 'pub const emitter = @import("emitter.zig");\ntest { _ = emitter; }\n',
            "src/jit/emitter.zig": 'test "emit" {}\n',
        })
        self.assertEqual((0, ""), (code, err))

    def test_ref_all_decls_on_an_import_covers_its_public_imports(self):
        code, _, err = run_check({
            "src/root.zig": 'test { @import("std").testing.refAllDecls(@import("mod.zig")); }\n',
            "src/jit/root.zig": "",
            "src/mod.zig": 'pub const base = @import("base.zig");\nconst hidden = @import("hidden.zig");\n',
            "src/base.zig": 'test "base" {}\n',
            "src/hidden.zig": 'test "hidden" {}\n',
        })
        self.assertEqual(1, code)
        self.assertNotIn("src/base.zig", err)
        self.assertIn("src/hidden.zig has 1 test declaration(s) and is imported only through lazy", err)

    def test_list_prints_status_and_counts(self):
        code, out, _ = run_check({
            "src/root.zig": 'test { _ = @import("a.zig"); }\n',
            "src/jit/root.zig": "",
            "src/a.zig": 'test "a" {}\ntest "b" {}\n',
            "src/orphan.zig": 'test "x" {}\n',
        }, show_list=True)
        self.assertEqual(1, code)
        self.assertRegex(out, r"covered\s+2\s+src/a\.zig\s+src/root\.zig")
        self.assertRegex(out, r"excluded\s+1\s+src/orphan\.zig\s+-")
        self.assertRegex(out, r"total excluded\s+1 files\s+1 test declarations")


class TestCommandLine(unittest.TestCase):
    def test_refuses_to_run_outside_a_repository_root(self):
        with tempfile.TemporaryDirectory() as empty:
            err = io.StringIO()
            with redirect_stderr(err):
                code = inventory.main(["--repo", empty])
        self.assertEqual(1, code)
        self.assertIn("run from the repository root", err.getvalue())

    def test_allowlist_is_empty(self):
        self.assertEqual({}, inventory.ALLOWLIST)


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
