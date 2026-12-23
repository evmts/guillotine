"""Tests for verify_w3.py. Run: python3 -m unittest blood/verify/test_w3.py

The IR fixtures are handwritten in the shape of normalized Blood output, so they
test the verifier and prove nothing about Blood. A missing z3 fails these tests.
"""

import contextlib
import hashlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_w3 as w3  # noqa: E402

SOLVER = w3.v.Solver("z3", 60)
HASH = "0123456789abcdef" * 2
TOP = 2**64 - 1
LAST = 92233720368547758  # The longest code whose price fits in 64 bits.

DEPLOY = f"""
define internal fastcc noundef i64 @"blood$guillotine_guillotine.call_deploy_gas${HASH}"(i64 noundef %arg_0) #7 {{
entry_alloca:
  %r_1 = icmp ugt i64 %arg_0, {LAST}
  br i1 %r_1, label %common.ret, label %bb_2

common.ret:                                       ; preds = %ov_ok_0, %entry_alloca
  %common.ret.op = phi i64 [ %r_5, %ov_ok_0 ], [ -1, %entry_alloca ]
  ret i64 %common.ret.op

bb_2:                                             ; preds = %entry_alloca
  %ovp_0 = call {{ i64, i1 }} @llvm.umul.with.overflow.i64(i64 %arg_0, i64 200)
  %ovb_0 = extractvalue {{ i64, i1 }} %ovp_0, 1
  br i1 %ovb_0, label %ov_trap_0, label %ov_ok_0, !prof !0

ov_trap_0:                                        ; preds = %bb_2
  call void @__blood_trap_integer_overflow(ptr nonnull @.lsite_0) #18
  unreachable

ov_ok_0:                                          ; preds = %bb_2
  %r_5 = extractvalue {{ i64, i1 }} %ovp_0, 0
  br label %common.ret
}}
"""

CAP_HEADER = (
    f'define hidden fastcc noundef i64 @"blood$guillotine_guillotine.call_gas_cap${HASH}"'
    "(i64 noundef %arg_0) #7 {\n"
)
CAP = f"""
{CAP_HEADER}entry_alloca:
  %r_1 = lshr i64 %arg_0, 6
  %ovp_0 = call {{ i64, i1 }} @llvm.usub.with.overflow.i64(i64 %arg_0, i64 %r_1)
  %ovb_0 = extractvalue {{ i64, i1 }} %ovp_0, 1
  br i1 %ovb_0, label %ov_trap_0, label %ov_ok_0, !prof !0

ov_trap_0:                                        ; preds = %entry_alloca
  call void @__blood_trap_integer_overflow(ptr nonnull @.lsite_1) #18
  unreachable

ov_ok_0:                                          ; preds = %entry_alloca
  %r_2 = extractvalue {{ i64, i1 }} %ovp_0, 0
  ret i64 %r_2
}}
"""

# `opt` may show that the subtraction cannot overflow and fold the trap away.
CAP_FOLDED = f"""
{CAP_HEADER}entry_alloca:
  %r_1 = lshr i64 %arg_0, 6
  %r_2 = sub nuw i64 %arg_0, %r_1
  ret i64 %r_2
}}
"""

ATTRIBUTES = """
attributes #7 = { nounwind }
attributes #18 = { cold noreturn nounwind }
!0 = !{!"branch_weights", i32 1, i32 10000}
"""
IR = DEPLOY + CAP + ATTRIBUTES
FOLDED = DEPLOY + CAP_FOLDED + ATTRIBUTES


class W3Test(unittest.TestCase):
    def check(self, ir, name):
        with w3.using(w3.w2, w3.SPECS):
            return w3.w2.verify(w3.v.Module(ir), name, SOLVER)

    def edit(self, old, new, source=IR):
        self.assertEqual(source.count(old), 1, old)
        return source.replace(old, new)

    def refuted(self, name, ir, reason="differs"):
        result = self.check(ir, name)
        self.assertFalse(result.proved)
        self.assertRegex(" ".join(result.reasons), reason)
        return result

    def test_every_u64_is_covered(self):
        self.assertEqual(
            {name: spec.limit for name, spec in w3.SPECS.items()}, {"call_deploy_gas": TOP, "call_gas_cap": TOP}
        )

    def test_specifications_match_integers(self):
        lengths = (0, 1, 2, 24575, 24576, 24577, 2**32, LAST - 1, LAST, LAST + 1, 2**63, TOP - 1, TOP)
        gas = (*range(130), 2**32, 2**58 - 1, 2**58, 2**63 - 1, 2**63, TOP - 64, TOP - 63, TOP - 1, TOP)
        points = {
            "call_deploy_gas": [(n, min(200 * n, TOP)) for n in lengths],
            # All but one 64th, rounded up: ceil(63 * n / 64).
            "call_gas_cap": [(n, (63 * n + 63) // 64) for n in gas],
        }
        self.assertEqual(points.keys(), w3.SPECS.keys())
        for name, cases in points.items():
            wrong = [
                f"(let ((arg (_ bv{arg} 64))) (not (= {w3.SPECS[name].result} (_ bv{want} 64))))"
                for arg, want in cases
            ]
            with self.subTest(name=name):
                self.assertEqual(SOLVER.run(f"(assert {w3.v.any_of(wrong)})(check-sat)"), "unsat")

    def test_proves_correct_code_and_refutes_every_mutant(self):
        for form, ir in (("checked", IR), ("folded", FOLDED)):
            for name in w3.SPECS:
                with self.subTest(form=form, name=name), w3.using(w3.w2, w3.SPECS):
                    self.assertEqual(w3.w2.verify(w3.v.Module(ir), name, SOLVER).reasons, [])
                    killed, survived = w3.w2.mutate(ir, name, SOLVER)
                    # Each fixture has exactly two instructions that the runner can change.
                    self.assertEqual((killed, survived), (2, []))

    def test_wrong_deploy_price_is_refuted(self):
        name = "call_deploy_gas"
        for factor in (0, 1, 199, 201, 2000):
            with self.subTest(factor=factor):
                changed = self.edit("i64 %arg_0, i64 200)", f"i64 %arg_0, i64 {factor})")
                self.refuted(name, changed, "differs|unmodelled.*trap")
        for sentinel in (0, -2, 2**63 - 1):
            with self.subTest(sentinel=sentinel):
                self.refuted(name, self.edit("[ -1, %entry_alloca ]", f"[ {sentinel}, %entry_alloca ]"))

    def test_wrong_deploy_saturation_is_refuted(self):
        name, guard = "call_deploy_gas", f"icmp ugt i64 %arg_0, {LAST}"
        early = self.refuted(name, self.edit(guard, f"icmp ugt i64 %arg_0, {LAST - 1}"))
        self.assertEqual(early.counterexample, LAST)
        late = self.refuted(name, self.edit(guard, f"icmp ugt i64 %arg_0, {LAST + 1}"), "unmodelled.*trap")
        self.assertEqual(late.counterexample, LAST + 1)
        self.refuted(name, self.edit(guard, f"icmp sgt i64 %arg_0, {LAST}"), "unmodelled.*trap")

    def test_wrong_gas_cap_is_refuted(self):
        name = "call_gas_cap"
        for shift in (5, 7):
            with self.subTest(shift=shift):
                self.refuted(name, self.edit("lshr i64 %arg_0, 6", f"lshr i64 %arg_0, {shift}"))
        self.refuted(name, self.edit("lshr i64", "ashr i64"))
        # Dividing before multiplying by 63 loses the remainder.
        self.refuted(name, self.edit("  ret i64 %r_2", "  %bad = mul i64 %r_1, 63\n  ret i64 %bad"))
        self.refuted(name, self.edit("  ret i64 %r_2", "  ret i64 %arg_0"))
        self.refuted(name, self.edit("  ret i64 %r_2", "  ret i64 %r_1", FOLDED))

    def test_one_wrong_input_is_found(self):
        for name, value, point in (("call_deploy_gas", "common.ret.op", 24577), ("call_gas_cap", "r_2", 777)):
            wrong = self.edit(
                f"  ret i64 %{value}",
                f"  %odd = icmp eq i64 %arg_0, {point}\n  %off = zext i1 %odd to i64\n"
                f"  %bad = add i64 %{value}, %off\n  ret i64 %bad",
            )
            with self.subTest(name=name):
                self.assertEqual(self.refuted(name, wrong).counterexample, point)

    def test_a_surviving_mutant_fails_the_check(self):
        with mock.patch.object(w3.w2, "mutate", return_value=(1, ["survivor"])):
            with contextlib.redirect_stdout(io.StringIO()):
                entries = w3.check(IR, SOLVER)
        self.assertEqual([(entry["proved"], entry["passed"]) for entry in entries.values()], [(True, False)] * 2)

    def run_main(self, text, pin=None, targets=tuple(w3.SPECS)):
        """Runs the command line. Without `pin`, the pins match the IR."""
        if pin is None:
            digest = hashlib.sha256((text or "").encode()).hexdigest()
            pin = json.dumps({"verify_ir": {"ir_sha256": digest}})
        with tempfile.TemporaryDirectory() as folder:
            path, report, pins = (Path(folder) / name for name in ("guillotine.ll", "calls.json", "ir_pins.json"))
            report.write_text('{"passed": true}')
            pins.write_text(pin)
            if text is not None:
                path.write_text(text)
            with (
                mock.patch.object(w3.v, "PROOF_TARGETS", targets),
                contextlib.redirect_stdout(io.StringIO()),
                contextlib.redirect_stderr(io.StringIO()),
            ):
                code = w3.main([str(path), "--pins", str(pins), "--report", str(report)])
            return code, json.loads(report.read_text())

    def test_command_line_passes_only_on_a_complete_proof(self):
        code, report = self.run_main(IR)
        self.assertEqual((code, report["passed"]), (0, True))
        self.assertEqual(report["ir_sha256"], hashlib.sha256(IR.encode()).hexdigest())
        self.assertEqual(report["functions"].keys(), w3.SPECS.keys())
        self.assertEqual(report["verifiers"].keys(), set(w3.VERIFIERS))

        for text in (
            None,
            "",
            "define void @broken() {\n",
            IR.replace(DEPLOY, ""),
            IR.replace(CAP, ""),
            IR + CAP.replace(HASH, HASH[::-1]),
            IR.replace("i64 %arg_0, i64 200)", "i64 %arg_0, i64 199)"),
            IR.replace("lshr i64 %arg_0, 6", "lshr i64 %arg_0, 5"),
        ):
            with self.subTest(text=(text or "")[-80:]):
                code, report = self.run_main(text)
                self.assertEqual((code, report["passed"]), (1, False))

    def test_ir_must_match_the_pins(self):
        for pin in ('{"verify_ir": {"ir_sha256": "00"}}', "{}", "[]", "not json"):
            with self.subTest(pin=pin):
                code, report = self.run_main(IR, pin)
                self.assertEqual((code, report["passed"], report["functions"]), (1, False, {}))

    def test_functions_must_be_proof_targets(self):
        for targets in ((), ("call_gas_cap",), ("call_deploy_gas",)):
            with self.subTest(targets=targets):
                code, report = self.run_main(IR, targets=targets)
                self.assertEqual((code, report["passed"], report["functions"]), (1, False, {}))
                self.assertIn("PROOF_TARGETS", report["error"])

    def test_pins_are_mandatory(self):
        with contextlib.redirect_stderr(io.StringIO()) as errors, self.assertRaises(SystemExit) as stop:
            w3.main(["guillotine.ll", "--report", "calls.json"])
        self.assertEqual(stop.exception.code, 2)
        self.assertIn("--pins", errors.getvalue())


if __name__ == "__main__":
    unittest.main()
