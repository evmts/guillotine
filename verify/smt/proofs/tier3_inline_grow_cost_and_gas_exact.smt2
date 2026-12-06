;; ==========================================================================
;; Theorem : tier3_inline_grow_cost_and_gas_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL offsets `offset < 2^32`, access sizes `size in {1, 32}`, 32-byte-aligned
;;   `old_len < new_len <= old_len + 4096` where `nw = (offset + size + 31) >> 5` and
;;   `new_len = nw << 5`, and `old_cost <= new_cost`:
;;   1) `nw < 2^28`, so `nw * nw < 2^56 < 2^64` (zero u64 wrap) and
;;      `new_cost = 3 * nw + (nw * nw) / 512 < 2^46 < 2^63` (zero i64 wrap) and equals exact
;;      Yellow Paper memory cost;
;;   2) signed `gas_now >= new_cost - old_cost` implies `gas_now >= 0` (preserving deferred-gas
;;      soundness) and `gas_now - (new_cost - old_cost) >= 0`;
;;   3) `(new_len - old_len)` is a positive multiple of 32 in `[32, 4096]`, so the 32-byte zero
;;      loop terminates in `1..128` iterations.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/tier3/emit_outline.zig:192 (buildGrowMemory)
;;   | fn buildGrowMemory(ir: *const Ir, function: Value) void {
;;   |     const b = ir.b;
;;   |     const ctx = param(function, 0);
;;   |     const offset = param(function, 1);
;;   |     const size = param(function, 2);
;;   |     const gas_now = param(function, 3);
;;   |     const small = ir.icmp(.ult, offset, ir.word(1 << 32));
;;   |     const low = c.LLVMBuildTrunc(b, offset, ir.i64, "");
;;   |     const end = c.LLVMBuildAdd(b, low, size, "");
;;   |     const nw = c.LLVMBuildLShr(b, c.LLVMBuildAdd(b, end, ir.int(ir.i64, 31), ""), ir.int(ir.i64, 5), "");
;;   |     const new_len = c.LLVMBuildShl(b, nw, ir.int(ir.i64, 5), "");
;;   |     const helpers = ir.load(ir.ptr, ctxField(ir, ctx, "helpers"), 8, .context);
;;   |     const resize = ir.load(ir.ptr, ir.bytePtr(helpers, @offsetOf(root.RuntimeHelpers, "memory_resize")), 8, .table);
;;   |     const no_hook = ir.icmp(.eq, c.LLVMBuildPtrToInt(b, resize, ir.i64, ""), ir.int(ir.i64, 0));
;;   |     const old_len = ir.load(ir.i64, ctxField(ir, ctx, "memory_len"), 8, .context);
;;   |     const cap = ir.load(ir.i64, ctxField(ir, ctx, "memory_cap"), 8, .context);
;;   |     const lim = ir.load(ir.i64, ctxField(ir, ctx, "memory_limit"), 8, .frame_const);
;;   |     const mem_ptr = ir.load(ir.ptr, ctxField(ir, ctx, "memory_ptr"), 8, .context);
;;   |     const quad = c.LLVMBuildLShr(b, c.LLVMBuildMul(b, nw, nw, ""), ir.int(ir.i64, 9), "");
;;   |     const new_cost = c.LLVMBuildAdd(b, c.LLVMBuildMul(b, nw, ir.int(ir.i64, 3), ""), quad, "");
;;   |     const old_cost = ir.load(ir.i64, ctxField(ir, ctx, "memory_cost"), 8, .context);
;;   |     const delta_gas = c.LLVMBuildSub(b, new_cost, old_cost, "");
;;   |     var ok = c.LLVMBuildAnd(b, small, no_hook, "");
;;   |     for ([_]Value{
;;   |         ir.icmp(.ule, new_len, cap),
;;   |         ir.icmp(.ule, new_len, lim),
;;   |         ir.icmp(.ugt, new_len, old_len),
;;   |         ir.icmp(.ule, c.LLVMBuildSub(b, new_len, old_len, ""), ir.int(ir.i64, inline_grow_max_bytes)),
;;   |         ir.icmp(.ne, c.LLVMBuildPtrToInt(b, mem_ptr, ir.i64, ""), ir.int(ir.i64, 0)),
;;   |         ir.icmp(.uge, new_cost, old_cost),
;;   |         ir.icmp(.sge, gas_now, delta_gas),
;;   |     }) |cond| ok = c.LLVMBuildAnd(b, ok, cond, "");
;;   |     const grow = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "grow");
;;   |     const zero_loop = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "zero");
;;   |     const done = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "done");
;;   |     const bail = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "bail");
;;   |     ir.condBr(ok, grow, bail, .likely);
;;   | 
;;   |     ir.at(grow);
;;   |     ir.store(new_cost, ctxField(ir, ctx, "memory_cost"), 8, .context);
;;   |     ir.store(new_len, ctxField(ir, ctx, "memory_len"), 8, .context);
;;   |     ir.br(zero_loop);
;;   | 
;;   |     ir.at(zero_loop);
;;   |     const cur = ir.phi(ir.i64);
;;   |     ir.incoming(cur, old_len, grow);
;;   |     ir.store(ir.word(0), ir.bytePtrAt(mem_ptr, cur), 1, .memory);
;;   |     const next = c.LLVMBuildAdd(b, cur, ir.int(ir.i64, 32), "");
;;   |     ir.incoming(cur, next, zero_loop);
;;   |     ir.condBr(ir.icmp(.ult, next, new_len), zero_loop, done, .likely);
;;   | 
;;   |     ir.at(done);
;;   |     _ = c.LLVMBuildRet(b, c.LLVMBuildSub(b, gas_now, delta_gas, ""));
;;   | 
;;   |     ir.at(bail);
;;   |     _ = c.LLVMBuildRet(b, c.LLVMConstAllOnes(ir.i64));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const offset Int)
(declare-const size Int)
(declare-const old_words Int)
(declare-const old_cost Int)
(declare-const gas_now Int)
(define-fun end_pos () Int (+ offset size))
(define-fun nw () Int (div (+ end_pos 31) 32))
(define-fun new_len () Int (* nw 32))
(define-fun old_len () Int (* old_words 32))
(define-fun new_cost () Int (+ (* 3 nw) (div (* nw nw) 512)))
(define-fun delta_gas () Int (- new_cost old_cost))
(define-fun span () Int (- new_len old_len))

;; ---- Hypotheses
; 0 <= offset < 2^32
(assert (and (<= 0 offset) (< offset 4294967296)))
; size in {1, 32}
(assert (or (= size 1) (= size 32)))
; old_words >= 0 and new_len > old_len
(assert (and (<= 0 old_words) (> new_len old_len)))
; span <= 4096
(assert (<= span 4096))
; 0 <= old_cost <= new_cost
(assert (and (<= 0 old_cost) (<= old_cost new_cost)))
; gas_now >= delta_gas and fits signed i64
(assert (and (>= gas_now delta_gas) (< gas_now 9223372036854775808)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (< nw 268435456)
     (< (* nw nw) 18446744073709551616)
     (<= 0 new_cost)
     (< new_cost 9223372036854775808)
     (>= gas_now 0)
     (>= (- gas_now delta_gas) 0)
     (= (mod span 32) 0)
     (>= (div span 32) 1)
     (<= (div span 32) 128))))
(check-sat)
(exit)
