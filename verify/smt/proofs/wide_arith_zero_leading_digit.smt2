;; ==========================================================================
;; Theorem : wide_arith_zero_leading_digit
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   If the high limb is below the top half of the normalized divisor,
;;   the first base-2^32 quotient digit vanishes. Its correction loop cannot run
;;   and the input to the second digit is the concatenated dividend prefix.
;; Notes   :
;;   The model compares the skipped step with the original division.
;;   The remaining digit and its correction loop receive the same input.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/wide_arith.zig:184 (estimateDigit)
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
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const high (_ BitVec 64))
(declare-const mid (_ BitVec 64))
(declare-const v (_ BitVec 64))
(define-fun vn1 () (_ BitVec 64) (bvlshr v (_ bv32 64)))
(define-fun vn0 () (_ BitVec 64) (bvand v #x00000000ffffffff))
(define-fun first () (_ BitVec 64) (bvudiv high vn1))
(define-fun un1 () (_ BitVec 64) (bvlshr mid (_ bv32 64)))
(define-fun rhat () (_ BitVec 64) (bvsub high (bvmul first vn1)))
(define-fun prefix () (_ BitVec 64) (bvshl high (_ bv32 64)))
(define-fun un21 () (_ BitVec 64) (bvsub (bvadd prefix un1) (bvmul first v)))

;; ---- Hypotheses
; normalized divisor
(assert (= ((_ extract 63 63) v) #b1))
; leading quotient digit skipped
(assert (bvult high vn1))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= first (_ bv0 64))
 (bvult first (_ bv4294967296 64))
 (bvule (bvmul first vn0) (bvadd (bvshl rhat (_ bv32 64)) un1))
 (= un21 (bvor prefix un1))
 (= un21 (concat ((_ extract 31 0) high) ((_ extract 63 32) mid))))))
(check-sat)
(exit)
