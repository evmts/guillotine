;; ==========================================================================
;; Theorem : bn254_fp2_sqr_and_redc_lookahead_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For BN254 `FpMont.zig` + `Fp2Mont.zig` Wave 6 AArch64 kernels:
;;   (1) In `fp2_mont_sqr_arm64_asm`: for ALL canonical `a0, a1 < FP_MOD`, `sum = a0 + a1 < 2*FP_MOD`,
;;       `diff = (FP_MOD - a1) + a0 < 2*FP_MOD`, and `2*a0 < 2*FP_MOD` (zero 256-bit wrap), and
;;       `4 * FP_MOD < 2^256`, which by monotonicity guarantees `sum * diff < (2*FP_MOD)^2 = 4*FP_MOD^2 < FP_MOD * 2^256`
;;       and `(2*a0) * a1 < 2*FP_MOD^2 < FP_MOD * 2^256` (zero CIOS 5th-limb overflow);
;;   (2) In `redcStepPinnedArm64`: for ALL 64-bit `(t0, t1, lo0, hi0, lo1)`, precomputing
;;       `next_t1 = (t1 + lo1 + c0) + hi0 mod 2^64` right after `adcs t1` (before feeding `* P_INV`) is
;;       bit-identical to limb 1 of the exact 128-bit sum `(t0 + t1*2^64) + (lo0 + hi0*2^64) + (lo1*2^64)`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/bn254/FpMont.zig:270 (redcStepPinnedArm64)
;;   | fn redcStepPinnedArm64(
;;   |     comptime m_reg: []const u8,
;;   |     comptime t0: []const u8,
;;   |     comptime t1: []const u8,
;;   |     comptime t2: []const u8,
;;   |     comptime t3: []const u8,
;;   |     comptime t4: []const u8,
;;   |     comptime preload_next_m: bool,
;;   | ) []const u8 {
;;   |     // Pipeline `next_m = ((t1 + lo1 + c0) + hi0) * P_INV` into dead `t0` using
;;   |     // non-flag-setting `add` + `mul` right after `adcs t1`, hiding 4 cycles of
;;   |     // flag-serialization latency behind the t2..t4/x3 carry chain!
;;   |     const next_m_code = if (preload_next_m)
;;   |         "add " ++ t0 ++ ", " ++ t1 ++ ", x17\n" ++
;;   |             "mul " ++ t0 ++ ", " ++ t0 ++ ", x2\n"
;;   |     else
;;   |         "";
;;   |     return "mul x14, " ++ m_reg ++ ", x19\n" ++
;;   |         "umulh x17, " ++ m_reg ++ ", x19\n" ++
;;   |         "mul x16, " ++ m_reg ++ ", x20\n" ++
;;   |         "umulh x1, " ++ m_reg ++ ", x20\n" ++
;;   |         "adds xzr, " ++ t0 ++ ", x14\n" ++
;;   |         "adcs " ++ t1 ++ ", " ++ t1 ++ ", x16\n" ++
;;   |         next_m_code ++
;;   |         "mul x14, " ++ m_reg ++ ", x21\n" ++
;;   |         "umulh x15, " ++ m_reg ++ ", x21\n" ++
;;   |         "adcs " ++ t2 ++ ", " ++ t2 ++ ", x14\n" ++
;;   |         "mul x14, " ++ m_reg ++ ", x22\n" ++
;;   |         "umulh x16, " ++ m_reg ++ ", x22\n" ++
;;   |         "adcs " ++ t3 ++ ", " ++ t3 ++ ", x14\n" ++
;;   |         "adcs " ++ t4 ++ ", " ++ t4 ++ ", x3\n" ++
;;   |         "adc x3, xzr, xzr\n" ++
;;   |         "adds " ++ t1 ++ ", " ++ t1 ++ ", x17\n" ++
;;   |         "adcs " ++ t2 ++ ", " ++ t2 ++ ", x1\n" ++
;;   |         "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
;;   |         "adcs " ++ t4 ++ ", " ++ t4 ++ ", x16\n" ++
;;   |         "adc x3, x3, xzr\n";
;;   | }
;; --- lib/voltaire/src/crypto/bn254/FpMont.zig:1346 (square)
;;   | pub inline fn square(self: *const FpMont) FpMont {
;;   |     if (!@inComptime() and comptime use_arm64_asm) {
;;   |         var out: Limbs = undefined;
;;   |         fpMontSqrArm64(&out, @ptrCast(&self.value));
;;   |         return FpMont{ .value = @bitCast(out) };
;;   |     }
;;   |     return self.mul(self);
;;   | }
;; --- lib/voltaire/src/crypto/bn254/Fp2Mont.zig:221 (squareBody)
;;   | inline fn squareBody(self: *const Fp2Mont) Fp2Mont {
;;   |     if (!@inComptime() and comptime FpMont.use_arm64_fp2_asm) {
;;   |         var out: [2][4]u64 = undefined;
;;   |         FpMont.fp2SqrArm64(
;;   |             &out,
;;   |             @ptrCast(&self.u0.value),
;;   |             @ptrCast(&self.u1.value),
;;   |         );
;;   |         return Fp2Mont{
;;   |             .u0 = .{ .value = @bitCast(out[0]) },
;;   |             .u1 = .{ .value = @bitCast(out[1]) },
;;   |         };
;;   |     }
;;   |     if (!@inComptime() and comptime FpMont.use_x86_adx_asm) {
;;   |         var out: [2][4]u64 = undefined;
;;   |         FpMont.fp2SqrX86Adx(
;;   |             &out,
;;   |             @ptrCast(&self.u0.value),
;;   |             @ptrCast(&self.u1.value),
;;   |         );
;;   |         return Fp2Mont{
;;   |             .u0 = .{ .value = @bitCast(out[0]) },
;;   |             .u1 = .{ .value = @bitCast(out[1]) },
;;   |         };
;;   |     }
;;   |     const sum = self.u0.value +% self.u1.value;
;;   |     const difference = self.u0.value +% (FpMont.FP_MOD -% self.u1.value);
;;   |     return Fp2Mont{
;;   |         .u0 = .{ .value = FpMont.redcWide(FpMont.mulWide(sum, difference)) },
;;   |         .u1 = .{ .value = FpMont.redcWide(FpMont.mulWide(self.u0.value, self.u1.value) << 1) },
;;   |     };
;;   | }
;; --- lib/voltaire/src/crypto/bn254/Fp2Mont.zig:103 (mulBody)
;;   | inline fn mulBody(self: *const Fp2Mont, other: *const Fp2Mont) Fp2Mont {
;;   |     if (!@inComptime() and comptime FpMont.use_arm64_fp2_asm) {
;;   |         var out: [2][4]u64 = undefined;
;;   |         FpMont.fp2MulArm64(
;;   |             &out,
;;   |             @ptrCast(&self.u0.value),
;;   |             @ptrCast(&self.u1.value),
;;   |             @ptrCast(&other.u0.value),
;;   |             @ptrCast(&other.u1.value),
;;   |         );
;;   |         return Fp2Mont{
;;   |             .u0 = .{ .value = @bitCast(out[0]) },
;;   |             .u1 = .{ .value = @bitCast(out[1]) },
;;   |         };
;;   |     }
;;   |     if (!@inComptime() and comptime FpMont.use_x86_adx_asm) {
;;   |         var out: [2][4]u64 = undefined;
;;   |         FpMont.fp2MulX86Adx(
;;   |             &out,
;;   |             @ptrCast(&self.u0.value),
;;   |             @ptrCast(&self.u1.value),
;;   |             @ptrCast(&other.u0.value),
;;   |             @ptrCast(&other.u1.value),
;;   |         );
;;   |         return Fp2Mont{
;;   |             .u0 = .{ .value = @bitCast(out[0]) },
;;   |             .u1 = .{ .value = @bitCast(out[1]) },
;;   |         };
;;   |     }
;;   |     const v0 = FpMont.mulWide(self.u0.value, other.u0.value);
;;   |     const v1 = FpMont.mulWide(self.u1.value, other.u1.value);
;;   |     const v2 = FpMont.mulWide(self.u0.value +% self.u1.value, other.u0.value +% other.u1.value);
;;   |     return Fp2Mont{
;;   |         .u0 = .{ .value = FpMont.redcWide(FpMont.subWide(v0, v1)) },
;;   |         .u1 = .{ .value = FpMont.redcWide(v2 -% v0 -% v1) },
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a0 Word)
(declare-const a1 Word)
(declare-const t0 (_ BitVec 64))
(declare-const t1 (_ BitVec 64))
(declare-const lo0 (_ BitVec 64))
(declare-const hi0 (_ BitVec 64))
(declare-const lo1 (_ BitVec 64))
(define-fun BN_P () Word #x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47)
(define-fun BN_P258 () (_ BitVec 258) ((_ zero_extend 2) BN_P))
(define-fun TWO_256 () (_ BitVec 258) (concat #b01 #x0000000000000000000000000000000000000000000000000000000000000000))
(define-fun BN_2P () (_ BitVec 258) (bvadd BN_P258 BN_P258))
(define-fun BN_4P () (_ BitVec 258) (bvadd BN_2P BN_2P))
(define-fun a0_258 () (_ BitVec 258) ((_ zero_extend 2) a0))
(define-fun a1_258 () (_ BitVec 258) ((_ zero_extend 2) a1))
(define-fun sum256 () Word (bvadd a0 a1))
(define-fun diff256 () Word (bvadd (bvsub BN_P a1) a0))
(define-fun dbl_a0 () Word (bvadd a0 a0))
(define-fun sum258 () (_ BitVec 258) (bvadd a0_258 a1_258))
(define-fun diff258 () (_ BitVec 258) (bvadd (bvsub BN_P258 a1_258) a0_258))
(define-fun dbl258 () (_ BitVec 258) (bvadd a0_258 a0_258))
; Exact 128-bit sum for redcStepPinnedArm64 lookahead proof
(define-fun s0 () (_ BitVec 65) (bvadd ((_ zero_extend 1) t0) ((_ zero_extend 1) lo0)))
(define-fun c0 () (_ BitVec 64) ((_ zero_extend 63) ((_ extract 64 64) s0)))
; After adcs t1, t1, lo1: t1_mid = t1 + lo1 + c0 mod 2^64
(define-fun t1_mid () (_ BitVec 64) (bvadd (bvadd t1 lo1) c0))
; Lookahead next_t1 = (t1_mid + hi0) mod 2^64 (fed to mul by P_INV)
(define-fun next_t1_lookahead () (_ BitVec 64) (bvadd t1_mid hi0))
; Reference full-step limb 1 = ((t0 + t1*2^64) + (lo0 + hi0*2^64) + (lo1*2^64)) / 2^64 mod 2^64
(define-fun ref_step () (_ BitVec 128)
  (bvadd (concat t1 t0)
         (bvadd (concat hi0 lo0) (concat lo1 #x0000000000000000))))
(define-fun next_t1_ref () (_ BitVec 64) ((_ extract 127 64) ref_step))

;; ---- Hypotheses
; canonical Fp inputs a0, a1 < BN_P
(assert (and (bvult a0 BN_P) (bvult a1 BN_P)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (= ((_ zero_extend 2) sum256) sum258)
     (= ((_ zero_extend 2) diff256) diff258)
     (= ((_ zero_extend 2) dbl_a0) dbl258)
     (bvult sum258 BN_2P)
     (bvult diff258 BN_2P)
     (bvult dbl258 BN_2P)
     (bvult BN_4P TWO_256)
     (= next_t1_lookahead next_t1_ref))))
(check-sat)
(exit)
