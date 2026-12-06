#!/usr/bin/env python3
"""Unit tests proving scripts/check-observability.py catches real DevX regressions."""

from __future__ import annotations

import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("check_obs", SCRIPTS_DIR / "check-observability.py")
assert spec is not None and spec.loader is not None
check_obs = importlib.util.module_from_spec(spec)
sys.modules["check_obs"] = check_obs
spec.loader.exec_module(check_obs)


class CheckObservabilityTests(unittest.TestCase):
    def test_catches_production_debug_print_but_ignores_test_blocks(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "src").mkdir()
            (root / "src" / "clean.zig").write_text(
                "pub fn ok() void {}\ntest \"t\" {\n    std.debug.print(\"ok\", .{});\n}\n",
                encoding="utf-8",
            )
            (root / "src" / "dirty.zig").write_text(
                "pub fn bad() void {\n    std.debug.print(\"leak\", .{});\n}\n",
                encoding="utf-8",
            )
            issues = check_obs.check_debug_prints(root)
            self.assertEqual(len(issues), 1)
            self.assertIn("src/dirty.zig:2", issues[0])

    def test_catches_missing_microarch_guard_and_cache_buster(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "bench").mkdir()
            (root / "bench" / "microarch_bench.zig").write_text("// empty\n", encoding="utf-8")
            (root / ".smithers").mkdir()
            (root / ".smithers" / "WORKSPACE.ts").write_text("export const w = {};\n", encoding="utf-8")
            (root / ".smithers" / "PACKAGE.ts").write_text("const x = process.env.GITHUB_RUN_ID;\n", encoding="utf-8")
            self.assertGreaterEqual(len(check_obs.check_microarch_guards(root)), 3)
            self.assertGreaterEqual(len(check_obs.check_smithers_cache_hygiene(root)), 2)

    def test_catches_docs_command_drift(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "scripts").mkdir()
            (root / "scripts" / "real.py").write_text("", encoding="utf-8")
            (root / "CLAUDE.md").write_text(
                "Run `python3 scripts/real.py` and `python3 scripts/nonexistent.py`.\n",
                encoding="utf-8",
            )
            issues = check_obs.check_docs_command_drift(root)
            self.assertEqual(len(issues), 1)
            self.assertIn("scripts/nonexistent.py", issues[0])


if __name__ == "__main__":
    unittest.main()
