;; ==========================================================================
;; Theorem : barrett_mulmod_u320_three_sub_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit moduli `m > 0`, 512-bit products `wide`, and approximate quotients `q_hat`
;;   such that `0 <= wide - q_hat * m < 4 * m` (proved by `barrett_mulmod_normalized_bound`):
;;   the `u320` modular subtraction `r0 = @truncate(u320, wide) -% u320(q_hat) *% u320(m)` in
;;   `src/core/barrett_mulmod.zig:reduceProductBarrett` equals exact `wide - q_hat * m` without
;;   wrapping, and 3 conditional subtractions of `m` produce exact `r < m` with `r == wide mod m`
;;   and `@truncate(u256, r) == r`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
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
(set-logic QF_LIA)

(declare-const m Int)
(declare-const rem_exact Int)
(declare-const qm_lo Int)
(define-fun B256 () Int 115792089237316195423570985008687907853269984665640564039457584007913129639936)
(define-fun B320 () Int 2135987035920910082395021706169552114602704522356652769947041607822219725780640550022962086936576)
; Since wide = q_hat*m + rem_exact, wide mod 2^320 == (qm_lo + rem_exact) mod 2^320.
(define-fun wide_lo () Int (mod (+ qm_lo rem_exact) B320))
; Zig u320 wrapping subtraction: wide_lo -% qm_lo == (wide_lo - qm_lo) mod 2^320.
(define-fun r0 () Int (mod (- wide_lo qm_lo) B320))
(define-fun s1 () Bool (>= r0 m))
(define-fun r1 () Int (ite s1 (- r0 m) r0))
(define-fun s2 () Bool (>= r1 m))
(define-fun r2 () Int (ite s2 (- r1 m) r1))
(define-fun s3 () Bool (>= r2 m))
(define-fun r3 () Int (ite s3 (- r2 m) r2))
(define-fun sub_total () Int (+ (ite s1 m 0) (ite s2 m 0) (ite s3 m 0)))
(define-fun r3_u256 () Int (mod r3 B256))

;; ---- Hypotheses
; 1 <= m < 2^256
(assert (and (<= 1 m) (< m B256)))
; qm_lo is an arbitrary u320 limb
(assert (and (<= 0 qm_lo) (< qm_lo B320)))
; exact residual satisfies 0 <= rem_exact < 4 * m
(assert (and (<= 0 rem_exact) (< rem_exact (* 4 m))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= r0 rem_exact)
     (<= 0 r3)
     (< r3 m)
     (= r3_u256 r3)
     (= (+ r3 sub_total) rem_exact))))
(check-sat)
(exit)
