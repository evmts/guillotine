"""Tests for verify_w4.py. Run: python3 -m unittest blood/verify/test_w4.py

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
import verify_w4 as w4  # noqa: E402

SOLVER = w4.v.Solver("z3", 60)
HASH = "0123456789abcdef" * 2
TOP = 2**64 - 1
LAST_SUM = 1844674407370953061  # The most tokens whose floor fits in 64 bits.
LAST_PRODUCT = 1844674407370955161  # The most tokens whose product with 10 fits.

REFUND = f"""
define hidden fastcc noundef i64 @"blood$guillotine_guillotine.tx_refund_cap${HASH}"(i64 noundef %arg_0) #7 {{
entry_alloca:
  %q_1 = udiv i64 %arg_0, 5
  ret i64 %q_1
}}
"""

FLOOR_HEADER = (
    f'define hidden fastcc noundef i64 @"blood$guillotine_guillotine.tx_data_floor${HASH}"(i64 noundef %arg_0) #7 {{'
)
FLOOR = f"""
{FLOOR_HEADER}
entry_alloca:
  %f_1 = call fastcc i64 @"blood$std.u64.saturating_mul${HASH}"(i64 %arg_0, i64 10)
  %f_2 = call fastcc i64 @"blood$std.u64.saturating_add${HASH}"(i64 21000, i64 %f_1)
  ret i64 %f_2
}}
"""

# Standard library bodies, which Blood copies into the module that calls them.
STD = f"""
define available_externally fastcc noundef i64 @"blood$std.u64.saturating_mul${HASH}"(i64 noundef %arg_0, i64 noundef %arg_1) #7 {{
entry_alloca:
  %m_1 = call {{ i64, i1 }} @llvm.umul.with.overflow.i64(i64 %arg_0, i64 %arg_1)
  %m_2 = extractvalue {{ i64, i1 }} %m_1, 1
  %m_3 = extractvalue {{ i64, i1 }} %m_1, 0
  %m_4 = select i1 %m_2, i64 -1, i64 %m_3
  ret i64 %m_4
}}

define available_externally fastcc noundef i64 @"blood$std.u64.saturating_add${HASH}"(i64 noundef %arg_0, i64 noundef %arg_1) #7 {{
entry_alloca:
  %s_1 = add i64 %arg_0, %arg_1
  %s_2 = icmp ult i64 %s_1, %arg_0
  %s_3 = select i1 %s_2, i64 -1, i64 %s_1
  ret i64 %s_3
}}
"""

# The same function if the library calls are inlined and folded.
FLOOR_FOLDED = f"""
{FLOOR_HEADER}
entry_alloca:
  %m_1 = call {{ i64, i1 }} @llvm.umul.with.overflow.i64(i64 %arg_0, i64 10)
  %m_2 = extractvalue {{ i64, i1 }} %m_1, 1
  %m_3 = extractvalue {{ i64, i1 }} %m_1, 0
  %m_4 = select i1 %m_2, i64 -1, i64 %m_3
  %f_2 = call i64 @llvm.uadd.sat.i64(i64 %m_4, i64 21000)
  ret i64 %f_2
}}
"""

ATTRIBUTES = """
attributes #7 = { nounwind }
"""
IR = REFUND + FLOOR + STD + ATTRIBUTES
FOLDED = REFUND + FLOOR_FOLDED + ATTRIBUTES


class W4Test(unittest.TestCase):
    def check(self, ir, name):
        with w4.setup():
            return w4.w2.verify(w4.v.Module(ir), name, SOLVER)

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
            {name: spec.limit for name, spec in w4.SPECS.items()}, {"tx_refund_cap": TOP, "tx_data_floor": TOP}
        )

    def test_capture_selects_both_functions(self):
        self.assertLessEqual(w4.SPECS.keys(), set(w4.v.PROOF_TARGETS))

    def test_specifications_match_integers(self):
        gas = (*range(12), 60000, 2**24, 2**32, 2**63 - 1, 2**63, *range(TOP - 6, TOP + 1))
        tokens = (0, 1, 2, 400, 2**32, 2**63, TOP - 1, TOP)
        tokens += tuple(edge + step for edge in (LAST_SUM, LAST_PRODUCT) for step in (-1, 0, 1, 2))
        points = {
            "tx_refund_cap": [(n, n // 5) for n in gas],
            "tx_data_floor": [(n, min(21000 + 10 * n, TOP)) for n in tokens],
        }
        self.assertEqual(points.keys(), w4.SPECS.keys())
        for name, cases in points.items():
            wrong = [
                f"(let ((arg (_ bv{arg} 64))) (not (= {w4.SPECS[name].result} (_ bv{want} 64))))"
                for arg, want in cases
            ]
            with self.subTest(name=name):
                self.assertEqual(SOLVER.run(f"(assert {w4.v.any_of(wrong)})(check-sat)"), "unsat")

    def test_probes_sit_on_the_saturation_edges(self):
        self.assertLessEqual(21000 + 10 * LAST_SUM, TOP)
        self.assertGreater(21000 + 10 * (LAST_SUM + 1), TOP)
        self.assertLessEqual(10 * LAST_PRODUCT, TOP)
        self.assertGreater(10 * (LAST_PRODUCT + 1), TOP)
        edges = {LAST_SUM, LAST_SUM + 1, LAST_PRODUCT, LAST_PRODUCT + 1}
        self.assertLessEqual(edges, set(w4.SPECS["tx_data_floor"].probes))

    def test_proves_correct_code_and_refutes_every_mutant(self):
        # The counts are the instructions that the runner can change in each fixture.
        for form, ir, counts in (
            ("calls", IR, {"tx_refund_cap": 1, "tx_data_floor": 3}),
            ("folded", FOLDED, {"tx_refund_cap": 1, "tx_data_floor": 2}),
        ):
            for name, count in counts.items():
                with self.subTest(form=form, name=name), w4.setup():
                    self.assertEqual(w4.w2.verify(w4.v.Module(ir), name, SOLVER).reasons, [])
                    self.assertEqual(w4.w2.mutate(ir, name, SOLVER), (count, []))

    def test_division_mutants(self):
        for line, changed in (
            ("%q = udiv i64 %a, 5", "%q = udiv i64 %a, 6"),
            ("%q = udiv exact i64 %a, 5, !dbg !7", "%q = udiv i64 %a, 6, !dbg !7"),
            ("%q = add nuw i64 %a, 5", "%q = sub i64 %a, 5"),
            ("%q = udiv i64 %a, %b", None),
            ("ret i64 %q", None),
        ):
            with self.subTest(line=line):
                self.assertEqual(w4.mutants(line), changed)

    def test_setup_restores_the_shared_modules(self):
        before = (w4.v.mutants, w4.w2.SPECS)
        with self.assertRaises(ValueError), w4.setup():
            self.assertIs(w4.v.mutants, w4.mutants)
            self.assertIs(w4.w2.SPECS, w4.SPECS)
            raise ValueError
        self.assertEqual((w4.v.mutants, w4.w2.SPECS), before)

    def test_wrong_refund_cap_is_refuted(self):
        name, code = "tx_refund_cap", "udiv i64 %arg_0, 5"
        # EIP-3529 replaced the divisor 2.
        for divisor in (1, 2, 4, 6, 10):
            with self.subTest(divisor=divisor):
                self.refuted(name, self.edit(code, f"udiv i64 %arg_0, {divisor}"))
        self.refuted(name, self.edit(code, "urem i64 %arg_0, 5"))
        self.refuted(name, self.edit(code, "udiv i64 %arg_0, 0"), "zero or poison divisor")
        self.refuted(name, self.edit(code, "udiv exact i64 %arg_0, 5"), "returns poison")
        self.refuted(name, self.edit(code, "sdiv i64 %arg_0, 5"), "unmodelled")
        # Rounding up instead of down.
        self.refuted(
            name, self.edit("  ret i64 %q_1", "  %up = add i64 %arg_0, 4\n  %bad = udiv i64 %up, 5\n  ret i64 %bad")
        )

    def test_wrong_floor_price_is_refuted(self):
        name = "tx_data_floor"
        # The standard token price is 4.
        for factor in (0, 4, 9, 11):
            with self.subTest(factor=factor):
                self.refuted(name, self.edit("i64 %arg_0, i64 10)", f"i64 %arg_0, i64 {factor})"))
        for base in (0, 20999, 21001, 53000):
            with self.subTest(base=base):
                self.refuted(name, self.edit("(i64 21000,", f"(i64 {base},"))

    def test_wrong_floor_saturation_is_refuted(self):
        name = "tx_data_floor"
        for old, new in (
            ("ret i64 %m_4", "ret i64 %m_3"),
            ("ret i64 %s_3", "ret i64 %s_1"),
            ("select i1 %m_2, i64 -1,", "select i1 %m_2, i64 0,"),
            ("select i1 %s_2, i64 -1,", "select i1 %s_2, i64 -2,"),
        ):
            with self.subTest(new=new):
                self.assertGreater(self.refuted(name, self.edit(old, new)).counterexample, LAST_SUM)

    def test_code_that_does_not_return_is_refuted(self):
        for name, value in (("tx_refund_cap", "q_1"), ("tx_data_floor", "f_2")):
            with self.subTest(name=name):
                self.refuted(name, self.edit(f"  ret i64 %{value}", "  unreachable"), "unreachable|not return")

    def test_one_wrong_input_is_found(self):
        for name, value, point in (("tx_refund_cap", "q_1", 777), ("tx_data_floor", "f_2", 401)):
            wrong = self.edit(
                f"  ret i64 %{value}",
                f"  %odd = icmp eq i64 %arg_0, {point}\n  %off = zext i1 %odd to i64\n"
                f"  %bad = add i64 %{value}, %off\n  ret i64 %bad",
            )
            with self.subTest(name=name):
                self.assertEqual(self.refuted(name, wrong).counterexample, point)

    def test_mutants_must_exist_and_be_refuted(self):
        for outcome in ((1, ["survivor"]), (0, [])):
            with self.subTest(outcome=outcome), mock.patch.object(w4.w2, "mutate", return_value=outcome):
                with contextlib.redirect_stdout(io.StringIO()):
                    entries = w4.check(IR, SOLVER)
                self.assertEqual(
                    [(entry["proved"], entry["passed"]) for entry in entries.values()], [(True, False)] * 2
                )

    @staticmethod
    def pins(text, verifier=None):
        """The parts of ir_pins.json that verify_w4.py reads. By default they match."""
        verifier = verifier or hashlib.sha256((w4.HERE / "verify_ir.py").read_bytes()).hexdigest()
        digest = hashlib.sha256((text or "").encode()).hexdigest()
        return json.dumps({"verifiers": {"verify_ir.py": verifier}, "verify_ir": {"ir_sha256": digest}})

    def run_main(self, text, pins=None, targets=tuple(w4.SPECS)):
        """Runs the command line over a stale passing report."""
        with tempfile.TemporaryDirectory() as folder:
            path, report, pin = (Path(folder) / name for name in ("guillotine.ll", "tx.json", "ir_pins.json"))
            report.write_text('{"passed": true}')
            pin.write_text(self.pins(text) if pins is None else pins)
            if text is not None:
                path.write_text(text)
            with (
                mock.patch.object(w4.v, "PROOF_TARGETS", targets),
                contextlib.redirect_stdout(io.StringIO()),
                contextlib.redirect_stderr(io.StringIO()),
            ):
                code = w4.main([str(path), "--pins", str(pin), "--report", str(report)])
            return code, json.loads(report.read_text())

    def test_command_line_passes_only_on_a_complete_proof(self):
        code, report = self.run_main(IR)
        self.assertEqual((code, report["passed"]), (0, True))
        self.assertEqual(report["ir_sha256"], hashlib.sha256(IR.encode()).hexdigest())
        self.assertEqual(report["functions"].keys(), w4.SPECS.keys())
        self.assertEqual(report["verifiers"].keys(), set(w4.VERIFIERS))

        for text in (
            None,
            "",
            "define void @broken() {\n",
            IR.replace(REFUND, ""),
            IR.replace(FLOOR, ""),
            IR.replace(STD, ""),
            IR + REFUND.replace(HASH, HASH[::-1]),
            IR.replace("udiv i64 %arg_0, 5", "udiv i64 %arg_0, 2"),
            IR.replace("(i64 21000,", "(i64 21001,"),
        ):
            with self.subTest(text=(text or "")[-80:]):
                code, report = self.run_main(text)
                self.assertEqual((code, report["passed"]), (1, False))

    def test_ir_must_match_the_pins(self):
        for pins in (self.pins(IR + "\n"), self.pins(IR, "00"), "{}", "[]", "not json"):
            with self.subTest(pins=pins):
                code, report = self.run_main(IR, pins)
                self.assertEqual((code, report["passed"], report["functions"]), (1, False, {}))

    def test_functions_must_be_proof_targets(self):
        for targets in ((), ("tx_refund_cap",), ("tx_data_floor",)):
            with self.subTest(targets=targets):
                code, report = self.run_main(IR, targets=targets)
                self.assertEqual((code, report["passed"], report["functions"]), (1, False, {}))
                self.assertIn("PROOF_TARGETS", report["error"])

    def test_a_crash_leaves_no_stale_report(self):
        with tempfile.TemporaryDirectory() as folder:
            report = Path(folder) / "tx.json"
            report.write_text('{"passed": true}')
            with mock.patch.object(w4.v, "digest", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
                w4.main([__file__, "--pins", __file__, "--report", str(report)])
            self.assertFalse(report.exists())

    def test_the_report_must_not_replace_an_input(self):
        with tempfile.TemporaryDirectory() as folder:
            path, pins = Path(folder) / "guillotine.ll", Path(folder) / "ir_pins.json"
            path.write_text(IR)
            pins.write_text(self.pins(IR))
            for report in (path, pins):
                with self.subTest(report=report.name), contextlib.redirect_stderr(io.StringIO()):
                    with self.assertRaises(SystemExit) as stop:
                        w4.main([str(path), "--pins", str(pins), "--report", str(report)])
                    self.assertEqual(stop.exception.code, 2)
            self.assertEqual((path.read_text(), pins.read_text()), (IR, self.pins(IR)))

    def test_pins_are_mandatory(self):
        with contextlib.redirect_stderr(io.StringIO()) as errors, self.assertRaises(SystemExit) as stop:
            w4.main(["guillotine.ll", "--report", "tx.json"])
        self.assertEqual(stop.exception.code, 2)
        self.assertIn("--pins", errors.getvalue())


if __name__ == "__main__":
    unittest.main()
