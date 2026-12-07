;; ==========================================================================
;; Theorem : addmod_reduced_carry_case
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL reduced a, b (a < modulus, b < modulus) whose sum a + b >= 2^256:
;;     (1) addmodReduced returns the wrapped difference, and it equals the exact
;;         a + b - modulus (computed in 258 bits),
;;     (2) that value is below modulus and below 2^256, so nothing was lost to the wrap,
;;     (3) modulus > 2^255: only a modulus with its top bit set reaches this case.
;;   The vacuity file shows the case exists (e.g. modulus = 2^256 - 1, a = b = modulus - 1).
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
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a Word)
(declare-const b Word)
(declare-const m Word)
; sum = @addWithOverflow(a, b): sum[0] wraps, sum[1] is the carry out of bit 255
(define-fun sumLow () Word (bvadd a b))
(define-fun carry () Bool (bvult (bvadd a b) a))
; difference = @subWithOverflow(sum[0], modulus): difference[1] is the borrow
(define-fun difference () Word (bvsub sumLow m))
(define-fun borrow () Bool (bvult sumLow m))
; if (sum[1] != 0 or difference[1] == 0) difference[0] else sum[0]
(define-fun addmodReduced () Word (ite (or carry (not borrow)) difference sumLow))
; verified_ops.zig addmodOperandsReduced: a < modulus and b < modulus
(define-fun operandsReduced () Bool (and (bvult a m) (bvult b m)))
; The exact sum a + b and the operands in 258 bits, where nothing wraps.
(define-fun exactSum () (_ BitVec 258) (bvadd ((_ zero_extend 2) a) ((_ zero_extend 2) b)))
(define-fun wide ((x Word)) (_ BitVec 258) ((_ zero_extend 2) x))

;; ---- Hypotheses
; both addends are reduced
(assert operandsReduced)
; the sum needs bit 256: a + b >= 2^256
(assert (bvuge exactSum #b010000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  carry
  (= addmodReduced difference)
  (= (wide addmodReduced) (bvsub exactSum (wide m)))
  (bvult addmodReduced m)
  (bvugt m #x8000000000000000000000000000000000000000000000000000000000000000))))
(check-sat)
(exit)
