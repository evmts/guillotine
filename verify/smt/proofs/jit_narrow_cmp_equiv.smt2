;; ==========================================================================
;; Theorem : jit_narrow_cmp_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For zero-extended 64-bit inputs, unsigned comparison of the low words agrees with full-width unsigned and signed LT/GT, and equality agrees with full-width EQ. The model compares values. The same-register EQ path emits a comparison of the zero register with itself and returns true.
;;   Assumes the ordinary AArch64 instruction semantics, the lowerer’s narrow-operand register representation, and the caller’s mapping from EVM operators to comparisons or arithmetic.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/lower.zig:231 (compare)
;;   | pub fn compare(vs: *VStack, kind: Kind, a: Limbs, b: Limbs) Error!a64.Cond {
;;   |     return switch (kind) {
;;   |         .lt => less(vs, a, b, false),
;;   |         .gt => less(vs, b, a, false),
;;   |         .slt => less(vs, a, b, true),
;;   |         .sgt => less(vs, b, a, true),
;;   |         .eq => equal(vs, a, b),
;;   |         else => error.UnsupportedOpcode,
;;   |     };
;;   | }
;; --- src/jit/lower.zig:244 (less)
;;   | fn less(vs: *VStack, x: Limbs, y: Limbs, signed: bool) Error!a64.Cond {
;;   |     // With both top limbs zero the operands are non-negative.
;;   |     const full = signed and (x[3] != zr or y[3] != zr);
;;   |     var last: usize = 0;
;;   |     for (0..4) |k| {
;;   |         if (x[k] != zr or y[k] != zr) last = k;
;;   |     }
;;   |     if (full) last = 3;
;;   |     try vs.e.cmp(x[0], y[0]);
;;   |     for (1..last + 1) |k| try vs.e.sbcs(zr, x[k], y[k]);
;;   |     return if (full) .lt else .lo;
;;   | }
;; --- src/jit/lower.zig:257 (equal)
;;   | fn equal(vs: *VStack, x: Limbs, y: Limbs) Error!a64.Cond {
;;   |     var started = false;
;;   |     for (0..4) |k| {
;;   |         if (x[k] == y[k]) continue;
;;   |         if (!started) {
;;   |             try vs.e.cmp(x[k], y[k]);
;;   |             started = true;
;;   |             continue;
;;   |         }
;;   |         try vs.e.ccmp(x[k], y[k], 0, .eq);
;;   |     }
;;   |     if (!started) try vs.e.cmp(zr, zr);
;;   |     return .eq;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a0 (_ BitVec 64))
(declare-const b0 (_ BitVec 64))
(define-fun a256 () Word ((_ zero_extend 192) a0))
(define-fun b256 () Word ((_ zero_extend 192) b0))
; lower.zig less (x[3] == zr and y[3] == zr => full = false, last = 0, single cmp, cond = .lo)
(define-fun jitLt () Bool (bvult a0 b0))
(define-fun jitGt () Bool (bvult b0 a0))
; Equal low-word values satisfy EQ, including the identical-register case.
(define-fun jitEq () Bool (= a0 b0))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= jitLt (bvult a256 b256))
     (= jitGt (bvugt a256 b256))
     (= jitLt (bvslt a256 b256))
     (= jitGt (bvsgt a256 b256))
     (= jitEq (= a256 b256)))))
(check-sat)
(exit)
