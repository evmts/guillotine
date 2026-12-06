;; ==========================================================================
;; Theorem : jit_bounds_check_and_fast_grow_gas
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   1) For ALL 256-bit offset, u32 width >= 1, and u64 len64:
;;      fast_paths.boundsCheck passes iff offset < 2^64 and offset + width <= len64 (no wrap).
;;   2) For ALL word-aligned memory_len <= memory_limit <= 64 GiB and ANY offset in [0, 0x10_0000]
;;      with offset + 32 > memory_len (aligned or unaligned):
;;      both ARM64 `fast_paths.emitMemFastGrow` and x86-64 `x86_64_codegen.emitMemFastGrow` compute
;;      `nw = (offset + 63) >> 5`, `new_len = nw << 5`, and quadratic cost `(nw * nw >> 9) + 3 * nw`
;;      without 64-bit overflow, yielding exact ceil((offset + 32) / 32) * 32 > memory_len and
;;      exact `memoryCost(nw) - memoryCost(ow) >= 0`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/fast_paths.zig:140 (boundsCheck)
;;   | fn boundsCheck(cg: *Codegen, offset: Operand, width: u32, len_field: u32, slow: Label) Error!void {
;;   |     const e = &cg.e;
;;   |     switch (offset) {
;;   |         .constant => |value| {
;;   |             try e.ldr(T.a, R.ctx, len_field);
;;   |             try cg.cmpConst(T.a, @as(u64, @intCast(value)) + width);
;;   |             try cg.bcond(.lo, slow);
;;   |         },
;;   |         .limbs => |limbs| {
;;   |             const high = try orLimbs(cg, &.{ limbs[1], limbs[2], limbs[3] });
;;   |             if (high != zr) try cg.cbnz(high, slow);
;;   |             try e.ldr(T.a, R.ctx, len_field);
;;   |             if (width == 1) {
;;   |                 try e.cmp(limbs[0], T.a);
;;   |                 return cg.bcond(.hs, slow);
;;   |             }
;;   |             // offset <= length - width, with the subtraction checked first so
;;   |             // that neither side can wrap.
;;   |             try e.subsImm(T.a, T.a, width);
;;   |             try cg.bcond(.lo, slow);
;;   |             try e.cmp(limbs[0], T.a);
;;   |             try cg.bcond(.hi, slow);
;;   |         },
;;   |     }
;;   | }
;; --- src/jit/fast_paths.zig:966 (emitMemFastGrow)
;;   | fn emitMemFastGrow(cg: *Codegen, off_op: Operand, rejoin: Label) Error!void {
;;   |     const e = &cg.e;
;;   |     const max_inline_off: u64 = 0x10_0000;
;;   |     const fallback = try cg.newLabel();
;;   |     const zero_loop = try cg.newLabel();
;;   |     switch (off_op) {
;;   |         .constant => |c| {
;;   |             if (c > max_inline_off) return;
;;   |             if (c == 0) try e.mov(T.d, zr) else try e.movImm64(T.d, @intCast(c));
;;   |         },
;;   |         .limbs => |off_limbs| {
;;   |             const high = try orLimbs(cg, &.{ off_limbs[1], off_limbs[2], off_limbs[3] });
;;   |             if (high != zr) try cg.cbnz(high, fallback);
;;   |             try e.mov(T.d, off_limbs[0]);
;;   |             try e.movImm64(T.a, max_inline_off);
;;   |             try e.cmp(T.d, T.a);
;;   |             try cg.bcond(.hi, fallback);
;;   |         },
;;   |     }
;;   |     // Custom memory_resize hooks must always be notified via the helper.
;;   |     try e.ldr(T.a, R.helpers, helperOffset("memory_resize"));
;;   |     try cg.cbnz(T.a, fallback);
;;   |     // `nw = (off + 63) >> 5`, `new_len = nw << 5` (word-aligned, >= off + 32).
;;   |     try e.addImm(T.b, T.d, 63);
;;   |     try e.lsrImm(T.c, T.b, 5);
;;   |     try e.lslImm(T.b, T.c, 5);
;;   |     try e.ldr(T.a, R.ctx, ctxOffset("memory_cap"));
;;   |     try e.cmp(T.b, T.a);
;;   |     try cg.bcond(.hi, fallback);
;;   |     try e.ldr(T.a, R.ctx, ctxOffset("memory_limit"));
;;   |     try e.cmp(T.b, T.a);
;;   |     try cg.bcond(.hi, fallback);
;;   |     try e.ldr(T.a, R.ctx, ctxOffset("memory_ptr"));
;;   |     try cg.cbz(T.a, fallback);
;;   |     try e.ldr(T.d, R.ctx, ctxOffset("memory_len"));
;;   |     try e.cmp(T.b, T.d);
;;   |     try cg.bcond(.ls, fallback);
;;   |     // Exact quadratic gas: (3 * nw + ((nw * nw) >> 9)) - memory_cost.
;;   |     // Guard `nw <= 0xFFFF_FFFF` so `nw * nw` never wraps 64-bit arithmetic in standalone runs.
;;   |     // On tight gas (`R.gas < delta`), fall back without mutating gas or memory so
;;   |     // the helper restores `rem_gas` and reports exact OOG semantics.
;;   |     try e.lsrImm(T.a, T.c, 32);
;;   |     try cg.cbnz(T.a, fallback);
;;   |     try e.mul(T.a, T.c, T.c);
;;   |     try e.lsrImm(T.a, T.a, 9);
;;   |     try e.add(T.a, T.a, T.c);
;;   |     try e.lslImm(T.c, T.c, 1);
;;   |     try e.add(T.c, T.a, T.c);
;;   |     try e.ldr(T.a, R.ctx, ctxOffset("memory_cost"));
;;   |     try e.sub(T.a, T.c, T.a);
;;   |     try e.cmp(R.gas, T.a);
;;   |     try cg.bcond(.lt, fallback);
;;   |     try e.sub(R.gas, R.gas, T.a);
;;   |     try e.str(T.c, R.ctx, ctxOffset("memory_cost"));
;;   |     try e.str(T.b, R.ctx, ctxOffset("memory_len"));
;;   |     try e.ldr(T.a, R.ctx, ctxOffset("memory_ptr"));
;;   |     try e.add(T.c, T.a, T.b);
;;   |     try e.add(T.a, T.a, T.d);
;;   |     cg.bind(zero_loop);
;;   |     try e.stp(zr, zr, T.a, 16, .post);
;;   |     try e.stp(zr, zr, T.a, 16, .post);
;;   |     try e.cmp(T.a, T.c);
;;   |     try cg.bcond(.lo, zero_loop);
;;   |     try cg.b(rejoin);
;;   |     cg.bind(fallback);
;;   | }
;; --- src/jit/x86_64_codegen.zig:1214 (emitMemFastGrow)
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
;;   |         try e.aluRI(.add, .rax, 63);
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
;;   |         try e.aluRR(.xor, .rax, .rax);
;;   |         self.bind(zero_loop);
;;   |         try e.store(.rcx, 0, .rax);
;;   |         try e.store(.rcx, 8, .rax);
;;   |         try e.store(.rcx, 16, .rax);
;;   |         try e.store(.rcx, 24, .rax);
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
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const offset Int)
(declare-const width Int)
(declare-const len64 Int)
(define-fun off64 () Int (mod offset 18446744073709551616))
(define-fun high_zero () Bool (< offset 18446744073709551616))
(define-fun jit_bounds_ok () Bool
  (and high_zero
       (ite (= width 1)
         (< off64 len64)
         (and (>= len64 width)
              (<= off64 (- len64 width))))))
(define-fun spec_bounds_ok () Bool
  (and (< offset 18446744073709551616)
       (<= (+ off64 width) len64)))

; emitMemFastGrow (ARM64 + x86-64) generalized offset rounding & gas delta
(declare-const mem_len Int)
(declare-const mem_limit Int)
(declare-const grow_off Int)
(define-fun nw () Int (div (+ grow_off 63) 32))
(define-fun new_len () Int (* nw 32))
(define-fun ow () Int (div mem_len 32))
(define-fun nw_sq () Int (* nw nw))
(define-fun jit_cost ((w Int)) Int (+ (+ (div (* w w) 512) w) (* 2 w)))
(define-fun spec_cost ((w Int)) Int (+ (* 3 w) (div (* w w) 512)))
(define-fun new_cost () Int (jit_cost nw))
(define-fun old_cost () Int (jit_cost ow))

;; ---- Hypotheses
; u256 offset, u32 width >= 1, u64 len64
(assert (and (<= 0 offset) (<= offset 115792089237316195423570985008687907853269984665640564039457584007913129639935) (<= 1 width) (<= width 4294967295) (<= 0 len64) (<= len64 18446744073709551615)))
; mem_len is 32-byte word aligned and <= mem_limit <= 64 GiB
(assert (and (<= 0 mem_len) (= (mod mem_len 32) 0) (<= mem_len mem_limit) (<= mem_limit 68719476736)))
; grow_off in [0, 0x10_0000] triggers expansion and new_len <= mem_limit
(assert (and (<= 0 grow_off) (<= grow_off 1048576) (> (+ grow_off 32) mem_len) (<= new_len mem_limit)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= jit_bounds_ok spec_bounds_ok)
     (> new_len mem_len)
     (>= new_len (+ grow_off 32))
     (< new_len (+ grow_off 64))
     (= (mod new_len 32) 0)
     (<= nw_sq 18446744073709551615)
     (<= new_cost 18446744073709551615)
     (= new_cost (spec_cost nw))
     (= old_cost (spec_cost ow))
     (>= new_cost old_cost)
     (= (- new_cost old_cost) (- (spec_cost nw) (spec_cost ow))))))
(check-sat)
(exit)
