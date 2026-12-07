;; ==========================================================================
;; Theorem : bn254_cios_redc_x86_carry_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For BN254 `FpMont.zig` x86-64 ADX+BMI2 kernels (`fpMontMulX86AdxImpl`,
;;   `fpMontRedcWideX86AdxImpl`):
;;   (1) `FP_MOD_LIMBS[0] * MINUS_P_INV_MOD_LIMB == -1 mod 2^64` (exact Montgomery factor),
;;   (2) In `redcStepX86Adx`, adding `hi3 + of_in` via `adox` and `r15 + cf_in` via `adcx`
;;       (with `r15 <= 2`, `of_in <= 1`, `cf_in <= 1`) into `t4` equals exact 66-bit sum
;;       `t4 + hi3 + of_in + r15 + cf_in` with carry-out `of_out + cf_out <= 2` (zero lost bits),
;;   (3) Final branchless `sub/sbb + cmovnc` on any `c < 2 * FP_MOD` computes `c mod FP_MOD`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/bn254/FpMont.zig:808 (mulBody)
;;   | inline fn mulBody(self: *const FpMont, other: *const FpMont) FpMont {
;;   |     if (!@inComptime()) {
;;   |         if (comptime use_arm64_asm) {
;;   |             const a = toLimbs(self.value);
;;   |             const b = toLimbs(other.value);
;;   |             var out: Limbs = undefined;
;;   |             fpMontMulArm64(&out, &a, &b);
;;   |             return FpMont{ .value = fromLimbs(out) };
;;   |         }
;;   |         if (comptime use_x86_adx_asm) {
;;   |             var out: Limbs = undefined;
;;   |             fpMontMulX86Adx(&out, @ptrCast(&self.value), @ptrCast(&other.value));
;;   |             return FpMont{ .value = @bitCast(out) };
;;   |         }
;;   |     }
;;   |     const a = toLimbs(self.value);
;;   |     const b = toLimbs(other.value);
;;   |     var t: Limbs = @splat(0);
;;   |     if (comptime builtin.mode == .small) {
;;   |         for (0..4) |i| {
;;   |             var product: u128 = @as(u128, a[0]) * b[i] + t[0];
;;   |             var high: u64 = @truncate(product >> 64);
;;   |             const factor: u64 = @as(u64, @truncate(product)) *% MINUS_P_INV_MOD_LIMB;
;;   |             var reduced: u128 = @as(u128, factor) * FP_MOD_LIMBS[0] + @as(u64, @truncate(product));
;;   |             var carry: u64 = @truncate(reduced >> 64);
;;   |             for (1..4) |j| {
;;   |                 product = @as(u128, a[j]) * b[i] + t[j] + high;
;;   |                 high = @truncate(product >> 64);
;;   |                 reduced = @as(u128, factor) * FP_MOD_LIMBS[j] + @as(u64, @truncate(product)) + carry;
;;   |                 carry = @truncate(reduced >> 64);
;;   |                 t[j - 1] = @truncate(reduced);
;;   |             }
;;   |             t[3] = high + carry;
;;   |         }
;;   |     } else {
;;   |         inline for (0..4) |i| {
;;   |             var product: u128 = @as(u128, a[0]) * b[i] + t[0];
;;   |             var high: u64 = @truncate(product >> 64);
;;   |             const factor: u64 = @as(u64, @truncate(product)) *% MINUS_P_INV_MOD_LIMB;
;;   |             var reduced: u128 = @as(u128, factor) * FP_MOD_LIMBS[0] + @as(u64, @truncate(product));
;;   |             var carry: u64 = @truncate(reduced >> 64);
;;   |             inline for (1..4) |j| {
;;   |                 product = @as(u128, a[j]) * b[i] + t[j] + high;
;;   |                 high = @truncate(product >> 64);
;;   |                 reduced = @as(u128, factor) * FP_MOD_LIMBS[j] + @as(u64, @truncate(product)) + carry;
;;   |                 carry = @truncate(reduced >> 64);
;;   |                 t[j - 1] = @truncate(reduced);
;;   |             }
;;   |             t[3] = high + carry;
;;   |         }
;;   |     }
;;   |     const c = fromLimbs(t);
;;   |     const reduced = @subWithOverflow(c, FP_MOD);
;;   |     return FpMont{
;;   |         .value = if (reduced[1] == 0) reduced[0] else c,
;;   |     };
;;   | }
;; --- lib/voltaire/src/crypto/bn254/FpMont.zig:919 (redcWideBody)
;;   | inline fn redcWideBody(wide: u512) u256 {
;;   |     if (!@inComptime()) {
;;   |         if (comptime use_arm64_asm) {
;;   |             var limbs8: [8]u64 = undefined;
;;   |             inline for (0..8) |i| limbs8[i] = @truncate(wide >> (64 * i));
;;   |             var out: Limbs = undefined;
;;   |             fpMontRedcWideArm64(&out, &limbs8);
;;   |             return fromLimbs(out);
;;   |         }
;;   |         if (comptime use_x86_adx_asm) {
;;   |             const limbs8: [8]u64 = @bitCast(wide);
;;   |             var out: Limbs = undefined;
;;   |             fpMontRedcWideX86Adx(&out, &limbs8);
;;   |             return @bitCast(out);
;;   |         }
;;   |     }
;;   |     var t: [8]u64 = undefined;
;;   |     inline for (0..8) |i| t[i] = @truncate(wide >> (64 * i));
;;   |     var carry_top: u64 = 0;
;;   |     if (comptime builtin.mode == .small) {
;;   |         for (0..4) |i| {
;;   |             const factor = t[i] *% MINUS_P_INV_MOD_LIMB;
;;   |             const p0: u128 = @as(u128, factor) * FP_MOD_LIMBS[0] + t[i];
;;   |             var carry: u64 = @truncate(p0 >> 64);
;;   |             for (1..4) |j| {
;;   |                 const prod: u128 = @as(u128, factor) * FP_MOD_LIMBS[j] + t[i + j] + carry;
;;   |                 t[i + j] = @truncate(prod);
;;   |                 carry = @truncate(prod >> 64);
;;   |             }
;;   |             const hi: u128 = @as(u128, t[i + 4]) + carry + carry_top;
;;   |             t[i + 4] = @truncate(hi);
;;   |             carry_top = @truncate(hi >> 64);
;;   |         }
;;   |     } else {
;;   |         inline for (0..4) |i| {
;;   |             const factor = t[i] *% MINUS_P_INV_MOD_LIMB;
;;   |             const p0: u128 = @as(u128, factor) * FP_MOD_LIMBS[0] + t[i];
;;   |             var carry: u64 = @truncate(p0 >> 64);
;;   |             inline for (1..4) |j| {
;;   |                 const prod: u128 = @as(u128, factor) * FP_MOD_LIMBS[j] + t[i + j] + carry;
;;   |                 t[i + j] = @truncate(prod);
;;   |                 carry = @truncate(prod >> 64);
;;   |             }
;;   |             const hi: u128 = @as(u128, t[i + 4]) + carry + carry_top;
;;   |             t[i + 4] = @truncate(hi);
;;   |             carry_top = @truncate(hi >> 64);
;;   |         }
;;   |     }
;;   |     const quotient = fromLimbs(.{ t[4], t[5], t[6], t[7] });
;;   |     const reduced = @subWithOverflow(quotient, FP_MOD);
;;   |     return if (reduced[1] == 0) reduced[0] else quotient;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const t4 (_ BitVec 64))
(declare-const hi3 (_ BitVec 64))
(declare-const r15 (_ BitVec 64))
(declare-const of_in (_ BitVec 1))
(declare-const cf_in (_ BitVec 1))
(declare-const c Word)
(define-fun P0 () (_ BitVec 64) #x3c208c16d87cfd47)
(define-fun P_INV () (_ BitVec 64) #x87d20782e4866389)
(define-fun BN_P () Word #x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47)
(define-fun BN_2P () Word (bvadd BN_P BN_P))
; adox hi3, t4  (65-bit sum: t4 + hi3 + of_in)
(define-fun s1 () (_ BitVec 65)
  (bvadd (bvadd ((_ zero_extend 1) t4) ((_ zero_extend 1) hi3)) ((_ zero_extend 64) of_in)))
(define-fun t4_1 () (_ BitVec 64) ((_ extract 63 0) s1))
(define-fun of_out () (_ BitVec 1) ((_ extract 64 64) s1))
; adcx r15, t4_1  (65-bit sum: t4_1 + r15 + cf_in)
(define-fun s2 () (_ BitVec 65)
  (bvadd (bvadd ((_ zero_extend 1) t4_1) ((_ zero_extend 1) r15)) ((_ zero_extend 64) cf_in)))
(define-fun t4_2 () (_ BitVec 64) ((_ extract 63 0) s2))
(define-fun cf_out () (_ BitVec 1) ((_ extract 64 64) s2))
(define-fun r15_new () (_ BitVec 64)
  (bvadd ((_ zero_extend 63) of_out) ((_ zero_extend 63) cf_out)))
; Exact 66-bit arithmetic reference
(define-fun exact66 () (_ BitVec 66)
  (bvadd (bvadd (bvadd (bvadd ((_ zero_extend 2) t4) ((_ zero_extend 2) hi3))
                       ((_ zero_extend 65) of_in))
                ((_ zero_extend 2) r15))
         ((_ zero_extend 65) cf_in)))
(define-fun adx66 () (_ BitVec 66)
  (concat ((_ extract 1 0) r15_new) t4_2))
; Final conditional sub
(define-fun sub_c () Word (bvsub c BN_P))
(define-fun no_borrow () Bool (bvuge c BN_P))
(define-fun c_red () Word (ite no_borrow sub_c c))

;; ---- Hypotheses
; r15 carry_top invariant <= 2
(assert (bvule r15 #x0000000000000002))
; CIOS / REDC output bound c < 2 * BN_P
(assert (bvult c BN_2P))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (bvmul P0 P_INV) #xffffffffffffffff)
     (bvule r15_new #x0000000000000002)
     (= adx66 exact66)
     (bvult c_red BN_P)
     (or (= c c_red) (= c (bvadd c_red BN_P))))))
(check-sat)
(exit)
