;; ==========================================================================
;; Theorem : secp256k1_modinv_cios_verify_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ANY odd modulus `m in (2^253, 2^256)` in `lib/voltaire/src/crypto/secp256k1_modinv.zig`:
;;   1) Single CIOS step invariant: if `0 <= T < 2*m`, `0 <= a < m`, `0 <= bi < 2^64`, and `0 <= k < 2^64`
;;      with `T + a*bi + k*m = T_next * 2^64`, then `0 <= T_next < 2*m`;
;;   2) Final conditional subtraction: for any `0 <= T < 2*m`,
;;      `fin_red = if T >= 2^256 then (T - 2^256) + (2^256 - m) else if T >= m then T - m else T`
;;      satisfies `0 <= fin_red < m` and `T == fin_red + (if T >= m then m else 0)` (exact `T mod m`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/secp256k1_modinv.zig:293 (montMul4)
;;   | pub inline fn montMul4(a: u256, b: u256, comptime modulus: u256) u256 {
;;   |     const m_limbs = comptime [4]u64{
;;   |         @truncate(modulus),
;;   |         @truncate(modulus >> 64),
;;   |         @truncate(modulus >> 128),
;;   |         @truncate(modulus >> 192),
;;   |     };
;;   |     const neg_m_inv = comptime negatedInverse64(modulus);
;;   |     const a_limbs = [4]u64{
;;   |         @truncate(a),
;;   |         @truncate(a >> 64),
;;   |         @truncate(a >> 128),
;;   |         @truncate(a >> 192),
;;   |     };
;;   |     const b_limbs = [4]u64{
;;   |         @truncate(b),
;;   |         @truncate(b >> 64),
;;   |         @truncate(b >> 128),
;;   |         @truncate(b >> 192),
;;   |     };
;;   | 
;;   |     var t: [5]u64 = .{ 0, 0, 0, 0, 0 }; // invariant: t < 2 * modulus < 2^257 (so t[4] <= 1)
;;   |     inline for (0..4) |i| {
;;   |         const bi = b_limbs[i];
;;   |         var carry: u64 = 0;
;;   |         inline for (0..4) |j| {
;;   |             const prod = @as(u128, a_limbs[j]) * bi + t[j] + carry;
;;   |             t[j] = @truncate(prod);
;;   |             carry = @intCast(prod >> 64);
;;   |         }
;;   |         const sum4 = @as(u128, t[4]) + carry;
;;   |         t[4] = @truncate(sum4);
;;   |         const t5: u64 = @intCast(sum4 >> 64);
;;   | 
;;   |         const k = t[0] *% neg_m_inv;
;;   |         const p0 = @as(u128, k) * m_limbs[0] + t[0];
;;   |         carry = @intCast(p0 >> 64);
;;   |         inline for (1..4) |j| {
;;   |             const prod = @as(u128, k) * m_limbs[j] + t[j] + carry;
;;   |             t[j - 1] = @truncate(prod);
;;   |             carry = @intCast(prod >> 64);
;;   |         }
;;   |         const hi = @as(u128, t[4]) + carry;
;;   |         t[3] = @truncate(hi);
;;   |         t[4] = t5 + @as(u64, @intCast(hi >> 64));
;;   |     }
;;   | 
;;   |     const lo: u256 = @as(u256, t[0]) |
;;   |         (@as(u256, t[1]) << 64) |
;;   |         (@as(u256, t[2]) << 128) |
;;   |         (@as(u256, t[3]) << 192);
;;   |     if (t[4] != 0) return lo -% modulus;
;;   |     return if (lo >= modulus) lo - modulus else lo;
;;   | }
;; --- lib/voltaire/src/crypto/secp256k1_modinv.zig:351 (verifyInverse)
;;   | pub inline fn verifyInverse(a: u256, candidate: u256, comptime modulus: u256) bool {
;;   |     if (a == 0 or a >= modulus or candidate == 0 or candidate >= modulus) return false;
;;   |     return montMul4(a, candidate, modulus) == comptime comptimeRInv(modulus);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const m Int)
(declare-const a Int)
(declare-const T Int)
(declare-const bi Int)
(declare-const k Int)
(declare-const T_next Int)
(define-fun B64 () Int 18446744073709551616)
(define-fun B253 () Int 14474011154664524427946373126085988481658748083205070504932198000989141204992)
(define-fun B256 () Int 115792089237316195423570985008687907853269984665640564039457584007913129639936)
(define-fun step_sum () Int (+ (+ T (* a bi)) (* k m)))
(define-fun T_lo () Int (ite (>= T B256) (- T B256) T))
(define-fun fin_red () Int
  (ite (>= T B256) (- (+ T_lo B256) m)
  (ite (>= T_lo m) (- T_lo m) T_lo)))
(define-fun fin_q () Int (ite (>= T m) 1 0))

;; ---- Hypotheses
; m in (2^253, 2^256)
(assert (and (> m B253) (< m B256)))
; a canonical
(assert (and (<= 0 a) (< a m)))
; 0 <= T < 2*m
(assert (and (<= 0 T) (< T (* 2 m))))
; 0 <= bi, k < 2^64
(assert (and (<= 0 bi) (< bi B64) (<= 0 k) (< k B64)))
; step_sum == T_next * 2^64
(assert (= step_sum (* T_next B64)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (<= 0 T_next) (< T_next (* 2 m))
     (<= 0 fin_red) (< fin_red m) (= T (+ fin_red (* fin_q m))))))
(check-sat)
(exit)
