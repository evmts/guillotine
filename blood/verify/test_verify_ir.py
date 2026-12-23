"""Tests for verify_ir.py. Run: python3 -m unittest blood/verify/test_verify_ir.py

WORDS and GAS are handwritten to exercise the translator. PRODUCTION is an
excerpt of normalized Blood 0.0.19 output, kept as a fixed translator input.
Passing here proves nothing about the current Blood sources; only
`verify_ir.py --build` does. A missing z3 fails these tests.
"""

import contextlib
import hashlib
import io
import json
import re
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_ir as v  # noqa: E402
import verify_w2  # noqa: E402
import verify_w2b_ir  # noqa: E402
import verify_w3  # noqa: E402
import verify_w4  # noqa: E402
import verify_words  # noqa: E402

SOLVER = v.Solver("z3", 60)


class Recorder(v.Solver):
    """Runs z3, keeps every checked script, and can fake a timeout for matching scripts."""

    def __init__(self, timeout_on=None):
        super().__init__("z3", 60)
        self.scripts, self.timeout_on = [], timeout_on

    def output(self, script):
        self.scripts.append(script)
        if self.timeout_on and self.timeout_on(script):
            return "timeout"
        return super().output(script)


def is_abstract(script):
    return v.ANY_SQUARE in script


def is_full_concrete(script):
    return v.EXACT_SQUARE in script and "(declare-const input " in script


WORDS = """
define noundef range(i64 0, 576460752303423489) i64 @blood_word_count(i64 noundef %bytes) local_unnamed_addr #0 {
entry:
  %q = lshr i64 %bytes, 5
  %r = and i64 %bytes, 31
  %nz = icmp ne i64 %r, 0
  %c = zext i1 %nz to i64
  %s = add nuw nsw i64 %q, %c, !dbg !7
  ret i64 %s
}
attributes #0 = { nounwind memory(none) }
"""

# Checked arithmetic with a trap block, reached through an export thunk.
GAS = """
define i64 @blood_memory_gas_cost(i64 %0) {
  %2 = tail call fastcc i64 @"guillotine.memory_gas_cost"(i64 noundef %0) #1
  ret i64 %2
}

define internal fastcc i64 @"guillotine.memory_gas_cost"(i64 %0) {
  %2 = tail call { i64, i1 } @llvm.umul.with.overflow.i64(i64 %0, i64 %0)
  %3 = extractvalue { i64, i1 } %2, 1
  br i1 %3, label %trap, label %4, !prof !3

4:                                                ; preds = %1
  %5 = extractvalue { i64, i1 } %2, 0
  %6 = lshr i64 %5, 9
  %7 = tail call { i64, i1 } @llvm.umul.with.overflow.i64(i64 %0, i64 3)
  %8 = extractvalue { i64, i1 } %7, 1
  br i1 %8, label %trap, label %9

9:                                                ; preds = %4
  %10 = extractvalue { i64, i1 } %7, 0
  %11 = tail call { i64, i1 } @llvm.uadd.with.overflow.i64(i64 %10, i64 %6)
  %12 = extractvalue { i64, i1 } %11, 1
  br i1 %12, label %trap, label %13

13:                                               ; preds = %9
  %14 = extractvalue { i64, i1 } %11, 0
  ret i64 %14

trap:                                             ; preds = %9, %4, %1
  tail call void @rt_trap(i32 1)
  unreachable
}
attributes #1 = { nounwind }
"""


PRODUCTION = r"""
target datalayout = "e-m:o-i64:64-i128:128-n32:64-S128"

; Function Attrs: inlinehint nounwind
define internal fastcc noundef i64 @"blood$guillotine_guillotine.memory_gas_cost$21936ffe957488479d87fbaf6500ff0d"(i64 noundef %arg_0) #8 align 64 {
entry_alloca:
  %mh_l_0 = zext i64 %arg_0 to i128
  %mh_r_0 = zext i64 %arg_0 to i128
  %mh_p_0 = mul nuw i128 %mh_l_0, %mh_r_0
  %mh_h_0 = lshr i128 %mh_p_0, 64
  %r_2 = trunc nuw i128 %mh_h_0 to i64
  %r_5 = icmp ugt i64 %r_2, 511
  br i1 %r_5, label %common.ret, label %bb_4

common.ret:                                       ; preds = %entry_alloca, %ov_ok_1
  %common.ret.op = phi i64 [ %r_22, %ov_ok_1 ], [ -1, %entry_alloca ]
  ret i64 %common.ret.op

bb_4:                                             ; preds = %entry_alloca
  %ovp_1 = call { i64, i1 } @llvm.umul.with.overflow.i64(i64 %arg_0, i64 3)
  %ovb_1 = extractvalue { i64, i1 } %ovp_1, 1
  br i1 %ovb_1, label %ov_trap_1, label %ov_ok_1, !prof !0

ov_trap_1:                                        ; preds = %bb_4
  call void @__blood_trap_integer_overflow(ptr nonnull @.lsite_10796bc87e73379df68f5ed0f1cb447d) #18
  unreachable

ov_ok_1:                                          ; preds = %bb_4
  %r_14 = mul i64 %arg_0, %arg_0
  %r_17 = call i64 @llvm.fshl.i64(i64 %r_2, i64 %r_14, i64 55)
  %r_20 = extractvalue { i64, i1 } %ovp_1, 0
  %r_22 = call fastcc i64 @"blood$std.u64.saturating_add$58b4c194b3b42a5d3cc44af8df1a4620"(i64 %r_17, i64 %r_20)
  br label %common.ret
}

; Function Attrs: inlinehint nounwind
define internal fastcc noundef i64 @"blood$guillotine_guillotine.word_count$0ea5524cc7d3559df17690fb6527e97b"(i64 noundef %arg_0) #8 align 64 {
entry_alloca:
  %r_2 = and i64 %arg_0, 31
  %r_4 = icmp eq i64 %r_2, 0
  %slot_2.0 = select i1 %r_4, i64 0, i64 1
  %r_10 = lshr i64 %arg_0, 5
  %r_12 = add nuw nsw i64 %r_10, %slot_2.0
  ret i64 %r_12
}

; Function Attrs: inlinehint nounwind
define available_externally fastcc { i64, i64 } @"blood$std.u64.checked_add$ced958ccd00b3ef49af9c3f6f6813a58"(i64 noundef %arg_0, i64 noundef %arg_1) #8 {
entry_alloca:
  %areg_10 = alloca { i64, i64 }, align 8
  %areg_11 = alloca { i64, i64 }, align 8
  %r_2 = add i64 %arg_0, %arg_1
  %r_5 = icmp ult i64 %r_2, %arg_0
  br i1 %r_5, label %bb_2, label %bb_4

bb_2:                                             ; preds = %entry_alloca
  store i64 0, ptr %areg_10, align 8
  %areg_10.repack2 = getelementptr inbounds nuw i8, ptr %areg_10, i64 8
  store i64 0, ptr %areg_10.repack2, align 8
  store i8 1, ptr %areg_10, align 1
  %retp1_1 = getelementptr inbounds nuw i8, ptr %areg_10, i64 8
  %retw1_1 = load i64, ptr %retp1_1, align 8
  br label %retc_exit

bb_4:                                             ; preds = %entry_alloca
  store i64 0, ptr %areg_11, align 8
  %areg_11.repack1 = getelementptr inbounds nuw i8, ptr %areg_11, i64 8
  store i64 0, ptr %areg_11.repack1, align 8
  store i8 0, ptr %areg_11, align 1
  %mef_2 = getelementptr inbounds nuw i8, ptr %areg_11, i64 8
  store i64 %r_2, ptr %mef_2, align 8
  %retp1_3 = getelementptr inbounds nuw i8, ptr %areg_11, i64 8
  %retw1_3 = load i64, ptr %retp1_3, align 8
  br label %retc_exit

retc_exit:                                        ; preds = %bb_4, %bb_2
  %retc_w0_4.in = phi ptr [ %areg_10, %bb_2 ], [ %areg_11, %bb_4 ]
  %retc_w1_4 = phi i64 [ %retw1_1, %bb_2 ], [ %retw1_3, %bb_4 ]
  %retc_w0_4 = load i64, ptr %retc_w0_4.in, align 8
  %retc_s0_4 = insertvalue { i64, i64 } poison, i64 %retc_w0_4, 0
  %retc_s1_4 = insertvalue { i64, i64 } %retc_s0_4, i64 %retc_w1_4, 1
  ret { i64, i64 } %retc_s1_4
}

; Function Attrs: inlinehint nounwind
define available_externally fastcc noundef i64 @"blood$std.u64.saturating_add$58b4c194b3b42a5d3cc44af8df1a4620"(i64 noundef %arg_0, i64 noundef %arg_1) #8 {
entry_alloca:
  %areg_7 = alloca { i64, i64 }, align 8
  %callw_0 = call fastcc { i64, i64 } @"blood$std.u64.checked_add$ced958ccd00b3ef49af9c3f6f6813a58"(i64 %arg_0, i64 %arg_1)
  %callw_0.elt = extractvalue { i64, i64 } %callw_0, 0
  store i64 %callw_0.elt, ptr %areg_7, align 8
  %areg_7.repack1 = getelementptr inbounds nuw i8, ptr %areg_7, i64 8
  %callw_0.elt2 = extractvalue { i64, i64 } %callw_0, 1
  store i64 %callw_0.elt2, ptr %areg_7.repack1, align 8
  %r_8 = load i8, ptr %areg_7, align 1, !range !3, !noundef !4
  %trunc = trunc nuw i8 %r_8 to i1
  %cond = icmp eq i1 %trunc, false
  %eef_1 = getelementptr inbounds nuw i8, ptr %areg_7, i64 8
  %r_2 = load i64, ptr %eef_1, align 8
  %slot_3.0 = select i1 %cond, i64 %r_2, i64 -1, !prof !2
  ret i64 %slot_3.0
}
attributes #8 = { inlinehint nounwind "target-cpu"="apple-m1" }
attributes #18 = { cold noreturn nounwind }

!0 = !{!"branch_weights", i32 1, i32 10000}
!2 = !{!"branch_weights", i32 10000, i32 1}
!3 = !{i8 0, i8 2}
!4 = !{}
"""

FAKE_BLOOD = """#!/bin/sh
set -eu
if [ "$1" = --version ]; then echo 'blood fake'; exit 0; fi
cp "{fixture}" stage.ll
{compile}
echo header > "$7"
echo library > "$9"
"""
FAKE_OPT = """#!/bin/sh
set -eu
if [ "$1" = --version ]; then echo 'opt fake'; exit 0; fi
cp "$3" "$5"
"""
# Joins two modules that share no definition, which is all these tests need from a linker.
FAKE_LINK = """#!/bin/sh
set -eu
if [ "$1" = --version ]; then echo 'llvm-link fake'; exit 0; fi
cat "$2" "$3" > "$5"
"""


def words(body):
    return "define i64 @blood_word_count(i64 %n) {\nentry:\n" + body + "\n}\n"


class VerifyTest(unittest.TestCase):
    def check(self, ir, name="blood_word_count"):
        return v.verify(v.Module(ir), name, SOLVER)

    def refuted(self, ir, reason, name="blood_word_count"):
        result = self.check(ir, name)
        self.assertFalse(result.proved)
        self.assertRegex(" ".join(result.reasons), reason)
        return result

    def test_specifications_match_exact_integers(self):
        points = {
            "blood_word_count": [(n, -(-n // 32)) for n in (0, 1, 31, 32, 33, 2**63, 2**64 - 32, 2**64 - 31, 2**64 - 1)],
            "blood_memory_gas_cost": [(n, 3 * n + n * n // 512) for n in (0, 1, 22, 23, 32, 724, 524287, 524288)],
        }
        self.assertEqual(points.keys(), v.SPECS.keys())
        for name, cases in points.items():
            for arg, want in cases:
                script = (
                    f"(define-fun arg () (_ BitVec 64) (_ bv{arg} 64)){v.EXACT_SQUARE}"
                    f"(assert (not (= {v.SPECS[name].result} (_ bv{want} 64))))(check-sat)"
                )
                self.assertEqual(SOLVER.run(script), "unsat", (name, arg))

    def test_proves_correct_functions(self):
        self.assertEqual(self.check(WORDS).reasons, [])
        self.assertTrue(self.check(WORDS).proved)
        self.assertEqual(self.check(GAS, "blood_memory_gas_cost").reasons, [])

    def test_every_mutant_is_refuted(self):
        for ir, name in ((WORDS, "blood_word_count"), (GAS, "blood_memory_gas_cost")):
            killed, survived = v.mutate(ir, name, SOLVER)
            self.assertGreater(killed, 2)
            self.assertEqual(survived, [])

    def test_finds_wraparound_in_naive_rounding(self):
        body = "  %a = add i64 %n, 31\n  %r = lshr i64 %a, 5\n  ret i64 %r"
        result = self.refuted(words(body), "differs from the specification")
        self.assertGreater(result.counterexample, 2**64 - 32)

    def test_false_no_wrap_flag_is_poison(self):
        body = "  %a = add nuw i64 %n, 31\n  %r = lshr i64 %a, 5\n  ret i64 %r"
        self.refuted(words(body), "poison")

    def test_false_return_range_is_poison(self):
        self.refuted(WORDS.replace("576460752303423489", "576460752303423488"), "poison")

    def test_reachable_trap_is_refuted(self):
        ir = GAS.replace("i64 %0, i64 3)", "i64 %0, i64 99999999999999999)")
        self.refuted(ir, "unmodelled.*rt_trap", "blood_memory_gas_cost")

    def test_unmodelled_code_on_a_live_path_is_refuted(self):
        for line in (
            "%x = call i64 @unknown(i64 %bytes)",
            "%x = load i64, ptr @global",
            "%x = sdiv i64 %bytes, 3",
            "%x = add i64 %bytes, 3, !range !4",
            "call void asm sideeffect \"nop\", \"\"()",
        ):
            with self.subTest(line=line):
                self.refuted(WORDS.replace("entry:\n", f"entry:\n  {line}\n"), "unmodelled")

    def test_division_by_zero_and_unreachable_are_refuted(self):
        # Return the correct result on every defined path so the only witness is zero.
        ir = WORDS.replace("entry:\n", "entry:\n  %x = udiv i64 7, %bytes\n")
        self.assertEqual(self.refuted(ir, "divisor").counterexample, 0)
        self.refuted(words("  unreachable"), "unreachable")

    def test_frozen_poison_is_arbitrary(self):
        # If freeze picked zero, this function would be a correct word count.
        body = WORDS.replace("  ret i64 %s", "  %f = freeze i64 poison\n  %t = add i64 %s, %f\n  ret i64 %t")
        self.refuted(body, "differs from the specification")

    def test_phi_select_and_switch(self):
        ir = words(
            """  %q = lshr i64 %n, 5
  %r = and i64 %n, 31
  switch i64 %r, label %some [
    i64 0, label %none
  ]

some:
  br label %join

none:
  br label %join

join:
  %c = phi i64 [ 1, %some ], [ 0, %none ]
  %b = icmp eq i64 %c, 0
  %k = select i1 %b, i64 0, i64 1
  %s = add i64 %q, %k
  ret i64 %s"""
        )
        self.assertEqual(self.check(ir).reasons, [])
        self.refuted(ir.replace("[ 1, %some ], [ 0, %none ]", "[ 0, %some ], [ 1, %none ]"), "differs")

    def test_rejects_what_it_cannot_bind(self):
        loop = words("  br label %again\nagain:\n  br label %again")
        cases = {
            "not defined": "declare i64 @blood_word_count(i64)",
            "loop": loop,
            "header": WORDS.replace("define noundef", "define weak"),
            "header parameters": WORDS.replace("i64 noundef %bytes", "i64 range(i64 0, 9) %bytes"),
            "noreturn": WORDS.replace("nounwind", "noreturn"),
            "calling convention": WORDS.replace("define noundef", "define fastcc noundef"),
            "signature": re.sub(r"\(i64 noundef %bytes\)", "(i32 %bytes)", WORDS),
            "undefined value": WORDS.replace("ret i64 %s", "ret i64 %zz"),
            "defined twice": WORDS + WORDS,
        }
        for reason, ir in cases.items():
            with self.subTest(reason=reason):
                with self.assertRaisesRegex(v.Reject, reason.split()[0]):
                    self.check(ir)

    def test_solver_answers_other_than_sat_and_unsat_fail(self):
        with self.assertRaises(v.Reject):
            SOLVER.run("(this is not smt)(check-sat)")


class ProductionTest(unittest.TestCase):
    def check(self, ir, name="memory_gas_cost"):
        module = v.Module(ir)
        return v.verify(module, v.production_symbol(module, name), SOLVER, v.PRODUCTION[name], "fastcc")

    def changed(self, old, new):
        self.assertIn(old, PRODUCTION)
        return PRODUCTION.replace(old, new)

    def refuted(self, old, new, reason, name="memory_gas_cost"):
        result = self.check(self.changed(old, new), name)
        self.assertFalse(result.proved)
        self.assertRegex(" ".join(result.reasons), reason)
        return result

    def test_specifications_match_exact_integers(self):
        top = 2**64 - 1
        gas = (0, 1, 22, 23, 524288, 2**32 - 1, 2**32, 97184015230, 97184015231, 97184015232, 2**37 - 1, top)
        points = {
            "memory_gas_cost": [(n, min(3 * n + n * n // 512, top)) for n in gas],
            "word_count": [(n, -(-n // 32)) for n in (0, 1, 31, 32, 33, top - 31, top - 30, top)],
        }
        self.assertEqual(points.keys(), v.PRODUCTION.keys())
        for name, cases in points.items():
            for arg, want in cases:
                script = (
                    f"(define-fun arg () (_ BitVec 64) (_ bv{arg} 64)){v.EXACT_SQUARE}"
                    f"(assert (not (= {v.PRODUCTION[name].result} (_ bv{want} 64))))(check-sat)"
                )
                self.assertEqual(SOLVER.run(script), "unsat", (name, arg))

    def test_proves_both_functions_and_refutes_every_mutant(self):
        for name in v.PRODUCTION:
            with self.subTest(name=name):
                self.assertEqual(self.check(PRODUCTION, name).reasons, [])
                symbol = v.production_symbol(v.Module(PRODUCTION), name)
                killed, survived = v.mutate(PRODUCTION, symbol, SOLVER, v.PRODUCTION[name], "fastcc")
                self.assertGreater(killed, 3)
                self.assertEqual(survived, [])

    def test_saturation_boundary_is_exact(self):
        self.refuted("%r_2, 511", "%r_2, 510", "differs from the specification")
        self.refuted("%r_2, 511", "%r_2, 512", "differs from the specification")
        self.refuted("[ -1, %entry_alloca ]", "[ -2, %entry_alloca ]", "differs from the specification")

    def test_production_symbol_must_be_unique_and_internal(self):
        head = 'define internal fastcc noundef i64 @"blood$guillotine_guillotine.word_count$'
        full = head + "0ea5524cc7d3559df17690fb6527e97b"
        other = head + "f" * 32 + '"(i64 %n) {\n  ret i64 %n\n}\n'
        cases = {
            "2 definitions": PRODUCTION + other,
            "0 definitions": self.changed(full, head + "0ea5"),
            "internal fastcc": self.changed(full, full.replace("internal", "available_externally")),
        }
        for reason, ir in cases.items():
            with self.subTest(reason=reason), self.assertRaisesRegex(v.Reject, reason):
                self.check(ir, "word_count")
        with self.assertRaisesRegex(v.Reject, "0 definitions"):
            self.check(WORDS, "word_count")

    def test_stack_memory_faults_are_refuted(self):
        self.refuted("store i8 0, ptr %areg_11", "store i8 2, ptr %areg_11", "undefined value")
        self.refuted("  store i64 %callw_0.elt, ptr %areg_7, align 8\n", "", "undefined value")
        self.refuted("ptr %areg_7, i64 8\n  %r_2 =", "ptr %areg_7, i64 9\n  %r_2 =", "unmodelled")
        self.refuted("ptr %areg_7, i64 8\n  %r_2 =", "ptr %areg_7, i64 4\n  %r_2 =", "unmodelled")
        self.refuted("ptr %areg_7, i64 8\n  %r_2 =", "ptr %areg_7, i64 16\n  %r_2 =", "unmodelled")
        self.refuted("%areg_7 = alloca { i64, i64 }", "%areg_7 = alloca %S_opaque", "unmodelled")
        self.refuted("load i8, ptr", "load volatile i8, ptr", "unmodelled")

    def test_stack_memory_needs_a_little_endian_layout(self):
        for layout in ('"E-m:o', '"m:o'):
            with self.subTest(layout=layout), self.assertRaisesRegex(v.Reject, "little-endian"):
                self.check(self.changed('"e-m:o', layout))

    def test_escaping_pointers_are_refuted(self):
        line = "  %r_8 = load i8, ptr %areg_7"
        self.refuted(line, "  call void @sink(ptr %areg_7)\n" + line, "unmodelled")

    def test_poison_argument_is_refuted_even_when_unused(self):
        ir = words("  %r = call i64 @f(i64 %n, i64 poison)\n  ret i64 %r")
        ir += WORDS.replace("@blood_word_count(i64 noundef %bytes)", "@f(i64 noundef %bytes, i64 noundef %unused)")
        result = v.verify(v.Module(ir), "blood_word_count", SOLVER)
        self.assertFalse(result.proved)
        self.assertEqual(result.reasons, ["passes poison to @f"])

    def test_funnel_shifts_and_saturation_match_integers(self):
        a, b, top = 0x8123456789ABCDEF, 0xFEDCBA9876543210, 2**64 - 1
        joined = a << 64 | b
        cases = [
            ("uadd.sat", (a, b), top), ("uadd.sat", (1, 2), 3), ("usub.sat", (a, b), 0), ("usub.sat", (b, a), b - a),
        ]  # fmt: skip
        for shift in (0, 1, 55, 63, 64, 65):
            cases.append(("fshl", (a, b, shift), joined << shift % 64 >> 64 & top))
            cases.append(("fshr", (a, b, shift), joined >> shift % 64 & top))
        for op, args, want in cases:
            with self.subTest(op=op, args=args):
                encoder = v.Encoder(v.Module(""))
                operands = ", ".join(f"i64 {arg}" for arg in args)
                _, term, poison = encoder.call(f"call i64 @llvm.{op}.i64({operands})", {})
                query = f"(assert (or {poison} (not (= {term} (_ bv{want} 64)))))(check-sat)"
                self.assertEqual(SOLVER.run("\n".join([*encoder.lines, query])), "unsat")


class SquareTest(unittest.TestCase):
    def check(self, ir, solver, name="memory_gas_cost"):
        module = v.Module(ir)
        return v.verify(module, v.production_symbol(module, name), solver, v.PRODUCTION[name], "fastcc")

    def test_gas_is_proved_for_any_square(self):
        solver = Recorder()
        result = self.check(PRODUCTION, solver)
        self.assertTrue(result.proved)
        self.assertEqual(result.method, "any square")
        self.assertEqual(sum(map(is_abstract, solver.scripts)), 1)
        self.assertFalse(any(map(is_full_concrete, solver.scripts)))
        # The abstract query has no product of two variables and keeps the whole range.
        script = next(filter(is_abstract, solver.scripts))
        self.assertIn(f"(assert (bvule input (_ bv{2**37 - 1} 37)))", script)
        for product in re.findall(r"\(bvmul .*", script):
            self.assertIn("(_ bv3 ", product)

    def test_functions_without_a_square_use_the_concrete_model(self):
        solver = Recorder()
        result = self.check(PRODUCTION, solver, "word_count")
        self.assertEqual((result.proved, result.method), (True, "concrete"))
        self.assertFalse(any(map(is_abstract, solver.scripts)))
        self.assertTrue(any(map(is_full_concrete, solver.scripts)))

    def test_spurious_counterexample_falls_back_to_the_concrete_model(self):
        # An arbitrary square overflows 64 bits and traps. A real one cannot for these inputs.
        solver = Recorder()
        result = v.verify(v.Module(GAS), "blood_memory_gas_cost", solver)
        self.assertEqual((result.proved, result.method), (True, "concrete"))
        self.assertTrue(any(map(is_abstract, solver.scripts)))
        self.assertTrue(any(map(is_full_concrete, solver.scripts)))

    def test_timeouts_in_either_model_fail(self):
        with self.assertRaisesRegex(v.Reject, "no answer"):
            self.check(PRODUCTION, Recorder(is_abstract))
        with self.assertRaisesRegex(v.Reject, "no answer"):
            v.verify(v.Module(GAS), "blood_memory_gas_cost", Recorder(is_full_concrete))

    def test_wrong_code_between_the_probes_is_refuted_concretely(self):
        # 12345 is not a probe, so only the abstract query and its replay can find it.
        old = "  ret i64 %common.ret.op"
        new = (
            "  %odd = icmp eq i64 %arg_0, 12345\n  %off = zext i1 %odd to i64\n"
            "  %bad = add i64 %common.ret.op, %off\n  ret i64 %bad"
        )
        self.assertIn(old, PRODUCTION)
        solver = Recorder()
        result = self.check(PRODUCTION.replace(old, new), solver)
        self.assertEqual((result.proved, result.counterexample, result.method), (False, 12345, "concrete"))
        self.assertEqual(result.reasons, ["result differs from the specification"])
        self.assertTrue(any(map(is_abstract, solver.scripts)))
        self.assertFalse(any(map(is_full_concrete, solver.scripts)))

    def test_mutants_need_no_unbounded_query(self):
        symbol = v.production_symbol(v.Module(PRODUCTION), "memory_gas_cost")
        solver = Recorder()
        killed, survived = v.mutate(PRODUCTION, symbol, solver, v.PRODUCTION["memory_gas_cost"], "fastcc")
        self.assertGreater(killed, 3)
        self.assertEqual(survived, [])
        self.assertEqual(sum(map(is_abstract, solver.scripts)), 1)  # The unmutated function.
        self.assertFalse(any(map(is_full_concrete, solver.scripts)))

    def test_replaced_products_are_exact(self):
        for arg in (0, 1, 2**32 - 1, 2**32, 2**37 - 1, 2**63, 2**64 - 1):
            for width in (64, 96, 128, 192, 256):
                with self.subTest(arg=arg, width=width):
                    encoder = v.Encoder(v.Module(""), abstract=True)
                    term = encoder.product("arg", "arg", 64, width)
                    self.assertIn("square", term)
                    self.assertNotIn("bvmul", term)
                    query = (
                        f"(define-fun arg () (_ BitVec 64) (_ bv{arg} 64)){v.EXACT_SQUARE}"
                        f"(assert (not (= {term} {v.const(arg * arg, width)})))(check-sat)"
                    )
                    self.assertEqual(SOLVER.run(query), "unsat")

    def test_only_products_of_exact_copies_are_replaced(self):
        def squared(*lines, abstract=True):
            encoder = v.Encoder(v.Module(""), abstract)
            env = {"n": (64, "arg", "false"), "m": (64, "other", "false")}
            for line in lines:
                encoder.instruction(line, env, {}, set())
            self.assertEqual(encoder.squared, "square" in " ".join(encoder.lines))
            return encoder.squared

        wide = "%w = zext i64 %n to i128"
        self.assertTrue(squared("%p = mul i64 %n, %n"))
        self.assertTrue(squared(wide, "%p = mul nuw i128 %w, %w"))
        self.assertTrue(squared("%p = call { i64, i1 } @llvm.umul.with.overflow.i64(i64 %n, i64 %n)"))
        self.assertFalse(squared("%p = mul i64 %n, %n", abstract=False))
        self.assertFalse(squared("%p = mul i64 %n, %m"))
        self.assertFalse(squared("%p = mul i64 %n, 3"))
        self.assertFalse(squared("%w = sext i64 %n to i128", "%p = mul i128 %w, %w"))
        self.assertFalse(squared("%t = trunc i64 %n to i32", "%w = zext i32 %t to i64", "%p = mul i64 %w, %n"))
        self.assertFalse(squared("%s = add i64 %n, 0", "%p = mul i64 %s, %s"))
        self.assertFalse(squared("%p = call { i64, i1 } @llvm.uadd.with.overflow.i64(i64 %n, i64 %n)"))


class BuildTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()

    def script(self, name, text):
        path = self.root / name
        path.write_text(text)
        path.chmod(0o755)
        return str(path)

    def run_main(self, compile_line):
        package = self.root / "package"
        (package / "src").mkdir(parents=True)
        (package / "package.blood").write_text("Package {}\n")
        (package / "src" / "a.blood").write_text("namespace guillotine\n")
        fixture = self.root / "fixture.ll"
        fixture.write_text(PRODUCTION)
        blood = self.script("blood", FAKE_BLOOD.format(fixture=fixture, compile=compile_line))
        self.ir, self.report = self.root / "out.ll", self.root / "report.json"
        self.ir.write_text("stale")
        self.report.write_text('{"passed": true}')
        argv = [str(self.ir), "--build", str(package), "--report", str(self.report), "--blood", blood]
        argv += ["--opt", self.script("opt", FAKE_OPT), "--cc", "/usr/bin/true"]
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            return v.main(argv)

    def test_build_records_every_artifact(self):
        self.assertEqual(self.run_main('"$BLOOD_CC" -c stage.ll'), 0)
        report = json.loads(self.report.read_text())
        self.assertTrue(report["passed"])
        self.assertEqual(report["functions"].keys(), v.PRODUCTION.keys())
        build = report["build"]
        self.assertEqual(build["sources"].keys(), {"package.blood", "src/a.blood"})
        self.assertEqual(build["raw_ir"]["sha256"], hashlib.sha256(PRODUCTION.encode()).hexdigest())
        self.assertEqual(build["library"]["sha256"], hashlib.sha256(b"library\n").hexdigest())
        self.assertEqual(build["header"]["sha256"], hashlib.sha256(b"header\n").hexdigest())
        self.assertEqual(report["ir_sha256"], hashlib.sha256(self.ir.read_bytes()).hexdigest())
        self.assertEqual(build["environment"]["BLOOD_OBJ_CACHE"], "0")
        # One module needs no linker, and this directory has none.
        self.assertIsNone(build["link"])
        self.assertEqual([item["sha256"] for item in build["raw_inputs"]], [build["raw_ir"]["sha256"]])

    def split_targets(self):
        """Returns a module without word_count, and a module with only word_count."""
        start = PRODUCTION.index('define internal fastcc noundef i64 @"blood$guillotine_guillotine.word_count$')
        count = PRODUCTION[start : PRODUCTION.index("; Function Attrs", start)]
        layout = re.search(r"^target .*\n", PRODUCTION, re.M)[0]
        return PRODUCTION.replace(count, ""), layout + count + PRODUCTION[PRODUCTION.index("attributes #8") :]

    def run_split(self, files, link=FAKE_LINK):
        if link:
            self.script("llvm-link", link)
        lines = []
        for number, text in enumerate(files):
            path = self.root / f"split{number}.ll"
            path.write_text(text)
            lines.append(f'"$BLOOD_CC" -c "{path}"')
        return self.run_main("\n".join(lines))

    def test_build_links_split_proof_targets(self):
        files = self.split_targets()
        self.assertEqual(self.run_split(files), 0)
        report = json.loads(self.report.read_text())
        self.assertTrue(report["passed"])
        build = report["build"]
        hashes = sorted(hashlib.sha256(text.encode()).hexdigest() for text in files)
        self.assertEqual([item["sha256"] for item in build["raw_inputs"]], hashes)
        inputs = [Path(item["path"]) for item in build["raw_inputs"]]
        self.assertEqual(Path(build["raw_ir"]["path"]).read_text(), "".join(path.read_text() for path in inputs))
        linker = self.root / "llvm-link"
        self.assertEqual(build["link"]["path"], str(linker))
        self.assertEqual(build["link"]["sha256"], hashlib.sha256(linker.read_bytes()).hexdigest())
        self.assertEqual(build["link"]["version"], "llvm-link fake")
        # Relative names in hash order make the link command the same for every build directory.
        self.assertEqual(build["link"]["command"][1:], ["-S", "module-0.ll", "module-1.ll", "-o", "raw.ll"])

    def test_bad_links_fail_the_build(self):
        rename = "s/word_count\\$0ea5524cc7d3559df17690fb6527e97b/&.1/"
        cases = {
            "cannot find": None,
            "exit status 3": FAKE_LINK.replace("cat ", "exit 3; cat "),
            "llvm-link changed the definitions": FAKE_LINK.replace('cat "$2" "$3"', 'cat "$2"'),
            "changed the definitions": FAKE_LINK.replace('cat "$2" "$3"', f"cat \"$2\" \"$3\" | sed '{rename}'"),
            "llvm-link changed during": FAKE_LINK + 'echo "# changed" >> "$0"\n',
        }
        for reason, link in cases.items():
            with self.subTest(reason=reason):
                self.setUp()
                self.assertEqual(self.run_split(self.split_targets(), link), 1)
                self.assertFalse(self.ir.exists())
                self.assertRegex(json.loads(self.report.read_text())["error"], reason)

    def test_modules_for_different_targets_are_not_linked(self):
        main, count = self.split_targets()
        for changed in (count.replace("n32:64", "n64"), count + 'target triple = "x86_64-linux"\n'):
            with self.subTest(changed=changed[:80]):
                self.setUp()
                self.assertNotEqual(changed, count)
                self.assertEqual(self.run_split([main, changed]), 1)
                self.assertRegex(json.loads(self.report.read_text())["error"], "different targets")

    def test_build_without_captured_ir_fails(self):
        self.assertEqual(self.run_main("true"), 1)
        self.assertFalse(self.ir.exists())
        self.assertFalse(json.loads(self.report.read_text())["passed"])

    def test_build_that_changes_its_sources_fails(self):
        self.assertEqual(self.run_main('"$BLOOD_CC" -c stage.ll; echo x >> src/a.blood'), 1)
        self.assertFalse(json.loads(self.report.read_text())["passed"])

    def test_capture_selection_fails_closed(self):
        gas, count = PRODUCTION.split("; Function Attrs: inlinehint nounwind\ndefine internal")[1:]
        count = count.split("; Function Attrs")[0]
        gas, count = "define internal" + gas, "define internal" + count
        cases = {
            "none": ([WORDS], None),
            "one": ([WORDS, PRODUCTION], [PRODUCTION]),
            "same file twice": ([PRODUCTION, PRODUCTION], [PRODUCTION]),
            "two versions": ([PRODUCTION, PRODUCTION + "\n"], None),
            "split": ([WORDS, gas, count], [gas, count]),
            "split with a second definition": ([gas, count, count + "\n"], None),
            "split with a missing definition": ([WORDS, gas], None),
        }
        for index, (name, (files, want)) in enumerate(cases.items()):
            directory = self.root / f"case{index}"
            directory.mkdir()
            for number, text in enumerate(files):
                (directory / str(number)).write_text(text)
            with self.subTest(name=name):
                if want is None:
                    with self.assertRaises(v.Reject):
                        v.select_capture(directory)
                else:
                    selected = [path.read_text() for path in v.select_capture(directory)]
                    self.assertEqual(selected, self.by_hash(*want))

    @staticmethod
    def by_hash(*texts):
        return sorted(texts, key=lambda text: hashlib.sha256(text.encode()).hexdigest())

    def select_all(self, *files):
        directory = Path(tempfile.mkdtemp(dir=self.root))
        for number, text in enumerate(files):
            (directory / str(number)).write_text(text)
        return [path.read_text() for path in v.select_capture(directory)]

    def select(self, *files):
        (only,) = self.select_all(*files)
        return only

    def split_build(self):
        """Returns a module with a hidden gas function, and a module with only a copy of it."""
        start = PRODUCTION.index("define internal fastcc noundef i64")
        gas = PRODUCTION[start : PRODUCTION.index("; Function Attrs", start)]
        self.assertIn("memory_gas_cost", gas)
        main = PRODUCTION.replace(gas, gas.replace("define internal", "define hidden"))
        copy = gas.replace("define internal", "define available_externally").replace(" #8 align 64 {", " #8 {")
        return main, copy + PRODUCTION[PRODUCTION.index("attributes #8") :]

    def test_capture_accepts_identical_copies_of_a_hidden_definition(self):
        main, copy = self.split_build()
        self.assertEqual(self.select(main), main)
        self.assertEqual(self.select(copy, main), main)
        self.assertEqual(self.select(main, copy, copy + "\n"), main)

    def test_capture_rejects_copies_that_disagree(self):
        main, copy = self.split_build()
        symbol = "21936ffe957488479d87fbaf6500ff0d"
        for reason, old, new in (
            ("disagree", "%r_2, 511", "%r_2, 510"),
            ("disagree", "(i64 noundef %arg_0) #8", "(i64 %arg_0) #8"),
            ("disagree", "fastcc noundef i64 @", "fastcc i64 @"),
            ("disagree", "%arg_0) #8 {", "%arg_0) cold #8 {"),
            ("disagree", "#8 = { inlinehint nounwind", "#8 = { inlinehint noreturn nounwind"),
            ("disagree", "i32 1, i32 10000", "i32 1, i32 20000"),
            ("different symbols", symbol, "f" * 32),
        ):
            with self.subTest(old=old), self.assertRaisesRegex(v.Reject, reason):
                self.assertIn(old, copy)
                self.select(main, copy.replace(old, new))

    def test_capture_accepts_only_a_copy_without_the_progress_attributes(self):
        # The header attributes and linkage are those of Blood's two word_is_zero definitions.
        main, _ = self.split_build()
        symbol = "@blood$guillotine_guillotine.word_is_zero$0fe5a96abd5530706cf6f3445b5940f7"
        progress = " willreturn mustprogress"
        params = "(ptr noalias nonnull readonly nocapture align 8 dereferenceable(32) %arg_0)"
        attrs = "inlinehint nofree nosync memory(argmem: read)"
        body = " #8 {\n  %r_0 = load i64, ptr %arg_0, align 8\n  %r_8 = icmp eq i64 %r_0, 0\n  ret i1 %r_8\n}\n"
        groups = PRODUCTION[PRODUCTION.index("attributes #8") :]
        weak = f"define available_externally fastcc noundef i1 {symbol}{params} {attrs}{body}"
        strong = weak.replace(attrs, attrs + progress)
        hidden = strong.replace("available_externally", "hidden")
        real = main + hidden

        self.assertEqual(self.select(real, weak + groups), real)
        self.assertEqual(self.select(real, strong + groups), real)
        aligned = main + hidden.replace(progress, progress + " align 64")
        self.assertEqual(self.select(aligned, weak + groups), aligned)

        for old, new in (
            ("i64 %r_0, 0", "i64 %r_0, 1"),
            ("ptr %arg_0, align 8", "ptr %arg_0, align 4"),
            ("nonnull readonly", "readonly"),
            ("dereferenceable(32)", "dereferenceable(16)"),
            ("noundef i1", "i1"),
            (" nofree", ""),
            (" nosync", ""),
            ("inlinehint ", ""),
            (" memory(argmem: read)", ""),
            ("memory(argmem: read)", "memory(none)"),
            (attrs, attrs + " willreturn"),
            (attrs, attrs + " mustprogress"),
            (attrs, attrs + " mustprogress willreturn"),
            (attrs, attrs + " nounwind"),
            (" #8 {", " #18 {"),
            ("#8 = { inlinehint nounwind", "#8 = { inlinehint"),
        ):
            with self.subTest(old=old, new=new), self.assertRaisesRegex(v.Reject, "disagree"):
                self.assertIn(old, weak + groups)
                self.select(real, (weak + groups).replace(old, new))

        # A copy that promises more than the linked definition is never accepted.
        with self.assertRaisesRegex(v.Reject, "disagree"):
            self.select(main + weak.replace("available_externally", "hidden"), strong + groups)
        # One good copy does not excuse a bad one.
        with self.assertRaisesRegex(v.Reject, "disagree"):
            self.select(real, weak + groups, weak.replace("i64 %r_0, 0", "i64 %r_0, 1") + groups)

    def test_capture_rejects_absent_or_ambiguous_definitions(self):
        main, copy = self.split_build()
        hidden = copy.replace("available_externally", "hidden")
        without_gas = main.replace("guillotine.memory_gas_cost$", "guillotine.other$")
        for reason, files in (
            ("0 linked definitions", [without_gas]),
            ("0 linked definitions", [without_gas, copy]),
            ("2 linked definitions", [main, hidden]),
            ("2 linked definitions", [main, main + "\n"]),
            ("must be hidden", [PRODUCTION, copy]),
            ("2 linked definitions", [without_gas, hidden, hidden + "\n"]),
            ("disagree", [without_gas, hidden, copy.replace("%r_2, 511", "%r_2, 510")]),
        ):
            with self.subTest(reason=reason, files=len(files)), self.assertRaisesRegex(v.Reject, reason):
                self.select_all(*files)
        # Targets may be split, as long as each has one linked definition.
        self.assertEqual(self.select_all(without_gas, hidden, copy), self.by_hash(without_gas, hidden))

    def test_capture_rejects_other_linkage(self):
        main, copy = self.split_build()
        for linkage in (
            "weak", "weak_odr", "linkonce", "linkonce_odr", "weak hidden", "linkonce_odr hidden", "protected", "private",
            "dso_local", "external", "",
        ):  # fmt: skip
            changed = copy.replace("define available_externally", f"define {linkage}".rstrip())
            with self.subTest(linkage=linkage), self.assertRaisesRegex(v.Reject, "unsupported linkage"):
                self.select(main, changed)
        with self.assertRaisesRegex(v.Reject, "unsupported linkage"):
            self.select(main, copy.replace("available_externally fastcc", "available_externally"))
        symbol = '@"blood$guillotine_guillotine.memory_gas_cost$21936ffe957488479d87fbaf6500ff0d"'
        with self.assertRaisesRegex(v.Reject, "alias"):
            self.select(main, f"{symbol} = weak alias i64 (i64), ptr @other\n")

    def test_capture_rejects_truncated_definitions(self):
        main, copy = self.split_build()
        with self.assertRaisesRegex(v.Reject, "cannot parse"):
            self.select(main, copy[: copy.index("\n}")])
        with self.assertRaisesRegex(v.Reject, "cannot parse"):
            self.select(main, copy.replace(" #8 {", " #8\n{"))

    def test_capture_checks_every_other_proof_target(self):
        main, _ = self.split_build()
        targets = {*verify_words.SPECS, *verify_w2.SPECS, *verify_w2b_ir.SCALARS, *verify_w2b_ir.WORDS,
                   *verify_w3.SPECS, *verify_w4.SPECS}
        self.assertEqual(set(v.PROOF_TARGETS), targets | v.PRODUCTION.keys())
        for name in sorted(targets - v.PRODUCTION.keys()):
            symbol = f"@blood$guillotine_guillotine.{name}${'a' * 32}"
            real = f"define hidden fastcc i64 {symbol}(i64 %n) align 64 {{\n  ret i64 %n\n}}\n"
            copy = real.replace("hidden", "available_externally").replace(" align 64", "")
            with self.subTest(name=name):
                self.assertEqual(self.select(main + real, copy), main + real)
                self.assertEqual(self.select_all(main, real, copy), self.by_hash(main, real))
                for reason, files in (
                    ("disagree", [main + real, copy.replace("ret i64 %n", "ret i64 0")]),
                    ("2 linked definitions", [main + real, real]),
                    ("0 linked definitions", [main, copy]),
                    ("disagree", [main, real, copy.replace("ret i64 %n", "ret i64 0")]),
                    ("unsupported linkage", [main + real, real.replace("hidden", "weak")]),
                ):
                    with self.assertRaisesRegex(v.Reject, reason):
                        self.select(*files)

    def test_build_with_split_modules_proves_the_hidden_definition(self):
        compile_line = (
            "sed 's/define internal/define hidden/' stage.ll > main.ll\n"
            "sed 's/define internal/define available_externally/; s/ align 64 {/ {/' stage.ll > copy.ll\n"
            '"$BLOOD_CC" -c copy.ll\n"$BLOOD_CC" -c main.ll'
        )
        self.assertEqual(self.run_main(compile_line), 0)
        report = json.loads(self.report.read_text())
        self.assertTrue(report["passed"])
        main = PRODUCTION.replace("define internal", "define hidden")
        self.assertEqual(report["build"]["raw_ir"]["sha256"], hashlib.sha256(main.encode()).hexdigest())


if __name__ == "__main__":
    unittest.main()
