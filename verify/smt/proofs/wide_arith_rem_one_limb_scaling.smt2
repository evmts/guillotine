;; ==========================================================================
;; Theorem : wide_arith_rem_one_limb_scaling
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Scaling both operands by the same positive factor preserves the Euclidean
;;   quotient and scales the remainder exactly. Hence the carried remainder stays shifted
;;   by the normalization count across all four steps of remOneLimbPreinv.
;; Notes   :
;;   Factor is 2^shift. Assumes the existing reciprocal and divWidePreinv
;;   contract for normalized divisors and high limbs below that divisor. The bit-vector
;;   step theorem establishes those preconditions. Seeded tests exercise the actual helper.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/wide_arith.zig:423 (remOneLimbPreinv)
;;   | inline fn remOneLimbPreinv(u: [4]u64, d: u64) u64 {
;;   |     const shift: u6 = @intCast(@clz(d));
;;   |     const normalized = d << shift;
;;   |     const inverse = recip2by1(normalized);
;;   |     var carry: u64 = 0;
;;   |     inline for (0..4) |i| {
;;   |         const word = u[3 - i];
;;   |         const high = if (shift == 0) carry else carry | (word >> @intCast(@as(u7, 64) - shift));
;;   |         _ = divWidePreinv(high, word << shift, normalized, inverse, &carry);
;;   |     }
;;   |     return carry >> shift;
;;   | }
;; --- src/core/wide_arith.zig:394 (recip2by1)
;;   | pub inline fn recip2by1(d: u64) u64 {
;;   |     invariant.assert((d >> 63) == 1, "wide_arith.recip2by1: divisor must be normalized");
;;   |     var rem_unused: u64 = undefined;
;;   |     return divWide(u64, ~d, std.math.maxInt(u64), d, &rem_unused);
;;   | }
;; --- src/core/wide_arith.zig:402 (divWidePreinv)
;;   | pub inline fn divWidePreinv(hi: u64, lo: u64, d: u64, d_inv: u64, rem_out: *u64) u64 {
;;   |     const prod: u128 = @as(u128, hi) * d_inv + ((@as(u128, hi) << 64) | lo);
;;   |     var q1: u64 = @truncate(prod >> 64);
;;   |     const q0: u64 = @truncate(prod);
;;   |     q1 +%= 1;
;;   |     var r: u64 = lo -% q1 *% d;
;;   |     if (r > q0) {
;;   |         q1 -%= 1;
;;   |         r +%= d;
;;   |     }
;;   |     if (r >= d) {
;;   |         q1 +%= 1;
;;   |         r -%= d;
;;   |     }
;;   |     rem_out.* = r;
;;   |     return q1;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const d Int)
(declare-const n Int)
(declare-const factor Int)
(declare-const q Int)
(declare-const r Int)
(declare-const q2 Int)
(declare-const r2 Int)

;; ---- Hypotheses
; positive divisor and scale, unsigned dividend
(assert (and (> d 0) (> factor 0) (>= n 0)))
; Euclidean division of the unshifted dividend
(assert (and (= n (+ (* d q) r)) (<= 0 r) (< r d)))
; exact normalized division
(assert (and (= (* n factor) (+ (* d factor q2) r2)) (<= 0 r2) (< r2 (* d factor))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= q q2) (= (* r factor) r2))))
(check-sat)
(exit)
