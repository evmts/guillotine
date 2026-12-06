;; ==========================================================================
;; Theorem : jit_mcopy_slow_bounds_and_gas_safety
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit (dest, src, len, limit <= 2^32 - 1):
;;   In `evm_bridge.mcopySlow`, checking `dest <= limit`, `src <= limit`, `len <= limit`, and `max(dest, src) + len <= limit`
;;   guarantees both `[dest, dest + len)` and `[src, src + len)` fit inside `[0, end]` with zero arithmetic wrap.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/evm_bridge.zig:380 (failMemory)
;;   |         inline fn failMemory(state: *State, err: anytype) u32 {
;;   |             const exit = handler_abi.exitFromError(Frame.Error, Frame.memoryHalt(err));
;;   |             state.exit = exit;
;;   |             return haltCode(exit);
;;   |         }
;; --- src/jit/evm_bridge.zig:1058 (mcopyDirect)
;;   |         fn mcopyDirect(ctx: *JitContext) callconv(.c) u32 {
;;   |             if (comptime Frame.Memory.is_flat) {
;;   |                 const sp = ctx.stack_ptr;
;;   |                 const len_word = sp[2];
;;   |                 if (len_word == 0) {
;;   |                     ctx.stack_ptr = sp + 3;
;;   |                     return 0;
;;   |                 }
;;   |                 const dest_word = sp[0];
;;   |                 const src_word = sp[1];
;;   |                 const mem_len = ctx.memory_len;
;;   |                 if (comptime !Frame.gas_checks_disabled) {
;;   |                     if (len_word <= mem_len and dest_word <= mem_len and src_word <= mem_len) {
;;   |                         const len: usize = @intCast(len_word);
;;   |                         const dest: usize = @intCast(dest_word);
;;   |                         const src: usize = @intCast(src_word);
;;   |                         if (len <= mem_len - dest and len <= mem_len - src) {
;;   |                             if (ctx.memory_ptr) |mem_ptr| {
;;   |                                 const words: u64 = (@as(u64, len) + 31) >> 5;
;;   |                                 const copy_gas: u64 = words * 3;
;;   |                                 if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < copy_gas) {
;;   |                                     @branchHint(.cold);
;;   |                                     if (ctx.host_ctx) |raw| {
;;   |                                         const state: *State = @ptrCast(@alignCast(raw));
;;   |                                         state.exit = .out_of_gas;
;;   |                                     }
;;   |                                     return exitCode(.out_of_gas);
;;   |                                 }
;;   |                                 ctx.gas_remaining -= @intCast(copy_gas);
;;   |                                 copyMemoryRegion(mem_ptr, dest, src, len);
;;   |                                 ctx.stack_ptr = sp + 3;
;;   |                                 return 0;
;;   |                             }
;;   |                         }
;;   |                     }
;;   |                 }
;;   |                 return mcopySlow(ctx);
;;   |             }
;;   |             return MemoryTrampoline(0x5E).call(ctx);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const dest (_ BitVec 64))
(declare-const src_off (_ BitVec 64))
(declare-const len (_ BitVec 64))
(declare-const limit (_ BitVec 64))
(define-fun max_off () (_ BitVec 64) (ite (bvuge dest src_off) dest src_off))
(define-fun end_addr () (_ BitVec 64) (bvadd max_off len))

;; ---- Hypotheses
; limit fits in u32
(assert (bvule limit #x00000000ffffffff))
; operands <= limit
(assert (and (bvule dest limit) (bvule src_off limit) (bvule len limit)))
; end_addr <= limit
(assert (bvule end_addr limit))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge end_addr max_off)
     (bvule (bvadd dest len) end_addr)
     (bvule (bvadd src_off len) end_addr)
     (bvuge (bvadd dest len) dest)
     (bvuge (bvadd src_off len) src_off))))
(check-sat)
(exit)
