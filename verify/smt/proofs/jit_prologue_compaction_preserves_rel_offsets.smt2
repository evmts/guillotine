;; ==========================================================================
;; Theorem : jit_prologue_compaction_preserves_rel_offsets
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL prologue save flags `(k0, k1, k2)`, `start <= 1024`, and any pair of post-save
;;   code positions `at, target >= (start + 3) * 4` within `[0..16MiB]`:
;;   `Codegen.compactPrologueSaves` removes `removed = 3 - (k0 + k1 + k2)` words (`shift = removed * 4`),
;;   never underflows `at - shift` or `target - shift`, and preserves exact relative displacement
;;   `(target - shift) - (at - shift) == target - at`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/vstack.zig:259 (alloc)
;;   |     pub fn alloc(self: *VStack) Error!Reg {
;;   |         while (self.free == 0) try self.spillDeepest();
;;   |         // Prefer zero-spill-cost registers (`x0..x13`, `x23`) before touching `x25..x28`.
;;   |         const pool = self.free & preferred_mask;
;;   |         const avail = if (pool != 0) pool else self.free;
;;   |         // The lowest free register in `avail` at or after `next`, wrapping around.
;;   |         const from_next = avail & ~((@as(u32, 1) << @intCast(self.next)) - 1);
;;   |         const reg: u8 = @ctz(if (from_next != 0) from_next else avail);
;;   |         invariant.assert(self.refs[reg] == 0, "VStack alloc: free register has nonzero refcount");
;;   |         invariant.assert((self.alloc_mask_val & (@as(u32, 1) << @intCast(reg))) != 0, "VStack alloc: non-alloc reg");
;;   |         const bit = @as(u32, 1) << @intCast(reg);
;;   |         self.free &= ~bit;
;;   |         self.used_mask |= bit;
;;   |         self.refs[reg] = 1;
;;   |         self.next = (reg + 1) % 32;
;;   |         return @intCast(reg);
;;   |     }
;; --- src/jit/vstack.zig:196 (beginCarried)
;;   |     pub fn beginCarried(self: *VStack, min_stack: u16, carry: u8) Error!void {
;;   |         invariant.assert(carry <= min_stack, "VStack beginCarried: carry exceeds min_stack");
;;   |         invariant.assert(carry <= max_carry, "VStack beginCarried: carry exceeds max_carry");
;;   |         try self.begin(min_stack);
;;   |         for (0..carry) |position| {
;;   |             const limbs = carryRegs(position);
;;   |             for (limbs) |reg| {
;;   |                 const bit = @as(u32, 1) << @intCast(reg);
;;   |                 self.refs[reg] = 1;
;;   |                 self.free &= ~bit;
;;   |                 self.used_mask |= bit;
;;   |             }
;;   |             self.items.items[min_stack - 1 - position] = .{ .val = .{ .reg256 = limbs }, .synced = false };
;;   |         }
;;   |         self.first_reg = min_stack - carry;
;;   |     }
;; --- src/jit/codegen.zig:412 (prologue)
;;   |     fn prologue(self: *Codegen) Error!void {
;;   |         const e = &self.e;
;;   |         try e.stp(a64.fp, a64.lr, a64.sp, -frame_size, .pre);
;;   |         try e.movSp(a64.fp, a64.sp);
;;   |         try e.stp(19, 20, a64.sp, 16, .offset);
;;   |         try e.stp(21, 22, a64.sp, 32, .offset);
;;   |         try e.stp(23, 24, a64.sp, 48, .offset);
;;   |         self.prologue_save_start = @intCast(e.words.items.len);
;;   |         try e.str(R.budget, a64.sp, 64);
;;   |         try e.stp(26, 27, a64.sp, preserved_base, .offset);
;;   |         try e.str(28, a64.sp, preserved_base + 16);
;;   |         try e.mov(R.ctx, 0);
;;   |         try e.ldr(R.sp, R.ctx, ctxOffset("stack_ptr"));
;;   |         try e.ldr(R.base, R.ctx, ctxOffset("stack_base"));
;;   |         try e.ldr(R.gas, R.ctx, ctxOffset("gas_remaining"));
;;   |         try e.ldr(R.helpers, R.ctx, ctxOffset("helpers"));
;;   |         if (self.count_budget) try e.ldr(R.budget, R.ctx, ctxOffset("instruction_budget"));
;;   |         if (self.an.blocks.items.len > 0 and self.an.blocks.items[0].carry > 0) {
;;   |             try self.b(blockLabel(0));
;;   |         }
;;   |     }
;; --- src/jit/codegen.zig:434 (exits)
;;   |     fn exits(self: *Codegen) Error!void {
;;   |         const e = &self.e;
;;   |         const stubs = [_]struct { label: Label, code: ExitCode }{
;;   |             .{ .label = exit_oog, .code = .out_of_gas },
;;   |             .{ .label = exit_underflow, .code = .stack_underflow },
;;   |             .{ .label = exit_overflow, .code = .stack_overflow },
;;   |             .{ .label = exit_invalid_jump, .code = .invalid_jump },
;;   |             .{ .label = exit_invalid_opcode, .code = .invalid_opcode },
;;   |             .{ .label = exit_budget, .code = .fallback },
;;   |         };
;;   |         if ((self.used_exits & (@as(u16, 1) << @intCast(exit_stack_bounds))) != 0) {
;;   |             self.bind(exit_stack_bounds);
;;   |             try e.cmp(T.a, zr);
;;   |             try self.bcond(.lt, exit_underflow);
;;   |             try self.b(exit_overflow);
;;   |         }
;;   |         for (stubs) |stub| {
;;   |             if ((self.used_exits & (@as(u16, 1) << @intCast(stub.label))) == 0) continue;
;;   |             self.bind(stub.label);
;;   |             try e.movzW(0, @intCast(@backingInt(stub.code)));
;;   |             try e.movz(R.gas, 0, 0);
;;   |             try self.b(epilogue);
;;   |         }
;;   |         // Helper failures keep the helper's code in w0; all are exceptional.
;;   |         if ((self.used_exits & (@as(u16, 1) << @intCast(exit_helper_err))) != 0) {
;;   |             self.bind(exit_helper_err);
;;   |             try e.movz(R.gas, 0, 0);
;;   |         }
;;   | 
;;   |         self.bind(epilogue);
;;   |         try e.str(R.sp, R.ctx, ctxOffset("stack_ptr"));
;;   |         try e.str(R.gas, R.ctx, ctxOffset("gas_remaining"));
;;   |         try e.strW(0, R.ctx, ctxOffset("exit_code"));
;;   |         if (self.needsSave28()) try e.ldr(28, a64.sp, preserved_base + 16);
;;   |         if (self.needsSave26_27()) try e.ldp(26, 27, a64.sp, preserved_base, .offset);
;;   |         if (self.needsSave25()) try e.ldr(R.budget, a64.sp, 64);
;;   |         try e.ldp(23, 24, a64.sp, 48, .offset);
;;   |         try e.ldp(21, 22, a64.sp, 32, .offset);
;;   |         try e.ldp(19, 20, a64.sp, 16, .offset);
;;   |         try e.ldp(a64.fp, a64.lr, a64.sp, frame_size, .post);
;;   |         try e.ret();
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const k0 (_ BitVec 32))
(declare-const k1 (_ BitVec 32))
(declare-const k2 (_ BitVec 32))
(declare-const start (_ BitVec 32))
(declare-const at (_ BitVec 32))
(declare-const target (_ BitVec 32))
(define-fun kept () (_ BitVec 32) (bvadd (bvadd k0 k1) k2))
(define-fun removed () (_ BitVec 32) (bvsub #x00000003 kept))
(define-fun shift () (_ BitVec 32) (bvshl removed #x00000002))
(define-fun min_byte () (_ BitVec 32) (bvshl (bvadd start #x00000003) #x00000002))

;; ---- Hypotheses
; keep flags are 0 or 1
(assert (and (bvule k0 #x00000001) (bvule k1 #x00000001) (bvule k2 #x00000001)))
; start <= 1024
(assert (bvule start #x00000400))
; at/target after prologue saves and <= 16MiB
(assert (and (bvuge at min_byte) (bvule at #x01000000) (bvuge target min_byte) (bvule target #x01000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (bvule removed #x00000003)
     (bvuge at shift)
     (bvuge target shift)
     (= (bvsub (bvsub target shift) (bvsub at shift)) (bvsub target at)))))
(check-sat)
(exit)
