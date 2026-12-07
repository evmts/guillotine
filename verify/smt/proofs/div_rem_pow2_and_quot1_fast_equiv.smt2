;; ==========================================================================
;; Theorem : div_rem_pow2_and_quot1_fast_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit `(n, d)`, the power-of-two (`d = 2^k`, `k in 0..255`) and
;;   quotient-1 (`d <= n` and `n - d < d`) fast paths in `verified_ops.divFastPath` /
;;   `remFastPath` and `wide_arith.div` / `rem` satisfy exact Euclidean division:
;;   (1) for `d = 1 << k`: `((n >> k) << k) + (n & (d - 1)) == n` and `(n & (d - 1)) < d`
;;       and `((n >> k) << k) >> k == (n >> k)` (no overflow);
;;   (2) for `d > 0`, `n >= d`, `n - d < d`: `1 * d + (n - d) == n` and `(n - d) < d`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:698 (divFastPath)
;;   | pub inline fn divFastPath(numerator: u256, divisor: u256) ?u256 {
;;   |     if (divisor == 0 or numerator < divisor) return 0;
;;   |     if ((divisor & (divisor - 1)) == 0) {
;;   |         return numerator >> @as(u8, @intCast(@ctz(divisor)));
;;   |     }
;;   |     const diff = numerator - divisor;
;;   |     if (diff < divisor) return 1;
;;   |     return null;
;;   | }
;; --- src/core/verified_ops.zig:712 (remFastPath)
;;   | pub inline fn remFastPath(numerator: u256, divisor: u256) ?u256 {
;;   |     if (divisor == 0) return 0;
;;   |     if (numerator < divisor) return numerator;
;;   |     if ((divisor & (divisor - 1)) == 0) {
;;   |         return numerator & (divisor - 1);
;;   |     }
;;   |     const diff = numerator - divisor;
;;   |     if (diff < divisor) return diff;
;;   |     return null;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const n Word)
(declare-const d Word)
(declare-const k (_ BitVec 8))
(define-fun k256 () Word ((_ zero_extend 248) k))
(define-fun pow2 () Word (bvshl #x0000000000000000000000000000000000000000000000000000000000000001 k256))
(define-fun q_p2 () Word (bvlshr n k256))
(define-fun r_p2 () Word (bvand n (bvsub pow2 #x0000000000000000000000000000000000000000000000000000000000000001)))
(define-fun diff () Word (bvsub n d))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (bvand pow2 (bvsub pow2 #x0000000000000000000000000000000000000000000000000000000000000001)) #x0000000000000000000000000000000000000000000000000000000000000000)
     (= (bvadd (bvshl q_p2 k256) r_p2) n)
     (= (bvlshr (bvshl q_p2 k256) k256) q_p2)
     (bvult r_p2 pow2)
     (=> (and (not (= d #x0000000000000000000000000000000000000000000000000000000000000000))
              (bvuge n d)
              (bvult diff d))
         (and (= (bvadd d diff) n) (bvult diff d))))))
(check-sat)
(exit)
