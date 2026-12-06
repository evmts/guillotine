#!/usr/bin/env python3
"""Unit tests for scripts/check-test-inventory.py."""

import importlib.util
import pathlib
import tempfile
import unittest

SCRIPT_PATH = pathlib.Path(__file__).with_name("check-test-inventory.py")
SPEC = importlib.util.spec_from_file_location("check_test_inventory", SCRIPT_PATH)
assert SPEC and SPEC.loader
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


class CheckTestInventoryTests(unittest.TestCase):
    def _write(self, root: pathlib.Path, rel: str, content: str) -> None:
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")

    def test_detects_commented_out_orphan(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            self._write(root, "build.zig", 'const root = b.path("test/integration.zig");\n')
            self._write(
                root,
                "test/integration.zig",
                'test {\n    _ = @import("good_test.zig");\n    // _ = @import("orphan_test.zig");\n}\n',
            )
            self._write(root, "test/good_test.zig", 'test "ok" {}\n')
            self._write(root, "test/orphan_test.zig", 'test "dead" {}\n')

            total, reachable, orphans, broken = MOD.check_repo(root)
            self.assertEqual(total, 3)
            self.assertEqual(reachable, 2)
            self.assertEqual(orphans, ["test/orphan_test.zig"])
            self.assertEqual(broken, [])

    def test_accepts_transitive_imports_and_auto_discovered_opcodes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            self._write(root, "build.zig", 'const root = b.path("test/integration.zig");\n')
            self._write(root, "bench/bench_step.zig", 'const pb = repository.path(b, "test/perf_test.zig");\n')
            self._write(root, "test/integration.zig", 'test { _ = @import("e2e/suite.zig"); }\n')
            self._write(root, "test/e2e/suite.zig", 'const h = @import("helper.zig");\n')
            self._write(root, "test/e2e/helper.zig", "pub const x = 1;\n")
            self._write(root, "test/perf_test.zig", 'test "p" {}\n')
            self._write(root, "test/evm/opcodes/add_test.zig", 'test "add" {}\n')

            total, reachable, orphans, broken = MOD.check_repo(root)
            self.assertEqual(total, 5)
            self.assertEqual(reachable, 5)
            self.assertEqual(orphans, [])
            self.assertEqual(broken, [])

    def test_detects_broken_import(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            self._write(root, "build.zig", 'const root = b.path("test/integration.zig");\n')
            self._write(root, "test/integration.zig", 'test { _ = @import("missing_test.zig"); }\n')

            _, _, orphans, broken = MOD.check_repo(root)
            self.assertEqual(orphans, [])
            self.assertEqual(len(broken), 1)
            self.assertIn("missing_test.zig", broken[0])


if __name__ == "__main__":
    unittest.main()
