;; ==========================================================================
;; Theorem : barrett_mulmod_5limb_branchless_sub_equiv  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 5-limb unsigned remainders `r = (r0..r4)` and 4-limb moduli `m = (m0..m3)`
;;   in `src/core/barrett_mulmod.zig:sub5Cond`:
;;   1) the 5-limb borrow chain (`d0..d4`, `keep_sub = (d4_borrow == 0)`) selects `d = r - m`
;;      iff `r >= m` in exact 320-bit arithmetic;
;;   2) 3 consecutive `sub5Cond` steps on any `0 <= r < 4 * m` produce exact `r mod m < m` with `r4 == 0`.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/core/barrett_mulmod.zig:241 (sub5Cond)
;;   | inline fn sub5Cond(r: *[5]u64, m: [4]u64) void {
;;   |     const d0 = @subWithOverflow(r[0], m[0]);
;;   |     const d1a = @subWithOverflow(r[1], m[1]);
;;   |     const d1 = @subWithOverflow(d1a[0], @as(u64, d0[1]));
;;   |     const b1: u1 = d1a[1] | d1[1];
;;   |     const d2a = @subWithOverflow(r[2], m[2]);
;;   |     const d2 = @subWithOverflow(d2a[0], @as(u64, b1));
;;   |     const b2: u1 = d2a[1] | d2[1];
;;   |     const d3a = @subWithOverflow(r[3], m[3]);
;;   |     const d3 = @subWithOverflow(d3a[0], @as(u64, b2));
;;   |     const b3: u1 = d3a[1] | d3[1];
;;   |     const d4 = @subWithOverflow(r[4], @as(u64, b3));
;;   |     const keep_sub = d4[1] == 0;
;;   |     r[0] = if (keep_sub) d0[0] else r[0];
;;   |     r[1] = if (keep_sub) d1[0] else r[1];
;;   |     r[2] = if (keep_sub) d2[0] else r[2];
;;   |     r[3] = if (keep_sub) d3[0] else r[3];
;;   |     r[4] = if (keep_sub) d4[0] else r[4];
;;   | }
;; --- src/core/barrett_mulmod.zig:264 (reduceProductBarrett)
;;   | inline fn reduceProductBarrett(wide: u512, m: u256, mu_lo: u256, s: u6) u256 {
;;   |     // X_n = wide << s < M * M_n < 2^512; q_hi = floor(X_n / 2^256).
;;   |     const q_hi: u256 = @truncate((wide << s) >> 256);
;;   |     const prod_hi: u256 = @truncate((@as(u512, q_hi) * mu_lo) >> 256);
;;   |     const q_hat: u256 = q_hi +% prod_hi;
;;   | 
;;   |     // 0 <= wide - q_hat * m < 4 * m < 2^258 < 2^320, so low 5 limbs are exact.
;;   |     const m_limbs = wide_arith.toLimbs(m);
;;   |     const qm = mul256Low5(wide_arith.toLimbs(q_hat), m_limbs);
;;   |     var r: [5]u64 = undefined;
;;   |     var borrow: u1 = 0;
;;   |     inline for (0..5) |i| {
;;   |         const w_i: u64 = @truncate(wide >> (64 * i));
;;   |         const d1 = @subWithOverflow(w_i, qm[i]);
;;   |         const d2 = @subWithOverflow(d1[0], @as(u64, borrow));
;;   |         r[i] = d2[0];
;;   |         borrow = d1[1] | d2[1];
;;   |     }
;;   |     sub5Cond(&r, m_limbs);
;;   |     sub5Cond(&r, m_limbs);
;;   |     sub5Cond(&r, m_limbs);
;;   |     return wide_arith.fromLimbs(.{ r[0], r[1], r[2], r[3] });
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const r0 (_ BitVec 64))
(declare-const r1 (_ BitVec 64))
(declare-const r2 (_ BitVec 64))
(declare-const r3 (_ BitVec 64))
(declare-const r4 (_ BitVec 64))
(declare-const m0 (_ BitVec 64))
(declare-const m1 (_ BitVec 64))
(declare-const m2 (_ BitVec 64))
(declare-const m3 (_ BitVec 64))
(define-fun r320 () (_ BitVec 320) (concat r4 r3 r2 r1 r0))
(define-fun m320 () (_ BitVec 320) (concat #x0000000000000000 m3 m2 m1 m0))
(define-fun b0 () Bool (bvult r0 m0))
(define-fun d0 () (_ BitVec 64) (bvsub r0 m0))
(define-fun d1a () (_ BitVec 64) (bvsub r1 m1))
(define-fun b1a () Bool (bvult r1 m1))
(define-fun b1b () Bool (and b0 (= d1a #x0000000000000000)))
(define-fun d1 () (_ BitVec 64) (bvsub d1a (ite b0 #x0000000000000001 #x0000000000000000)))
(define-fun b1 () Bool (or b1a b1b))
(define-fun d2a () (_ BitVec 64) (bvsub r2 m2))
(define-fun b2a () Bool (bvult r2 m2))
(define-fun b2b () Bool (and b1 (= d2a #x0000000000000000)))
(define-fun d2 () (_ BitVec 64) (bvsub d2a (ite b1 #x0000000000000001 #x0000000000000000)))
(define-fun b2 () Bool (or b2a b2b))
(define-fun d3a () (_ BitVec 64) (bvsub r3 m3))
(define-fun b3a () Bool (bvult r3 m3))
(define-fun b3b () Bool (and b2 (= d3a #x0000000000000000)))
(define-fun d3 () (_ BitVec 64) (bvsub d3a (ite b2 #x0000000000000001 #x0000000000000000)))
(define-fun b3 () Bool (or b3a b3b))
(define-fun b4 () Bool (and b3 (= r4 #x0000000000000000)))
(define-fun d4 () (_ BitVec 64) (bvsub r4 (ite b3 #x0000000000000001 #x0000000000000000)))
(define-fun keep_sub () Bool (not b4))
(define-fun sub5_res () (_ BitVec 320)
  (ite keep_sub (concat d4 d3 d2 d1 d0) r320))
(define-fun ref_step ((x (_ BitVec 320))) (_ BitVec 320)
  (ite (bvuge x m320) (bvsub x m320) x))
(define-fun after3 () (_ BitVec 320) (ref_step (ref_step (ref_step sub5_res))))
(define-fun r322 () (_ BitVec 322) ((_ zero_extend 2) r320))
(define-fun m322 () (_ BitVec 322) ((_ zero_extend 2) m320))

;; ---- Hypotheses
; 4-limb modulus m >= 2^192
(assert (not (= m3 #x0000000000000000)))
; Barrett remainder bound r < 4*m
(assert (bvult r322 (bvshl m322 (_ bv2 322))))

(check-sat)
(exit)
