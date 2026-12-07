;; ==========================================================================
;; Theorem : jit_x86_mem_fast_grow_lastbyte_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit offsets `off`, widths `w in {1, 32}` (`MSTORE8` and `MLOAD`/`MSTORE`),
;;   and 32-byte-aligned `mem_len`:
;;   1. The overflow-checked `last_byte = off + (w - 1)` in `x86_64_codegen.zig:emitMemSlowStubs`
;;      never wraps when its carry check passes;
;;   2. When `last_byte <= 0x10_0000`, `new_words = (last_byte + 32) >> 5` and `new_len = new_words << 5`
;;      equal exact EVM `ceil32(off + w)` with zero 64-bit overflow in `new_words * new_words`;
;;   3. Whenever `off + w > mem_len` and `mem_len % 32 == 0`, `new_len >= mem_len + 32` so the
;;      SSE2 `zero_loop` runs at least one 32-byte iteration.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/x86_64_codegen.zig:1355 (emitMemFastGrow)
;;   |     fn emitMemFastGrow(self: *Codegen) Error!void {
;;   |         const e = &self.e;
;;   |         const max_inline_off: u64 = 0x10_0000;
;;   |         const fail = try self.newLabel();
;;   |         const zero_loop = try self.newLabel();
;;   |         try e.aluRI(.cmp, .rax, @intCast(max_inline_off));
;;   |         try self.jcc(.a, fail);
;;   |         try e.load(.rcx, R.ctx, ctxOffset("helpers"));
;;   |         try e.aluMI(.cmp, .rcx, helperOffset("memory_resize"), 0);
;;   |         try self.jcc(.ne, fail);
;;   |         try e.aluRI(.add, .rax, 32);
;;   |         try e.movRR(.rcx, .rax);
;;   |         try e.shrImm(.rcx, 5);
;;   |         try e.movRR(.rax, .rcx);
;;   |         try e.shlImm(.rax, 5);
;;   |         try e.aluRM(.cmp, .rax, R.ctx, ctxOffset("memory_cap"));
;;   |         try self.jcc(.a, fail);
;;   |         try e.aluRM(.cmp, .rax, R.ctx, ctxOffset("memory_limit"));
;;   |         try self.jcc(.a, fail);
;;   |         try e.aluMI(.cmp, R.ctx, ctxOffset("memory_ptr"), 0);
;;   |         try self.jcc(.e, fail);
;;   |         // Caller prologue reserves a 32-byte-aligned 128-byte scratch frame at
;;   |         // caller `[rsp+0..127]` which holds no live state across slow stubs.
;;   |         // After `call routine_mem_grow` pushes the 8-byte return address, those
;;   |         // two scratch slots sit at `[rsp+8]` (new_len) and `[rsp+16]` (new_cost).
;;   |         try e.store(.rsp, 8, .rax);
;;   |         try e.movRR(.rdx, .rcx);
;;   |         try e.imulRR(.rdx, .rcx);
;;   |         try e.shrImm(.rdx, 9);
;;   |         try e.movRR(.rax, .rcx);
;;   |         try e.aluRR(.add, .rcx, .rcx);
;;   |         try e.aluRR(.add, .rcx, .rax);
;;   |         try e.aluRR(.add, .rdx, .rcx);
;;   |         try e.store(.rsp, 16, .rdx);
;;   |         try e.aluRM(.sub, .rdx, R.ctx, ctxOffset("memory_cost"));
;;   |         try e.aluRR(.cmp, R.gas, .rdx);
;;   |         try self.jcc(.b, fail);
;;   |         try e.aluRR(.sub, R.gas, .rdx);
;;   |         try e.load(.rax, R.ctx, ctxOffset("memory_ptr"));
;;   |         try e.load(.rcx, R.ctx, ctxOffset("memory_len"));
;;   |         try e.aluRR(.add, .rcx, .rax);
;;   |         try e.load(.rdx, .rsp, 8);
;;   |         try e.aluRR(.add, .rdx, .rax);
;;   |         try e.xorpsRR(0, 0);
;;   |         self.bind(zero_loop);
;;   |         try e.movdquStore(.rcx, 0, 0);
;;   |         try e.movdquStore(.rcx, 16, 0);
;;   |         try e.aluRI(.add, .rcx, 32);
;;   |         try e.aluRR(.cmp, .rcx, .rdx);
;;   |         try self.jcc(.b, zero_loop);
;;   |         try e.load(.rax, .rsp, 8);
;;   |         try e.store(R.ctx, ctxOffset("memory_len"), .rax);
;;   |         try e.load(.rax, .rsp, 16);
;;   |         try e.store(R.ctx, ctxOffset("memory_cost"), .rax);
;;   |         try e.aluRR(.xor, .rax, .rax); // ZF = 1 (success)
;;   |         try e.ret();
;;   |         self.bind(fail);
;;   |         try e.movImm(.rax, 1);
;;   |         try e.testRR32(.rax, .rax); // ZF = 0 (fallback)
;;   |         try e.ret();
;;   |     }
;; --- src/jit/x86_64_codegen.zig:1417 (emitMemSlowStubs)
;;   |     fn emitMemSlowStubs(self: *Codegen) Error!void {
;;   |         const e = &self.e;
;;   |         for (self.mem_stubs.items) |stub| {
;;   |             self.bind(stub.entry);
;;   |             if (stub.rejoin_op) |rejoin| {
;;   |                 const max_inline_off: u64 = 0x10_0000;
;;   |                 const extra: u64 = if (stub.kind == .mstore8) 0 else 31;
;;   |                 if (stub.off_op != .constant or stub.off_op.constant +| extra <= max_inline_off) {
;;   |                     const fallback = try self.newLabel();
;;   |                     if (stub.off_op == .constant) {
;;   |                         try e.movImm(.rax, @intCast(stub.off_op.constant + extra));
;;   |                     } else {
;;   |                         try lower.offsetOpToRax(self, stub.off_op, fallback);
;;   |                         if (extra != 0) {
;;   |                             try e.aluRI(.add, .rax, @intCast(extra));
;;   |                             try self.jcc(.b, fallback);
;;   |                         }
;;   |                     }
;;   |                     try self.callRoutine(.mem_grow);
;;   |                     try self.jcc(.e, rejoin);
;;   |                     self.bind(fallback);
;;   |                 }
;;   |             }
;;   |             try lower.Stack.storeSlotTo(e, .rsp, 0, stub.off_op);
;;   |             if (stub.kind == .mstore or stub.kind == .mstore8 or stub.kind == .storage_store) {
;;   |                 try lower.Stack.storeSlotTo(e, .rsp, 32, stub.val_op);
;;   |             }
;;   |             const has_gas = stub.kind != .calldataload;
;;   |             if (has_gas and stub.rem_gas > 0) {
;;   |                 try self.aluConst(.add, R.gas, stub.rem_gas);
;;   |             }
;;   |             try e.load(.rax, R.ctx, ctxOffset("helpers"));
;;   |             try e.load(.rax, .rax, stub.helper);
;;   |             if (stub.kind == .storage_load or stub.kind == .storage_store) {
;;   |                 try e.testRR(.rax, .rax);
;;   |                 try self.jcc(.e, exit_budget);
;;   |             }
;;   |             try self.callRoutine(if (has_gas) .mem_gas else .mem_nogas);
;;   |             if (has_gas and stub.rem_gas > 0) {
;;   |                 try self.chargeGas(stub.rem_gas);
;;   |             }
;;   |             if (stub.kind == .mload or stub.kind == .calldataload or stub.kind == .storage_load) {
;;   |                 if (stub.post_shift) |ps| {
;;   |                     try e.load(.rax, .rsp, 24);
;;   |                     if (ps.signed) {
;;   |                         if (ps.amount != 0) try e.sarImm(.rax, ps.amount);
;;   |                         if (ps.dest_r0) |r0| {
;;   |                             const r1 = ps.dest_r1.?;
;;   |                             try e.movRR(r0, .rax);
;;   |                             try e.movRR(r1, .rax);
;;   |                             try e.sarImm(r1, 63);
;;   |                         } else {
;;   |                             try e.store(R.sp, stub.dest, .rax);
;;   |                             try e.sarImm(.rax, 63);
;;   |                             for (1..4) |limb| try e.store(R.sp, stub.dest + @as(i32, @intCast(8 * limb)), .rax);
;;   |                         }
;;   |                     } else {
;;   |                         if (ps.amount != 0) try e.shrImm(.rax, ps.amount);
;;   |                         if (ps.dest_r0) |r0| {
;;   |                             try e.movRR(r0, .rax);
;;   |                         } else {
;;   |                             try e.store(R.sp, stub.dest, .rax);
;;   |                             for (1..4) |limb| try e.storeImm32(R.sp, stub.dest + @as(i32, @intCast(8 * limb)), 0);
;;   |                         }
;;   |                     }
;;   |                 } else if (stub.post_mask) |pm| {
;;   |                     try e.load(.rax, .rsp, 0);
;;   |                     try x86_64_fast.applyMask64(e, .rax, pm.mask);
;;   |                     if (pm.dest_r0) |r0| {
;;   |                         try e.movRR(r0, .rax);
;;   |                     } else {
;;   |                         try e.store(R.sp, stub.dest, .rax);
;;   |                         for (1..4) |limb| try e.storeImm32(R.sp, stub.dest + @as(i32, @intCast(8 * limb)), 0);
;;   |                     }
;;   |                 } else if (stub.post_accum) |pa| {
;;   |                     for (pa.acc_regs, 0..) |r, limb| {
;;   |                         const disp: i32 = @intCast(8 * limb);
;;   |                         switch (pa.op) {
;;   |                             .add => try e.aluRM(if (limb == 0) .add else .adc, r, .rsp, disp),
;;   |                             .@"and" => try e.aluRM(.@"and", r, .rsp, disp),
;;   |                             .@"or" => try e.aluRM(.@"or", r, .rsp, disp),
;;   |                             .xor => try e.aluRM(.xor, r, .rsp, disp),
;;   |                         }
;;   |                     }
;;   |                 } else if (stub.dest_regs) |regs| {
;;   |                     for (regs, 0..) |r, limb| try e.load(r, .rsp, @intCast(8 * limb));
;;   |                 } else {
;;   |                     try lower.copySlotBetween(e, R.sp, stub.dest, .rsp, 0);
;;   |                 }
;;   |             }
;;   |             try self.jmp(stub.done);
;;   |         }
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const off (_ BitVec 64))
(declare-const is_byte Bool)
(declare-const mem_len (_ BitVec 64))
(define-fun extra () (_ BitVec 64) (ite is_byte #x0000000000000000 #x000000000000001f))
(define-fun width () (_ BitVec 64) (ite is_byte #x0000000000000001 #x0000000000000020))
(define-fun last_byte () (_ BitVec 64) (bvadd off extra))
(define-fun no_wrap () Bool (bvuge last_byte off))
(define-fun in_cap () Bool (and no_wrap (bvule last_byte #x0000000000100000)))
(define-fun nw () (_ BitVec 64) (bvlshr (bvadd last_byte #x0000000000000020) #x0000000000000005))
(define-fun new_len () (_ BitVec 64) (bvshl nw #x0000000000000005))
(define-fun spec_end () (_ BitVec 64) (bvadd off width))
(define-fun spec_nw () (_ BitVec 64) (bvlshr (bvadd spec_end #x000000000000001f) #x0000000000000005))
(define-fun spec_len () (_ BitVec 64) (bvshl spec_nw #x0000000000000005))
(define-fun nw128 () (_ BitVec 128) ((_ zero_extend 64) nw))

;; ---- Hypotheses
; fast-grow guard passes (no wrap and last_byte <= 0x10_0000)
(assert in_cap)
; mem_len is 32-byte aligned
(assert (= (bvand mem_len #x000000000000001f) #x0000000000000000))
; slow path entered because off + width > mem_len
(assert (bvugt spec_end mem_len))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= new_len spec_len)
     (bvuge new_len (bvadd mem_len #x0000000000000020))
     (= ((_ extract 127 64) (bvmul nw128 nw128)) #x0000000000000000))))
(check-sat)
(exit)
