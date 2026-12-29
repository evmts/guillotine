;; ==========================================================================
;; Theorem : jit_inline_return_bounds_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (offset, size) and 64-bit `memory_len`:
;;   the inline `RETURN`/`REVERT` fast-path guard in `src/jit/codegen.zig:emitReturn` and
;;   `src/jit/x86_64_codegen.zig:emitReturn` (branching on `size == 0` first, then checking
;;   high limbs zero, `memory_len >= size_lo`, and `offset_lo <= memory_len - size_lo`)
;;   is bit-exact equivalent to:
;;     `size == 0` OR (`offset + size <= memory_len` in exact 257-bit arithmetic),
;;   with zero u64 wraparound and zero false positives when `offset` is huge and `size == 0`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/codegen.zig:1102 (emitReturn)
;;   |     fn emitReturn(self: *Codegen, revert: bool) Error!void {
;;   |         comptime {
;;   |             if (ctxOffset("output_len") != ctxOffset("output_offset") + 8) {
;;   |                 @compileError("output_offset/output_len must be adjacent");
;;   |             }
;;   |         }
;;   |         const vs = &self.vs;
;;   |         const e = &self.e;
;;   |         const exit_code: ExitCode = if (revert) .revert else .return_ok;
;;   |         if (!self.inline_return) {
;;   |             try vs.flush();
;;   |             self.checked_growth = 0;
;;   |             return self.emitReturnSlow(revert, exit_code);
;;   |         }
;;   |         if (vs.peek(1)) |sz_val| {
;;   |             if (sz_val == .const_u256 and sz_val.const_u256 == 0) {
;;   |                 vs.releaseVal(try self.popVal());
;;   |                 vs.releaseVal(try self.popVal());
;;   |                 try vs.flush();
;;   |                 try e.stp(zr, zr, R.ctx, @intCast(ctxOffset("output_offset")), .offset);
;;   |                 return self.exitWith(exit_code);
;;   |             }
;;   |             if (vs.peek(0)) |off_val| {
;;   |                 if (off_val == .const_u256 and sz_val == .const_u256 and
;;   |                     off_val.const_u256 <= std.math.maxInt(u32) and
;;   |                     sz_val.const_u256 <= std.math.maxInt(u32) and
;;   |                     @as(u64, @intCast(off_val.const_u256)) + @as(u64, @intCast(sz_val.const_u256)) <= self.known_mem_bound)
;;   |                 {
;;   |                     const off_u: u64 = @intCast(off_val.const_u256);
;;   |                     const sz_u: u64 = @intCast(sz_val.const_u256);
;;   |                     vs.releaseVal(try self.popVal());
;;   |                     vs.releaseVal(try self.popVal());
;;   |                     try vs.flush();
;;   |                     if (off_u == 0) try e.mov(T.a, zr) else try e.movImm64(T.a, off_u);
;;   |                     try e.movImm64(T.b, sz_u);
;;   |                     try e.stp(T.a, T.b, R.ctx, @intCast(ctxOffset("output_offset")), .offset);
;;   |                     return self.exitWith(exit_code);
;;   |                 }
;;   |             }
;;   |         }
;;   |         try vs.flush();
;;   |         self.checked_growth = 0;
;;   |         const slow = try self.newLabel();
;;   |         const zero_out = try self.newLabel();
;;   |         try e.ldp(T.a, T.b, R.sp, 40, .offset);
;;   |         try e.ldr(T.c, R.sp, 56);
;;   |         try e.orr(T.a, T.a, T.b);
;;   |         try e.orr(T.a, T.a, T.c);
;;   |         try self.cbnz(T.a, slow);
;;   |         try e.ldr(T.b, R.sp, 32);
;;   |         try self.cbz(T.b, zero_out);
;;   |         try e.ldp(T.a, T.c, R.sp, 8, .offset);
;;   |         try e.ldr(T.d, R.sp, 24);
;;   |         try e.orr(T.a, T.a, T.c);
;;   |         try e.orr(T.a, T.a, T.d);
;;   |         try self.cbnz(T.a, slow);
;;   |         try e.ldr(T.a, R.sp, 0);
;;   |         try e.ldr(T.c, R.ctx, ctxOffset("memory_len"));
;;   |         try e.subs(T.c, T.c, T.b);
;;   |         try self.bcond(.lo, slow);
;;   |         try e.cmp(T.a, T.c);
;;   |         try self.bcond(.hi, slow);
;;   |         try e.stp(T.a, T.b, R.ctx, @intCast(ctxOffset("output_offset")), .offset);
;;   |         try e.addImm(R.sp, R.sp, 64);
;;   |         try self.exitWith(exit_code);
;;   |         self.bind(zero_out);
;;   |         try e.stp(zr, zr, R.ctx, @intCast(ctxOffset("output_offset")), .offset);
;;   |         try e.addImm(R.sp, R.sp, 64);
;;   |         try self.exitWith(exit_code);
;;   |         self.bind(slow);
;;   |         return self.emitReturnSlow(revert, exit_code);
;;   |     }
;; --- src/jit/x86_64_codegen.zig:1231 (emitReturn)
;;   |     fn emitReturn(self: *Codegen, revert: bool) Error!void {
;;   |         const st = &self.st;
;;   |         const e = &self.e;
;;   |         const exit_code: ExitCode = if (revert) .revert else .return_ok;
;;   |         if (!self.inline_return) {
;;   |             try st.flush();
;;   |             try st.sync();
;;   |             try self.ctxCallBody(helperOffset("ret"), @intFromBool(revert));
;;   |             return self.exitWith(exit_code);
;;   |         }
;;   |         if (try st.known(1)) |sz| {
;;   |             if (sz == 0) {
;;   |                 try st.drop(2);
;;   |                 try st.flush();
;;   |                 try st.sync();
;;   |                 try e.storeImm32(R.ctx, ctxOffset("output_offset"), 0);
;;   |                 try e.storeImm32(R.ctx, ctxOffset("output_len"), 0);
;;   |                 return self.exitWith(exit_code);
;;   |             }
;;   |             if (try st.known(0)) |off| {
;;   |                 if (off <= std.math.maxInt(u32) and sz <= std.math.maxInt(u32) and
;;   |                     @as(u64, @intCast(off)) + @as(u64, @intCast(sz)) <= self.known_mem_bound)
;;   |                 {
;;   |                     try st.drop(2);
;;   |                     try st.flush();
;;   |                     try st.sync();
;;   |                     try self.storeCtxU64(ctxOffset("output_offset"), @intCast(off));
;;   |                     try self.storeCtxU64(ctxOffset("output_len"), @intCast(sz));
;;   |                     return self.exitWith(exit_code);
;;   |                 }
;;   |             }
;;   |         }
;;   |         try st.flush();
;;   |         try st.sync();
;;   |         const slow = try self.newLabel();
;;   |         const zero_out = try self.newLabel();
;;   |         try e.load(.rax, R.sp, 40);
;;   |         try e.aluRM(.@"or", .rax, R.sp, 48);
;;   |         try e.aluRM(.@"or", .rax, R.sp, 56);
;;   |         try self.jcc(.ne, slow);
;;   |         try e.load(.rdx, R.sp, 32); // rdx = size
;;   |         try e.testRR(.rdx, .rdx);
;;   |         try self.jcc(.e, zero_out);
;;   |         try e.load(.rax, R.sp, 8);
;;   |         try e.aluRM(.@"or", .rax, R.sp, 16);
;;   |         try e.aluRM(.@"or", .rax, R.sp, 24);
;;   |         try self.jcc(.ne, slow);
;;   |         try e.load(.rax, R.sp, 0); // rax = off
;;   |         try e.load(.rcx, R.ctx, ctxOffset("memory_len"));
;;   |         try e.aluRR(.sub, .rcx, .rdx);
;;   |         try self.jcc(.b, slow);
;;   |         try e.aluRR(.cmp, .rax, .rcx);
;;   |         try self.jcc(.a, slow);
;;   |         try e.store(R.ctx, ctxOffset("output_offset"), .rax);
;;   |         try e.store(R.ctx, ctxOffset("output_len"), .rdx);
;;   |         try e.lea(R.sp, R.sp, 64);
;;   |         try self.exitWith(exit_code);
;;   |         self.bind(zero_out);
;;   |         try e.storeImm32(R.ctx, ctxOffset("output_offset"), 0);
;;   |         try e.storeImm32(R.ctx, ctxOffset("output_len"), 0);
;;   |         try e.lea(R.sp, R.sp, 64);
;;   |         try self.exitWith(exit_code);
;;   |         self.bind(slow);
;;   |         try self.ctxCallBody(helperOffset("ret"), @intFromBool(revert));
;;   |         try self.exitWith(exit_code);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const o0 (_ BitVec 64))
(declare-const o1 (_ BitVec 64))
(declare-const o2 (_ BitVec 64))
(declare-const o3 (_ BitVec 64))
(declare-const s0 (_ BitVec 64))
(declare-const s1 (_ BitVec 64))
(declare-const s2 (_ BitVec 64))
(declare-const s3 (_ BitVec 64))
(declare-const mem_len (_ BitVec 64))
(define-fun z64 () (_ BitVec 64) #x0000000000000000)
(define-fun off () Word (concat o3 o2 o1 o0))
(define-fun sz () Word (concat s3 s2 s1 s0))
(define-fun sz_hi_zero () Bool (= (bvor s1 (bvor s2 s3)) z64))
(define-fun off_hi_zero () Bool (= (bvor o1 (bvor o2 o3)) z64))
(define-fun fast_zero_out () Bool (and sz_hi_zero (= s0 z64)))
(define-fun fast_in_bounds () Bool
  (and sz_hi_zero (not (= s0 z64))
       off_hi_zero
       (bvuge mem_len s0)
       (bvule o0 (bvsub mem_len s0))))
(define-fun fast_takes_inline () Bool (or fast_zero_out fast_in_bounds))
(define-fun spec_zero_out () Bool (= sz #x0000000000000000000000000000000000000000000000000000000000000000))
(define-fun off257 () (_ BitVec 257) ((_ zero_extend 1) off))
(define-fun sz257 () (_ BitVec 257) ((_ zero_extend 1) sz))
(define-fun mem257 () (_ BitVec 257) ((_ zero_extend 193) mem_len))
(define-fun spec_inline () Bool (or spec_zero_out (bvule (bvadd off257 sz257) mem257)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= fast_zero_out spec_zero_out)
     (= fast_takes_inline spec_inline))))
(check-sat)
(exit)
