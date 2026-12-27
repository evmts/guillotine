;; ==========================================================================
;; Theorem : fused_mul_add_u64_limbs_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit words acc, x (limbs in [0, 2^64)) and 64-bit multipliers k:
;;   fused_limb_ops.mulAddU64Limbs produces `(acc + x * k) mod 2^256` bit-for-bit, and every
;;   u128 intermediate p0, p1, p2 stays strictly below 2^128 without wrapping.
;; Notes   :
;;   Tight upper bound: p1, p2 <= (2^64-1)^2 + 2*(2^64-1) = 2^128 - 1 < 2^128.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/fused_limb_ops.zig:111 (mulAddU64Limbs)
;;   | pub fn mulAddU64Limbs(acc: Limbs, x: Limbs, k: u64) Limbs {
;;   |     const p0: u128 = @as(u128, x[0]) * k + acc[0];
;;   |     const p1: u128 = @as(u128, x[1]) * k + acc[1] + (p0 >> 64);
;;   |     const p2: u128 = @as(u128, x[2]) * k + acc[2] + (p1 >> 64);
;;   |     const r3: u64 = x[3] *% k +% acc[3] +% @as(u64, @truncate(p2 >> 64));
;;   |     return .{ @truncate(p0), @truncate(p1), @truncate(p2), r3 };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const a0 Int) (declare-const a1 Int) (declare-const a2 Int) (declare-const a3 Int)
(declare-const x0 Int) (declare-const x1 Int) (declare-const x2 Int) (declare-const x3 Int)
(declare-const k Int)
(define-fun acc () Int (+ a0 (* 18446744073709551616 a1) (* 340282366920938463463374607431768211456 a2) (* 6277101735386680763835789423207666416102355444464034512896 a3)))
(define-fun x () Int (+ x0 (* 18446744073709551616 x1) (* 340282366920938463463374607431768211456 x2) (* 6277101735386680763835789423207666416102355444464034512896 x3)))
(define-fun p0 () Int (+ (* x0 k) a0))
(define-fun p1 () Int (+ (* x1 k) a1 (div p0 18446744073709551616)))
(define-fun p2 () Int (+ (* x2 k) a2 (div p1 18446744073709551616)))
(define-fun r0 () Int (mod p0 18446744073709551616))
(define-fun r1 () Int (mod p1 18446744073709551616))
(define-fun r2 () Int (mod p2 18446744073709551616))
(define-fun r3 () Int (mod (+ (* x3 k) a3 (div p2 18446744073709551616)) 18446744073709551616))
(define-fun fused () Int (+ r0 (* 18446744073709551616 r1) (* 340282366920938463463374607431768211456 r2) (* 6277101735386680763835789423207666416102355444464034512896 r3)))

;; ---- Hypotheses
; a0 in u64
(assert (and (<= 0 a0) (< a0 18446744073709551616)))
; a1 in u64
(assert (and (<= 0 a1) (< a1 18446744073709551616)))
; a2 in u64
(assert (and (<= 0 a2) (< a2 18446744073709551616)))
; a3 in u64
(assert (and (<= 0 a3) (< a3 18446744073709551616)))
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
    (= fused (mod (+ acc (* x k)) 115792089237316195423570985008687907853269984665640564039457584007913129639936))
    (< p0 340282366920938463463374607431768211456)
    (< p1 340282366920938463463374607431768211456)
    (< p2 340282366920938463463374607431768211456))))
(check-sat)
(exit)
