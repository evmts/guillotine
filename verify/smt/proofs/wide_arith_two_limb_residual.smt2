;; ==========================================================================
;; Theorem : wide_arith_two_limb_residual
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For a two-limb normalized divisor and a valid algorithm D window,
;;   the residual computed from the corrected digit and the stored low word of rhat
;;   is exactly the Euclidean remainder. A wrapped rhat changes the subtraction by
;;   a multiple of B squared, so no multiply-subtract loop or add-back is needed.
;; Notes   :
;;   Assumes the standard algorithm D window and the estimate invariant.
;;   The last hypothesis holds because the initial quotient is exact for the prefix
;;   or saturated. Each decrement occurs only when the preceding estimate failed
;;   the comparison. The proof covers one step, not the whole division loop.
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
;; --- src/core/wide_arith.zig:263 (divMany)
;;   |         inline fn divMany(
;;   |             comptime N: usize,
;;   |             comptime M: usize,
;;   |             comptime need_q: bool,
;;   |             comptime need_r: bool,
;;   |             u: [N]Limb,
;;   |             v: [M]Limb,
;;   |             q: *[N]Limb,
;;   |             n: usize,
;;   |         ) [M]Limb {
;;   |             var r: [M]Limb = @splat(0);
;;   |             const m = significant(N, u);
;;   |             if (m < n) {
;;   |                 if (comptime need_r) {
;;   |                     for (0..M) |i| r[i] = u[i];
;;   |                 }
;;   |                 return r;
;;   |             }
;;   | 
;;   |             const s = @clz(v[n - 1]);
;;   |             var vn: [M]Limb = v;
;;   |             var un: [N + 1]Limb = @splat(0);
;;   |             if (s == 0) {
;;   |                 for (0..N) |i| un[i] = u[i];
;;   |             } else {
;;   |                 const left: Shift = @intCast(s);
;;   |                 const right: Shift = @intCast(bits - @as(usize, s));
;;   |                 vn[0] = v[0] << left;
;;   |                 inline for (1..M) |i| vn[i] = (v[i] << left) | (v[i - 1] >> right);
;;   |                 un[0] = u[0] << left;
;;   |                 inline for (1..N) |i| un[i] = (u[i] << left) | (u[i - 1] >> right);
;;   |                 un[N] = u[N - 1] >> right;
;;   |             }
;;   | 
;;   |             const v_top = vn[n - 1];
;;   |             const v_next = vn[n - 2];
;;   |             var j: usize = m - n;
;;   |             while (true) {
;;   |                 const fast_rem = builtin.cpu.arch == .aarch64 and builtin.zig_backend == .stage2_llvm and
;;   |                     Limb == u64 and N == 4 and M == 4 and !need_q and need_r;
;;   |                 const est = estimateDigit(un[j + n], un[j + n - 1], un[j + n - 2], v_top, v_next, fast_rem);
;;   |                 if (fast_rem and n == 2) {
;;   |                     // D3 compared both divisor limbs. The corrected digit is exact,
;;   |                     // so D6 cannot occur. A wrapped rhat loses only a multiple of B^2.
;;   |                     const pair = (@as(Double, est.r) << bits) | un[j];
;;   |                     const residual = pair -% (@as(Double, est.q) * v_next);
;;   |                     un[j] = @truncate(residual);
;;   |                     un[j + 1] = @truncate(residual >> bits);
;;   |                     un[j + 2] = 0;
;;   |                 } else {
;;   |                     const qhat = subtractDigit(N, M, &un, &vn, j, n, est.q);
;;   |                     if (comptime need_q) q[j] = qhat;
;;   |                 }
;;   |                 if (j == 0) break;
;;   |                 j -= 1;
;;   |             }
;;   | 
;;   |             if (comptime need_r) {
;;   |                 if (s == 0) {
;;   |                     for (0..M) |i| r[i] = un[i];
;;   |                 } else {
;;   |                     const right: Shift = @intCast(s);
;;   |                     const left: Shift = @intCast(bits - @as(usize, s));
;;   |                     for (0..M) |i| r[i] = (un[i] >> right) | (un[i + 1] << left);
;;   |                 }
;;   |             }
;;   |             return r;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(define-fun B () Int 18446744073709551616)
(declare-const top Int)
(declare-const next Int)
(declare-const prefix Int)
(declare-const low Int)
(declare-const q Int)
(declare-const r Int)
(declare-const stored Int)
(define-fun divisor () Int (+ (* B top) next))
(define-fun dividend () Int (+ (* B prefix) low))
(define-fun residual () Int (- (+ (* r B) low) (* q next)))
(define-fun wrapped () Int (mod (- (+ (* stored B) low) (* q next)) (* B B)))

;; ---- Hypotheses
; normalized divisor limbs
(assert (and (<= 9223372036854775808 top) (< top B) (<= 0 next) (< next B)))
; valid window
(assert (and (<= 0 low) (< low B) (<= 0 prefix) (< dividend (* B divisor))))
; estimate invariant
(assert (and (<= 0 q) (< q B) (<= 0 r) (< r (* 2 B)) (= prefix (+ (* q top) r))))
; rhat stored modulo B
(assert (= stored (ite (< r B) r (- r B))))
; correction finished or rhat overflowed
(assert (<= (* q next) (+ (* B r) low)))
; initial, saturated, or last decrement
(assert (or (< r top) (= q (- B 1)) (> (* (+ q 1) next) (+ (* B (- r top)) low))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= wrapped residual) (<= 0 wrapped) (< wrapped divisor)
 (= dividend (+ (* q divisor) wrapped)))))
(check-sat)
(exit)
