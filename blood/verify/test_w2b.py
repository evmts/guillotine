"""Tests for verify_w2b_ir.py. Run: python3 -m unittest blood/verify/test_w2b.py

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

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_w2b_ir as b  # noqa: E402

SOLVER = b.v.Solver("z3", 60)
HASH = "0123456789abcdef" * 2
TOP = 2**64 - 1

LOG_GAS = f"""
define internal fastcc noundef i64 @"blood$guillotine_guillotine.ctx_log_data_gas${HASH}"(i64 noundef %arg_0) #7 {{
entry_alloca:
  %ovp_0 = call {{ i64, i1 }} @llvm.umul.with.overflow.i64(i64 %arg_0, i64 8)
  %ovb_0 = extractvalue {{ i64, i1 }} %ovp_0, 1
  br i1 %ovb_0, label %ov_trap_0, label %ov_ok_0, !prof !0

ov_trap_0:                                        ; preds = %entry_alloca
  call void @__blood_trap_integer_overflow(ptr nonnull @.lsite_0) #18
  unreachable

ov_ok_0:                                          ; preds = %entry_alloca
  %r_3 = extractvalue {{ i64, i1 }} %ovp_0, 0
  ret i64 %r_3
}}
"""

DISTANCE_HEADER = (
    f'define internal fastcc noundef i64 @"blood$guillotine_guillotine.ctx_block_distance${HASH}"'
    "(i64 noundef %arg_0) #7 {\n"
)
DISTANCE = f"""
{DISTANCE_HEADER}entry_alloca:
  %zero = icmp eq i64 %arg_0, 0
  %old = icmp ugt i64 %arg_0, 256
  %outside = or i1 %zero, %old
  br i1 %outside, label %common.ret, label %bb_2

common.ret:                                       ; preds = %ov_ok_0, %entry_alloca
  %common.ret.op = phi i64 [ %r_5, %ov_ok_0 ], [ 256, %entry_alloca ]
  ret i64 %common.ret.op

bb_2:                                             ; preds = %entry_alloca
  %ovp_0 = call {{ i64, i1 }} @llvm.usub.with.overflow.i64(i64 %arg_0, i64 1)
  %ovb_0 = extractvalue {{ i64, i1 }} %ovp_0, 1
  br i1 %ovb_0, label %ov_trap_0, label %ov_ok_0, !prof !0

ov_trap_0:                                        ; preds = %bb_2
  call void @__blood_trap_integer_overflow(ptr nonnull @.lsite_1) #18
  unreachable

ov_ok_0:                                          ; preds = %bb_2
  %r_5 = extractvalue {{ i64, i1 }} %ovp_0, 0
  br label %common.ret
}}
"""

# `opt` may fold the branches into this form.
DISTANCE_MIN = f"""
{DISTANCE_HEADER}entry_alloca:
  %less = add i64 %arg_0, -1
  %r_1 = call i64 @llvm.umin.i64(i64 %less, i64 256)
  ret i64 %r_1
}}
"""

ADDRESS = f"""
define internal fastcc void @"blood$guillotine_guillotine.state_address${HASH}"(ptr noalias nonnull sret(%S_w) align 8 dereferenceable(32) %__sret, ptr noalias nonnull readonly align 8 captures(none) dereferenceable(32) %arg_0) #8 {{
entry_alloca:
  %r_0 = load i64, ptr %arg_0, align 8
  %gep_f_1 = getelementptr inbounds nuw i8, ptr %arg_0, i64 8
  %r_1 = load i64, ptr %gep_f_1, align 8
  %gep_f_2 = getelementptr inbounds nuw i8, ptr %arg_0, i64 16
  %r_2 = load i64, ptr %gep_f_2, align 8
  %r_3 = and i64 %r_2, 4294967295
  store i64 %r_0, ptr %__sret, align 8
  %msf_5 = getelementptr inbounds nuw i8, ptr %__sret, i64 8
  store i64 %r_1, ptr %msf_5, align 8
  %msf_6 = getelementptr inbounds nuw i8, ptr %__sret, i64 16
  store i64 %r_3, ptr %msf_6, align 8
  %msf_7 = getelementptr inbounds nuw i8, ptr %__sret, i64 24
  store i64 0, ptr %msf_7, align 8
  ret void
}}
"""

TYPES = "%S_w = type { i64, i64, i64, i64 }\n"
ATTRIBUTES = """
attributes #7 = { nounwind }
attributes #8 = { inlinehint nounwind }
attributes #18 = { cold noreturn nounwind }
!0 = !{!"branch_weights", i32 1, i32 10000}
"""
IR = TYPES + LOG_GAS + DISTANCE + ADDRESS + ATTRIBUTES
FOLDED = DISTANCE_MIN + ATTRIBUTES


def block_distance(delta):
    """How many newer hashes precede the one `delta` blocks back, or 256 if it is not available."""
    return delta - 1 if delta in range(1, 257) else 256


class W2bTest(unittest.TestCase):
    def check(self, ir, name):
        if name in b.WORDS:
            with b.using(b.words, b.WORDS):
                return b.words.verify(b.words.load(ir), name, SOLVER)
        with b.using(b.w2, b.SCALARS):
            return b.w2.verify(b.v.Module(ir), name, SOLVER)

    def edit(self, old, new, source=IR):
        self.assertEqual(source.count(old), 1, old)
        return source.replace(old, new)

    def refuted(self, name, ir, reason="differs"):
        result = self.check(ir, name)
        self.assertFalse(result.proved)
        self.assertRegex(" ".join(result.reasons), reason)
        return result

    def test_the_proved_functions_and_ranges(self):
        self.assertEqual(
            {name: spec.limit for name, spec in b.SCALARS.items()},
            {"ctx_log_data_gas": 0xFFFFFF, "ctx_block_distance": TOP},
        )
        self.assertEqual(set(b.WORDS), {"state_address"})

    def test_scalar_specifications_match_integers(self):
        points = {
            "ctx_log_data_gas": [(n, 8 * n) for n in (0, 1, 31, 32, 33, 0xFFFFFE, 0xFFFFFF)],
            "ctx_block_distance": [(n, block_distance(n)) for n in (*range(260), 2**32, 2**63, TOP - 1, TOP)],
        }
        self.assertEqual(points.keys(), b.SCALARS.keys())
        for name, cases in points.items():
            wrong = [
                f"(let ((arg (_ bv{arg} 64))) (not (= {b.SCALARS[name].result} (_ bv{want} 64))))"
                for arg, want in cases
            ]
            with self.subTest(name=name):
                self.assertEqual(SOLVER.run(f"(assert {b.v.any_of(wrong)})(check-sat)"), "unsat")

    def test_address_specification_matches_integers(self):
        top = 2**256 - 1
        points = (0, 1, 2**64, 2**159, 2**160 - 1, 2**160, 2**160 + 7, 2**192, 2**255, top)
        result = b.WORDS["state_address"].result
        wrong = [f"(let ((a (_ bv{a} 256))) (not (= {result} (_ bv{a % 2**160} 256))))" for a in points]
        self.assertEqual(SOLVER.run(f"(assert {b.v.any_of(wrong)})(check-sat)"), "unsat")

    def test_proves_correct_code_and_refutes_every_mutant(self):
        for name in (*b.SCALARS, *b.WORDS):
            with self.subTest(name=name):
                self.assertEqual(self.check(IR, name).reasons, [])
        with b.using(b.w2, b.SCALARS):
            for name in b.SCALARS:
                killed, survived = b.w2.mutate(IR, name, SOLVER)
                self.assertGreater(killed, 0)
                self.assertEqual(survived, [])
        with b.using(b.words, b.WORDS):
            counts = b.words.mutate(b.words.load(IR), "state_address", SOLVER)
        self.assertGreater(counts["refuted"], 0)
        self.assertEqual(counts["survived"], [])

    def test_wrong_log_gas_is_refuted(self):
        name = "ctx_log_data_gas"
        for factor in (0, 7, 9, 16):
            with self.subTest(factor=factor):
                self.refuted(name, self.edit("i64 %arg_0, i64 8)", f"i64 %arg_0, i64 {factor})"))
        # 0xffffff * 2 ** 41 does not fit in 64 bits.
        self.refuted(name, self.edit("i64 %arg_0, i64 8)", f"i64 %arg_0, i64 {2**41})"), "unmodelled.*trap")

    def test_log_gas_is_proved_up_to_the_memory_limit_only(self):
        def wrong_at(size):
            return self.edit(
                "  ret i64 %r_3",
                f"  %odd = icmp eq i64 %arg_0, {size}\n  %off = zext i1 %odd to i64\n"
                "  %bad = add i64 %r_3, %off\n  ret i64 %bad",
            )

        self.assertEqual(self.refuted("ctx_log_data_gas", wrong_at(0xFFFFFF)).counterexample, 0xFFFFFF)
        self.assertTrue(self.check(wrong_at(0x1000000), "ctx_log_data_gas").proved)

    def test_wrong_block_distances_are_refuted(self):
        name = "ctx_block_distance"
        # A bound of 257 is missing here because it is right: 257 - 1 is the sentinel.
        for old, new in (
            ("icmp ugt i64 %arg_0, 256", "icmp ugt i64 %arg_0, 255"),
            ("icmp ugt i64 %arg_0, 256", "icmp ugt i64 %arg_0, 258"),
            ("icmp ugt i64 %arg_0, 256", "icmp sgt i64 %arg_0, 256"),
            ("icmp eq i64 %arg_0, 0", "icmp eq i64 %arg_0, 1"),
            ("[ 256, %entry_alloca ]", "[ 255, %entry_alloca ]"),
            ("[ 256, %entry_alloca ]", "[ 0, %entry_alloca ]"),
            ("i64 %arg_0, i64 1)", "i64 %arg_0, i64 0)"),
        ):
            with self.subTest(new=new):
                self.refuted(name, self.edit(old, new))
        # Without the zero check, a delta of zero underflows.
        dropped = self.edit("or i1 %zero, %old", "or i1 false, %old")
        self.assertEqual(self.refuted(name, dropped, "unmodelled.*trap").counterexample, 0)

    def test_one_wrong_distance_is_found(self):
        wrong = self.edit(
            "  ret i64 %common.ret.op",
            "  %odd = icmp eq i64 %arg_0, 74\n  %off = zext i1 %odd to i64\n"
            "  %bad = add i64 %common.ret.op, %off\n  ret i64 %bad",
        )
        self.assertEqual(self.refuted("ctx_block_distance", wrong).counterexample, 74)

    def test_folded_block_distance(self):
        name = "ctx_block_distance"
        self.assertTrue(self.check(FOLDED, name).proved)
        self.refuted(name, self.edit("umin", "umax", FOLDED))
        with b.using(b.w2, b.SCALARS):
            killed, survived = b.w2.mutate(FOLDED, name, SOLVER)
        self.assertGreater(killed, 0)
        self.assertEqual(survived, [])

    def test_wrong_addresses_are_refuted(self):
        for old, new in (
            ("i64 %r_2, 4294967295", "i64 %r_2, 2147483647"),
            ("i64 %r_2, 4294967295", "i64 %r_2, 8589934591"),
            ("store i64 %r_3, ptr", "store i64 %r_2, ptr"),
            ("store i64 0, ptr", "store i64 1, ptr"),
            ("store i64 %r_1, ptr", "store i64 %r_0, ptr"),
        ):
            with self.subTest(new=new):
                self.refuted("state_address", self.edit(old, new))
        with self.assertRaisesRegex(b.v.Reject, "never written"):
            self.check(self.edit("  store i64 0, ptr %msf_7, align 8\n", ""), "state_address")

    def test_specifications_are_restored(self):
        before = b.w2.SPECS
        with self.assertRaises(ValueError), b.using(b.w2, b.SCALARS):
            self.assertIs(b.w2.SPECS, b.SCALARS)
            raise ValueError
        self.assertIs(b.w2.SPECS, before)

    def run_main(self, text, pin=None):
        """Runs the command line. Without `pin`, the pins match the IR."""
        if pin is None:
            digest = hashlib.sha256((text or "").encode()).hexdigest()
            pin = json.dumps({"verify_ir": {"ir_sha256": digest}})
        with tempfile.TemporaryDirectory() as folder:
            path, report, pins = (Path(folder) / name for name in ("guillotine.ll", "context.json", "ir_pins.json"))
            report.write_text('{"passed": true}')
            pins.write_text(pin)
            if text is not None:
                path.write_text(text)
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                code = b.main([str(path), "--pins", str(pins), "--report", str(report)])
            return code, json.loads(report.read_text())

    def test_command_line_passes_only_on_a_complete_proof(self):
        code, report = self.run_main(IR)
        self.assertEqual((code, report["passed"]), (0, True))
        self.assertEqual(report["ir_sha256"], hashlib.sha256(IR.encode()).hexdigest())
        self.assertEqual(report["functions"].keys(), b.SCALARS.keys() | b.WORDS.keys())
        self.assertIn("verify_w2b_ir.py", report["verifiers"])

        for text in (
            None,
            "",
            "define void @broken() {\n",
            IR.replace(LOG_GAS, ""),
            IR.replace(DISTANCE, ""),
            IR.replace(ADDRESS, ""),
            IR + DISTANCE.replace(HASH, HASH[::-1]),
            IR.replace("i64 %arg_0, i64 8)", "i64 %arg_0, i64 9)"),
            IR.replace("i64 %r_2, 4294967295", "i64 %r_2, 65535"),
        ):
            with self.subTest(text=(text or "")[-80:]):
                code, report = self.run_main(text)
                self.assertEqual((code, report["passed"]), (1, False))

    def test_ir_must_match_the_pins(self):
        for pin in ('{"verify_ir": {"ir_sha256": "00"}}', "{}", "[]", "not json"):
            with self.subTest(pin=pin):
                code, report = self.run_main(IR, pin)
                self.assertEqual((code, report["passed"], report["functions"]), (1, False, {}))

    def test_pins_are_mandatory(self):
        with contextlib.redirect_stderr(io.StringIO()) as errors, self.assertRaises(SystemExit) as stop:
            b.main(["guillotine.ll", "--report", "context.json"])
        self.assertEqual(stop.exception.code, 2)
        self.assertIn("--pins", errors.getvalue())


if __name__ == "__main__":
    unittest.main()
