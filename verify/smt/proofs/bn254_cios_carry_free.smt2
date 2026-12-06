;; ==========================================================================
;; Theorem : bn254_cios_carry_free
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For BN254 prime p = 0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47 < 2^254:
;;   1) In every 4-limb CIOS step with accumulator t < 2p, multiplier limb a_i < 2^64,
;;      multiplicand b < p, and Montgomery factor m = ((t + a_i*b) * (-p^-1)) mod 2^64 < 2^64:
;;      t_next = (t + a_i * b + m * p) / 2^64 is exact (divisible by 2^64) and satisfies
;;      t_next < 2p < 2^255 (strictly zero 5th-limb carry overflow in t4!);
;;   2) After the final conditional subtraction `if t >= p then t - p else t`, the result
;;      lies in [0, p).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/bn254/FpMont.zig:303 (mul)
;;   | pub inline fn mul(self: *const FpMont, other: *const FpMont) FpMont {
;;   |     if (!@inComptime()) {
;;   |         if (comptime use_arm64_asm) {
;;   |             const a = toLimbs(self.value);
;;   |             const b = toLimbs(other.value);
;;   |             var out: Limbs = undefined;
;;   |             fpMontMulArm64(&out, &a, &b);
;;   |             return FpMont{ .value = fromLimbs(out) };
;;   |         }
;;   |     }
;;   |     const a = toLimbs(self.value);
;;   |     const b = toLimbs(other.value);
;;   |     var t: Limbs = @splat(0);
;;   |     inline for (0..4) |i| {
;;   |         var product: u128 = @as(u128, a[0]) * b[i] + t[0];
;;   |         var high: u64 = @truncate(product >> 64);
;;   |         const factor: u64 = @as(u64, @truncate(product)) *% MINUS_P_INV_MOD_LIMB;
;;   |         var reduced: u128 = @as(u128, factor) * FP_MOD_LIMBS[0] + @as(u64, @truncate(product));
;;   |         var carry: u64 = @truncate(reduced >> 64);
;;   |         inline for (1..4) |j| {
;;   |             product = @as(u128, a[j]) * b[i] + t[j] + high;
;;   |             high = @truncate(product >> 64);
;;   |             reduced = @as(u128, factor) * FP_MOD_LIMBS[j] + @as(u64, @truncate(product)) + carry;
;;   |             carry = @truncate(reduced >> 64);
;;   |             t[j - 1] = @truncate(reduced);
;;   |         }
;;   |         t[3] = high + carry;
;;   |     }
;;   |     const c = fromLimbs(t);
;;   |     const reduced = @subWithOverflow(c, FP_MOD);
;;   |     return FpMont{
;;   |         .value = if (reduced[1] == 0) reduced[0] else c,
;;   |     };
;;   | }
;; --- lib/voltaire/src/crypto/bn254/FpMont.zig:360 (redcWide)
;;   | pub inline fn redcWide(wide: u512) u256 {
;;   |     if (!@inComptime()) {
;;   |         if (comptime use_arm64_asm) {
;;   |             var limbs8: [8]u64 = undefined;
;;   |             inline for (0..8) |i| limbs8[i] = @truncate(wide >> (64 * i));
;;   |             var out: Limbs = undefined;
;;   |             fpMontRedcWideArm64(&out, &limbs8);
;;   |             return fromLimbs(out);
;;   |         }
;;   |     }
;;   |     var t: [8]u64 = undefined;
;;   |     inline for (0..8) |i| t[i] = @truncate(wide >> (64 * i));
;;   |     var carry_top: u64 = 0;
;;   |     inline for (0..4) |i| {
;;   |         const factor = t[i] *% MINUS_P_INV_MOD_LIMB;
;;   |         const p0: u128 = @as(u128, factor) * FP_MOD_LIMBS[0] + t[i];
;;   |         var carry: u64 = @truncate(p0 >> 64);
;;   |         inline for (1..4) |j| {
;;   |             const prod: u128 = @as(u128, factor) * FP_MOD_LIMBS[j] + t[i + j] + carry;
;;   |             t[i + j] = @truncate(prod);
;;   |             carry = @truncate(prod >> 64);
;;   |         }
;;   |         const hi: u128 = @as(u128, t[i + 4]) + carry + carry_top;
;;   |         t[i + 4] = @truncate(hi);
;;   |         carry_top = @truncate(hi >> 64);
;;   |     }
;;   |     const quotient = fromLimbs(.{ t[4], t[5], t[6], t[7] });
;;   |     const reduced = @subWithOverflow(quotient, FP_MOD);
;;   |     return if (reduced[1] == 0) reduced[0] else quotient;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const t Int)
(declare-const a_i Int)
(declare-const b Int)
(declare-const m Int)
(define-fun B64 () Int 18446744073709551616)
(define-fun B255 () Int 57896044618658097711785492504343953926634992332820282019728792003956564819968)
(define-fun BN_P () Int 21888242871839275222246405745257275088696311157297823662689037894645226208583)
(define-fun step_sum () Int (+ (+ t (* a_i b)) (* m BN_P)))
(define-fun t_next () Int (div step_sum B64))
(define-fun final_red () Int (ite (>= t_next BN_P) (- t_next BN_P) t_next))

;; ---- Hypotheses
; input accumulator t < 2p, limb a_i < 2^64, b < p, m < 2^64
(assert (and (<= 0 t) (< t (* 2 BN_P)) (<= 0 a_i) (< a_i B64) (<= 0 b) (< b BN_P) (<= 0 m) (< m B64)))
; Montgomery reduction cancels low 64 bits
(assert (= (mod step_sum B64) 0))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (< t_next (* 2 BN_P))
     (< t_next B255)
     (<= 0 final_red)
     (< final_red BN_P))))
(check-sat)
(exit)
