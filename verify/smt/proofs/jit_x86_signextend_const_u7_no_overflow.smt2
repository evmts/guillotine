;; ==========================================================================
;; Theorem : jit_x86_signextend_const_u7_no_overflow
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL constant byte indices `b < 31` in `src/jit/x86_64_lower.zig:signExtendOp`:
;;   1) `bit_in_limb = ((b % 8) + 1) * 8` lies in `{8, 16, 24, 32, 40, 48, 56, 64}` — strictly fitting
;;      in `u7` (catching `b in {7, 15, 23}` where `bit_in_limb == 64` previously overflowed `u6`!);
;;   2) when `bit_in_limb < 64`, `sh = 64 - bit_in_limb` lies in `[8, 56]` (fitting in `u6` without UB),
;;      and `(limb << sh) >>a sh` sign-extends the low `bit_in_limb` bits identically to EVM `SIGNEXTEND`;
;;   3) when `bit_in_limb == 64`, the target limb is already 64-bit sign-extended (`sh = 0` no-op).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/x86_64_lower.zig:3023 (signExtendOp)
;;   | pub fn signExtendOp(cg: *Codegen, instr: Instr) Error!void {
;;   |     const st = &cg.st;
;;   |     const e = &cg.e;
;;   |     if (try foldTop(st, 0x0B)) return;
;;   |     if (try st.known(0)) |b_u256| {
;;   |         if (b_u256 >= 31) {
;;   |             try st.drop(1);
;;   |             return;
;;   |         }
;;   |         const b: usize = @intCast(b_u256);
;;   |         const w: usize = b / 8;
;;   |         const bit_in_limb: u7 = @intCast(((b % 8) + 1) * 8);
;;   |         // Fast register path for SIGNEXTEND(0..7) (int8..int64 -> i256, huge for onchain_lm_v2!)
;;   |         if (w == 0) {
;;   |             const top = try st.popRaw();
;;   |             const val = try st.popRaw();
;;   |             const cand: ?Reg = switch (val) {
;;   |                 .reg64 => |r| if (st.refs[@backingInt(r)] == 1) r else null,
;;   |                 else => null,
;;   |             };
;;   |             const need_free: usize = if (cand != null) 1 else 2;
;;   |             if (@popCount(st.free_mask) >= need_free) {
;;   |                 const r0 = if (cand) |r| blk: {
;;   |                     st.retainReg(r);
;;   |                     break :blk r;
;;   |                 } else st.tryAllocFreeReg().?;
;;   |                 const r1 = st.tryAllocFreeReg().?;
;;   |                 try loadLimb(e, r0, val, 0);
;;   |                 if (bit_in_limb < 64) {
;;   |                     const sh: u6 = @intCast(64 - bit_in_limb);
;;   |                     try e.shlImm(r0, sh);
;;   |                     try e.sarImm(r0, sh);
;;   |                 }
;;   |                 try e.movRR(r1, r0);
;;   |                 try e.sarImm(r1, 63);
;;   |                 st.retainReg(r1);
;;   |                 st.retainReg(r1);
;;   |                 st.releaseSlot(top);
;;   |                 st.releaseSlot(val);
;;   |                 return st.pushSlotOwned(.{ .reg256 = .{ r0, r1, r1, r1 } });
;;   |             }
;;   |             const keep_len = st.slots.items.len;
;;   |             const dest = if (val == .mem and !st.isUsedBelow(keep_len, val.mem))
;;   |                 val.mem
;;   |             else
;;   |                 try st.allocDisp(keep_len, st.disp(-1), null, null);
;;   |             try loadLimb(e, .rax, val, 0);
;;   |             if (bit_in_limb < 64) {
;;   |                 const sh: u6 = @intCast(64 - bit_in_limb);
;;   |                 try e.shlImm(.rax, sh);
;;   |                 try e.sarImm(.rax, sh);
;;   |             }
;;   |             try e.store(R.sp, dest, .rax);
;;   |             try e.sarImm(.rax, 63);
;;   |             for (1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
;;   |             st.releaseSlot(top);
;;   |             st.releaseSlot(val);
;;   |             return st.pushMemAt(dest);
;;   |         }
;;   |         const src = try st.materializeToMem(1);
;;   |         const keep_len = st.slots.items.len - 2;
;;   |         const dest = if (!st.isUsedBelow(keep_len, src)) src else try st.allocDisp(keep_len, st.disp(1), src, null);
;;   |         if (dest != src) {
;;   |             for (0..w) |limb| {
;;   |                 try e.load(.rax, R.sp, limbDisp(src, limb));
;;   |                 try e.store(R.sp, limbDisp(dest, limb), .rax);
;;   |             }
;;   |         }
;;   |         try e.load(.rax, R.sp, limbDisp(src, w));
;;   |         if (bit_in_limb < 64) {
;;   |             const sh: u6 = @intCast(64 - bit_in_limb);
;;   |             try e.shlImm(.rax, sh);
;;   |             try e.sarImm(.rax, sh);
;;   |             try e.store(R.sp, limbDisp(dest, w), .rax);
;;   |         } else if (dest != src) {
;;   |             try e.store(R.sp, limbDisp(dest, w), .rax);
;;   |         }
;;   |         try e.sarImm(.rax, 63);
;;   |         for (w + 1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
;;   |         try st.drop(2);
;;   |         return st.pushMemAt(dest);
;;   |     }
;;   |     // Full inline dynamic SIGNEXTEND for all 0 <= b <= 30 (and no-op for b >= 31):
;;   |     // zero spillAllRegs(), zero C helper calls.
;;   |     _ = instr;
;;   |     const src = try st.materializeToMem(1);
;;   |     const top = try st.popRaw();
;;   |     const val = try st.popRaw();
;;   |     const keep_len = st.slots.items.len;
;;   |     const dest = if (!st.isUsedBelow(keep_len, src)) src else try st.allocDisp(keep_len, st.disp(-1), src, null);
;;   |     const unchanged = try cg.newLabel();
;;   |     const done = try cg.newLabel();
;;   |     const limb1 = try cg.newLabel();
;;   |     const limb2 = try cg.newLabel();
;;   |     const limb3 = try cg.newLabel();
;;   |     if (!top.isNarrow()) {
;;   |         try loadLimb(e, .rax, top, 1);
;;   |         try aluLimb(e, .@"or", .rax, top, 2);
;;   |         try aluLimb(e, .@"or", .rax, top, 3);
;;   |         try cg.jcc(.ne, unchanged);
;;   |     }
;;   |     try loadLimb(e, .rcx, top, 0);
;;   |     try e.aluRI(.cmp, .rcx, 31);
;;   |     try cg.jcc(.ae, unchanged);
;;   |     try e.aluRI(.cmp, .rcx, 8);
;;   |     try cg.jcc(.ae, limb1);
;;   |     // Limb 0 (0 <= b <= 7)
;;   |     try e.shlImm(.rcx, 3);
;;   |     try e.movImm(.rdx, 56);
;;   |     try e.aluRR(.sub, .rdx, .rcx);
;;   |     try e.movRR(.rcx, .rdx);
;;   |     try e.load(.rax, R.sp, src);
;;   |     try e.shlCl(.rax);
;;   |     try e.sarCl(.rax);
;;   |     try e.store(R.sp, dest, .rax);
;;   |     try e.sarImm(.rax, 63);
;;   |     for (1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
;;   |     try cg.jmp(done);
;;   | 
;;   |     inline for (.{
;;   |         .{ limb1, @as(?codegen.Label, limb2), 1 },
;;   |         .{ limb2, @as(?codegen.Label, limb3), 2 },
;;   |         .{ limb3, @as(?codegen.Label, null), 3 },
;;   |     }) |cfg| {
;;   |         cg.bind(cfg[0]);
;;   |         const w: usize = cfg[2];
;;   |         if (cfg[1]) |next_lbl| {
;;   |             try e.aluRI(.cmp, .rcx, @intCast((w + 1) * 8));
;;   |             try cg.jcc(.ae, next_lbl);
;;   |         }
;;   |         try e.aluRI(.sub, .rcx, @intCast(w * 8));
;;   |         try e.shlImm(.rcx, 3);
;;   |         try e.movImm(.rdx, 56);
;;   |         try e.aluRR(.sub, .rdx, .rcx);
;;   |         try e.movRR(.rcx, .rdx);
;;   |         if (dest != src) {
;;   |             for (0..w) |limb| {
;;   |                 try e.load(.rax, R.sp, limbDisp(src, limb));
;;   |                 try e.store(R.sp, limbDisp(dest, limb), .rax);
;;   |             }
;;   |         }
;;   |         try e.load(.rax, R.sp, limbDisp(src, w));
;;   |         try e.shlCl(.rax);
;;   |         try e.sarCl(.rax);
;;   |         try e.store(R.sp, limbDisp(dest, w), .rax);
;;   |         if (w < 3) {
;;   |             try e.sarImm(.rax, 63);
;;   |             for (w + 1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
;;   |         }
;;   |         try cg.jmp(done);
;;   |     }
;;   | 
;;   |     cg.bind(unchanged);
;;   |     if (dest != src) {
;;   |         for (0..4) |limb| {
;;   |             try e.load(.rax, R.sp, limbDisp(src, limb));
;;   |             try e.store(R.sp, limbDisp(dest, limb), .rax);
;;   |         }
;;   |     }
;;   |     cg.bind(done);
;;   |     st.releaseSlot(top);
;;   |     st.releaseSlot(val);
;;   |     return st.pushMemAt(dest);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const b (_ BitVec 8))
(declare-const limb (_ BitVec 64))
(define-fun b_mod8 () (_ BitVec 8) (bvand b #x07))
(define-fun bit_in_limb () (_ BitVec 8) (bvshl (bvadd b_mod8 #x01) #x03))
(define-fun needs_shift () Bool (bvult bit_in_limb #x40))
(define-fun sh8 () (_ BitVec 8) (bvsub #x40 bit_in_limb))
(define-fun sh64 () (_ BitVec 64) ((_ zero_extend 56) sh8))
(define-fun fast_limb () (_ BitVec 64)
  (ite needs_shift (bvashr (bvshl limb sh64) sh64) limb))
; Bit-level spec on the 64-bit target limb: sign bit sits at index `bit_in_limb - 1`.
(define-fun sign_pos64 () (_ BitVec 64) ((_ zero_extend 56) (bvsub bit_in_limb #x01)))
(define-fun sign_bit () (_ BitVec 64) (bvand (bvlshr limb sign_pos64) #x0000000000000001))
(define-fun low_mask () (_ BitVec 64)
  (ite (= bit_in_limb #x40) #xffffffffffffffff
       (bvsub (bvshl #x0000000000000001 ((_ zero_extend 56) bit_in_limb)) #x0000000000000001)))
(define-fun spec_limb () (_ BitVec 64)
  (ite (= sign_bit #x0000000000000001)
       (bvor limb (bvnot low_mask))
       (bvand limb low_mask)))

;; ---- Hypotheses
; b < 31
(assert (bvult b #x1f))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge bit_in_limb #x08)
     (bvule bit_in_limb #x40)
     (=> needs_shift (and (bvuge sh8 #x08) (bvule sh8 #x38)))
     (= fast_limb spec_limb))))
(check-sat)
(exit)
