;; ==========================================================================
;; Theorem : wide_arith_normalized_zero_high
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For every normalized 64-bit divisor top limb, with high limb zero,
;;   the compare and subtract in estimateDigit returns the exact initial quotient
;;   and remainder of the leading pair. A leading one in d ensures the pair is
;;   strictly smaller than twice d.
;; Notes   :
;;   For nonzero high limbs the existing software division gets shift zero
;;   because normalization in divMany sets the top bit. That algorithm is assumed exact.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/wide_arith.zig:176 (estimateDigit)
;;   |         inline fn estimateDigit(
;;   |             high: Limb,
;;   |             mid: Limb,
;;   |             low: Limb,
;;   |             v_top: Limb,
;;   |             v_next: Limb,
;;   |             comptime fast_rem: bool,
;;   |         ) Estimate {
;;   |             var qhat: Limb = undefined;
;;   |             var rhat: Limb = undefined;
;;   |             var rhat_fits = true;
;;   |             if (high >= v_top) {
;;   |                 qhat = limb_max;
;;   |                 const sum = @addWithOverflow(mid, v_top);
;;   |                 rhat = sum[0];
;;   |                 rhat_fits = sum[1] == 0;
;;   |             } else if (comptime fast_rem) {
;;   |                 // With a zero high limb the normalized divisor fits at most once.
;;   |                 if (high == 0) {
;;   |                     qhat = @intFromBool(mid >= v_top);
;;   |                     rhat = mid - qhat * v_top;
;;   |                 } else {
;;   |                     qhat = divWideShifted(high, mid, v_top, &rhat, 0, true);
;;   |                 }
;;   |             } else {
;;   |                 qhat = divWide(Limb, high, mid, v_top, &rhat);
;;   |             }
;;   |             while (rhat_fits) {
;;   |                 const lhs = @as(Double, qhat) * v_next;
;;   |                 const rhs = (@as(Double, rhat) << bits) | low;
;;   |                 if (lhs <= rhs) break;
;;   |                 qhat -= 1;
;;   |                 const sum = @addWithOverflow(rhat, v_top);
;;   |                 rhat = sum[0];
;;   |                 rhat_fits = sum[1] == 0;
;;   |             }
;;   | 
;;   |             return .{ .q = qhat, .r = rhat };
;;   |         }
;; --- src/core/wide_arith.zig:52 (divWideShifted)
;;   | inline fn divWideShifted(hi: u64, lo: u64, d: u64, remainder: *u64, s: u6, comptime skip_leading: bool) u64 {
;;   |     const b: u64 = 1 << 32;
;;   |     const mask: u64 = b - 1;
;;   | 
;;   |     // Normalize so the divisor's top bit is set. `hi < d` implies `d != 0`.
;;   |     const v = d << s;
;;   |     const vn1 = v >> 32;
;;   |     const vn0 = v & mask;
;;   |     const un32 = if (s == 0) hi else (hi << s) | (lo >> @intCast(@as(u7, 64) - s));
;;   |     const un10 = lo << s;
;;   |     const un1 = un10 >> 32;
;;   |     const un0 = un10 & mask;
;;   | 
;;   |     // First quotient digit. The estimate is at most 2 too large.
;;   |     var q1: u64 = 0;
;;   |     var un21 = (un32 << 32) | un1;
;;   |     // Below vn1 the first digit is zero and needs no correction.
;;   |     // Only normalized AArch64 remainder estimates opt into this branch.
;;   |     if (!skip_leading or un32 >= vn1) {
;;   |         q1 = un32 / vn1;
;;   |         var rhat = un32 - q1 * vn1;
;;   |         while (q1 >= b or q1 * vn0 > (rhat << 32) + un1) {
;;   |             q1 -= 1;
;;   |             rhat += vn1;
;;   |             if (rhat >= b) break;
;;   |         }
;;   |         un21 -%= q1 *% v;
;;   |     }
;;   | 
;;   |     // Second quotient digit.
;;   |     var q0 = un21 / vn1;
;;   |     var rhat = un21 - q0 * vn1;
;;   |     while (q0 >= b or q0 * vn0 > (rhat << 32) + un0) {
;;   |         q0 -= 1;
;;   |         rhat += vn1;
;;   |         if (rhat >= b) break;
;;   |     }
;;   | 
;;   |     remainder.* = ((un21 << 32) +% un0 -% q0 *% v) >> s;
;;   |     return (q1 << 32) +% q0;
;;   | }
;; --- src/core/wide_arith.zig:47 (divWideSoft)
;;   | pub inline fn divWideSoft(hi: u64, lo: u64, d: u64, remainder: *u64) u64 {
;;   |     return divWideShifted(hi, lo, d, remainder, @intCast(@clz(d)), false);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const d (_ BitVec 64))
(declare-const mid (_ BitVec 64))
(define-fun q () (_ BitVec 64) (ite (bvuge mid d) (_ bv1 64) (_ bv0 64)))
(define-fun r () (_ BitVec 64) (bvsub mid (bvmul q d)))

;; ---- Hypotheses
; top limb normalized
(assert (= ((_ extract 63 63) d) #b1))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult r d)
 (= ((_ zero_extend 64) mid)
    (bvadd (bvmul ((_ zero_extend 64) q) ((_ zero_extend 64) d)) ((_ zero_extend 64) r))))))
(check-sat)
(exit)
