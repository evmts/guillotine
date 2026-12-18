;; ==========================================================================
;; Theorem : barrett_mulmod_qhi_limb_shift_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 512-bit products `wide = (w0..w7)` and ALL 6-bit normalization shifts
;;   `s in [0, 63]` in `src/core/barrett_mulmod.zig:extractQHi`:
;;   computing `q_hi` directly from the top 5 limbs `w[3..8]` (branching only on `s == 0`)
;;   equals `@truncate((wide << s) >> 256)` bit-for-bit across all 2^518 inputs.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/barrett_mulmod.zig:270 (extractQHi)
;;   | inline fn extractQHi(w: [8]u64, s: u6) [4]u64 {
;;   |     if (s == 0) return .{ w[4], w[5], w[6], w[7] };
;;   |     const rs: u6 = @intCast(64 - @as(u7, s));
;;   |     return .{
;;   |         (w[4] << s) | (w[3] >> rs),
;;   |         (w[5] << s) | (w[4] >> rs),
;;   |         (w[6] << s) | (w[5] >> rs),
;;   |         (w[7] << s) | (w[6] >> rs),
;;   |     };
;;   | }
;; --- src/core/barrett_mulmod.zig:284 (reduceProductBarrett)
;;   | inline fn reduceProductBarrett(wide: u512, m: u256, mu_lo: u256, s: u6) u256 {
;;   |     var w: [8]u64 = undefined;
;;   |     inline for (0..8) |i| w[i] = @truncate(wide >> (64 * i));
;;   |     // X_n = wide << s < M * M_n < 2^512; q_hi = floor(X_n / 2^256).
;;   |     const q_hi = wide_arith.fromLimbs(extractQHi(w, s));
;;   |     const prod_hi: u256 = @truncate((@as(u512, q_hi) * mu_lo) >> 256);
;;   |     const q_hat: u256 = q_hi +% prod_hi;
;;   | 
;;   |     // 0 <= wide - q_hat * m < 4 * m < 2^258 < 2^320, so low 5 limbs are exact.
;;   |     const m_limbs = wide_arith.toLimbs(m);
;;   |     const qm = mul256Low5(wide_arith.toLimbs(q_hat), m_limbs);
;;   |     var r: [5]u64 = undefined;
;;   |     var borrow: u1 = 0;
;;   |     inline for (0..5) |i| {
;;   |         const d1 = @subWithOverflow(w[i], qm[i]);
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
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const w0 (_ BitVec 64))
(declare-const w1 (_ BitVec 64))
(declare-const w2 (_ BitVec 64))
(declare-const w3 (_ BitVec 64))
(declare-const w4 (_ BitVec 64))
(declare-const w5 (_ BitVec 64))
(declare-const w6 (_ BitVec 64))
(declare-const w7 (_ BitVec 64))
(declare-const s6 (_ BitVec 6))
(define-fun wide () (_ BitVec 512) (concat w7 w6 w5 w4 w3 w2 w1 w0))
(define-fun s512 () (_ BitVec 512) ((_ zero_extend 506) s6))
(define-fun ref_qhi () (_ BitVec 256) ((_ extract 511 256) (bvshl wide s512)))
(define-fun s64 () (_ BitVec 64) ((_ zero_extend 58) s6))
(define-fun rs64 () (_ BitVec 64) (bvsub (_ bv64 64) s64))
(define-fun is0 () Bool (= s6 (_ bv0 6)))
(define-fun q0 () (_ BitVec 64) (ite is0 w4 (bvor (bvshl w4 s64) (bvlshr w3 rs64))))
(define-fun q1 () (_ BitVec 64) (ite is0 w5 (bvor (bvshl w5 s64) (bvlshr w4 rs64))))
(define-fun q2 () (_ BitVec 64) (ite is0 w6 (bvor (bvshl w6 s64) (bvlshr w5 rs64))))
(define-fun q3 () (_ BitVec 64) (ite is0 w7 (bvor (bvshl w7 s64) (bvlshr w6 rs64))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (concat q3 q2 q1 q0) ref_qhi)))
(check-sat)
(exit)
