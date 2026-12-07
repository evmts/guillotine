;; ==========================================================================
;; Theorem : fused_limb_eq_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (top, second): fused_limb_ops.eqLimbs equals 256-bit equality,
;;   is reflexive, and is symmetric.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/fused_limb_ops.zig:80 (eqLimbs)
;;   | pub fn eqLimbs(top: Limbs, second: Limbs) bool {
;;   |     const difference = (top[0] ^ second[0]) | (top[1] ^ second[1]) |
;;   |         (top[2] ^ second[2]) | (top[3] ^ second[3]);
;;   |     return difference == 0;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const t0 (_ BitVec 64))
(declare-const t1 (_ BitVec 64))
(declare-const t2 (_ BitVec 64))
(declare-const t3 (_ BitVec 64))
(declare-const s0 (_ BitVec 64))
(declare-const s1 (_ BitVec 64))
(declare-const s2 (_ BitVec 64))
(declare-const s3 (_ BitVec 64))
(define-fun top () Word (concat t3 t2 t1 t0))
(define-fun sec () Word (concat s3 s2 s1 s0))
(define-fun eqLimbs ((a0 (_ BitVec 64)) (a1 (_ BitVec 64)) (a2 (_ BitVec 64)) (a3 (_ BitVec 64))
                     (b0 (_ BitVec 64)) (b1 (_ BitVec 64)) (b2 (_ BitVec 64)) (b3 (_ BitVec 64))) Bool
  (= (bvor (bvor (bvxor a0 b0) (bvxor a1 b1)) (bvor (bvxor a2 b2) (bvxor a3 b3))) #x0000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (eqLimbs t0 t1 t2 t3 s0 s1 s2 s3) (= top sec))
     (eqLimbs t0 t1 t2 t3 t0 t1 t2 t3)
     (= (eqLimbs t0 t1 t2 t3 s0 s1 s2 s3) (eqLimbs s0 s1 s2 s3 t0 t1 t2 t3)))))
(check-sat)
(exit)
