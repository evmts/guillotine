;; ==========================================================================
;; Theorem : jit_sub_small_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit words `a` (4 x 64-bit limbs) and ALL 12-bit immediates `small`
;;   (1 <= small <= 4095, `lower.max_small`): `lower.subSmall` (subsImm on limb 0 followed by
;;   sbcs borrow propagation across limbs 1..3) equals 256-bit `bvsub(a, zero_extend(small))`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/lower.zig:49 (subSmall)
;;   | pub fn subSmall(vs: *VStack, a: Limbs, small: u32) Error!Limbs {
;;   |     return subWith(vs, a, vstack.zero_limbs, small);
;;   | }
;; --- src/jit/lower.zig:96 (subWith)
;;   | fn subWith(vs: *VStack, a: Limbs, b: Limbs, small: u32) Error!Limbs {
;;   |     var out: Limbs = vstack.zero_limbs;
;;   |     errdefer vs.release(out);
;;   |     var borrow = false;
;;   |     // Register holding 0 - 0 - borrow; every following 0 - 0 limb equals it.
;;   |     var fill: Reg = zr;
;;   |     for (0..4) |k| {
;;   |         const x = a[k];
;;   |         const y = b[k];
;;   |         if (k == 0 and small != 0) {
;;   |             out[0] = try vs.allocOver(x, zr);
;;   |             try vs.e.subsImm(out[0], x, small);
;;   |             borrow = true;
;;   |             continue;
;;   |         }
;;   |         if (!borrow) {
;;   |             if (y == zr) {
;;   |                 out[k] = vs.retain(x);
;;   |                 continue;
;;   |             }
;;   |             out[k] = try vs.allocOver(x, y);
;;   |             try vs.e.subs(out[k], x, y);
;;   |             borrow = true;
;;   |             continue;
;;   |         }
;;   |         if (x == zr and y == zr) {
;;   |             if (fill == zr) {
;;   |                 fill = try vs.alloc();
;;   |                 try vs.e.sbcs(fill, zr, zr);
;;   |                 out[k] = fill;
;;   |                 continue;
;;   |             }
;;   |             out[k] = vs.retain(fill);
;;   |             continue;
;;   |         }
;;   |         fill = zr;
;;   |         out[k] = try vs.allocOver(x, y);
;;   |         try vs.e.sbcs(out[k], x, y);
;;   |     }
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a0 (_ BitVec 64))
(declare-const a1 (_ BitVec 64))
(declare-const a2 (_ BitVec 64))
(declare-const a3 (_ BitVec 64))
(declare-const small (_ BitVec 12))
(define-fun s64 () (_ BitVec 64) ((_ zero_extend 52) small))
(define-fun a256 () Word (concat a3 a2 a1 a0))
(define-fun s256 () Word ((_ zero_extend 192) s64))
; Limb 0: subsImm out0, a0, small
(define-fun out0 () (_ BitVec 64) (bvsub a0 s64))
(define-fun b0 () (_ BitVec 64) (ite (bvult a0 s64) #x0000000000000001 #x0000000000000000))
; Limb 1: sbcs out1, a1, xzr
(define-fun out1 () (_ BitVec 64) (bvsub a1 b0))
(define-fun b1 () (_ BitVec 64) (ite (bvult a1 b0) #x0000000000000001 #x0000000000000000))
; Limb 2: sbcs out2, a2, xzr
(define-fun out2 () (_ BitVec 64) (bvsub a2 b1))
(define-fun b2 () (_ BitVec 64) (ite (bvult a2 b1) #x0000000000000001 #x0000000000000000))
; Limb 3: sbcs out3, a3, xzr
(define-fun out3 () (_ BitVec 64) (bvsub a3 b2))
(define-fun jitResult () Word (concat out3 out2 out1 out0))

;; ---- Hypotheses
; nonzero 12-bit immediate (subSmall precondition)
(assert (bvugt small #x000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= jitResult (bvsub a256 s256))))
(check-sat)
(exit)
