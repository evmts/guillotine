#!/usr/bin/env python3
"""Regression tests (including negative proofs) for scripts/check-lean-hygiene.py."""

import importlib.util
import pathlib
import sys
import unittest

SCRIPT_PATH = pathlib.Path(__file__).resolve().parent / "check-lean-hygiene.py"
SPEC = importlib.util.spec_from_file_location("check_lean_hygiene", SCRIPT_PATH)
MOD = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
sys.modules["check_lean_hygiene"] = MOD
SPEC.loader.exec_module(MOD)


class TestCheckLeanHygiene(unittest.TestCase):
    def test_ignores_doc_comments_nested_comments_and_strings(self):
        src = """
/-!
Zero sorry, zero admit, zero axiom, zero native_decide, zero bv_decide!
/- nested comment with sorry, bv_decide, set_option maxHeartbeats 999999, and axiom bad : False -/
-/
-- line comment mentioning sorry, bv_decide, and implemented_by
def note : String := "zero sorry, bv_decide, and native_decide"
-- measured at 260k heartbeats due to large case split
set_option maxHeartbeats 350000 in
theorem ok : 1 + 1 = 2 := by decide
"""
        self.assertEqual(MOD.scan_lean_text("verify/lean/GuillotineVerify/Test.lean", src), [])

    def test_catches_all_soundness_bypasses(self):
        src = """
axiom badAxiom : False
theorem t1 : True := by sorry
theorem t2 : True := by admit
theorem t3 : 1 = 1 := by native_decide
theorem t4 : 1 = 1 := by decide +native
theorem t5 (x : BitVec 8) : x = x := by bv_decide
@[implemented_by fooImpl] opaque foo : Nat
"""
        findings = MOD.scan_lean_text("verify/lean/GuillotineVerify/Bad.lean", src)
        rules = sorted(f.rule for f in findings)
        self.assertEqual(
            rules,
            ["admit", "axiom", "bv_decide", "decide_native", "implemented_by", "native_decide", "sorry"],
        )

    def test_catches_unscoped_options_undocumented_budgets_and_stray_hash(self):
        src = """
set_option maxHeartbeats 800000
set_option linter.unusedSimpArgs false
set_option maxRecDepth 1024 in
theorem t1 : True := trivial
#check Nat.add
"""
        findings = MOD.scan_lean_text("verify/lean/GuillotineVerify/BadOpts.lean", src)
        rules = sorted(f.rule for f in findings)
        self.assertEqual(
            rules,
            ["stray_hash_command", "undocumented_budget", "unscoped_set_option", "unscoped_set_option"],
        )

    def test_allows_scoped_options_in_generated_zean_files(self):
        src = """
set_option maxRecDepth 8192 in
set_option maxHeartbeats 2000000 in
theorem generated_fn : True := trivial
"""
        self.assertEqual(
            MOD.scan_lean_text("verify/lean/GuillotineZean/ScalarOps/Generated.lean", src),
            [],
        )

    def test_repo_passes(self):
        scanned, findings = MOD.scan_repo(MOD.REPO_ROOT)
        self.assertGreaterEqual(scanned, 70)
        self.assertEqual(findings, [])


if __name__ == "__main__":
    unittest.main()
