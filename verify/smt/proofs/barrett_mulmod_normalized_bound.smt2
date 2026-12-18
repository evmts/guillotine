;; ==========================================================================
;; Theorem : barrett_mulmod_normalized_bound
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL normalized non-power-of-two moduli M_n = M * 2^s in (2^255, 2^256),
;;   precomputed mu = floor(2^512 / M_n) = 2^256 + mu_lo, and product X = a * b with 0 <= a, b < M:
;;   1) X_n = X * 2^s < 2^512 so q_hi = floor(X_n / 2^256) < 2^256;
;;   2) q_hat = q_hi + floor((q_hi * mu_lo) / 2^256) satisfies q - 3 <= q_hat <= q
;;      where q = floor(X / M);
;;   3) r = X - q_hat * M satisfies 0 <= r < 4 * M < 2^258 < 2^320, so at most 3
;;      conditional subtractions of M yield exact X mod M.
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
;; --- src/core/barrett_mulmod.zig:144 (prepareModulus)
;;   | fn prepareModulus(modulus: u256) CachedModulus {
;;   |     const v = wide_arith.toLimbs(modulus);
;;   |     const s: u6 = @intCast(@clz(v[3]));
;;   |     var vn: [4]u64 = v;
;;   |     if (s != 0) {
;;   |         const right: u6 = @intCast(64 - @as(usize, s));
;;   |         vn[0] = v[0] << s;
;;   |         inline for (1..4) |i| vn[i] = (v[i] << s) | (v[i - 1] >> right);
;;   |     }
;;   |     const d_inv = wide_arith.recip2by1(vn[3]);
;;   |     return .{
;;   |         .modulus = modulus,
;;   |         .vn = vn,
;;   |         .mu_lo = computeMuLo(vn, d_inv),
;;   |         .d_inv = d_inv,
;;   |         .shift = s,
;;   |         .valid = true,
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const M Int)
(declare-const pow2s Int)
(declare-const X Int)
(declare-const mu_lo Int)
(define-fun B256 () Int 115792089237316195423570985008687907853269984665640564039457584007913129639936)
(define-fun B512 () Int (* B256 B256))
(define-fun M_n () Int (* M pow2s))
(define-fun mu () Int (+ B256 mu_lo))
(define-fun X_n () Int (* X pow2s))
(define-fun q_hi () Int (div X_n B256))
(define-fun q_hat () Int (+ q_hi (div (* q_hi mu_lo) B256)))
(define-fun q () Int (div X M))
(define-fun r () Int (- X (* q_hat M)))

;; ---- Hypotheses
; pow2s in [1, 2^63] and M_n = M * pow2s in (2^255, 2^256)
(assert (and (>= pow2s 1) (<= pow2s 9223372036854775808) (> M 0) (> M_n 57896044618658097711785492504343953926634992332820282019728792003956564819968) (< M_n B256)))
; mu = floor(2^512 / M_n) = 2^256 + mu_lo
(assert (and (>= mu_lo 1) (< mu_lo B256) (<= (* mu M_n) B512) (> (* (+ mu 1) M_n) B512)))
; X = a * b < M^2
(assert (and (<= 0 X) (< X (* M M))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (< X_n B512)
     (< q_hi B256)
     (<= (- q 3) q_hat)
     (<= q_hat q)
     (<= 0 r)
     (< r (* 4 M))
     (< r 2135987035920910082395021706169552114602704522356652769947041607822219725780640550022962086936576))))
(check-sat)
(exit)
