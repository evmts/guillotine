;; ==========================================================================
;; Theorem : secp256k1_modinv_verify_bijection_exact  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ANY modulus `m > 1`, Montgomery radix `R`, and canonical `t, r_inv, rem_ac in [0, m)`
;;   satisfying `t * R == rem_ac (mod m)` and `r_inv * R == 1 (mod m)` in
;;   `lib/voltaire/src/crypto/secp256k1_modinv.zig:verifyInverse`:
;;   `(t == r_inv) <=> (rem_ac == 1)` over all integers (Z3 QF_NIA).
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/secp256k1_modinv.zig:351 (verifyInverse)
;;   | pub inline fn verifyInverse(a: u256, candidate: u256, comptime modulus: u256) bool {
;;   |     if (a == 0 or a >= modulus or candidate == 0 or candidate >= modulus) return false;
;;   |     return montMul4(a, candidate, modulus) == comptime comptimeRInv(modulus);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_NIA)

(declare-const m Int)
(declare-const R Int)
(declare-const t Int)
(declare-const r_inv Int)
(declare-const rem_ac Int)
(declare-const k1 Int)
(declare-const k2 Int)
(define-fun q_diff () Int (- (* r_inv (- k1 k2)) (* k2 (- t r_inv))))

;; ---- Hypotheses
; m > 1
(assert (> m 1))
; t, r_inv, rem_ac in [0, m)
(assert (and (<= 0 t) (< t m) (<= 0 r_inv) (< r_inv m) (<= 0 rem_ac) (< rem_ac m)))
; t * R == rem_ac (mod m)
(assert (= (* t R) (+ rem_ac (* k1 m))))
; r_inv * R == 1 (mod m)
(assert (= (* r_inv R) (+ 1 (* k2 m))))

(check-sat)
(exit)
