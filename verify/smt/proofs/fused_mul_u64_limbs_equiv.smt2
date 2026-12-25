;; ==========================================================================
;; Theorem : fused_mul_u64_limbs_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit words x (limbs x0..x3 in [0, 2^64)) and 64-bit multipliers k:
;;   fused_limb_ops.mulU64Limbs produces `(x * k) mod 2^256` bit-for-bit, and every u128
;;   intermediate p0, p1, p2 stays strictly below 2^128 without wrapping.
;; Notes   :
;;   Formulated in QF_NIA (exact integer ring) because bit-blasting 256x64 bvmul is exponential in QF_BV.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/fused_limb_ops.zig:101 (mulU64Limbs)
;;   | pub fn mulU64Limbs(x: Limbs, k: u64) Limbs {
;;   |     const p0: u128 = @as(u128, x[0]) * k;
;;   |     const p1: u128 = @as(u128, x[1]) * k + (p0 >> 64);
;;   |     const p2: u128 = @as(u128, x[2]) * k + (p1 >> 64);
;;   |     const r3: u64 = x[3] *% k +% @as(u64, @truncate(p2 >> 64));
;;   |     return .{ @truncate(p0), @truncate(p1), @truncate(p2), r3 };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const x0 Int) (declare-const x1 Int) (declare-const x2 Int) (declare-const x3 Int)
(declare-const k Int)
(define-fun x () Int (+ x0 (* 18446744073709551616 x1) (* 340282366920938463463374607431768211456 x2) (* 6277101735386680763835789423207666416102355444464034512896 x3)))
(define-fun p0 () Int (* x0 k))
(define-fun p1 () Int (+ (* x1 k) (div p0 18446744073709551616)))
(define-fun p2 () Int (+ (* x2 k) (div p1 18446744073709551616)))
(define-fun r0 () Int (mod p0 18446744073709551616))
(define-fun r1 () Int (mod p1 18446744073709551616))
(define-fun r2 () Int (mod p2 18446744073709551616))
(define-fun r3 () Int (mod (+ (* x3 k) (div p2 18446744073709551616)) 18446744073709551616))
(define-fun fused () Int (+ r0 (* 18446744073709551616 r1) (* 340282366920938463463374607431768211456 r2) (* 6277101735386680763835789423207666416102355444464034512896 r3)))

;; ---- Hypotheses
; x0 in u64
(assert (and (<= 0 x0) (< x0 18446744073709551616)))
; x1 in u64
(assert (and (<= 0 x1) (< x1 18446744073709551616)))
; x2 in u64
(assert (and (<= 0 x2) (< x2 18446744073709551616)))
; x3 in u64
(assert (and (<= 0 x3) (< x3 18446744073709551616)))
; k in u64
(assert (and (<= 0 k) (< k 18446744073709551616)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= fused (mod (* x k) 115792089237316195423570985008687907853269984665640564039457584007913129639936))
    (< p0 340282366920938463463374607431768211456)
    (< p1 340282366920938463463374607431768211456)
    (< p2 340282366920938463463374607431768211456))))
(check-sat)
(exit)
