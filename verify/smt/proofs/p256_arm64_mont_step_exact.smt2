;; ==========================================================================
;; Theorem : p256_arm64_mont_step_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit limbs `t0, t1, t2, t3, t4` in `lib/voltaire/src/crypto/p256_fast.zig`:
;;   (1) `P_LIMB1 = 0x00000000ffffffff` and `P_LIMB3 = -P_LIMB1 mod 2^64 = 0xffffffff00000001` (`orr/neg` idiom),
;;   (2) `t0 + t0 * P_256 == 2^64 * (x13 + x14*2^64 + x15*2^128 + x16*2^192)` identically (low 64 bits cancel to 0),
;;   (3) The zero-mul 9-instruction AArch64 shift-add reduction step in `p256RedcWideStepArm64` computes the exact
;;       320-bit shifted sum `(t0 + t1*2^64 + t2*2^128 + t3*2^192 + t4*2^256 + t0 * P_256) / 2^64` with zero lost carries.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/p256_fast.zig:153 (feAdd)
;;   | inline fn feAdd(a: Limbs, b: Limbs) Limbs {
;;   |     if (comptime has_x64_asm) {
;;   |         var a0 = a[0];
;;   |         var a1 = a[1];
;;   |         var a2 = a[2];
;;   |         var a3 = a[3];
;;   |         var t0 = b[0];
;;   |         var t1 = b[1];
;;   |         var t2 = b[2];
;;   |         var t3 = b[3];
;;   |         var c: u64 = undefined;
;;   |         var tmp: u64 = undefined;
;;   |         asm (
;;   |             \\addq %[t0], %[a0]
;;   |             \\adcq %[t1], %[a1]
;;   |             \\adcq %[t2], %[a2]
;;   |             \\adcq %[t3], %[a3]
;;   |             \\movq $0, %[c]
;;   |             \\adcq $0, %[c]
;;   |             \\movq %[a0], %[t0]
;;   |             \\movq %[a1], %[t1]
;;   |             \\movq %[a2], %[t2]
;;   |             \\movq %[a3], %[t3]
;;   |             \\subq $-1, %[t0]
;;   |             \\movabsq $0x00000000ffffffff, %[tmp]
;;   |             \\sbbq %[tmp], %[t1]
;;   |             \\sbbq $0, %[t2]
;;   |             \\movabsq $0xffffffff00000001, %[tmp]
;;   |             \\sbbq %[tmp], %[t3]
;;   |             \\sbbq $0, %[c]
;;   |             \\cmovncq %[t0], %[a0]
;;   |             \\cmovncq %[t1], %[a1]
;;   |             \\cmovncq %[t2], %[a2]
;;   |             \\cmovncq %[t3], %[a3]
;;   |             : [a0] "+r" (a0),
;;   |               [a1] "+r" (a1),
;;   |               [a2] "+r" (a2),
;;   |               [a3] "+r" (a3),
;;   |               [t0] "+r" (t0),
;;   |               [t1] "+r" (t1),
;;   |               [t2] "+r" (t2),
;;   |               [t3] "+r" (t3),
;;   |               [c] "=&r" (c),
;;   |               [tmp] "=&r" (tmp),
;;   |             :
;;   |             : .{ .cc = true });
;;   |         return .{ a0, a1, a2, a3 };
;;   |     }
;;   |     if (comptime has_arm64_asm) {
;;   |         if (!@inComptime()) {
;;   |             var a0 = a[0];
;;   |             var a1 = a[1];
;;   |             var a2 = a[2];
;;   |             var a3 = a[3];
;;   |             var t0: u64 = undefined;
;;   |             var t1: u64 = undefined;
;;   |             var t2: u64 = undefined;
;;   |             var t3: u64 = undefined;
;;   |             var c: u64 = undefined;
;;   |             var p1: u64 = undefined;
;;   |             var p3: u64 = undefined;
;;   |             asm (
;;   |                 \\adds %[a0], %[a0], %[b0]
;;   |                 \\adcs %[a1], %[a1], %[b1]
;;   |                 \\adcs %[a2], %[a2], %[b2]
;;   |                 \\adcs %[a3], %[a3], %[b3]
;;   |                 \\adc %[c], xzr, xzr
;;   |                 \\orr %[p1], xzr, #0xffffffff
;;   |                 \\neg %[p3], %[p1]
;;   |                 \\adds %[t0], %[a0], #1
;;   |                 \\sbcs %[t1], %[a1], %[p1]
;;   |                 \\sbcs %[t2], %[a2], xzr
;;   |                 \\sbcs %[t3], %[a3], %[p3]
;;   |                 \\sbcs xzr, %[c], xzr
;;   |                 \\csel %[a0], %[t0], %[a0], cs
;;   |                 \\csel %[a1], %[t1], %[a1], cs
;;   |                 \\csel %[a2], %[t2], %[a2], cs
;;   |                 \\csel %[a3], %[t3], %[a3], cs
;;   |                 : [a0] "+&r" (a0),
;;   |                   [a1] "+&r" (a1),
;;   |                   [a2] "+&r" (a2),
;;   |                   [a3] "+&r" (a3),
;;   |                   [t0] "=&r" (t0),
;;   |                   [t1] "=&r" (t1),
;;   |                   [t2] "=&r" (t2),
;;   |                   [t3] "=&r" (t3),
;;   |                   [c] "=&r" (c),
;;   |                   [p1] "=&r" (p1),
;;   |                   [p3] "=&r" (p3),
;;   |                 : [b0] "r" (b[0]),
;;   |                   [b1] "r" (b[1]),
;;   |                   [b2] "r" (b[2]),
;;   |                   [b3] "r" (b[3]),
;;   |                 : .{ .nzcv = true });
;;   |             return .{ a0, a1, a2, a3 };
;;   |         }
;;   |     }
;;   |     const s = add256(a, b);
;;   |     const r = sub256(s[0], P_LIMBS);
;;   |     return if (s[1] != 0 or r[1] == 0) r[0] else s[0];
;;   | }
;; --- lib/voltaire/src/crypto/p256_fast.zig:255 (feSub)
;;   | inline fn feSub(a: Limbs, b: Limbs) Limbs {
;;   |     if (comptime has_x64_asm) {
;;   |         var a0 = a[0];
;;   |         var a1 = a[1];
;;   |         var a2 = a[2];
;;   |         var a3 = a[3];
;;   |         var mask: u64 = undefined;
;;   |         var t1: u64 = undefined;
;;   |         var t3: u64 = undefined;
;;   |         asm (
;;   |             \\subq %[b0], %[a0]
;;   |             \\sbbq %[b1], %[a1]
;;   |             \\sbbq %[b2], %[a2]
;;   |             \\sbbq %[b3], %[a3]
;;   |             \\sbbq %[mask], %[mask]
;;   |             \\movabsq $0x00000000ffffffff, %[t1]
;;   |             \\andq %[mask], %[t1]
;;   |             \\movabsq $0xffffffff00000001, %[t3]
;;   |             \\andq %[mask], %[t3]
;;   |             \\addq %[mask], %[a0]
;;   |             \\adcq %[t1], %[a1]
;;   |             \\adcq $0, %[a2]
;;   |             \\adcq %[t3], %[a3]
;;   |             : [a0] "+&r" (a0),
;;   |               [a1] "+&r" (a1),
;;   |               [a2] "+&r" (a2),
;;   |               [a3] "+&r" (a3),
;;   |               [mask] "=&r" (mask),
;;   |               [t1] "=&r" (t1),
;;   |               [t3] "=&r" (t3),
;;   |             : [b0] "r" (b[0]),
;;   |               [b1] "r" (b[1]),
;;   |               [b2] "r" (b[2]),
;;   |               [b3] "r" (b[3]),
;;   |             : .{ .cc = true });
;;   |         return .{ a0, a1, a2, a3 };
;;   |     }
;;   |     if (comptime has_arm64_asm) {
;;   |         if (!@inComptime()) {
;;   |             var a0 = a[0];
;;   |             var a1 = a[1];
;;   |             var a2 = a[2];
;;   |             var a3 = a[3];
;;   |             var mask: u64 = undefined;
;;   |             var p1: u64 = undefined;
;;   |             var p3: u64 = undefined;
;;   |             asm (
;;   |                 \\subs %[a0], %[a0], %[b0]
;;   |                 \\sbcs %[a1], %[a1], %[b1]
;;   |                 \\sbcs %[a2], %[a2], %[b2]
;;   |                 \\sbcs %[a3], %[a3], %[b3]
;;   |                 \\csetm %[mask], cc
;;   |                 \\orr %[p1], xzr, #0xffffffff
;;   |                 \\neg %[p3], %[p1]
;;   |                 \\and %[p1], %[p1], %[mask]
;;   |                 \\and %[p3], %[p3], %[mask]
;;   |                 \\adds %[a0], %[a0], %[mask]
;;   |                 \\adcs %[a1], %[a1], %[p1]
;;   |                 \\adcs %[a2], %[a2], xzr
;;   |                 \\adc %[a3], %[a3], %[p3]
;;   |                 : [a0] "+&r" (a0),
;;   |                   [a1] "+&r" (a1),
;;   |                   [a2] "+&r" (a2),
;;   |                   [a3] "+&r" (a3),
;;   |                   [mask] "=&r" (mask),
;;   |                   [p1] "=&r" (p1),
;;   |                   [p3] "=&r" (p3),
;;   |                 : [b0] "r" (b[0]),
;;   |                   [b1] "r" (b[1]),
;;   |                   [b2] "r" (b[2]),
;;   |                   [b3] "r" (b[3]),
;;   |                 : .{ .nzcv = true });
;;   |             return .{ a0, a1, a2, a3 };
;;   |         }
;;   |     }
;;   |     const d = sub256(a, b);
;;   |     return if (d[1] != 0) add256(d[0], P_LIMBS)[0] else d[0];
;;   | }
;; --- lib/voltaire/src/crypto/p256_fast.zig:904 (feMul)
;;   | inline fn feMul(a: Limbs, b: Limbs) Limbs {
;;   |     if (comptime has_arm64_asm) {
;;   |         if (!@inComptime()) {
;;   |             var out: Limbs = undefined;
;;   |             @as(P256MulFn, @ptrCast(&p256FeMulArm64Impl))(&out, &a, &b);
;;   |             return out;
;;   |         }
;;   |     }
;;   |     if (comptime has_x64_adx) {
;;   |         if (!@inComptime() and p256_x64.isAvailable()) {
;;   |             return feMulAdx(&a, &b);
;;   |         }
;;   |     }
;;   |     return feMulPortable(a, b);
;;   | }
;; --- lib/voltaire/src/crypto/p256_fast.zig:920 (feSqr)
;;   | inline fn feSqr(a: Limbs) Limbs {
;;   |     if (comptime has_arm64_asm) {
;;   |         if (!@inComptime()) {
;;   |             var out: Limbs = undefined;
;;   |             @as(P256SqrFn, @ptrCast(&p256FeSqrArm64Impl))(&out, &a);
;;   |             return out;
;;   |         }
;;   |     }
;;   |     if (comptime has_x64_adx) {
;;   |         if (!@inComptime() and p256_x64.isAvailable()) {
;;   |             return feSqrAdx(&a);
;;   |         }
;;   |     }
;;   |     return feMul(a, a);
;;   | }
;; --- lib/voltaire/src/crypto/p256_fast.zig:807 (p256RedcWideStepArm64)
;;   | fn p256RedcWideStepArm64(comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
;;   |     return "lsl x13, " ++ t0 ++ ", #32\n" ++
;;   |         "lsr x14, " ++ t0 ++ ", #32\n" ++
;;   |         "subs x15, " ++ t0 ++ ", x13\n" ++
;;   |         "sbc x16, " ++ t0 ++ ", x14\n" ++
;;   |         "adds " ++ t1 ++ ", " ++ t1 ++ ", x13\n" ++
;;   |         "adcs " ++ t2 ++ ", " ++ t2 ++ ", x14\n" ++
;;   |         "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
;;   |         "adcs " ++ t4 ++ ", " ++ t4 ++ ", x16\n" ++
;;   |         "adc x17, xzr, xzr\n" ++
;;   |         "adds " ++ t4 ++ ", " ++ t4 ++ ", x2\n" ++
;;   |         "adc x2, x17, xzr\n";
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const t0 (_ BitVec 64))
(declare-const t1 (_ BitVec 64))
(declare-const t2 (_ BitVec 64))
(declare-const t3 (_ BitVec 64))
(declare-const t4 (_ BitVec 64))
(define-fun P1 () (_ BitVec 64) #x00000000ffffffff)
(define-fun P3 () (_ BitVec 64) #xffffffff00000001)
; Exact P-256 = 2^256 - 2^224 + 2^192 + 2^96 - 1 checked against hex literal:
(define-fun P256_HEX () (_ BitVec 384)
  #x00000000000000000000000000000000ffffffff00000001000000000000000000000000ffffffffffffffffffffffff)
(define-fun ONE384 () (_ BitVec 384)
  #x000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001)
(define-fun P256_SOLINAS () (_ BitVec 384)
  (bvsub
    (bvadd (bvadd (bvsub (bvshl ONE384 #x000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000100)
                         (bvshl ONE384 #x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000e0))
                  (bvshl ONE384 #x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000c0))
           (bvshl ONE384 #x000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000060))
    ONE384))
; t0 * P256 = t0 * (2^256 - 2^224 + 2^192 + 2^96 - 1) in 384 bits (exact, zero multiplier):
(define-fun t0_384 () (_ BitVec 384) ((_ zero_extend 320) t0))
(define-fun t0_mul_P () (_ BitVec 384)
  (bvsub
    (bvadd (bvadd (bvsub (bvshl t0_384 #x000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000100)
                         (bvshl t0_384 #x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000e0))
                  (bvshl t0_384 #x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000c0))
           (bvshl t0_384 #x000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000060))
    t0_384))
; p256RedcWideStepArm64 shift-add terms:
;   x13 = t0 << 32, x14 = t0 >> 32
;   (x15, borrow) = t0 - x13
;   x16 = t0 - x14 - borrow
(define-fun x13 () (_ BitVec 64) (bvshl t0 #x0000000000000020))
(define-fun x14 () (_ BitVec 64) (bvlshr t0 #x0000000000000020))
(define-fun borrow15 () (_ BitVec 64) (ite (bvult t0 x13) #x0000000000000001 #x0000000000000000))
(define-fun x15 () (_ BitVec 64) (bvsub t0 x13))
(define-fun x16 () (_ BitVec 64) (bvsub (bvsub t0 x14) borrow15))
; Add (x13, x14, x15, x16) into (t1, t2, t3, t4) as a 320-bit unsigned addition:
(define-fun add_vec () (_ BitVec 320)
  (bvadd (concat #x0000000000000000 t4 t3 t2 t1)
         (concat #x0000000000000000 x16 x15 x14 x13)))
; Exact 384-bit reference: (T + t0 * P256) >> 64
(define-fun T384 () (_ BitVec 384) (concat #x0000000000000000 t4 t3 t2 t1 t0))
(define-fun ref384 () (_ BitVec 384) (bvadd T384 t0_mul_P))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (= P256_SOLINAS P256_HEX)
     (= (bvneg P1) P3)
     (= ((_ extract 63 0) ref384) #x0000000000000000)
     (= add_vec ((_ extract 383 64) ref384)))))
(check-sat)
(exit)
