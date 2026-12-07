;; ==========================================================================
;; Theorem : addmod_reduced_euclid
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 a, b, modulus with a < modulus and b < modulus:
;;     addmodReduced(a, b, modulus) == (a + b) mod modulus,
;;   where a + b is the exact integer sum (up to 2^257 - 2) and mod is the Euclidean
;;   remainder: the unique r with a + b = q * modulus + r, 0 <= r < modulus, q >= 0.
;;   The result is a u256 (0 <= result < 2^256). This is addmodRef on those operands.
;; Notes   :
;;   Solved by Z3 over the integers. `addmod_reduced_equiv` proves the bit-vector
;;   form of the same function, with the carry and borrow flags of the 256-bit operations.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:659 (addmodReduced)
;;   | pub inline fn addmodReduced(a: u256, b: u256, modulus: u256) u256 {
;;   |     const sum = @addWithOverflow(a, b);
;;   |     const difference = @subWithOverflow(sum[0], modulus);
;;   |     return if (sum[1] != 0 or difference[1] == 0) difference[0] else sum[0];
;;   | }
;; --- src/core/verified_ops.zig:646 (addmodOperandsReduced)
;;   | pub inline fn addmodOperandsReduced(a: u256, b: u256, modulus: u256) bool {
;;   |     return a < modulus and b < modulus;
;;   | }
;; --- src/core/verified_ops.zig:638 (addmodRef)
;;   | pub inline fn addmodRef(a: u256, b: u256, modulus: u256) u256 {
;;   |     if (modulus == 0) return 0;
;;   |     const sum = @as(u512, a) + @as(u512, b);
;;   |     return @intCast(sum % modulus);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const a Int)
(declare-const b Int)
(declare-const m Int)
; sum = @addWithOverflow(a, b)
(define-fun carry () Bool (>= (+ a b) 115792089237316195423570985008687907853269984665640564039457584007913129639936))
(define-fun sumLow () Int (ite carry (- (+ a b) 115792089237316195423570985008687907853269984665640564039457584007913129639936) (+ a b)))
; difference = @subWithOverflow(sum[0], modulus)
(define-fun borrow () Bool (< sumLow m))
(define-fun difference () Int (ite borrow (+ (- sumLow m) 115792089237316195423570985008687907853269984665640564039457584007913129639936) (- sumLow m)))
; verified_ops.zig addmodReduced
(define-fun addmodReduced () Int (ite (or carry (not borrow)) difference sumLow))
; verified_ops.zig addmodOperandsReduced
(define-fun operandsReduced () Bool (and (< a m) (< b m)))
; addmodRef: (a + b) % modulus over the unreduced sum
(declare-const q_ref Int)
(declare-const r_ref Int)

;; ---- Hypotheses
; a, b, modulus are u256
(assert (and (<= 0 a) (< a 115792089237316195423570985008687907853269984665640564039457584007913129639936) (<= 0 b) (< b 115792089237316195423570985008687907853269984665640564039457584007913129639936) (<= 0 m) (< m 115792089237316195423570985008687907853269984665640564039457584007913129639936)))
; both addends are reduced: addmodOperandsReduced(a, b, modulus)
(assert operandsReduced)
; r_ref = (a + b) % m
(assert (and (= (+ a b) (+ (* q_ref m) r_ref)) (<= 0 r_ref) (< r_ref m) (<= 0 q_ref)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= addmodReduced r_ref)
     (<= 0 addmodReduced)
     (< addmodReduced 115792089237316195423570985008687907853269984665640564039457584007913129639936)
     (< 0 m))))
(check-sat)
(exit)
