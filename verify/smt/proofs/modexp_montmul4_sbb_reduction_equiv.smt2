;; ==========================================================================
;; Theorem : modexp_montmul4_sbb_reduction_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit odd moduli `m >= 1` and ALL 257-bit CIOS outputs
;;   `val = top * 2^256 + acc < 2 * m` (`top in {0, 1}`), the branchless x86-64
;;   sequence `sub/sbb (acc - m); sbb $0, top; cmovnc` in
;;   `lib/voltaire/src/crypto/modexp.zig:montMul4X86AdxImpl`:
;;   (1) has `CF = 0` after `sbb $0, top` iff `val >= m` (`top == 1 or acc >= m`),
;;   (2) produces `res = if val >= m then val - m else val` with `res < m`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/modexp.zig:547 (montMul4)
;;   | inline fn montMul4(lhs: [4]u64, rhs: [4]u64, modulus: [4]u64, inv: u64) [4]u64 {
;;   |     if (!@inComptime() and comptime has_arm64_asm) {
;;   |         var out: [4]u64 = undefined;
;;   |         @as(MontMul4Fn, @ptrCast(&montMul4Arm64Impl))(&out, &lhs, &rhs, &modulus, inv);
;;   |         return out;
;;   |     }
;;   |     if (!@inComptime() and comptime has_x86_adx_sysv) {
;;   |         var out: [4]u64 = undefined;
;;   |         @as(MontMul4Fn, @ptrCast(&montMul4X86AdxImpl))(&out, &lhs, &rhs, &modulus, inv);
;;   |         return out;
;;   |     }
;;   |     return montMulFixed(4, lhs, rhs, modulus, inv);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const acc Word)
(declare-const m Word)
(declare-const top (_ BitVec 1))
(define-fun val257 () (_ BitVec 257) (concat top acc))
(define-fun m257 () (_ BitVec 257) ((_ zero_extend 1) m))
(define-fun m2_258 () (_ BitVec 258) (bvadd ((_ zero_extend 2) m) ((_ zero_extend 2) m)))
(define-fun borrow_lo () Bool (bvult acc m))
(define-fun diff_lo () Word (bvsub acc m))
; sbb $0, %r15: CF=1 iff (top < borrow_lo), i.e., top == 0 and acc < m
(define-fun cf_final () Bool (and (= top #b0) borrow_lo))
(define-fun res () Word (ite (not cf_final) diff_lo acc))
(define-fun res257 () (_ BitVec 257) ((_ zero_extend 1) res))

;; ---- Hypotheses
; odd modulus m >= 1
(assert (= ((_ extract 0 0) m) #b1))
; CIOS invariant val257 < 2 * m
(assert (bvult ((_ zero_extend 1) val257) m2_258))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (not cf_final) (bvuge val257 m257))
     (bvult res m)
     (= res257 (ite (bvuge val257 m257) (bvsub val257 m257) val257)))))
(check-sat)
(exit)
