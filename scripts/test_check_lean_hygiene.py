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
Zero sorry, zero admit, zero axiom, zero native_decide!
/- nested comment with sorry and axiom bad : False -/
-/
-- line comment mentioning sorry and implemented_by
def note : String := "zero sorry and native_decide"
theorem ok : 1 + 1 = 2 := by decide
"""
        self.assertEqual(MOD.scan_lean_text("verify/lean/Test.lean", src), [])

    def test_catches_all_five_proof_bypasses(self):
        src = """
axiom badAxiom : False
theorem t1 : True := by sorry
theorem t2 : True := by admit
theorem t3 : 1 = 1 := by native_decide
@[implemented_by fooImpl] opaque foo : Nat
"""
        findings = MOD.scan_lean_text("verify/lean/Bad.lean", src)
        rules = sorted(f.rule for f in findings)
        self.assertEqual(rules, ["admit", "axiom", "implemented_by", "native_decide", "sorry"])

    def test_repo_passes(self):
        scanned, findings = MOD.scan_repo(MOD.REPO_ROOT)
        self.assertGreaterEqual(scanned, 60)
        self.assertEqual(findings, [])


if __name__ == "__main__":
    unittest.main()
