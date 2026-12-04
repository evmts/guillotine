;; ==========================================================================
;; Theorem : jit_add_small_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit words `a` (4 x 64-bit limbs) and ALL 12-bit immediates `small`
;;   (1 <= small <= 4095, `lower.max_small`): `lower.addSmall` (addsImm on limb 0 followed by
;;   adcs carry propagation across limbs 1..3) equals 256-bit `bvadd(a, zero_extend(small))`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/lower.zig:44 (addSmall)
;;   | pub fn addSmall(vs: *VStack, a: Limbs, small: u32) Error!Limbs {
;;   |     return addWith(vs, a, vstack.zero_limbs, small);
;;   | }
;; --- src/jit/lower.zig:54 (addWith)
;;   | fn addWith(vs: *VStack, a: Limbs, b: Limbs, small: u32) Error!Limbs {
;;   |     var out: Limbs = vstack.zero_limbs;
;;   |     errdefer vs.release(out);
;;   |     var carry = false;
;;   |     for (0..4) |k| {
;;   |         const x = a[k];
;;   |         const y = b[k];
;;   |         if (k == 0 and small != 0) {
;;   |             out[0] = try vs.allocOver(x, zr);
;;   |             try vs.e.addsImm(out[0], x, small);
;;   |             carry = true;
;;   |             continue;
;;   |         }
;;   |         if (!carry) {
;;   |             if (x == zr or y == zr) {
;;   |                 // Adding zero without a carry in: the limb passes through.
;;   |                 out[k] = vs.retain(if (x == zr) y else x);
;;   |                 continue;
;;   |             }
;;   |             out[k] = try vs.allocOver(x, y);
;;   |             try vs.e.adds(out[k], x, y);
;;   |             carry = true;
;;   |             continue;
;;   |         }
;;   |         out[k] = try vs.allocOver(x, y);
;;   |         if (x == zr and y == zr) {
;;   |             // 0 + 0 + carry cannot carry out.
;;   |             try vs.e.adc(out[k], zr, zr);
;;   |             carry = false;
;;   |             continue;
;;   |         }
;;   |         try vs.e.adcs(out[k], x, y);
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
; Limb 0: addsImm out0, a0, small
(define-fun sum0 () (_ BitVec 65) (bvadd ((_ zero_extend 1) a0) ((_ zero_extend 1) s64)))
(define-fun out0 () (_ BitVec 64) ((_ extract 63 0) sum0))
(define-fun c0 () (_ BitVec 65) ((_ zero_extend 64) ((_ extract 64 64) sum0)))
; Limb 1: adcs out1, a1, xzr
(define-fun sum1 () (_ BitVec 65) (bvadd ((_ zero_extend 1) a1) c0))
(define-fun out1 () (_ BitVec 64) ((_ extract 63 0) sum1))
(define-fun c1 () (_ BitVec 65) ((_ zero_extend 64) ((_ extract 64 64) sum1)))
; Limb 2: adcs out2, a2, xzr
(define-fun sum2 () (_ BitVec 65) (bvadd ((_ zero_extend 1) a2) c1))
(define-fun out2 () (_ BitVec 64) ((_ extract 63 0) sum2))
(define-fun c2 () (_ BitVec 65) ((_ zero_extend 64) ((_ extract 64 64) sum2)))
; Limb 3: adcs out3, a3, xzr
(define-fun sum3 () (_ BitVec 65) (bvadd ((_ zero_extend 1) a3) c2))
(define-fun out3 () (_ BitVec 64) ((_ extract 63 0) sum3))
(define-fun jitResult () Word (concat out3 out2 out1 out0))

;; ---- Hypotheses
; nonzero 12-bit immediate (addSmall precondition)
(assert (bvugt small #x000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= jitResult (bvadd a256 s256))))
(check-sat)
(exit)
