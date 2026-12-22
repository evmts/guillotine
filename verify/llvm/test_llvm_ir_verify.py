#!/usr/bin/env python3
"""Unit tests for llvm_ir_verify.py translator extensions.

Semantic checks require an SMT solver (bitwuzla or z3); CI installs both.
"""

import os
import shutil
import tempfile
import unittest
from typing import List
from unittest import mock

from llvm_ir_verify import (
    SMTBuilder,
    _gep_stride,
    _parse_phi_arms,
    main as production_main,
    parse_llvm_ir,
    run_solver,
)


def _solver_cmd() -> List[str]:
    for name, cmd in [("bitwuzla", ["bitwuzla", "--produce-models"]),
                      ("z3", ["z3", "-in"])]:
        if shutil.which(name):
            return cmd
    raise RuntimeError("Neither bitwuzla nor z3 found in PATH")


def _smt_check(defs, assertion, decls=()):
    cmd = _solver_cmd()
    smt = "\n".join(["(set-logic QF_BV)", *decls, *defs,
                      f"(assert {assertion})", "(check-sat)"]) + "\n"
    r, _, _ = run_solver(cmd, smt, timeout_s=10)
    return r


class SolverMixin:
    """SMT solver-based assertions; requires bitwuzla or z3."""

    def assertPoisonFalse(self, b, p, decls=()):
        self.assertEqual(_smt_check(b.defs, p, decls), "unsat")

    def assertPoisonSat(self, b, p, decls=()):
        self.assertEqual(_smt_check(b.defs, p, decls), "sat")

    def assertEquiv(self, br, bf, rr, fr, decls=()):
        self.assertEqual(
            _smt_check([*br.defs, *bf.defs], f"(not (= {rr} {fr}))", decls),
            "unsat")


def _ll(s):
    return s + "\n"


# ---------------------------------------------------------------------------
# GEP stride (pure unit, no solver)
# ---------------------------------------------------------------------------

class TestGepStride(unittest.TestCase):
    def test_i8(self):
        self.assertEqual(_gep_stride("i8"), 1)

    def test_i64(self):
        self.assertEqual(_gep_stride("i64"), 8)

    def test_i128(self):
        self.assertEqual(_gep_stride("i128"), 16)

    def test_array_i8(self):
        self.assertEqual(_gep_stride("[8 x i8]"), 8)

    def test_array_i64(self):
        self.assertEqual(_gep_stride("[4 x i64]"), 32)

    def test_nested_array(self):
        self.assertEqual(_gep_stride("[2 x [4 x i8]]"), 8)

    def test_non_byte_aligned(self):
        with self.assertRaises(ValueError):
            _gep_stride("i3")

    def test_i24_non_standard_rejected(self):
        with self.assertRaises(ValueError):
            _gep_stride("i24")

    def test_unsupported_type(self):
        with self.assertRaises(ValueError):
            _gep_stride("float")


# ---------------------------------------------------------------------------
# llvm.umul.with.overflow intrinsic
# ---------------------------------------------------------------------------

class TestUmulWithOverflow(SolverMixin, unittest.TestCase):
    UMUL_PAIR = _ll("""
define i8 @umul_ref(i8 %a, i8 %b) {
Entry:
  %r = mul i8 %a, %b
  ret i8 %r
}
define i8 @umul_fast(i8 %a, i8 %b) {
Entry:
  %s = call { i8, i1 } @llvm.umul.with.overflow.i8(i8 %a, i8 %b)
  %v = extractvalue { i8, i1 } %s, 0
  ret i8 %v
}""")

    def test_low_bits_equiv(self):
        funcs = parse_llvm_ir(self.UMUL_PAIR)
        d = ["(declare-const a (_ BitVec 8))", "(declare-const b (_ BitVec 8))"]
        a = [("bv", "a"), ("bv", "b")]
        br, bf = SMTBuilder("ref"), SMTBuilder("fast")
        rr, _, rw = br.translate_function(funcs["umul_ref"], a)
        fr, _, fw = bf.translate_function(funcs["umul_fast"], a)
        self.assertEqual(rw, fw)
        self.assertEquiv(br, bf, rr, fr, d)

    UMUL_OVF = _ll("""
define i1 @umul_ovf_ref(i8 %a, i8 %b) {
Entry:
  %wa = zext i8 %a to i16
  %wb = zext i8 %b to i16
  %wp = mul i16 %wa, %wb
  %hi = lshr i16 %wp, 8
  %ovf = icmp ne i16 %hi, 0
  %r = zext i1 %ovf to i8
  %bit = trunc i8 %r to i1
  ret i1 %bit
}
define i1 @umul_ovf_fast(i8 %a, i8 %b) {
Entry:
  %s = call { i8, i1 } @llvm.umul.with.overflow.i8(i8 %a, i8 %b)
  %v = extractvalue { i8, i1 } %s, 1
  %r = zext i1 %v to i8
  %bit = trunc i8 %r to i1
  ret i1 %bit
}""")

    def test_overflow_bit_equiv(self):
        funcs = parse_llvm_ir(self.UMUL_OVF)
        d = ["(declare-const a (_ BitVec 8))", "(declare-const b (_ BitVec 8))"]
        a = [("bv", "a"), ("bv", "b")]
        br, bf = SMTBuilder("ref"), SMTBuilder("fast")
        rr, _, _ = br.translate_function(funcs["umul_ovf_ref"], a)
        fr, _, _ = bf.translate_function(funcs["umul_ovf_fast"], a)
        self.assertEquiv(br, bf, rr, fr, d)

    UMUL_MASKED = _ll("""
define i8 @umul_masked_fast(i8 %a, i8 %b) {
Entry:
  %s = call { i8, i1 } @llvm.umul.with.overflow.i8(i8 %a, i8 %b)
  %v = extractvalue { i8, i1 } %s, 0
  %sel = select i1 false, i8 %v, i8 0
  ret i8 %sel
}""")

    def test_poison_masked_by_select(self):
        funcs = parse_llvm_ir(self.UMUL_MASKED)
        b = SMTBuilder("t")
        _, rp, _ = b.translate_function(funcs["umul_masked_fast"],
                                        [("bv", "a"), ("bv", "b")])
        d = ["(declare-const a (_ BitVec 8))", "(declare-const b (_ BitVec 8))"]
        self.assertPoisonFalse(b, rp, d)


# ---------------------------------------------------------------------------
# Array alloca: constant offsets + negative tests
# ---------------------------------------------------------------------------

class TestAllocaArray(SolverMixin, unittest.TestCase):
    CONST = _ll("""
define i64 @arr_const_ref(i64 %x, i64 %y) {
Entry:
  %r = add i64 %x, %y
  ret i64 %r
}
define i64 @arr_const_fast(i64 %x, i64 %y) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  %p1 = getelementptr inbounds i8, ptr %a, i64 8
  store i64 %y, ptr %p1, align 8
  %v0 = load i64, ptr %a, align 8
  %v1 = load i64, ptr %p1, align 8
  %r = add i64 %v0, %v1
  ret i64 %r
}""")

    def test_const_offset_equiv(self):
        funcs = parse_llvm_ir(self.CONST)
        d = ["(declare-const x (_ BitVec 64))", "(declare-const y (_ BitVec 64))"]
        a = [("bv", "x"), ("bv", "y")]
        br, bf = SMTBuilder("ref"), SMTBuilder("fast")
        rr, _, rw = br.translate_function(funcs["arr_const_ref"], a)
        fr, _, fw = bf.translate_function(funcs["arr_const_fast"], a)
        self.assertEqual(rw, fw)
        self.assertEquiv(br, bf, rr, fr, d)

    def test_misaligned_load_rejected(self):
        ll = _ll("""
define i64 @mis_fast(i64 %x) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  %p = getelementptr inbounds i8, ptr %a, i64 3
  %v = load i64, ptr %p, align 8
  ret i64 %v
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["mis_fast"], [("bv", "x")])

    def test_oob_store_rejected(self):
        ll = _ll("""
define i64 @oob_fast(i64 %x) {
Entry:
  %a = alloca [2 x i64], align 8
  %p = getelementptr inbounds i8, ptr %a, i64 16
  store i64 %x, ptr %p, align 8
  %v = load i64, ptr %a, align 8
  ret i64 %v
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["oob_fast"], [("bv", "x")])

    def test_uninitialized_element_rejected(self):
        ll = _ll("""
define i64 @uninit_fast(i64 %x) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  %p1 = getelementptr inbounds i8, ptr %a, i64 8
  %v = load i64, ptr %p1, align 8
  ret i64 %v
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["uninit_fast"], [("bv", "x")])

    def test_bad_elem_width_rejected(self):
        ll = _ll("""
define i3 @bad_fast(i3 %x) {
Entry:
  %a = alloca [2 x i3], align 1
  store i3 %x, ptr %a, align 1
  %v = load i3, ptr %a, align 1
  ret i3 %v
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["bad_fast"], [("bv", "x")])

    def test_negative_const_offset_rejected(self):
        ll = _ll("""
define i64 @neg_fast(i64 %x) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  %p = getelementptr inbounds i8, ptr %a, i64 -8
  %v = load i64, ptr %p, align 8
  ret i64 %v
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["neg_fast"], [("bv", "x")])

    def test_dynamic_array_count_rejected(self):
        ll = _ll("""
define i64 @dynalloc_fast(i64 %x, i64 %n) {
Entry:
  %a = alloca [4 x i64], i64 %n
  store i64 %x, ptr %a, align 8
  %v = load i64, ptr %a, align 8
  ret i64 %v
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["dynalloc_fast"], [("bv", "x"), ("bv", "n")])

    def test_oob_const_gep_rejected(self):
        """OOB constant GEP is rejected at creation, not deferred to load/store."""
        ll = _ll("""
define i64 @oobgep_fast(i64 %x) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  %p = getelementptr inbounds i8, ptr %a, i64 24
  ret i64 %x
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["oobgep_fast"], [("bv", "x")])


# ---------------------------------------------------------------------------
# Array alloca: symbolic GEP + negative tests for restrictions
# ---------------------------------------------------------------------------

class TestAllocaArrayDynamic(SolverMixin, unittest.TestCase):
    DYN = _ll("""
define i64 @dyn_fast(i64 %x, i64 %y, i64 %idx) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  %p1 = getelementptr inbounds i8, ptr %a, i64 8
  store i64 %y, ptr %p1, align 8
  %dp = getelementptr inbounds [8 x i8], ptr %a, i64 %idx
  %r = load i64, ptr %dp, align 8
  ret i64 %r
}""")

    def test_dynamic_index_translates(self):
        b = SMTBuilder("t")
        _, _, rw = b.translate_function(
            parse_llvm_ir(self.DYN)["dyn_fast"],
            [("bv", "x"), ("bv", "y"), ("bv", "idx")])
        self.assertEqual(rw, 64)

    DYN_POISON = _ll("""
define i64 @dynp_fast(i64 %x, i8 %raw) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  %p1 = getelementptr inbounds i8, ptr %a, i64 8
  store i64 %x, ptr %p1, align 8
  %idx = zext nneg i8 %raw to i64
  %dp = getelementptr inbounds [8 x i8], ptr %a, i64 %idx
  %r = load i64, ptr %dp, align 8
  ret i64 %r
}""")

    def test_poison_index_propagates(self):
        """nneg violation or OOB index propagates poison through dynamic load."""
        b = SMTBuilder("t")
        _, rp, _ = b.translate_function(
            parse_llvm_ir(self.DYN_POISON)["dynp_fast"],
            [("bv", "x"), ("bv", "raw")])
        d = ["(declare-const x (_ BitVec 64))", "(declare-const raw (_ BitVec 8))"]
        self.assertPoisonSat(b, rp, d)

    def test_uninit_dynamic_rejected(self):
        ll = _ll("""
define i64 @udyn_fast(i64 %x, i64 %idx) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  %dp = getelementptr inbounds [8 x i8], ptr %a, i64 %idx
  %r = load i64, ptr %dp, align 8
  ret i64 %r
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["udyn_fast"], [("bv", "x"), ("bv", "idx")])

    def test_nonzero_base_rejected(self):
        ll = _ll("""
define i64 @nzb_fast(i64 %x, i64 %idx) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  %p1 = getelementptr inbounds i8, ptr %a, i64 8
  store i64 %x, ptr %p1, align 8
  %off = getelementptr inbounds i8, ptr %a, i64 8
  %dp = getelementptr inbounds [8 x i8], ptr %off, i64 %idx
  %r = load i64, ptr %dp, align 8
  ret i64 %r
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["nzb_fast"], [("bv", "x"), ("bv", "idx")])

    def test_stride_mismatch_rejected(self):
        ll = _ll("""
define i64 @sm_fast(i64 %x, i64 %idx) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  %p1 = getelementptr inbounds i8, ptr %a, i64 8
  store i64 %x, ptr %p1, align 8
  %dp = getelementptr inbounds i8, ptr %a, i64 %idx
  %r = load i64, ptr %dp, align 8
  ret i64 %r
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["sm_fast"], [("bv", "x"), ("bv", "idx")])

    def test_non_i64_index_rejected(self):
        ll = _ll("""
define i64 @ni_fast(i64 %x, i32 %idx) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  %p1 = getelementptr inbounds i8, ptr %a, i64 8
  store i64 %x, ptr %p1, align 8
  %dp = getelementptr inbounds [8 x i8], ptr %a, i32 %idx
  %r = load i64, ptr %dp, align 8
  ret i64 %r
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["ni_fast"], [("bv", "x"), ("bv", "idx")])


# ---------------------------------------------------------------------------
# Array alloca: cross-block intersection
# ---------------------------------------------------------------------------

class TestAllocaCrossBlock(unittest.TestCase):
    def test_partial_init_across_blocks_rejected(self):
        """Element initialized on only one predecessor is unavailable after merge."""
        ll = _ll("""
define i64 @xblock_fast(i1 %c, i64 %x) {
Entry:
  %a = alloca [2 x i64], align 8
  store i64 %x, ptr %a, align 8
  br i1 %c, label %T, label %F
T:
  %p1 = getelementptr inbounds i8, ptr %a, i64 8
  store i64 42, ptr %p1, align 8
  br label %Merge
F:
  br label %Merge
Merge:
  %p1m = getelementptr inbounds i8, ptr %a, i64 8
  %v = load i64, ptr %p1m, align 8
  ret i64 %v
}""")
        with self.assertRaises(ValueError):
            SMTBuilder("t").translate_function(
                parse_llvm_ir(ll)["xblock_fast"], [("bv", "c"), ("bv", "x")])


# ---------------------------------------------------------------------------
# Memory ordering (last store wins)
# ---------------------------------------------------------------------------

class TestMemoryOrder(SolverMixin, unittest.TestCase):
    ORDER = _ll("""
define i64 @order_ref(i64 %x, i64 %y) {
Entry:
  ret i64 %y
}
define i64 @order_fast(i64 %x, i64 %y) {
Entry:
  %a = alloca [1 x i64], align 8
  store i64 %x, ptr %a, align 8
  store i64 %y, ptr %a, align 8
  %r = load i64, ptr %a, align 8
  ret i64 %r
}""")

    def test_last_store_wins(self):
        funcs = parse_llvm_ir(self.ORDER)
        d = ["(declare-const x (_ BitVec 64))", "(declare-const y (_ BitVec 64))"]
        a = [("bv", "x"), ("bv", "y")]
        br, bf = SMTBuilder("ref"), SMTBuilder("fast")
        rr, _, _ = br.translate_function(funcs["order_ref"], a)
        fr, _, _ = bf.translate_function(funcs["order_fast"], a)
        self.assertEquiv(br, bf, rr, fr, d)


# ---------------------------------------------------------------------------
# End-to-end: exp_special_pow2 pattern
# ---------------------------------------------------------------------------

class TestExpSpecialPow2Pattern(unittest.TestCase):
    EXP = _ll("""
define i8 @exp_pow2_ref(i8 %a, i8 %b) {
Entry:
  %z1 = icmp eq i8 %a, 0
  %z2 = icmp eq i8 %b, 0
  %any_z = select i1 %z1, i1 true, i1 %z2
  br i1 %any_z, label %Ret, label %Compute
Ret:
  %rv = phi i8 [ 0, %Entry ], [ %sel, %Compute ]
  ret i8 %rv
Compute:
  %s = call { i8, i1 } @llvm.umul.with.overflow.i8(i8 %a, i8 %b)
  %ovf = extractvalue { i8, i1 } %s, 1
  %val = extractvalue { i8, i1 } %s, 0
  %shl = shl i8 1, %val
  %sel = select i1 %ovf, i8 0, i8 %shl
  br label %Ret
}
define i8 @exp_pow2_fast(i8 %a, i8 %b) {
Entry:
  %z1 = icmp eq i8 %a, 0
  %z2 = icmp eq i8 %b, 0
  %any_z = select i1 %z1, i1 true, i1 %z2
  br i1 %any_z, label %Ret, label %Compute
Ret:
  %rv = phi i8 [ 0, %Entry ], [ %sel, %Compute ]
  ret i8 %rv
Compute:
  %s = call { i8, i1 } @llvm.umul.with.overflow.i8(i8 %a, i8 %b)
  %ovf = extractvalue { i8, i1 } %s, 1
  %val = extractvalue { i8, i1 } %s, 0
  %shl = shl i8 1, %val
  %sel = select i1 %ovf, i8 0, i8 %shl
  br label %Ret
}""")

    def test_exp_pow2_translates(self):
        funcs = parse_llvm_ir(self.EXP)
        b = SMTBuilder("t")
        ret, _, rw = b.translate_function(funcs["exp_pow2_fast"],
                                          [("bv", "a"), ("bv", "b")])
        self.assertEqual(rw, 8)
        self.assertIsNotNone(ret)


# ---------------------------------------------------------------------------
# Phi arm parser (pure unit, no solver)
# ---------------------------------------------------------------------------

class TestParsePhiArms(unittest.TestCase):
    def test_register_arms(self):
        self.assertEqual(_parse_phi_arms("[ %a, %B1 ], [ %c, %B2 ]"),
                         [("%a", "B1"), ("%c", "B2")])

    def test_zeroinitializer(self):
        self.assertEqual(
            _parse_phi_arms("[ %x, %Else1 ], [ zeroinitializer, %Entry ]"),
            [("%x", "Else1"), ("zeroinitializer", "Entry")])

    def test_struct_literal(self):
        self.assertEqual(
            _parse_phi_arms("[ %b, %Else1 ], [ { i64 1, i64 0 }, %Entry ]"),
            [("%b", "Else1"), ("{ i64 1, i64 0 }", "Entry")])


# ---------------------------------------------------------------------------
# Aggregate return type parsing
# ---------------------------------------------------------------------------

class TestDefineReAggregate(unittest.TestCase):
    def test_aggregate_return_parsed(self):
        ll = _ll("""
define { i64, i64 } @agg_ref(i8 %a) {
Entry:
  %lo = zext i8 %a to i64
  %r = insertvalue { i64, i64 } zeroinitializer, i64 %lo, 0
  ret { i64, i64 } %r
}""")
        funcs = parse_llvm_ir(ll)
        self.assertIn("agg_ref", funcs)
        self.assertEqual(funcs["agg_ref"].ret_ty, "{ i64, i64 }")


# ---------------------------------------------------------------------------
# insertvalue { i64, i64 }
# ---------------------------------------------------------------------------

class TestInsertvalue(SolverMixin, unittest.TestCase):
    INSERT = _ll("""
define { i64, i64 } @iv_ref(i64 %lo, i64 %hi) {
Entry:
  %a = insertvalue { i64, i64 } poison, i64 %lo, 0
  %b = insertvalue { i64, i64 } %a, i64 %hi, 1
  ret { i64, i64 } %b
}
define { i64, i64 } @iv_fast(i64 %lo, i64 %hi) {
Entry:
  %a = insertvalue { i64, i64 } poison, i64 %lo, 0
  %b = insertvalue { i64, i64 } %a, i64 %hi, 1
  ret { i64, i64 } %b
}""")

    def test_insertvalue_builds_struct(self):
        funcs = parse_llvm_ir(self.INSERT)
        d = ["(declare-const lo (_ BitVec 64))",
             "(declare-const hi (_ BitVec 64))"]
        a = [("bv", "lo"), ("bv", "hi")]
        br, bf = SMTBuilder("ref"), SMTBuilder("fast")
        rr, rp, rw = br.translate_function(funcs["iv_ref"], a)
        fr, _, fw = bf.translate_function(funcs["iv_fast"], a)
        self.assertEqual(rw, 128)
        self.assertPoisonFalse(br, rp, d)
        self.assertEquiv(br, bf, rr, fr, d)

    def test_partial_poison_field1(self):
        ll = _ll("""
define { i64, i64 } @pp_ref(i64 %x) {
Entry:
  %a = insertvalue { i64, i64 } poison, i64 %x, 0
  ret { i64, i64 } %a
}""")
        b = SMTBuilder("t")
        _, rp, rw = b.translate_function(parse_llvm_ir(ll)["pp_ref"],
                                         [("bv", "x")])
        self.assertEqual(rw, 128)
        self.assertPoisonSat(b, rp, ["(declare-const x (_ BitVec 64))"])


# ---------------------------------------------------------------------------
# Aggregate phi { i64, i64 }
# ---------------------------------------------------------------------------

class TestAggregatePhi(unittest.TestCase):
    AGG_PHI = _ll("""
define { i64, i64 } @aphi_fast(i8 %a, i8 %b) {
Entry:
  %z = icmp eq i8 %a, 0
  br i1 %z, label %Ret, label %Compute
Ret:
  %rv = phi { i64, i64 } [ %built, %Compute ], [ zeroinitializer, %Entry ]
  ret { i64, i64 } %rv
Compute:
  %lo = zext i8 %b to i64
  %s0 = insertvalue { i64, i64 } zeroinitializer, i64 %lo, 0
  %built = insertvalue { i64, i64 } %s0, i64 0, 1
  br label %Ret
}""")

    def test_aggregate_phi_translates(self):
        b = SMTBuilder("t")
        _, _, rw = b.translate_function(
            parse_llvm_ir(self.AGG_PHI)["aphi_fast"],
            [("bv", "a"), ("bv", "b")])
        self.assertEqual(rw, 128)

    AGG_PHI_LIT = _ll("""
define { i64, i64 } @aplit_ref(i1 %c) {
Entry:
  br i1 %c, label %T, label %F
T:
  br label %Merge
F:
  br label %Merge
Merge:
  %rv = phi { i64, i64 } [ { i64 1, i64 0 }, %T ], [ { i64 0, i64 2 }, %F ]
  ret { i64, i64 } %rv
}""")

    def test_aggregate_phi_literal(self):
        b = SMTBuilder("t")
        _, _, rw = b.translate_function(
            parse_llvm_ir(self.AGG_PHI_LIT)["aplit_ref"], [("bv", "c")])
        self.assertEqual(rw, 128)


# ---------------------------------------------------------------------------
# Coverage gate: exercise production main() directly
# ---------------------------------------------------------------------------

class TestCoverageGate(unittest.TestCase):
    """Call production main() with temp .ll fixtures to test all gate paths."""

    def _run_main(self, ll_text):
        """Write ll_text to a temp file, invoke main(), return exit code."""
        fd, path = tempfile.mkstemp(suffix=".ll")
        try:
            os.write(fd, ll_text.encode())
            os.close(fd)
            with mock.patch("sys.argv", ["verify", path]):
                return production_main()
        finally:
            os.unlink(path)

    def test_paired_scalar_passes(self):
        rc = self._run_main(_ll("""
define i128 @foo_ref(i8 %a) {
Entry:
  %r = zext i8 %a to i128
  ret i128 %r
}
define i128 @foo_fast(i8 %a) {
Entry:
  %r = zext i8 %a to i128
  ret i128 %r
}"""))
        self.assertEqual(rc, 0)

    def test_paired_aggregate_alias_passes(self):
        rc = self._run_main(_ll("""
@bar_ref = alias { i64, i64 } (i8), ptr @internal.bar_ref
@bar_fast = alias { i64, i64 } (i8), ptr @internal.bar_fast
define internal { i64, i64 } @internal.bar_ref(i8 %a) {
Entry:
  %r = insertvalue { i64, i64 } zeroinitializer, i64 0, 0
  ret { i64, i64 } %r
}
define internal { i64, i64 } @internal.bar_fast(i8 %a) {
Entry:
  %r = insertvalue { i64, i64 } zeroinitializer, i64 0, 0
  ret { i64, i64 } %r
}"""))
        self.assertEqual(rc, 0)

    def test_ref_without_fast_fails(self):
        rc = self._run_main(_ll("""
define i128 @foo_ref(i8 %a) {
Entry:
  %r = zext i8 %a to i128
  ret i128 %r
}"""))
        self.assertEqual(rc, 2)

    def test_fast_without_ref_fails(self):
        rc = self._run_main(_ll("""
define i128 @foo_fast(i8 %a) {
Entry:
  %r = zext i8 %a to i128
  ret i128 %r
}"""))
        self.assertEqual(rc, 2)

    def test_internal_names_not_required_to_pair(self):
        rc = self._run_main(_ll("""
@foo_ref = alias i128 (i8), ptr @internal.foo_ref
@foo_fast = alias i128 (i8), ptr @internal.foo_fast
define internal i128 @internal.foo_ref(i8 %a) {
Entry:
  %r = zext i8 %a to i128
  ret i128 %r
}
define internal i128 @internal.foo_fast(i8 %a) {
Entry:
  %r = zext i8 %a to i128
  ret i128 %r
}"""))
        self.assertEqual(rc, 0)


# ---------------------------------------------------------------------------
# Aggregate ret zeroinitializer
# ---------------------------------------------------------------------------

class TestAggregateRetZeroinitializer(SolverMixin, unittest.TestCase):
    ZERO_RET = _ll("""
define { i64, i64 } @zr_fast() {
Entry:
  ret { i64, i64 } zeroinitializer
}""")

    def test_zeroinitializer_ret(self):
        b = SMTBuilder("t")
        _, rp, rw = b.translate_function(
            parse_llvm_ir(self.ZERO_RET)["zr_fast"], [])
        self.assertEqual(rw, 128)
        self.assertPoisonFalse(b, rp)


if __name__ == "__main__":
    unittest.main()
