#!/usr/bin/env python3
"""Prove-it-can-fail negative gate tests for Guillotine's Lean 4 verification stack.

Implements the Trail of Bits `writing-lean-proofs` ("Prove it can fail" in
`references/linting.md`) requirement: deliberately injects every forbidden
proof bypass and linter violation into temporary Lean 4 modules and asserts
that Guillotine's actual Lean 4.35 kernel + linter stack REJECTS every bad
case while ACCEPTING a clean near-miss proof.

Run from the repository root:

    python3 -m unittest -v scripts/test_lean_gates.py
"""

from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
LEAN_DIR = REPO_ROOT / "verify" / "lean"

LINTER_HEADER = """import Lean
import Mathlib.Tactic.Linter.AuxLemma
import Mathlib.Tactic.Linter.DeprecatedSyntaxLinter
import Mathlib.Tactic.Linter.Multigoal
import Mathlib.Tactic.Linter.Style
import Mathlib.Tactic.Linter.UnusedInstancesInType
"""

AXIOM_AUDIT_SNIPPET = """
open Lean Elab Command in
elab "#assert_standard_axioms " id:ident : command => do
  let allowed : List Name := [``propext, ``Classical.choice, ``Quot.sound]
  let axioms ← liftCoreM <| Lean.collectAxioms id.getId
  let bad := axioms.filter fun ax => !allowed.contains ax
  if !bad.isEmpty then
    throwError "non-standard axioms for {id.getId}: {bad.toList}"
"""

LINTER_FLAGS = [
    "-DwarningAsError=true",
    "-Dlinter.unusedVariables=true",
    "-Dlinter.unusedSimpArgs=true",
    "-Dlinter.deprecated=true",
    "-Dlinter.unnecessarySimpa=true",
    "-Dlinter.unnecessaryRwa=true",
    "-Dlinter.unusedRCasesPattern=true",
    "-Dlinter.tactic.unusedName=true",
    "-Dlinter.extra.unreachableTactic=true",
    "-Dlinter.extra.dupNamespace=true",
    "-Dlinter.extra.unusedDecidableInType=true",
    "-Dlinter.loopingSimpArgs=true",
    "-Dweak.linter.auxLemma=true",
    "-Dweak.linter.style.nativeDecide=true",
    "-Dweak.linter.style.native=true",
    "-Dweak.linter.style.admit=true",
    "-Dweak.linter.style.maxHeartbeats=true",
    "-Dweak.linter.style.multiGoal=true",
    "-Dweak.linter.style.setOption=true",
    "-Dweak.linter.style.show=true",
    "-Dweak.linter.style.missingEnd=true",
    "-Dweak.linter.style.openClassical=true",
    "-Dweak.linter.unusedDecidableInType=true",
    "-Dweak.linter.unusedFintypeInType=true",
]


class TestLeanGatesCanFail(unittest.TestCase):
    lean_env: dict[str, str]
    lean_bin: str

    @classmethod
    def setUpClass(cls) -> None:
        env = os.environ.copy()
        elan_bin = str(pathlib.Path.home() / ".elan" / "bin")
        env["PATH"] = f"{elan_bin}:{env.get('PATH', '')}"
        # Resolve LEAN_PATH and lean binary once via `lake env` to keep tests fast
        probe = subprocess.run(
            ["lake", "env", "python3", "-c", "import os, shutil; print(shutil.which('lean')); print(os.environ['LEAN_PATH'])"],
            cwd=LEAN_DIR,
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        lines = [l.strip() for l in probe.stdout.splitlines() if l.strip()]
        cls.lean_bin = lines[-2]
        cls.lean_env = env.copy()
        cls.lean_env["LEAN_PATH"] = lines[-1]

    def run_lean(self, body: str, extra_imports: str = "") -> subprocess.CompletedProcess[str]:
        src = LINTER_HEADER + extra_imports + "\n" + body + "\n"
        with tempfile.NamedTemporaryFile(
            "w", suffix=".lean", dir=LEAN_DIR, delete=False, encoding="utf-8"
        ) as tf:
            tf.write(src)
            tmp = tf.name
        try:
            return subprocess.run(
                [self.lean_bin, *LINTER_FLAGS, tmp],
                cwd=LEAN_DIR,
                env=self.lean_env,
                capture_output=True,
                text=True,
            )
        finally:
            os.unlink(tmp)

    def test_01_rejects_direct_sorry(self) -> None:
        res = self.run_lean(
            AXIOM_AUDIT_SNIPPET
            + """
theorem bad_sorry : 1 = 2 := by sorry
#assert_standard_axioms bad_sorry
"""
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("sorryAx", res.stdout + res.stderr)

    def test_02_rejects_transitive_sorry_helper(self) -> None:
        res = self.run_lean(
            AXIOM_AUDIT_SNIPPET
            + """
private theorem helper_hole : 1 = 2 := by sorry
theorem main_using_hole : 1 = 2 := helper_hole
#assert_standard_axioms main_using_hole
"""
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("sorryAx", res.stdout + res.stderr)

    def test_03_rejects_native_decide(self) -> None:
        res = self.run_lean(
            AXIOM_AUDIT_SNIPPET
            + """
theorem bad_native : 2 + 2 = 4 := by native_decide
#assert_standard_axioms bad_native
"""
        )
        self.assertNotEqual(res.returncode, 0)
        out = res.stdout + res.stderr
        self.assertTrue("native_decide" in out or "Lean.ofReduceBool" in out, out)

    def test_04_rejects_bv_decide(self) -> None:
        # Use a bitvector identity that exercises the SAT/LRAT oracle (not purely `bv_normalize`)
        # so Lean injects `Lean.ofReduceBool` / `Lean.trustCompiler` / `_native.bv_decide.*`.
        res = self.run_lean(
            AXIOM_AUDIT_SNIPPET
            + """
theorem bad_bv (x y : BitVec 8) : x + y = (x ^^^ y) + ((x &&& y) <<< 1) := by bv_decide
#assert_standard_axioms bad_bv
""",
            extra_imports="import Std.Tactic.BVDecide\n",
        )
        self.assertNotEqual(res.returncode, 0)
        out = res.stdout + res.stderr
        self.assertIn("non-standard axioms", out)

    def test_05_rejects_multigoal(self) -> None:
        res = self.run_lean(
            """
theorem bad_multigoal (a b : Nat) : a = a ∧ b = b := by
  constructor
  rfl
  rfl
"""
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Please focus on the current goal", res.stdout + res.stderr)

    def test_06_rejects_dishonest_show(self) -> None:
        res = self.run_lean(
            """
def myId (n : Nat) : Nat := n
theorem bad_show (n : Nat) : myId n = n := by
  show n = n
  rfl
"""
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("show", res.stdout + res.stderr)

    def test_07_rejects_unscoped_max_heartbeats(self) -> None:
        res = self.run_lean(
            """
set_option maxHeartbeats 400000
theorem ok_body : True := trivial
"""
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Unscoped option maxHeartbeats", res.stdout + res.stderr)

    def test_08_rejects_undocumented_scoped_max_heartbeats(self) -> None:
        res = self.run_lean(
            """
set_option maxHeartbeats 400000 in
theorem ok_body : True := trivial
"""
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("comment explaining the need", res.stdout + res.stderr)

    def test_09_rejects_deprecated_if_pos(self) -> None:
        res = self.run_lean(
            """
theorem bad_if_pos (h : True) : (if True then 1 else 2) = 1 := by
  rw [if_pos h]
"""
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("if_pos", res.stdout + res.stderr)

    def test_10_rejects_unused_simp_arg(self) -> None:
        res = self.run_lean(
            """
theorem bad_unused_simp (x : Nat) : x + 0 = x := by
  simp [Nat.mul_one]
"""
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("This simp argument is unused", res.stdout + res.stderr)

    def test_11_rejects_unreachable_tactic(self) -> None:
        res = self.run_lean(
            """
theorem bad_unreachable (x : Nat) : x = x := by
  rfl <;> omega
"""
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("this tactic is never executed", res.stdout + res.stderr)

    def test_12_accepts_clean_near_miss_proof(self) -> None:
        res = self.run_lean(
            AXIOM_AUDIT_SNIPPET
            + """
/-- Clean kernel proof mentioning sorry, bv_decide, and native_decide only in docs. -/
theorem clean_near_miss (x : BitVec 8) : (x &&& x) = x := by
  ext i hi
  simp

#assert_standard_axioms clean_near_miss
"""
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual((res.stdout + res.stderr).strip(), "")


if __name__ == "__main__":
    unittest.main()
