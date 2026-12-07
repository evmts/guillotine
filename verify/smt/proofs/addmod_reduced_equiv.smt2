;; ==========================================================================
;; Theorem : addmod_reduced_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 a, b, modulus with a < modulus and b < modulus (the operands
;;   addmodOperandsReduced admits): r = addmodReduced(a, b, modulus) satisfies, over the
;;   exact 258-bit sum a + b (which never wraps),
;;     (1) r < modulus, and
;;     (2) a + b = r  or  a + b = r + modulus,
;;   i.e. a + b = q * modulus + r with q in {0, 1} and 0 <= r < modulus. That is the
;;   definition of r = (a + b) mod modulus, so r is exactly the ADDMOD result
;;   (addmodRef). The Zig @addWithOverflow carry is the true bit 256 of the sum (3).
;; Notes   :
;;   Division-free statement of the remainder: the quotient of a sum below
;;   2 * modulus is 0 or 1, so the Euclidean identity is linear. `addmod_reduced_euclid`
;;   proves the same function equal to the Euclidean remainder over the integers.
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
; both addends are reduced: addmodOperandsReduced(a, b, modulus)
(assert operandsReduced)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (bvult addmodReduced m)
  (or (= exactSum (wide addmodReduced))
      (= exactSum (bvadd (wide addmodReduced) (wide m))))
  (= carry (= ((_ extract 256 256) exactSum) #b1)))))
(check-sat)
(exit)
