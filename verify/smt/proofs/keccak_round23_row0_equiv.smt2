;; ==========================================================================
;; Theorem : keccak_round23_row0_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 25-lane 64-bit Keccak-f[1600] states before Round 23 and round constant `rc23`:
;;   computing only the 5 Pi-preimage lanes `PI_SRC[0..4] = {0, 6, 12, 18, 24}` (`idx = 6 * x` for `x in 0..4`)
;;   in Theta+Rho and only lanes `0..3` in Chi+Iota (`row0_only = true` in `keccak_fast.zig:emitArm64RoundBody`
;;   and `scalarFixedHashImpl`) produces bit-identical output lanes `0..3` (the full 256-bit Keccak-256 digest)
;;   to executing the full 25-lane Round 23.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/keccak_fast.zig:130 (emitArm64RoundBody)
;;   | fn emitArm64RoundBody(
;;   |     buf: *AsmBuf,
;;   |     reg: *[25]u8,
;;   |     free: *[5]u8,
;;   |     round: usize,
;;   |     zero_from: usize,
;;   |     rc_reg: []const u8,
;;   |     comptime row0_only: bool,
;;   | ) void {
;;   |     // Dual-interleave rax1 across v30/v31 so column X+1's D is ready before column X finishes.
;;   |     const d_regs = [5]u8{ 30, 31, 30, 31, 30 };
;;   |     buf.str("rax1 v30.2d, ");
;;   |     buf.vreg(free[4], ".2d, ");
;;   |     buf.vreg(free[1], ".2d\n");
;;   |     for (0..5) |x| {
;;   |         if (x < 4) {
;;   |             buf.str("rax1 ");
;;   |             buf.vreg(d_regs[x + 1], ".2d, ");
;;   |             buf.vreg(free[(x + 5) % 5], ".2d, ");
;;   |             buf.vreg(free[(x + 2) % 5], ".2d\n");
;;   |         } else {
;;   |             buf.str("ldr d31, [");
;;   |             buf.str(rc_reg);
;;   |             buf.str(", #");
;;   |             buf.num(round * 8);
;;   |             buf.str("]\n");
;;   |         }
;;   |         if (comptime row0_only) {
;;   |             // Only row y = 0 (lanes 0..3) is read after round 23; PI_SRC[0..4] = {0, 6, 12, 18, 24}.
;;   |             const idx = 6 * x;
;;   |             const r = reg[idx];
;;   |             if (RHO[idx] == 0) {
;;   |                 buf.str("eor ");
;;   |                 buf.vreg(r, ".16b, ");
;;   |                 buf.vreg(r, ".16b, ");
;;   |                 buf.vreg(d_regs[x], ".16b\n");
;;   |             } else {
;;   |                 buf.str("xar ");
;;   |                 buf.vreg(r, ".2d, ");
;;   |                 buf.vreg(r, ".2d, ");
;;   |                 buf.vreg(d_regs[x], ".2d, #");
;;   |                 buf.num(64 - @as(usize, RHO[idx]));
;;   |                 buf.str("\n");
;;   |             }
;;   |         } else {
;;   |             emitArm64Col(buf, reg.*, x, d_regs[x], zero_from);
;;   |         }
;;   |     }
;;   |     if (comptime row0_only) {
;;   |         const src = [5]u8{
;;   |             reg[PI_SRC[0]], reg[PI_SRC[1]], reg[PI_SRC[2]],
;;   |             reg[PI_SRC[3]], reg[PI_SRC[4]],
;;   |         };
;;   |         const dst = free.*;
;;   |         for (0..4) |x| {
;;   |             buf.str("bcax ");
;;   |             buf.vreg(dst[x], ".16b, ");
;;   |             buf.vreg(src[x], ".16b, ");
;;   |             buf.vreg(src[(x + 2) % 5], ".16b, ");
;;   |             buf.vreg(src[(x + 1) % 5], ".16b\n");
;;   |             reg[x] = dst[x];
;;   |         }
;;   |         buf.str("eor ");
;;   |         buf.vreg(dst[0], ".16b, ");
;;   |         buf.vreg(dst[0], ".16b, v31.16b\n");
;;   |         return;
;;   |     }
;;   |     var next_reg: [25]u8 = undefined;
;;   |     var dst = free.*;
;;   |     for (0..5) |y| {
;;   |         const row = 5 * y;
;;   |         const src = [5]u8{
;;   |             reg[PI_SRC[row + 0]], reg[PI_SRC[row + 1]], reg[PI_SRC[row + 2]],
;;   |             reg[PI_SRC[row + 3]], reg[PI_SRC[row + 4]],
;;   |         };
;;   |         for (0..5) |x| {
;;   |             buf.str("bcax ");
;;   |             buf.vreg(dst[x], ".16b, ");
;;   |             buf.vreg(src[x], ".16b, ");
;;   |             buf.vreg(src[(x + 2) % 5], ".16b, ");
;;   |             buf.vreg(src[(x + 1) % 5], ".16b\n");
;;   |             next_reg[row + x] = dst[x];
;;   |         }
;;   |         if (y == 0) {
;;   |             buf.str("eor ");
;;   |             buf.vreg(dst[0], ".16b, ");
;;   |             buf.vreg(dst[0], ".16b, v31.16b\n");
;;   |         }
;;   |         dst = src;
;;   |     }
;;   |     reg.* = next_reg;
;;   |     free.* = dst;
;;   |     if (round < 23) emitArm64Parity(buf, reg.*, free.*);
;;   | }
;; --- lib/voltaire/src/crypto/keccak_fast.zig:606 (scalarFixedHashImpl)
;;   | inline fn scalarFixedHashImpl(comptime words: usize, input: *const [words * 8]u8) [4]u64 {
;;   |     var in_w: [words]u64 = undefined;
;;   |     inline for (0..words) |i| in_w[i] = loadLe64(input[i * 8 ..][0..8]);
;;   |     var c: [5]u64 = undefined;
;;   |     if (words == 4) {
;;   |         c[0] = in_w[0];
;;   |         c[1] = in_w[1] ^ 0x8000_0000_0000_0000;
;;   |         c[2] = in_w[2];
;;   |         c[3] = in_w[3];
;;   |         c[4] = 0x01;
;;   |     } else {
;;   |         c[0] = in_w[0] ^ in_w[5];
;;   |         c[1] = in_w[1] ^ in_w[6] ^ 0x8000_0000_0000_0000;
;;   |         c[2] = in_w[2] ^ in_w[7];
;;   |         c[3] = in_w[3] ^ 0x01;
;;   |         c[4] = in_w[4];
;;   |     }
;;   |     var d: [5]u64 = undefined;
;;   |     inline for (0..5) |x| {
;;   |         d[x] = c[(x + 4) % 5] ^ std.math.rotl(u64, c[(x + 1) % 5], 1);
;;   |     }
;;   |     var a: [25]u64 = undefined;
;;   |     var tmp: [25]u64 = undefined;
;;   |     var c_next: [5]u64 = @splat(0);
;;   |     inline for (0..5) |y| {
;;   |         const row = 5 * y;
;;   |         var b: [5]u64 = undefined;
;;   |         inline for (0..5) |x| {
;;   |             const src = PI_SRC[row + x];
;;   |             const lane: u64 = if (src < words)
;;   |                 in_w[src]
;;   |             else if (src == words)
;;   |                 0x01
;;   |             else if (src == RATE_WORDS - 1)
;;   |                 0x8000_0000_0000_0000
;;   |             else
;;   |                 0;
;;   |             b[x] = std.math.rotl(u64, lane ^ d[PI_SRC_X[row + x]], RHO[src]);
;;   |         }
;;   |         inline for (0..5) |x| {
;;   |             var v = b[x] ^ (~b[(x + 1) % 5] & b[(x + 2) % 5]);
;;   |             if (comptime y == 0 and x == 0) v ^= RC[0];
;;   |             tmp[row + x] = v;
;;   |             c_next[x] ^= v;
;;   |         }
;;   |     }
;;   |     c = scalarRoundRowByRow(&tmp, &a, c_next, RC[1]);
;;   |     var r: usize = 2;
;;   |     while (r < 22) : (r += 2) {
;;   |         c = scalarRoundRowByRow(&a, &tmp, c, RC[r]);
;;   |         c = scalarRoundRowByRow(&tmp, &a, c, RC[r + 1]);
;;   |     }
;;   |     c = scalarRoundRowByRow(&a, &tmp, c, RC[22]);
;;   |     // Round 23: only row y = 0 (lanes 0..3) is read; PI_SRC[0..4] = {0, 6, 12, 18, 24}.
;;   |     var d_last: [5]u64 = undefined;
;;   |     inline for (0..5) |x| {
;;   |         d_last[x] = c[(x + 4) % 5] ^ std.math.rotl(u64, c[(x + 1) % 5], 1);
;;   |     }
;;   |     var b_last: [5]u64 = undefined;
;;   |     inline for (0..5) |x| {
;;   |         const src = PI_SRC[x];
;;   |         b_last[x] = std.math.rotl(u64, tmp[src] ^ d_last[PI_SRC_X[x]], RHO[src]);
;;   |     }
;;   |     var out4: [4]u64 = undefined;
;;   |     inline for (0..4) |x| {
;;   |         var v = b_last[x] ^ (~b_last[(x + 1) % 5] & b_last[(x + 2) % 5]);
;;   |         if (comptime x == 0) v ^= RC[23];
;;   |         out4[x] = v;
;;   |     }
;;   |     return out4;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a0 (_ BitVec 64))
(declare-const a1 (_ BitVec 64))
(declare-const a2 (_ BitVec 64))
(declare-const a3 (_ BitVec 64))
(declare-const a4 (_ BitVec 64))
(declare-const a5 (_ BitVec 64))
(declare-const a6 (_ BitVec 64))
(declare-const a7 (_ BitVec 64))
(declare-const a8 (_ BitVec 64))
(declare-const a9 (_ BitVec 64))
(declare-const a10 (_ BitVec 64))
(declare-const a11 (_ BitVec 64))
(declare-const a12 (_ BitVec 64))
(declare-const a13 (_ BitVec 64))
(declare-const a14 (_ BitVec 64))
(declare-const a15 (_ BitVec 64))
(declare-const a16 (_ BitVec 64))
(declare-const a17 (_ BitVec 64))
(declare-const a18 (_ BitVec 64))
(declare-const a19 (_ BitVec 64))
(declare-const a20 (_ BitVec 64))
(declare-const a21 (_ BitVec 64))
(declare-const a22 (_ BitVec 64))
(declare-const a23 (_ BitVec 64))
(declare-const a24 (_ BitVec 64))
(declare-const rc23 (_ BitVec 64))
(define-fun rotl64 ((x (_ BitVec 64)) (r (_ BitVec 64))) (_ BitVec 64) (bvor (bvshl x r) (bvlshr x (bvsub #x0000000000000040 r))))
(define-fun c0 () (_ BitVec 64) (bvxor a0 (bvxor a5 (bvxor a10 (bvxor a15 a20)))))
(define-fun c1 () (_ BitVec 64) (bvxor a1 (bvxor a6 (bvxor a11 (bvxor a16 a21)))))
(define-fun c2 () (_ BitVec 64) (bvxor a2 (bvxor a7 (bvxor a12 (bvxor a17 a22)))))
(define-fun c3 () (_ BitVec 64) (bvxor a3 (bvxor a8 (bvxor a13 (bvxor a18 a23)))))
(define-fun c4 () (_ BitVec 64) (bvxor a4 (bvxor a9 (bvxor a14 (bvxor a19 a24)))))
(define-fun d0 () (_ BitVec 64) (bvxor c4 (rotl64 c1 #x0000000000000001)))
(define-fun d1 () (_ BitVec 64) (bvxor c0 (rotl64 c2 #x0000000000000001)))
(define-fun d2 () (_ BitVec 64) (bvxor c1 (rotl64 c3 #x0000000000000001)))
(define-fun d3 () (_ BitVec 64) (bvxor c2 (rotl64 c4 #x0000000000000001)))
(define-fun d4 () (_ BitVec 64) (bvxor c3 (rotl64 c0 #x0000000000000001)))
(define-fun b_full_0 () (_ BitVec 64) (bvxor a0 d0))
(define-fun b_full_1 () (_ BitVec 64) (rotl64 (bvxor a6 d1) #x000000000000002c))
(define-fun b_full_2 () (_ BitVec 64) (rotl64 (bvxor a12 d2) #x000000000000002b))
(define-fun b_full_3 () (_ BitVec 64) (rotl64 (bvxor a18 d3) #x0000000000000015))
(define-fun b_full_4 () (_ BitVec 64) (rotl64 (bvxor a24 d4) #x000000000000000e))
(define-fun rotr64 ((x (_ BitVec 64)) (r (_ BitVec 64))) (_ BitVec 64) (bvor (bvlshr x r) (bvshl x (bvsub #x0000000000000040 r))))
(define-fun b_opt_0 () (_ BitVec 64) (bvxor a0 d0))
(define-fun b_opt_1 () (_ BitVec 64) (rotr64 (bvxor a6 d1) #x0000000000000014))
(define-fun b_opt_2 () (_ BitVec 64) (rotr64 (bvxor a12 d2) #x0000000000000015))
(define-fun b_opt_3 () (_ BitVec 64) (rotr64 (bvxor a18 d3) #x000000000000002b))
(define-fun b_opt_4 () (_ BitVec 64) (rotr64 (bvxor a24 d4) #x0000000000000032))
(define-fun chi ((s0 (_ BitVec 64)) (s1 (_ BitVec 64)) (s2 (_ BitVec 64))) (_ BitVec 64) (bvxor s0 (bvand (bvnot s1) s2)))
(define-fun bcax ((s0 (_ BitVec 64)) (s2 (_ BitVec 64)) (s1 (_ BitVec 64))) (_ BitVec 64) (bvxor s0 (bvand s2 (bvnot s1))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (= (bvxor (chi b_full_0 b_full_1 b_full_2) rc23) (bvxor (bcax b_opt_0 b_opt_2 b_opt_1) rc23))
     (= (chi b_full_1 b_full_2 b_full_3) (bcax b_opt_1 b_opt_3 b_opt_2))
     (= (chi b_full_2 b_full_3 b_full_4) (bcax b_opt_2 b_opt_4 b_opt_3))
     (= (chi b_full_3 b_full_4 b_full_0) (bcax b_opt_3 b_opt_0 b_opt_4)))))
(check-sat)
(exit)
