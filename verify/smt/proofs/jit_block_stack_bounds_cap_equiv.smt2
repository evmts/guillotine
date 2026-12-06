;; ==========================================================================
;; Theorem : jit_block_stack_bounds_cap_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   A block's stack needs are stored in u16 after capping at stack_capacity + 1. For ALL
;;   running minima `lowest` and maxima `highest` a block of at most 24576 instructions can
;;   produce, and ALL stack heights depth <= 1024:
;;     (1) both capped values are non-negative and fit u16, so `@intCast` is lossless,
;;     (2) the native underflow check `(base - sp) < min_stack * 32` fires exactly when the
;;         block pops below the stack: depth < -lowest,
;;     (3) the native overflow check `(sp - limit) < max_growth * 32` fires exactly when the
;;         block grows past the stack: depth + highest > 1024,
;;   so capping changes no outcome, and the u64 products by 32 cannot wrap.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/analysis.zig:512 (close)
;;   |     fn close(self: Open, end_pc: usize, falls_through: bool) Block {
;;   |         const cap = root.stack_capacity + 1;
;;   |         const min_stack: u16 = @intCast(@min(-self.lowest, cap));
;;   |         return .{
;;   |             .start_pc = self.start_pc,
;;   |             .end_pc = @intCast(end_pc),
;;   |             .count = self.count,
;;   |             .min_stack = min_stack,
;;   |             .max_growth = @intCast(@min(self.highest, cap)),
;;   |             .is_dest = self.is_dest,
;;   |             .falls_through = falls_through,
;;   |             .carry = if (self.loop) carryOf(min_stack) else 0,
;;   |         };
;;   |     }
;; --- src/jit/analysis.zig:504 (add)
;;   |     fn add(self: *Open, shape: Shape) void {
;;   |         self.count += 1;
;;   |         self.height -= shape.pops;
;;   |         self.lowest = @min(self.lowest, self.height);
;;   |         self.height += shape.pushes;
;;   |         self.highest = @max(self.highest, self.height);
;;   |     }
;; --- src/jit/codegen.zig:677 (emitBlock)
;;   |     fn emitBlock(self: *Codegen, index: usize) Error!void {
;;   |         const blocks = self.an.blocks.items;
;;   |         const block = blocks[index];
;;   |         self.cur_block_idx = index;
;;   |         self.inverted_cold_skip = false;
;;   |         self.extra_seg_cursor = block.extra_seg_start;
;;   |         try self.enterBlock(index);
;;   |         var pc: u32 = block.start_pc;
;;   |         var segment_ended = false;
;;   |         while (pc < block.end_pc) {
;;   |             if (segment_ended) {
;;   |                 const seg: u64 = self.an.extra_seg_gas.items[self.extra_seg_cursor];
;;   |                 self.extra_seg_cursor += 1;
;;   |                 try self.chargeGas(seg);
;;   |                 self.seg_remaining_gas = seg;
;;   |             }
;;   |             const instr = Instr.decode(self.code, self.kinds, pc);
;;   |             self.seg_remaining_gas -= instr.shape().gas;
;;   |             segment_ended = instr.kind.endsSegment();
;;   |             const next_pc = try self.emitInstr(instr, block.end_pc);
;;   |             var skipped = instr.next();
;;   |             while (skipped < next_pc and skipped < block.end_pc) {
;;   |                 const skipped_instr = Instr.decode(self.code, self.kinds, skipped);
;;   |                 self.seg_remaining_gas -= skipped_instr.shape().gas;
;;   |                 skipped = skipped_instr.next();
;;   |             }
;;   |             pc = next_pc;
;;   |         }
;;   |         if (!block.falls_through) return;
;;   |         if (self.inverted_cold_skip) return;
;;   |         if (index + 1 == blocks.len) {
;;   |             try self.vs.flush();
;;   |             return self.exitWith(.stop);
;;   |         }
;;   |         if (blocks[index + 1].is_cold) {
;;   |             try self.vs.flush();
;;   |             self.checked_growth = 0;
;;   |             self.checked_items = 0;
;;   |             return self.b(blockLabel(index + 1));
;;   |         }
;;   |         // A block that is not a JUMPDEST continues with this virtual stack.
;;   |         if (blocks[index + 1].is_dest) try self.leaveTo(index + 1, true);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const lowest (_ BitVec 32))
(declare-const highest (_ BitVec 32))
(declare-const depth (_ BitVec 64))
(define-fun cap () (_ BitVec 32) #x00000401)
; analysis.zig Open.close: @min(-self.lowest, cap) and @min(self.highest, cap)
(define-fun minStack () (_ BitVec 32) (let ((need (bvneg lowest))) (ite (bvslt need cap) need cap)))
(define-fun maxGrowth () (_ BitVec 32) (ite (bvslt highest cap) highest cap))
; codegen.zig emitBlock: sub x9, base, sp ; cmp x9, #(min_stack * 32) ; b.lo underflow
(define-fun nativeUnderflow () Bool
  (bvult (bvmul depth #x0000000000000020) (bvmul ((_ zero_extend 32) minStack) #x0000000000000020)))
; codegen.zig emitBlock: sub x9, sp, limit ; cmp x9, #(max_growth * 32) ; b.lo overflow
(define-fun free () (_ BitVec 64) (bvsub #x0000000000000400 depth))
(define-fun nativeOverflow () Bool
  (bvult (bvmul free #x0000000000000020) (bvmul ((_ zero_extend 32) maxGrowth) #x0000000000000020)))

;; ---- Hypotheses
; Open.add keeps lowest <= 0 (it starts at 0 and only takes minima)
(assert (bvsle lowest #x00000000))
; at most 24576 instructions, each popping at most 17 items
(assert (bvsge lowest (bvneg #x00066000)))
; Open.add keeps highest >= 0 (it starts at 0 and only takes maxima)
(assert (bvsge highest #x00000000))
; at most 24576 instructions, each pushing at most 17 items
(assert (bvsle highest #x00066000))
; RunGuard.validate: the stack holds at most 1024 items
(assert (bvule depth #x0000000000000400))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvsge minStack #x00000000) (bvule minStack #x0000ffff)
     (bvsge maxGrowth #x00000000) (bvule maxGrowth #x0000ffff)
     (= nativeUnderflow (bvult depth ((_ zero_extend 32) (bvneg lowest))))
     (= nativeOverflow (bvult free ((_ zero_extend 32) highest))))))
(check-sat)
(exit)
