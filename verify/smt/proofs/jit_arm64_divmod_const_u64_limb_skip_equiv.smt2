;; ==========================================================================
;; Theorem : jit_arm64_divmod_const_u64_limb_skip_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 128-bit dividends `a = a0 + 2^64*a1` (`a[2] == 0, a[3] == 0`) and
;;   ALL non-power-of-two `u64` divisors `c >= 3` with normalization shift `s = clz(c) <= 62`
;;   and `d = c << s >= 2^63`:
;;   the shifted top word `rem1 = (s == 0) ? 0 : (a1 >> (64 - s))` satisfies `rem1 < d`,
;;   so running Möller-Granlund steps 3 and 2 on `a[3]=a[2]=0` produces `q3 = 0, q2 = 0, rem = rem1`
;;   identically to the runtime limb-skip fast path in `src/jit/fast_paths.zig:divModConstU64`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/fast_paths.zig:640 (divModConstU64)
;;   | fn divModConstU64(cg: *Codegen, dividend: VVal, constant: u64, modulo: bool) Error!void {
;;   |     const vs = &cg.vs;
;;   |     const e = &cg.e;
;;   |     const a = try vs.toRegs(dividend);
;;   |     errdefer vs.release(a);
;;   |     var highest: usize = 3;
;;   |     while (highest > 0 and a[highest] == zr) highest -= 1;
;;   |     if (highest == 0) {
;;   |         const out = try lower.divModConst64(vs, a[0], constant, modulo);
;;   |         vs.release(a);
;;   |         return vs.pushLimbs(out);
;;   |     }
;;   |     const s: u6 = @intCast(@clz(constant));
;;   |     const d: u64 = constant << s;
;;   |     const d_inv: u64 = @intCast(((@as(u128, ~d) << 64) | std.math.maxInt(u64)) / d);
;;   | 
;;   |     const d_reg = try vs.alloc();
;;   |     errdefer vs.releaseReg(d_reg);
;;   |     const d_inv_reg = try vs.alloc();
;;   |     errdefer vs.releaseReg(d_inv_reg);
;;   |     const rem_reg = try vs.alloc();
;;   |     errdefer vs.releaseReg(rem_reg);
;;   |     const ui_reg: Reg = if (s > 0) try vs.alloc() else zr;
;;   |     errdefer if (ui_reg != zr) vs.releaseReg(ui_reg);
;;   | 
;;   |     var dest: Limbs = vstack.zero_limbs;
;;   |     errdefer vs.release(dest);
;;   |     if (!modulo) {
;;   |         for (0..highest + 1) |k| dest[k] = try vs.alloc();
;;   |     }
;;   | 
;;   |     const wide = try cg.newLabel();
;;   |     const done = try cg.newLabel();
;;   |     const high = try orLimbs(cg, a[1 .. highest + 1]);
;;   |     try cg.cbnz(high, wide);
;;   |     try lower.divModConst64Into(vs, if (modulo) rem_reg else dest[0], a[0], constant, modulo);
;;   |     if (!modulo) {
;;   |         for (1..highest + 1) |k| try e.movz(dest[k], 0, 0);
;;   |     }
;;   |     try cg.b(done);
;;   | 
;;   |     cg.bind(wide);
;;   |     try e.movImm64(d_reg, d);
;;   |     try e.movImm64(d_inv_reg, d_inv);
;;   |     if (highest == 3) {
;;   |         // Runtime leading-zero limb skip: when a[2] == 0 and a[3] == 0 (65..128-bit
;;   |         // DeFi fixed-point / 18-decimal amounts), skip steps 3 and 2 (28 insns saved).
;;   |         const full256 = try cg.newLabel();
;;   |         const step1_lbl = try cg.newLabel();
;;   |         try e.orr(T.a, a[2], a[3]);
;;   |         try cg.cbnz(T.a, full256);
;;   |         if (!modulo) {
;;   |             try e.movz(dest[3], 0, 0);
;;   |             try e.movz(dest[2], 0, 0);
;;   |         }
;;   |         if (s == 0) {
;;   |             try e.movz(rem_reg, 0, 0);
;;   |         } else {
;;   |             try e.lsrImm(rem_reg, a[1], @intCast(64 - @as(u7, s)));
;;   |         }
;;   |         try cg.b(step1_lbl);
;;   |         cg.bind(full256);
;;   |         if (s == 0) {
;;   |             try e.movz(rem_reg, 0, 0);
;;   |         } else {
;;   |             try e.lsrImm(rem_reg, a[3], @intCast(64 - @as(u7, s)));
;;   |         }
;;   |         var step: usize = 4;
;;   |         while (step > 0) {
;;   |             step -= 1;
;;   |             if (step == 1) cg.bind(step1_lbl);
;;   |             const ui: Reg = if (s == 0)
;;   |                 a[step]
;;   |             else if (step == 0) blk: {
;;   |                 if (a[0] == zr) break :blk zr;
;;   |                 try e.lslImm(ui_reg, a[0], s);
;;   |                 break :blk ui_reg;
;;   |             } else blk: {
;;   |                 if (a[step] == zr and a[step - 1] == zr) break :blk zr;
;;   |                 try e.extr(ui_reg, a[step], a[step - 1], @intCast(64 - @as(u7, s)));
;;   |                 break :blk ui_reg;
;;   |             };
;;   |             try emitPreinvStep(e, rem_reg, ui, d_reg, d_inv_reg, if (modulo) null else dest[step]);
;;   |         }
;;   |     } else {
;;   |         if (s == 0) {
;;   |             try e.movz(rem_reg, 0, 0);
;;   |         } else {
;;   |             try e.lsrImm(rem_reg, a[highest], @intCast(64 - @as(u7, s)));
;;   |         }
;;   |         var step: usize = highest + 1;
;;   |         while (step > 0) {
;;   |             step -= 1;
;;   |             const ui: Reg = if (s == 0)
;;   |                 a[step]
;;   |             else if (step == 0) blk: {
;;   |                 if (a[0] == zr) break :blk zr;
;;   |                 try e.lslImm(ui_reg, a[0], s);
;;   |                 break :blk ui_reg;
;;   |             } else blk: {
;;   |                 if (a[step] == zr and a[step - 1] == zr) break :blk zr;
;;   |                 try e.extr(ui_reg, a[step], a[step - 1], @intCast(64 - @as(u7, s)));
;;   |                 break :blk ui_reg;
;;   |             };
;;   |             try emitPreinvStep(e, rem_reg, ui, d_reg, d_inv_reg, if (modulo) null else dest[step]);
;;   |         }
;;   |     }
;;   |     if (modulo and s > 0) try e.lsrImm(rem_reg, rem_reg, s);
;;   |     cg.bind(done);
;;   | 
;;   |     vs.release(a);
;;   |     vs.releaseReg(d_reg);
;;   |     vs.releaseReg(d_inv_reg);
;;   |     if (ui_reg != zr) vs.releaseReg(ui_reg);
;;   |     if (modulo) return vs.push(.{ .reg64 = rem_reg });
;;   |     vs.releaseReg(rem_reg);
;;   |     return vs.pushLimbs(dest);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a1 (_ BitVec 64))
(declare-const c (_ BitVec 64))
(declare-const s (_ BitVec 64))
(define-fun d () (_ BitVec 64) (bvshl c s))
(define-fun rem1 () (_ BitVec 64)
  (ite (= s #x0000000000000000)
    #x0000000000000000
    (bvlshr a1 (bvsub #x0000000000000040 s))))
; Exact 128-bit division step 2 on (rem=0, ui=rem1) by d:
(define-fun num2 () (_ BitVec 128) ((_ zero_extend 64) rem1))
(define-fun d128 () (_ BitVec 128) ((_ zero_extend 64) d))
(define-fun q2 () (_ BitVec 128) (bvudiv num2 d128))
(define-fun r2 () (_ BitVec 128) (bvurem num2 d128))

;; ---- Hypotheses
; c >= 3 and s <= 62 normalizes d into [2^63, 2^64)
(assert (and (bvuge c #x0000000000000003) (bvule s #x000000000000003e) (= ((_ extract 63 63) d) #b1)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult rem1 d) (= q2 (_ bv0 128)) (= r2 num2))))
(check-sat)
(exit)
