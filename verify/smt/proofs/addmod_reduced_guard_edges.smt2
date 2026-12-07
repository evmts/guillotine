;; ==========================================================================
;; Theorem : addmod_reduced_guard_edges
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 a, b, at the three edge moduli:
;;     (1) modulus = 0: addmodOperandsReduced is false for every a, b, so a zero modulus
;;         never takes the compare-subtract path (the general path returns 0),
;;     (2) modulus = 1: addmodOperandsReduced holds exactly for a = b = 0, and then
;;         addmodReduced = 0,
;;     (3) modulus = 2^256 - 1: addmodOperandsReduced holds exactly when neither addend
;;         is 2^256 - 1, and then addmodReduced is a + b when that is below the modulus
;;         and a + b + 1 (mod 2^256) otherwise, both below the modulus.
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
; verified_ops.zig addmodOperandsReduced
(define-fun operandsReduced ((m Word)) Bool (and (bvult a m) (bvult b m)))
; verified_ops.zig addmodReduced
(define-fun addmodReduced ((m Word)) Word
  (let ((sumLow (bvadd a b)))
  (let ((carry (bvult sumLow a)) (borrow (bvult sumLow m)))
    (ite (or carry (not borrow)) (bvsub sumLow m) sumLow))))
(define-fun exactSum () (_ BitVec 258) (bvadd ((_ zero_extend 2) a) ((_ zero_extend 2) b)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (not (operandsReduced #x0000000000000000000000000000000000000000000000000000000000000000))
  (= (operandsReduced #x0000000000000000000000000000000000000000000000000000000000000001) (and (= a #x0000000000000000000000000000000000000000000000000000000000000000) (= b #x0000000000000000000000000000000000000000000000000000000000000000)))
  (=> (operandsReduced #x0000000000000000000000000000000000000000000000000000000000000001) (= (addmodReduced #x0000000000000000000000000000000000000000000000000000000000000001) #x0000000000000000000000000000000000000000000000000000000000000000))
  (= (operandsReduced #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff) (and (not (= a #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff)) (not (= b #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff))))
  (=> (operandsReduced #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff)
      (and (bvult (addmodReduced #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff) #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff)
           (= (addmodReduced #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff)
              (ite (bvult exactSum #b001111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111) (bvadd a b) (bvadd (bvadd a b) #x0000000000000000000000000000000000000000000000000000000000000001))))))))
(check-sat)
(exit)
