;; ==========================================================================
;; Theorem : jit_x86_dynamic_shift_and_signextend_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit values `val` and 256-bit shift/byte-index `amt`:
;;   1) x86-64 JIT `emitDynamicShift` (4-limb word-bucket dispatch + 64-bit `SHLD`/`SHRD`/`SHL`/`SHR`/`SAR`
;;      with hardware `cl & 63` count masking) equals exact 256-bit EVM `SHL`, `SHR`, and `SAR`;
;;   2) x86-64 JIT `signExtendOp` (4-limb dispatch with `shift = 56 - ((b & 7) << 3)` and
;;      `(limb << shift) >>a shift` + sign-fill upper limbs) equals exact 256-bit EVM `SIGNEXTEND`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/x86_64_lower.zig:2512 (emitDynamicShiftCase)
;;   | fn emitDynamicShiftCase(e: *Emitter, op: u8, dest: i32, src: i32, comptime w: usize) Error!void {
;;   |     if (op == 0x1B) {
;;   |         var d: usize = 3;
;;   |         while (true) {
;;   |             if (d > w) {
;;   |                 try e.load(.rax, R.sp, limbDisp(src, d - w));
;;   |                 try e.load(.rdx, R.sp, limbDisp(src, d - w - 1));
;;   |                 try e.shldCl(.rax, .rdx);
;;   |                 try e.store(R.sp, limbDisp(dest, d), .rax);
;;   |             } else if (d == w) {
;;   |                 try e.load(.rax, R.sp, limbDisp(src, 0));
;;   |                 try e.shlCl(.rax);
;;   |                 try e.store(R.sp, limbDisp(dest, d), .rax);
;;   |             } else {
;;   |                 try e.storeImm32(R.sp, limbDisp(dest, d), 0);
;;   |             }
;;   |             if (d == 0) break;
;;   |             d -= 1;
;;   |         }
;;   |         return;
;;   |     }
;;   |     for (0..4) |d| {
;;   |         const s_lo = d + w;
;;   |         if (s_lo < 3) {
;;   |             try e.load(.rax, R.sp, limbDisp(src, s_lo));
;;   |             try e.load(.rdx, R.sp, limbDisp(src, s_lo + 1));
;;   |             try e.shrdCl(.rax, .rdx);
;;   |             try e.store(R.sp, limbDisp(dest, d), .rax);
;;   |         } else if (s_lo == 3) {
;;   |             try e.load(.rax, R.sp, limbDisp(src, 3));
;;   |             if (op == 0x1D) try e.sarCl(.rax) else try e.shrCl(.rax);
;;   |             try e.store(R.sp, limbDisp(dest, d), .rax);
;;   |             if (op == 0x1D and w > 0) try e.sarImm(.rax, 63);
;;   |         } else if (op == 0x1D) {
;;   |             try e.store(R.sp, limbDisp(dest, d), .rax);
;;   |         } else {
;;   |             try e.storeImm32(R.sp, limbDisp(dest, d), 0);
;;   |         }
;;   |     }
;;   | }
;; --- src/jit/x86_64_lower.zig:2554 (emitDynamicShift)
;;   | fn emitDynamicShift(cg: *Codegen, op: u8) Error!void {
;;   |     const st = &cg.st;
;;   |     const e = &cg.e;
;;   |     const src = try st.materializeToMem(1);
;;   |     const top = try st.popRaw();
;;   |     const val = try st.popRaw();
;;   |     const keep_len = st.slots.items.len;
;;   |     const dest = if (!st.isUsedBelow(keep_len, src)) src else try st.allocDisp(keep_len, st.disp(-1), src, null);
;;   |     const overflow = try cg.newLabel();
;;   |     const done = try cg.newLabel();
;;   |     const w1 = try cg.newLabel();
;;   |     const w2 = try cg.newLabel();
;;   |     const w3 = try cg.newLabel();
;;   |     if (!top.isNarrow()) {
;;   |         try loadLimb(e, .rax, top, 1);
;;   |         try aluLimb(e, .@"or", .rax, top, 2);
;;   |         try aluLimb(e, .@"or", .rax, top, 3);
;;   |         try cg.jcc(.ne, overflow);
;;   |     }
;;   |     try loadLimb(e, .rcx, top, 0);
;;   |     try e.aluRI(.cmp, .rcx, 256);
;;   |     try cg.jcc(.ae, overflow);
;;   |     try e.aluRI(.cmp, .rcx, 64);
;;   |     try cg.jcc(.ae, w1);
;;   |     try emitDynamicShiftCase(e, op, dest, src, 0);
;;   |     try cg.jmp(done);
;;   |     inline for (.{
;;   |         .{ w1, @as(?codegen.Label, w2), 1 },
;;   |         .{ w2, @as(?codegen.Label, w3), 2 },
;;   |         .{ w3, @as(?codegen.Label, null), 3 },
;;   |     }) |cfg| {
;;   |         cg.bind(cfg[0]);
;;   |         if (cfg[1]) |next_lbl| {
;;   |             try e.aluRI(.cmp, .rcx, @intCast((cfg[2] + 1) * 64));
;;   |             try cg.jcc(.ae, next_lbl);
;;   |         }
;;   |         try emitDynamicShiftCase(e, op, dest, src, cfg[2]);
;;   |         try cg.jmp(done);
;;   |     }
;;   |     cg.bind(overflow);
;;   |     if (op == 0x1D) {
;;   |         try e.load(.rax, R.sp, limbDisp(src, 3));
;;   |         try e.sarImm(.rax, 63);
;;   |         for (0..4) |limb| try e.store(R.sp, limbDisp(dest, limb), .rax);
;;   |     } else {
;;   |         for (0..4) |limb| try e.storeImm32(R.sp, limbDisp(dest, limb), 0);
;;   |     }
;;   |     cg.bind(done);
;;   |     st.releaseSlot(top);
;;   |     st.releaseSlot(val);
;;   |     return st.pushMemAt(dest);
;;   | }
;; --- src/jit/x86_64_lower.zig:2666 (signExtendOp)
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

(declare-const val Word)
(declare-const amt Word)
(define-fun l0 ((x Word)) (_ BitVec 64) ((_ extract 63 0) x))
(define-fun l1 ((x Word)) (_ BitVec 64) ((_ extract 127 64) x))
(define-fun l2 ((x Word)) (_ BitVec 64) ((_ extract 191 128) x))
(define-fun l3 ((x Word)) (_ BitVec 64) ((_ extract 255 192) x))
(define-fun shld64 ((hi (_ BitVec 64)) (lo (_ BitVec 64)) (c (_ BitVec 64))) (_ BitVec 64)
  (let ((k (bvand c #x000000000000003f)))
    (ite (= k #x0000000000000000) hi
      (bvor (bvshl hi k) (bvlshr lo (bvsub #x0000000000000040 k))))))
(define-fun shrd64 ((lo (_ BitVec 64)) (hi (_ BitVec 64)) (c (_ BitVec 64))) (_ BitVec 64)
  (let ((k (bvand c #x000000000000003f)))
    (ite (= k #x0000000000000000) lo
      (bvor (bvlshr lo k) (bvshl hi (bvsub #x0000000000000040 k))))))
(define-fun hi_nz () Bool (not (= (bvor (l1 amt) (l2 amt) (l3 amt)) #x0000000000000000)))
(define-fun c () (_ BitVec 64) (l0 amt))
(define-fun sign64 () (_ BitVec 64) (bvashr (l3 val) #x000000000000003f))

; Dynamic SHL
(define-fun shl_jit () Word
  (ite (or hi_nz (bvuge c #x0000000000000100)) #x0000000000000000000000000000000000000000000000000000000000000000
  (ite (bvult c #x0000000000000040)
    (concat (shld64 (l3 val) (l2 val) c) (shld64 (l2 val) (l1 val) c) (shld64 (l1 val) (l0 val) c) (bvshl (l0 val) (bvand c #x000000000000003f)))
  (ite (bvult c #x0000000000000080)
    (concat (shld64 (l2 val) (l1 val) c) (shld64 (l1 val) (l0 val) c) (bvshl (l0 val) (bvand c #x000000000000003f)) #x0000000000000000)
  (ite (bvult c #x00000000000000c0)
    (concat (shld64 (l1 val) (l0 val) c) (bvshl (l0 val) (bvand c #x000000000000003f)) #x0000000000000000 #x0000000000000000)
    (concat (bvshl (l0 val) (bvand c #x000000000000003f)) #x0000000000000000 #x0000000000000000 #x0000000000000000))))))
(define-fun shl_spec () Word
  (ite (bvuge amt #x0000000000000000000000000000000000000000000000000000000000000100)
    #x0000000000000000000000000000000000000000000000000000000000000000
    (bvshl val amt)))

; Dynamic SHR
(define-fun shr_jit () Word
  (ite (or hi_nz (bvuge c #x0000000000000100)) #x0000000000000000000000000000000000000000000000000000000000000000
  (ite (bvult c #x0000000000000040)
    (concat (bvlshr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c) (shrd64 (l1 val) (l2 val) c) (shrd64 (l0 val) (l1 val) c))
  (ite (bvult c #x0000000000000080)
    (concat #x0000000000000000 (bvlshr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c) (shrd64 (l1 val) (l2 val) c))
  (ite (bvult c #x00000000000000c0)
    (concat #x0000000000000000 #x0000000000000000 (bvlshr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c))
    (concat #x0000000000000000 #x0000000000000000 #x0000000000000000 (bvlshr (l3 val) (bvand c #x000000000000003f))))))))
(define-fun shr_spec () Word
  (ite (bvuge amt #x0000000000000000000000000000000000000000000000000000000000000100)
    #x0000000000000000000000000000000000000000000000000000000000000000
    (bvlshr val amt)))

; Dynamic SAR
(define-fun sar_jit () Word
  (ite (or hi_nz (bvuge c #x0000000000000100)) (concat sign64 sign64 sign64 sign64)
  (ite (bvult c #x0000000000000040)
    (concat (bvashr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c) (shrd64 (l1 val) (l2 val) c) (shrd64 (l0 val) (l1 val) c))
  (ite (bvult c #x0000000000000080)
    (concat sign64 (bvashr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c) (shrd64 (l1 val) (l2 val) c))
  (ite (bvult c #x00000000000000c0)
    (concat sign64 sign64 (bvashr (l3 val) (bvand c #x000000000000003f)) (shrd64 (l2 val) (l3 val) c))
    (concat sign64 sign64 sign64 (bvashr (l3 val) (bvand c #x000000000000003f))))))))
(define-fun sar_spec () Word
  (ite (bvuge amt #x0000000000000000000000000000000000000000000000000000000000000100)
    (bvashr val #x00000000000000000000000000000000000000000000000000000000000000ff)
    (bvashr val amt)))

; Dynamic SIGNEXTEND
(define-fun sext_limb ((x (_ BitVec 64)) (b_in_w (_ BitVec 64))) (_ BitVec 64)
  (let ((sh (bvsub #x0000000000000038 (bvshl b_in_w #x0000000000000003))))
    (bvashr (bvshl x sh) sh)))
(define-fun sext_jit () Word
  (ite (or hi_nz (bvuge c #x000000000000001f)) val
  (ite (bvult c #x0000000000000008)
    (let ((r0 (sext_limb (l0 val) c))) (let ((s (bvashr r0 #x000000000000003f))) (concat s s s r0)))
  (ite (bvult c #x0000000000000010)
    (let ((r1 (sext_limb (l1 val) (bvsub c #x0000000000000008)))) (let ((s (bvashr r1 #x000000000000003f))) (concat s s r1 (l0 val))))
  (ite (bvult c #x0000000000000018)
    (let ((r2 (sext_limb (l2 val) (bvsub c #x0000000000000010)))) (let ((s (bvashr r2 #x000000000000003f))) (concat s r2 (l1 val) (l0 val))))
    (let ((r3 (sext_limb (l3 val) (bvsub c #x0000000000000018)))) (concat r3 (l2 val) (l1 val) (l0 val))))))))
(define-fun sext_spec () Word
  (ite (bvuge amt #x000000000000000000000000000000000000000000000000000000000000001f) val
    (let ((sh (bvsub #x00000000000000000000000000000000000000000000000000000000000000f8 (bvshl amt #x0000000000000000000000000000000000000000000000000000000000000003))))
      (bvashr (bvshl val sh) sh))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= shl_jit shl_spec) (= shr_jit shr_spec) (= sar_jit sar_spec) (= sext_jit sext_spec))))
(check-sat)
(exit)
