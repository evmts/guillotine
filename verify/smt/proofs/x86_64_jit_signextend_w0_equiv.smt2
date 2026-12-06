;; ==========================================================================
;; Theorem : x86_64_jit_signextend_w0_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit `val` and ALL byte indices `b` in 0..7 (the w == 0 fast register path in x86_64_lower.signExtendOp):
;;   Shifting limb 0 left by `sh = 64 - (b + 1)*8`, arithmetic right by `sh`, and broadcasting
;;   `r1 = sar(r0, 63)` across limbs 1..3 is bit-exact equivalent to Yellow Paper SIGNEXTEND(b, val).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/x86_64_lower.zig:2571 (signExtendOp)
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
;;   |     // Inline dynamic SIGNEXTEND fast path for b < 8 (int8..int64) and b >= 31 (no-op);
;;   |     // falls back to C helper only for 8 <= b <= 30.
;;   |     try st.spillAllRegs();
;;   |     const top = try st.materializeToMem(0);
;;   |     const second = try st.materializeToMem(1);
;;   |     const keep_len = st.slots.items.len - 2;
;;   |     const dest = if (!st.isUsedBelow(keep_len, second)) second else try st.allocDisp(keep_len, st.disp(1), null, null);
;;   |     const slow = try cg.newLabel();
;;   |     const unchanged = try cg.newLabel();
;;   |     const done = try cg.newLabel();
;;   |     try e.load(.rax, R.sp, limbDisp(top, 1));
;;   |     try e.aluRM(.@"or", .rax, R.sp, limbDisp(top, 2));
;;   |     try e.aluRM(.@"or", .rax, R.sp, limbDisp(top, 3));
;;   |     try cg.jcc(.ne, unchanged);
;;   |     try e.load(.rcx, R.sp, top);
;;   |     try e.aluRI(.cmp, .rcx, 31);
;;   |     try cg.jcc(.ae, unchanged);
;;   |     try e.aluRI(.cmp, .rcx, 8);
;;   |     try cg.jcc(.ae, slow);
;;   |     // 0 <= b <= 7: shift = 56 - b * 8
;;   |     try e.shlImm(.rcx, 3);
;;   |     try e.movImm(.rdx, 56);
;;   |     try e.aluRR(.sub, .rdx, .rcx);
;;   |     try e.movRR(.rcx, .rdx);
;;   |     try e.load(.rax, R.sp, second);
;;   |     try e.shlCl(.rax);
;;   |     try e.sarCl(.rax);
;;   |     try e.store(R.sp, dest, .rax);
;;   |     try e.sarImm(.rax, 63);
;;   |     for (1..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
;;   |     try cg.jmp(done);
;;   |     cg.bind(unchanged);
;;   |     if (dest != second) {
;;   |         for (0..4) |limb| {
;;   |             try e.load(.rax, R.sp, limbDisp(second, limb));
;;   |             try e.store(R.sp, limbDisp(dest, limb), .rax);
;;   |         }
;;   |     }
;;   |     try cg.jmp(done);
;;   |     cg.bind(slow);
;;   |     try e.lea(.rdi, R.sp, top);
;;   |     try e.lea(.rsi, R.sp, second);
;;   |     try e.lea(.rdx, R.sp, dest);
;;   |     try e.callMem(R.helpers, instr.shape().helper);
;;   |     cg.bind(done);
;;   |     try st.drop(2);
;;   |     return st.pushMemAt(dest);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const b_lo (_ BitVec 64))
(declare-const val Word)
(define-fun b () Word ((_ zero_extend 192) b_lo))
; Yellow Paper reference for b < 8: shl(248 - 8*b) then ashr(248 - 8*b)
(define-fun ref_sh () Word (bvsub #x00000000000000000000000000000000000000000000000000000000000000f8 (bvshl b #x0000000000000000000000000000000000000000000000000000000000000003)))
(define-fun se_ref () Word (bvashr (bvshl val ref_sh) ref_sh))
; x86_64_lower.zig signExtendOp w == 0 fast path
(define-fun l0 () (_ BitVec 64) ((_ extract 63 0) val))
(define-fun bit_in_limb () (_ BitVec 64) (bvshl (bvadd b_lo #x0000000000000001) #x0000000000000003))
(define-fun sh64 () (_ BitVec 64) (bvsub #x0000000000000040 bit_in_limb))
(define-fun r0 () (_ BitVec 64) (ite (bvult bit_in_limb #x0000000000000040) (bvashr (bvshl l0 sh64) sh64) l0))
(define-fun r1 () (_ BitVec 64) (bvashr r0 #x000000000000003f))
(define-fun se_jit () Word (concat r1 (concat r1 (concat r1 r0))))

;; ---- Hypotheses
; w == 0 fast path: b <= 7
(assert (bvule b_lo #x0000000000000007))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= se_jit se_ref)))
(check-sat)
(exit)
