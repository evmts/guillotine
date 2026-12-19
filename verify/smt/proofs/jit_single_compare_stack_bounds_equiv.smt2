;; ==========================================================================
;; Theorem : jit_single_compare_stack_bounds_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL valid EVM stack states (`base - limit == 32768`, `limit <= sp <= base`,
;;   `(sp - limit) % 32 == 0`) and ALL block requirements `items, growth in [0, 2048]`:
;;   the single-compare stack check in `src/jit/codegen.zig:emitStackChecks` and
;;   `src/jit/x86_64_codegen.zig:emitStackChecks` (using `used = base - sp`,
;;   `d = used -% items*32`, `d > (1024 - items - growth)*32` -> sign-bit disambiguation
;;   `d <s 0 ? underflow : overflow`) yields the EXACT same outcome `{ok=0, underflow=1, overflow=2}`
;;   as the two-check reference (`used < items*32 => underflow`, else `sp - limit < growth*32 => overflow`, else `ok`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/codegen.zig:723 (emitStackChecks)
;;   |     fn emitStackChecks(self: *Codegen, items: u64, growth: i64) Error!void {
;;   |         const e = &self.e;
;;   |         const g: u64 = if (growth > 0) @intCast(growth) else 0;
;;   |         if (items == 0 and g == 0) return;
;;   |         if (items > 0 and g > 0) {
;;   |             if (items + g > root.stack_capacity) {
;;   |                 if (items <= root.stack_capacity) {
;;   |                     try e.sub(T.a, R.base, R.sp);
;;   |                     try self.cmpConst(T.a, items * 32);
;;   |                     try self.bcond(.lo, exit_underflow);
;;   |                 } else {
;;   |                     return self.b(exit_underflow);
;;   |                 }
;;   |                 return self.b(exit_overflow);
;;   |             }
;;   |             try e.sub(T.a, R.base, R.sp);
;;   |             try self.subConstTo(T.a, T.a, items * 32);
;;   |             try self.cmpConst(T.a, (root.stack_capacity - items - g) * 32);
;;   |             try self.bcond(.hi, exit_stack_bounds);
;;   |             return;
;;   |         }
;;   |         if (items > 0) {
;;   |             if (items > root.stack_capacity) return self.b(exit_underflow);
;;   |             try e.sub(T.a, R.base, R.sp);
;;   |             try self.cmpConst(T.a, items * 32);
;;   |             try self.bcond(.lo, exit_underflow);
;;   |             return;
;;   |         }
;;   |         if (g > root.stack_capacity) return self.b(exit_overflow);
;;   |         try e.sub(T.a, R.base, R.sp);
;;   |         try self.cmpConst(T.a, (root.stack_capacity - g) * 32);
;;   |         try self.bcond(.hi, exit_overflow);
;;   |     }
;; --- src/jit/codegen.zig:760 (blockChecks)
;;   |     fn blockChecks(self: *Codegen, block: analysis.Block, items: u64, growth: i64) Error!void {
;;   |         if (self.count_budget) {
;;   |             try self.subsConst(R.budget, block.count);
;;   |             try self.bcond(.lo, exit_budget);
;;   |         }
;;   |         const seg: u64 = block.first_seg_gas;
;;   |         try self.chargeGas(seg);
;;   |         self.seg_remaining_gas = seg;
;;   |         try self.emitStackChecks(items, growth);
;;   |     }
;; --- src/jit/x86_64_codegen.zig:685 (emitStackChecks)
;;   |     fn emitStackChecks(self: *Codegen, items: u64, growth: i64) Error!void {
;;   |         const e = &self.e;
;;   |         const g: u64 = if (growth > 0) @intCast(growth) else 0;
;;   |         if (items == 0 and g == 0) return;
;;   |         if (items > 0 and g > 0) {
;;   |             if (items + g > root.stack_capacity) {
;;   |                 if (items <= root.stack_capacity) {
;;   |                     try e.load(.rax, R.ctx, ctxOffset("stack_base"));
;;   |                     try e.aluRR(.sub, .rax, R.sp);
;;   |                     try self.aluConst(.cmp, .rax, items * 32);
;;   |                     try self.jcc(.b, exit_underflow);
;;   |                 } else {
;;   |                     return self.jmp(exit_underflow);
;;   |                 }
;;   |                 return self.jmp(exit_overflow);
;;   |             }
;;   |             try e.load(.rax, R.ctx, ctxOffset("stack_base"));
;;   |             try e.aluRR(.sub, .rax, R.sp);
;;   |             try self.aluConst(.sub, .rax, items * 32);
;;   |             try self.aluConst(.cmp, .rax, (root.stack_capacity - items - g) * 32);
;;   |             try self.jcc(.a, exit_stack_bounds);
;;   |             return;
;;   |         }
;;   |         if (items > 0) {
;;   |             if (items > root.stack_capacity) return self.jmp(exit_underflow);
;;   |             try e.load(.rax, R.ctx, ctxOffset("stack_base"));
;;   |             try e.aluRR(.sub, .rax, R.sp);
;;   |             try self.aluConst(.cmp, .rax, items * 32);
;;   |             try self.jcc(.b, exit_underflow);
;;   |             return;
;;   |         }
;;   |         if (g > root.stack_capacity) return self.jmp(exit_overflow);
;;   |         try e.load(.rax, R.ctx, ctxOffset("stack_base"));
;;   |         try e.aluRR(.sub, .rax, R.sp);
;;   |         try self.aluConst(.cmp, .rax, (root.stack_capacity - g) * 32);
;;   |         try self.jcc(.a, exit_overflow);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const limit (_ BitVec 64))
(declare-const base (_ BitVec 64))
(declare-const sp (_ BitVec 64))
(declare-const items (_ BitVec 64))
(declare-const growth (_ BitVec 64))
(define-fun cap () (_ BitVec 64) #x0000000000000400)
(define-fun used () (_ BitVec 64) (bvsub base sp))
(define-fun avail () (_ BitVec 64) (bvsub sp limit))
(define-fun i_bytes () (_ BitVec 64) (bvmul items #x0000000000000020))
(define-fun g_bytes () (_ BitVec 64) (bvmul growth #x0000000000000020))
(define-fun ref_res () (_ BitVec 2)
  (ite (and (bvugt items #x0000000000000000) (bvult used i_bytes))
    #b01
    (ite (and (bvugt growth #x0000000000000000) (bvult avail g_bytes))
      #b10
      #b00)))
(define-fun d () (_ BitVec 64) (bvsub used i_bytes))
(define-fun rem_bytes () (_ BitVec 64) (bvmul (bvsub (bvsub cap items) growth) #x0000000000000020))
(define-fun opt_res () (_ BitVec 2)
  (ite (and (= items #x0000000000000000) (= growth #x0000000000000000))
    #b00
    (ite (and (bvugt items #x0000000000000000) (bvugt growth #x0000000000000000))
      (ite (bvugt (bvadd items growth) cap)
        (ite (bvule items cap)
          (ite (bvult used i_bytes) #b01 #b10)
          #b01)
        (ite (bvugt d rem_bytes)
          (ite (bvslt d #x0000000000000000) #b01 #b10)
          #b00))
      (ite (bvugt items #x0000000000000000)
        (ite (bvugt items cap) #b01 (ite (bvult used i_bytes) #b01 #b00))
        (ite (bvugt growth cap) #b10 (ite (bvugt used (bvmul (bvsub cap growth) #x0000000000000020)) #b10 #b00))))))

;; ---- Hypotheses
; limit + 32768 == base without wrap
(assert (and (bvule limit #xffffffffffff7fff) (= base (bvadd limit #x0000000000008000))))
; sp in [limit, base] and 32-byte aligned
(assert (and (bvule limit sp) (bvule sp base) (= ((_ extract 4 0) (bvsub sp limit)) #b00000)))
; items, growth <= 2048
(assert (and (bvule items #x0000000000000800) (bvule growth #x0000000000000800)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= opt_res ref_res)))
(check-sat)
(exit)
