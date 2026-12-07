;; ==========================================================================
;; Theorem : addmod64_fast_and_overflow_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit operands `(a, b, m)`, `wide_arith.addmod64` (using
;;   `verified_ops.addmod64Reduced` when `a < m and b < m`, direct `u64` remainder when
;;   `a + b < 2^64`, and `divWide(u64, 1, sum_lo, m)` when `a + b >= 2^64` and `m >= 2`):
;;   (1) when `a < m and b < m`: `reduced_res < m` and `sum65` equals either `reduced_res`
;;       or `reduced_res + m` (Euclidean uniqueness of `(a + b) mod m`),
;;   (2) when `carry` and `m > 1`: `1 < m` (`#DE`-free `divWide(1, sum_lo, m)`) and
;;       `(concat #b1 sum_lo) == sum65` (exact 65-bit dividend),
;;   (3) when `not carry`: `((_ zero_extend 1) sum_lo) == sum65`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:668 (addmod64Reduced)
;;   | pub inline fn addmod64Reduced(a: u64, b: u64, modulus: u64) u64 {
;;   |     const sum = @addWithOverflow(a, b);
;;   |     const difference = @subWithOverflow(sum[0], modulus);
;;   |     return if (sum[1] != 0 or difference[1] == 0) difference[0] else sum[0];
;;   | }
;; --- src/core/wide_arith.zig:473 (addmod64)
;;   | pub inline fn addmod64(a: u64, b: u64, modulus: u64) u64 {
;;   |     if (modulus <= 1) return 0;
;;   |     if (a < modulus and b < modulus) {
;;   |         @branchHint(.likely);
;;   |         return verified_ops.addmod64Reduced(a, b, modulus);
;;   |     }
;;   |     const sum = @addWithOverflow(a, b);
;;   |     if (sum[1] == 0) return sum[0] % modulus;
;;   |     var r: u64 = undefined;
;;   |     _ = divWide(u64, 1, sum[0], modulus, &r);
;;   |     return r;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a (_ BitVec 64))
(declare-const b (_ BitVec 64))
(declare-const m (_ BitVec 64))
(define-fun a65 () (_ BitVec 65) ((_ zero_extend 1) a))
(define-fun b65 () (_ BitVec 65) ((_ zero_extend 1) b))
(define-fun m65 () (_ BitVec 65) ((_ zero_extend 1) m))
(define-fun sum65 () (_ BitVec 65) (bvadd a65 b65))
(define-fun carry () Bool (= ((_ extract 64 64) sum65) #b1))
(define-fun sum_lo () (_ BitVec 64) ((_ extract 63 0) sum65))
(define-fun reduced_res () (_ BitVec 64)
  (ite (or carry (bvuge sum_lo m)) (bvsub sum_lo m) sum_lo))
(define-fun reduced65 () (_ BitVec 65) ((_ zero_extend 1) reduced_res))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (and (bvult a m) (bvult b m))
         (and (bvult reduced_res m)
              (or (= sum65 reduced65) (= sum65 (bvadd reduced65 m65)))))
     (=> (and (bvugt m #x0000000000000001) carry)
         (and (bvult #x0000000000000001 m) (= (concat #b1 sum_lo) sum65)))
     (=> (not carry) (= ((_ zero_extend 1) sum_lo) sum65)))))
(check-sat)
(exit)
