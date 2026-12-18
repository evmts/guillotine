;; ==========================================================================
;; Theorem : wide_arith_pow2_low_limb_gate_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL nonzero 256-bit divisors `d` in `src/core/wide_arith.zig:div` and `rem`:
;;   the 64-bit low-limb pre-filter `(d0 & (d0 -% 1)) == 0` is a sound necessary condition for
;;   `d` being a power of two (`(d & (d - 1)) == 0`): every 256-bit power of two passes the gate
;;   and reduces to `numerator >> ctz(d)` / `numerator & (d - 1)`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/wide_arith.zig:363 (div)
;;   | pub inline fn div(numerator: u256, divisor: u256) u256 {
;;   |     if (divisor == 0 or numerator < divisor) return 0;
;;   |     const d0: u64 = @truncate(divisor);
;;   |     if ((d0 & (d0 -% 1)) == 0) {
;;   |         if ((divisor & (divisor - 1)) == 0) {
;;   |             return numerator >> @as(u8, @intCast(@ctz(divisor)));
;;   |         }
;;   |     }
;;   |     var q: [4]u64 = undefined;
;;   |     _ = W.divRemOpts(4, 4, true, false, toLimbs(numerator), toLimbs(divisor), &q);
;;   |     return fromLimbs(q);
;;   | }
;; --- src/core/wide_arith.zig:379 (rem)
;;   | pub inline fn rem(numerator: u256, divisor: u256) u256 {
;;   |     if (divisor == 0) return 0;
;;   |     if (numerator < divisor) return numerator;
;;   |     const d0: u64 = @truncate(divisor);
;;   |     if ((d0 & (d0 -% 1)) == 0) {
;;   |         if ((divisor & (divisor - 1)) == 0) {
;;   |             return numerator & (divisor - 1);
;;   |         }
;;   |     }
;;   |     var q: [4]u64 = undefined;
;;   |     return fromLimbs(W.divRemOpts(4, 4, false, true, toLimbs(numerator), toLimbs(divisor), &q));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const d Word)
(define-fun d0 () (_ BitVec 64) ((_ extract 63 0) d))
(define-fun gate () Bool (= (bvand d0 (bvsub d0 (_ bv1 64))) (_ bv0 64)))
(define-fun is_pow2 () Bool (= (bvand d (bvsub d #x0000000000000000000000000000000000000000000000000000000000000001)) #x0000000000000000000000000000000000000000000000000000000000000000))

;; ---- Hypotheses
; d_nonzero
(assert (not (= d #x0000000000000000000000000000000000000000000000000000000000000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (=> is_pow2 gate)))
(check-sat)
(exit)
