#!/usr/bin/env python3
"""Negative-proof unit tests for `scripts/check-review-gates.py`.

Every deterministic review gate must prove both sides:
  1. A planted violation deterministically fails with an actionable error.
  2. The fixed version deterministically passes with zero false positives.
"""

from __future__ import annotations

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("check_review_gates", ROOT / "scripts" / "check-review-gates.py")
assert SPEC and SPEC.loader
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


def _write(base: Path, rel: str, content: str) -> None:
    target = base / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")


class ReviewGatesNegativeProofTests(unittest.TestCase):
    def test_fuzz_allocator_safety_catches_testing_allocator_in_exported_fuzz_fn(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                "test/fuzz/bad_fuzz.zig",
                """const std = @import("std");
pub fn fuzzBad(input: []const u8) !void {
    _ = input;
    const alloc = std.testing.allocator;
    _ = alloc;
}
test "unit test may use testing allocator" {
    _ = std.testing.allocator;
}
""",
            )
            issues = MOD.check_fuzz_allocator_safety(root)
            self.assertEqual(len(issues), 1)
            self.assertIn("fuzz_alloc.get()", issues[0])

            # Fix it -> passes cleanly
            _write(
                root,
                "test/fuzz/bad_fuzz.zig",
                """const fuzz_alloc = @import("fuzz_alloc.zig");
pub fn fuzzBad(input: []const u8) !void {
    _ = input;
    const alloc = fuzz_alloc.get();
    _ = alloc;
}
test "unit test may use testing allocator" {
    _ = std.testing.allocator;
}
""",
            )
            self.assertEqual(MOD.check_fuzz_allocator_safety(root), [])

    def test_chain_pattern_conformance_catches_missing_readme_and_stub(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root, "src/chains/demo/mod.zig", "pub fn f() !void { return error.NotImplemented; }\n")
            _write(root, "src/chains/demo/host.zig", "pub fn g() void { _ = h() catch {}; }\n")
            issues = MOD.check_chain_pattern_conformance(root)
            joined = "\n".join(issues)
            self.assertIn("missing required README.md", joined)
            self.assertIn("error.NotImplemented", joined)
            self.assertIn("catch {}", joined)
            self.assertIn("no inline `test` blocks", joined)

            _write(root, "src/chains/demo/README.md", "# Demo Chain\n")
            _write(root, "src/chains/demo/mod.zig", 'pub fn f() void {}\ntest "ok" {}\n')
            _write(root, "src/chains/demo/host.zig", "pub fn g() !void { try h(); }\n")
            self.assertEqual(MOD.check_chain_pattern_conformance(root), [])

    def test_workflow_security_and_cache_catches_pr_secret_leak_and_sdkroot_buster(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                ".github/workflows/bad.yml",
                """on:
  pull_request:
env:
  SMITHERS_CACHE_WRITE_TOKEN: ${{ secrets.SMITHERS_CACHE_WRITE_TOKEN }}
jobs:
  build:
    steps:
      - uses: actions/checkout@v7
""",
            )
            _write(
                root,
                "scripts/smthrs",
                'SDKROOT="$(xcrun --show-sdk-path)"\nexport SDKROOT\n',
            )
            issues = MOD.check_workflow_security_and_cache(root)
            joined = "\n".join(issues)
            self.assertIn("concurrency:", joined)
            self.assertIn("persist-credentials: false", joined)
            self.assertIn("SMITHERS_CACHE_WRITE_TOKEN", joined)
            self.assertIn("scripts/smthrs", joined)

            _write(
                root,
                ".github/workflows/bad.yml",
                """on:
  pull_request:
concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: true
env:
  SMITHERS_CACHE_WRITE_TOKEN: ${{ (github.event_name == 'push' && github.ref == 'refs/heads/main') && secrets.SMITHERS_CACHE_WRITE_TOKEN || '' }}
jobs:
  build:
    steps:
      - uses: actions/checkout@v7
        with:
          persist-credentials: false
""",
            )
            _write(root, "scripts/smthrs", "unset SDKROOT\n")
            self.assertEqual(MOD.check_workflow_security_and_cache(root), [])

    def test_vibelang_and_factory_quickjs_catches_node_import_and_tag_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                ".smithers/workflows/demo.vibe",
                'import fs from "node:fs"\nimport { Flow } from "@smthrs/flow"\nexport default Flow.make("wrong", {})\n',
            )
            _write(
                root,
                ".smithers/FACTORY.ts",
                'triggers: { t: { _tag: "TriggerBinding", flow: "missing-flow" } }\n',
            )
            issues = MOD.check_vibelang_and_factory_quickjs(root)
            joined = "\n".join(issues)
            self.assertIn("non-QuickJS workflow import", joined)
            self.assertIn("must match filename stem", joined)
            self.assertIn("missing literal `description:`", joined)
            self.assertIn("missing-flow", joined)

            _write(
                root,
                ".smithers/workflows/demo.vibe",
                'import { Flow } from "@smthrs/flow"\nexport default Flow.make("demo", { description: "Demo" })\n',
            )
            _write(
                root,
                ".smithers/FACTORY.ts",
                'triggers: { t: { _tag: "TriggerBinding", flow: "demo" } }\n',
            )
            self.assertEqual(MOD.check_vibelang_and_factory_quickjs(root), [])

    def test_eval_baseline_parity_catches_missing_baseline(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root, "evals/alpha.eval.ts", "export const suite = {}\n")
            issues = MOD.check_eval_baseline_parity(root)
            self.assertEqual(len(issues), 1)
            self.assertIn("alpha.baseline.json", issues[0])

            _write(root, "evals/alpha.baseline.json", json.dumps({"suite": "alpha", "observations": []}))
            self.assertEqual(MOD.check_eval_baseline_parity(root), [])

    def test_live_repository_passes_all_review_gates(self) -> None:
        report = MOD.run_all(ROOT)
        self.assertTrue(report["ok"], f"Live repo review gates failed: {json.dumps(report['gates'], indent=2)}")


if __name__ == "__main__":
    unittest.main()
