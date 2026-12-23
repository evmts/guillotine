"""Tests for verify_settlement.py. Run: python3 -m unittest blood/verify/test_settlement.py

The IR fixture copies the shape of one normalized Blood build, so these tests
check the verifier and prove nothing about the library. A missing z3 fails them.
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
import verify_settlement as s  # noqa: E402

SOLVER = s.v.Solver("z3", 300)
HASH = "0123456789abcdef" * 2
SETTLE_NAME = f"blood$guillotine_guillotine.tx_settle_gas${HASH}"
CAP_NAME = f"blood$guillotine_guillotine.tx_refund_cap${HASH}"
TOP = 2**64 - 1

CAP = f"""
define hidden fastcc noundef i64 @"{CAP_NAME}"(i64 noundef %arg_0) #1 {{
entry_alloca:
  %r_2 = udiv i64 %arg_0, 5
  ret i64 %r_2
}}
"""

SETTLE = """
define hidden fastcc { i64, i64, i64 } @"SETTLE_NAME"(i64 noundef %arg_0, i64 noundef %arg_1, i64 noundef %arg_2, i64 noundef %arg_3) #2 align 64 {
entry_alloca:
  %r_2 = icmp ult i64 %arg_1, %arg_0
  %r_5 = sub nuw i64 %arg_0, %arg_1
  %slot_10.0 = select i1 %r_2, i64 %r_5, i64 0
  %r_9 = call fastcc i64 @"CAP_NAME"(i64 %slot_10.0)
  %r_12 = icmp ult i64 %arg_2, %r_9
  %slot_11.0 = select i1 %r_12, i64 %arg_2, i64 %r_9
  %ovp_0 = call { i64, i1 } @llvm.usub.with.overflow.i64(i64 %slot_10.0, i64 %slot_11.0)
  %ovb_0 = extractvalue { i64, i1 } %ovp_0, 1
  br i1 %ovb_0, label %ov_trap_0, label %ov_ok_0, !prof !2

ov_trap_0:                                        ; preds = %entry_alloca
  call void @__blood_trap_integer_overflow(ptr nonnull @.lsite_0) #17
  unreachable

ov_ok_0:                                          ; preds = %entry_alloca
  %r_18 = extractvalue { i64, i1 } %ovp_0, 0
  %r_21 = icmp ult i64 %r_18, %arg_3
  %slot_12.0 = select i1 %r_21, i64 %arg_3, i64 %r_18
  %r_27 = icmp ult i64 %slot_12.0, %arg_0
  %slot_13.0 = select i1 %r_27, i64 %slot_12.0, i64 %arg_0
  %r_33 = sub nuw i64 %arg_0, %slot_13.0
  %0 = insertvalue { i64, i64, i64 } poison, i64 %slot_13.0, 0
  %1 = insertvalue { i64, i64, i64 } %0, i64 %r_33, 1
  %retb_45 = insertvalue { i64, i64, i64 } %1, i64 %slot_11.0, 2
  ret { i64, i64, i64 } %retb_45
}
""".replace("SETTLE_NAME", SETTLE_NAME).replace("CAP_NAME", CAP_NAME)

ATTRIBUTES = """
attributes #1 = { inlinehint nounwind willreturn }
attributes #2 = { nounwind }
"""
IR = CAP + SETTLE + ATTRIBUTES

# One mutant per instruction: 4 icmp, 4 select, 2 sub, 3 insertvalue, the overflow call, the branch, the division.
MUTANTS = 16


def settle(limit, left, counter, floor):
    """The settlement rules on Python integers."""
    spent = max(limit - left, 0)
    refund = min(counter, spent // 5)
    used = min(max(spent - refund, floor), limit)
    return used, limit - used, refund


@contextlib.contextmanager
def quietly():
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        yield


class SettlementTest(unittest.TestCase):
    def edit(self, old, new, source=IR):
        self.assertEqual(source.count(old), 1, old)
        return source.replace(old, new)

    def failures(self, ir):
        """Returns the checks that fail, with their counterexamples."""
        _, checks = s.verify(s.Module(ir), SETTLE_NAME, SOLVER)
        return {name: found for name, found in checks.items() if found is not None}

    def test_definitions_match_integers(self):
        edges = (0, 1, 4, 5, 6, 21000, 2**63, TOP - 1, TOP)
        wrong = []
        for limit in edges:
            for left in edges:
                for counter in (0, 1, 4200, TOP):
                    for floor in (0, 21000, TOP):
                        values = dict(zip(s.INPUTS, (limit, left, counter, floor)))
                        used, rest, refund = settle(*values.values())
                        fixed = " ".join(f"(= {name} {s.v.const(value, 64)})" for name, value in values.items())
                        same = (
                            f"(= want_used {s.v.const(used, 64)}) (= want_left {s.v.const(rest, 64)}) "
                            f"(= want_refund {s.v.const(refund, 64)})"
                        )
                        wrong.append(f"(and {fixed} (not (and {same})))")
        inputs = "".join(f"(declare-const {name} (_ BitVec 64))" for name in s.INPUTS)
        script = f"{inputs}{s.DEFINITIONS}(assert {s.v.any_of(wrong)})(check-sat)"
        self.assertEqual(SOLVER.run(script), "unsat")

    def test_properties_without_division_allow_one_result(self):
        names = (*s.INPUTS, *s.OUTPUTS)
        constants = "".join(f"(declare-const {name} (_ BitVec 64))" for name in names)
        exact = [claim for name, claim in s.PROPERTIES.items() if name.endswith("is exact")]
        others = [claim for name, claim in s.PROPERTIES.items() if not name.endswith("is exact")]
        self.assertEqual((len(exact), len(others)), (3, 8))
        self.assertFalse([claim for claim in others if "want_" in claim or "cap" in claim or "udiv" in claim])
        given = " ".join(others)
        script = f"{constants}{s.DEFINITIONS}(assert (and {given}))"
        self.assertEqual(SOLVER.run(f"{script}(check-sat)"), "sat")
        self.assertEqual(SOLVER.run(f"{script}(assert (not (and {' '.join(exact)})))(check-sat)"), "unsat")

    def test_proves_correct_code_and_refutes_every_mutant(self):
        with quietly():
            entry = s.check(IR, SOLVER)
        self.assertEqual(entry["mutants"], {"refuted": MUTANTS, "survived": []})
        self.assertEqual((entry["proved"], entry["passed"]), (True, True))
        self.assertEqual(entry["visited"], sorted([CAP_NAME, SETTLE_NAME]))
        self.assertLessEqual({*s.PROPERTIES, "always returns", "never returns poison"}, entry["checks"].keys())

    def test_wrong_code_fails_the_matching_check(self):
        for old, new, expected in (
            # The divisor before EIP-3529.
            ("udiv i64 %arg_0, 5", "udiv i64 %arg_0, 2", "the refund is at most a fifth of the gas spent"),
            ("udiv i64 %arg_0, 5", "udiv i64 %arg_0, 10", "the refund is the largest allowed"),
            ("i64 %arg_2, i64 %r_9\n", "i64 %r_9, i64 %r_9\n", "the refund is at most the counter"),
            ("i64 %arg_3, i64 %r_18\n", "i64 %r_18, i64 %r_18\n", "gas_used is at least a floor within the limit"),
            ("i64 %slot_11.0, 2", "i64 0, 2", "refund_applied is exact"),
            ("i64 %r_33, 1", "i64 %arg_1, 1", "gas_used + gas_left is the gas limit"),
            ("i64 %slot_12.0, i64 %arg_0\n", "i64 %slot_12.0, i64 %slot_12.0\n", "never returns poison"),
            ("%1, i64 %slot_11.0, 2", "poison, i64 %slot_11.0, 2", "never returns poison"),
            ("  ret { i64, i64, i64 } %retb_45", "  unreachable", "always returns"),
        ):
            with self.subTest(new=new):
                self.assertIn(expected, self.failures(self.edit(old, new)))

    def test_a_reachable_trap_is_refuted(self):
        wrong = self.edit("(i64 %slot_10.0, i64 %slot_11.0)", "(i64 %slot_11.0, i64 %slot_10.0)")
        self.assertRegex(" ".join(self.failures(wrong)), "unmodelled code: call void @__blood_trap")

    def test_one_wrong_input_is_found(self):
        wrong = self.edit(
            "  %0 = insertvalue { i64, i64, i64 } poison, i64 %slot_13.0, 0",
            "  %odd = icmp eq i64 %arg_0, 777\n  %off = zext i1 %odd to i64\n  %bad = add i64 %slot_13.0, %off\n"
            "  %0 = insertvalue { i64, i64, i64 } poison, i64 %bad, 0",
        )
        self.assertEqual(self.failures(wrong)["gas_used is exact"]["in_limit"], 777)

    def test_other_uses_of_three_fields_are_not_trusted(self):
        for line in (
            "%x = extractvalue { i64, i64, i64 } %retb_45, 0",
            "%x = freeze { i64, i64, i64 } %retb_45",
            "%x = insertvalue { i64, i64, i64 } %retb_45, i64 0, 3",
        ):
            with self.subTest(line=line):
                wrong = self.edit("  ret { i64, i64, i64 }", f"  {line}\n  ret {{ i64, i64, i64 }}")
                self.assertRegex(" ".join(self.failures(wrong)), "unmodelled")

    def test_malformed_code_is_rejected(self):
        for old, new in (
            ("ret { i64, i64, i64 } %retb_45", "ret { i64, i64, i64 } %r_33"),
            ("ret { i64, i64, i64 } %retb_45", "ret i64 %r_33"),
            ("ret { i64, i64, i64 } %retb_45", "ret { i64, i64, i64 } %missing"),
            ("i64 %slot_11.0, 2", "i64 %ovb_0, 2"),
            (", i64 noundef %arg_3)", ")"),
            ("i64 noundef %arg_3)", "i32 noundef %arg_3)"),
            ("br i1 %ovb_0, label %ov_trap_0,", "br i1 %ovb_0, label %entry_alloca,"),
            ("hidden fastcc { i64, i64, i64 }", "hidden fastcc i64"),
            ("hidden fastcc { i64, i64, i64 }", "hidden fastcc { i64, i64, i32 }"),
            ("hidden fastcc { i64, i64, i64 }", "hidden { i64, i64, i64 }"),
        ):
            with self.subTest(new=new), self.assertRaises(s.v.Reject):
                self.failures(self.edit(old, new))

    def test_a_false_claim_that_holds_is_rejected(self):
        with mock.patch.object(s, "FALSE_CLAIMS", ("(= used want_used)",)), self.assertRaises(s.v.Reject):
            self.failures(IR)

    def test_mutations(self):
        for line, changed in (
            ("%q = udiv i64 %a, 5", "%q = udiv i64 %a, 6"),
            ("%q = select i1 %c, i64 %a, i64 0, !prof !3", "%q = select i1 %c, i64 0, i64 %a, !prof !3"),
            ("br i1 %c, label %a, label %b, !prof !2", "br i1 %c, label %b, label %a, !prof !2"),
            (
                "%1 = insertvalue { i64, i64, i64 } %0, i64 %r, 2",
                "%1 = insertvalue { i64, i64, i64 } %0, i64 %r, 0",
            ),
            ("%q = icmp ult i64 %a, %b", "%q = icmp uge i64 %a, %b"),
            ("%q = sub nuw i64 %a, %b", "%q = add i64 %a, %b"),
            ("br label %a", None),
            ("ret { i64, i64, i64 } %q", None),
        ):
            with self.subTest(line=line):
                self.assertEqual(s.mutants(line), changed)

    def test_mutants_must_exist_and_be_refuted(self):
        for outcome in ((1, ["survivor"]), (0, [])):
            with self.subTest(outcome=outcome), mock.patch.object(s, "mutate", return_value=outcome), quietly():
                entry = s.check(IR, SOLVER)
                self.assertEqual((entry["proved"], entry["passed"]), (True, False))

    # The captured modules. `linked` went into the IR; `caller` holds copies that clang may inline.
    @staticmethod
    def capture(folder, linked=IR, caller=None):
        captured = Path(folder) / "captured"
        captured.mkdir()
        (captured / "aaaa").write_text(linked)
        (captured / "bbbb").write_text(
            IR.replace("define hidden", "define available_externally") if caller is None else caller
        )
        return captured, [hashlib.sha256(linked.encode()).hexdigest()]

    def copies(self, visited=(CAP_NAME, SETTLE_NAME), inputs=None, **modules):
        with tempfile.TemporaryDirectory() as folder:
            captured, hashes = self.capture(folder, **modules)
            hashes = hashes if inputs is None else inputs
            return s.check_copies(captured, hashes, {CAP_NAME, SETTLE_NAME}, list(visited))

    def test_matching_copies_pass(self):
        before = s.v.PROOF_TARGETS
        self.assertEqual(self.copies(), {"passed": True, "files": 2, "copies": 2})
        self.assertIs(s.v.PROOF_TARGETS, before)

    def test_bad_copies_are_rejected(self):
        before = s.v.PROOF_TARGETS
        copy = IR.replace("define hidden", "define available_externally")
        for case in (
            {"caller": copy.replace("udiv i64 %arg_0, 5", "udiv i64 %arg_0, 2")},
            {"caller": copy.replace("icmp ult i64 %r_18", "icmp ule i64 %r_18")},
            {"caller": IR + "\n; a second linked definition"},
            {"linked": CAP + ATTRIBUTES},
            {"linked": "", "caller": ""},
            {"inputs": []},
            {"inputs": ["00"]},
            {"inputs": [hashlib.sha256(copy.encode()).hexdigest()]},
            {"visited": (CAP_NAME, SETTLE_NAME, "blood$std.u64.min")},
        ):
            with self.subTest(case=str(case)[:80]), self.assertRaises(s.v.Reject):
                self.copies(**case)
        self.assertIs(s.v.PROOF_TARGETS, before)

    @staticmethod
    def pins(text, inputs, verifier=None):
        """The parts of ir_pins.json that verify_settlement.py reads. By default they match."""
        verifier = verifier or hashlib.sha256((s.HERE / "verify_ir.py").read_bytes()).hexdigest()
        digest = hashlib.sha256((text or "").encode()).hexdigest()
        return json.dumps(
            {
                "verifiers": {"verify_ir.py": verifier},
                "verify_ir": {"ir_sha256": digest},
                "raw_inputs_sha256": inputs,
            }
        )

    def run_main(self, text, pins=None, captured=True):
        """Runs the command line over a stale passing report."""
        with tempfile.TemporaryDirectory() as folder:
            path, report, pin = (Path(folder) / name for name in ("guillotine.ll", "settlement.json", "ir_pins.json"))
            modules, hashes = self.capture(folder)
            report.write_text('{"passed": true}')
            pin.write_text(self.pins(text, hashes) if pins is None else pins)
            if text is not None:
                path.write_text(text)
            command = [str(path), "--pins", str(pin), "--report", str(report)]
            command += ["--captured", str(modules)] if captured else []
            with quietly():
                code = s.main(command)
            return code, json.loads(report.read_text())

    def test_command_line_passes_on_a_complete_proof(self):
        code, report = self.run_main(IR)
        self.assertEqual((code, report["passed"], report["copies"]["passed"]), (0, True, True), report)
        self.assertEqual(report["ir_sha256"], hashlib.sha256(IR.encode()).hexdigest())
        self.assertEqual(report["verifiers"].keys(), set(s.VERIFIERS))

    def test_command_line_fails_without_the_captured_modules(self):
        code, report = self.run_main(IR, captured=False)
        self.assertEqual((code, report["passed"], report["copies"]["passed"]), (1, False, False))
        self.assertTrue(report["functions"][s.TARGET]["passed"])
        self.assertIn("--captured", report["error"])

    def test_command_line_fails_on_bad_input(self):
        for text in (
            None,
            "",
            "define void @broken() {\n",
            IR.replace(CAP, ""),
            IR.replace(SETTLE, ""),
            IR + SETTLE.replace(HASH, HASH[::-1]),
            IR.replace("udiv i64 %arg_0, 5", "udiv i64 %arg_0, 2"),
        ):
            with self.subTest(text=(text or "")[-80:]):
                code, report = self.run_main(text)
                self.assertEqual((code, report["passed"]), (1, False))

    def test_ir_must_match_the_pins(self):
        for pins in (self.pins(IR + "\n", []), self.pins(IR, [], "00"), "{}", "[]", "not json"):
            with self.subTest(pins=pins):
                code, report = self.run_main(IR, pins)
                self.assertEqual((code, report["passed"], report["functions"]), (1, False, {}))

    def test_a_crash_leaves_no_stale_report(self):
        with tempfile.TemporaryDirectory() as folder:
            report = Path(folder) / "settlement.json"
            report.write_text('{"passed": true}')
            with mock.patch.object(s.v, "digest", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
                s.main([__file__, "--pins", __file__, "--report", str(report)])
            self.assertFalse(report.exists())

    def test_the_report_must_not_replace_an_input(self):
        with tempfile.TemporaryDirectory() as folder:
            path, pins = Path(folder) / "guillotine.ll", Path(folder) / "ir_pins.json"
            path.write_text(IR)
            pins.write_text("{}")
            captured, _ = self.capture(folder)
            for report in (path, pins, captured / "aaaa"):
                command = [str(path), "--pins", str(pins), "--captured", str(captured), "--report", str(report)]
                with self.subTest(report=report.name), quietly(), self.assertRaises(SystemExit) as stop:
                    s.main(command)
                self.assertEqual(stop.exception.code, 2)
            self.assertEqual((path.read_text(), pins.read_text()), (IR, "{}"))
            self.assertEqual((captured / "aaaa").read_text(), IR)


if __name__ == "__main__":
    unittest.main()
