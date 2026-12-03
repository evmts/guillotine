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
;; Notes   :
;;   This models capped requirements at a materialized stack entry. enterBlock and
;;   emitHeaderEntry pass those requirements to blockChecks. Continued virtual windows
;;   and carried loop edges can reuse prior checks; their adjustment is modeled separately.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/analysis.zig:362 (close)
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
;; --- src/jit/analysis.zig:354 (add)
;;   |     fn add(self: *Open, shape: Shape) void {
;;   |         self.count += 1;
;;   |         self.height -= shape.pops;
;;   |         self.lowest = @min(self.lowest, self.height);
;;   |         self.height += shape.pushes;
;;   |         self.highest = @max(self.highest, self.height);
;;   |     }
;; --- src/jit/codegen.zig:564 (emitBlock)
;;   |     fn emitBlock(self: *Codegen, index: usize) Error!void {
;;   |         const blocks = self.an.blocks.items;
;;   |         const block = blocks[index];
;;   |         try self.enterBlock(index);
;;   |         var pc: u32 = block.start_pc;
;;   |         var segment_ended = false;
;;   |         while (pc < block.end_pc) {
;;   |             if (segment_ended) try self.chargeGas(self.segmentGas(pc, block.end_pc));
;;   |             const instr = Instr.decode(self.code, self.kinds, pc);
;;   |             segment_ended = instr.kind.endsSegment();
;;   |             pc = try self.emitInstr(instr, block.end_pc);
;;   |         }
;;   |         if (!block.falls_through) return;
;;   |         if (index + 1 == blocks.len) {
;;   |             try self.vs.flush();
;;   |             return self.exitWith(.stop);
;;   |         }
;;   |         // A block that is not a JUMPDEST continues with this virtual stack.
;;   |         if (blocks[index + 1].is_dest) try self.leaveTo(index + 1, true);
;;   |     }
;; --- src/jit/codegen.zig:521 (enterBlock)
;;   |     fn enterBlock(self: *Codegen, index: usize) Error!void {
;;   |         const vs = &self.vs;
;;   |         const blocks = self.an.blocks.items;
;;   |         const block = blocks[index];
;;   |         if (block.carry > 0) {
;;   |             // Carried items exist: the edge that passes them had them in its
;;   |             // window. Only deeper items still need the underflow check.
;;   |             // Check overflow first so backedges with proven headroom can jump
;;   |             // directly to `carryCheckedLabel`.
;;   |             self.bind(self.carryLabel(index));
;;   |             if (block.max_growth > 0) {
;;   |                 try self.e.sub(T.a, R.sp, R.limit);
;;   |                 try self.cmpConst(T.a, @as(u64, block.max_growth) * 32);
;;   |                 try self.bcond(.lo, exit_overflow);
;;   |             }
;;   |             self.bind(self.carryCheckedLabel(index));
;;   |             try self.blockChecks(block, if (block.min_stack > block.carry) block.min_stack else 0, 0);
;;   |             self.checked_growth = block.max_growth;
;;   |             const body = try self.newLabel();
;;   |             self.bind(body);
;;   |             try self.headers.append(self.allocator, .{ .index = @intCast(index), .body = body });
;;   |             return vs.beginCarried(block.min_stack, block.carry);
;;   |         }
;;   |         self.bind(blockLabel(index));
;;   |         const continues = index > 0 and !block.is_dest and blocks[index - 1].falls_through;
;;   |         if (!continues or vs.len() > max_continued_window) {
;;   |             if (continues) try vs.flush();
;;   |             try self.blockChecks(block, block.min_stack, block.max_growth);
;;   |             self.checked_growth = block.max_growth;
;;   |             return vs.begin(block.min_stack);
;;   |         }
;;   |         // The window covers `depth` items at and below `R.sp` and its top is
;;   |         // `len - depth` items above `R.sp`.
;;   |         const len: i64 = @intCast(vs.len());
;;   |         const extra: u64 = @intCast(@max(0, @as(i64, block.min_stack) - len));
;;   |         const items = if (extra > 0) @as(u64, @intCast(vs.depth)) + extra else 0;
;;   |         const needed: i64 = @as(i64, block.max_growth) + len - vs.depth;
;;   |         const growth: i64 = if (needed <= self.checked_growth) 0 else needed;
;;   |         try self.blockChecks(block, items, growth);
;;   |         if (needed > self.checked_growth) self.checked_growth = needed;
;;   |         try vs.extend(extra);
;;   |     }
;; --- src/jit/codegen.zig:500 (blockChecks)
;;   |     fn blockChecks(self: *Codegen, block: analysis.Block, items: u64, growth: i64) Error!void {
;;   |         const e = &self.e;
;;   |         if (self.count_budget) {
;;   |             try self.subsConst(R.budget, block.count);
;;   |             try self.bcond(.lo, exit_budget);
;;   |         }
;;   |         try self.chargeGas(self.segmentGas(block.start_pc, block.end_pc));
;;   |         if (items > 0) {
;;   |             try e.sub(T.a, R.base, R.sp);
;;   |             try self.cmpConst(T.a, items * 32);
;;   |             try self.bcond(.lo, exit_underflow);
;;   |         }
;;   |         if (growth > 0) {
;;   |             try e.sub(T.a, R.sp, R.limit);
;;   |             try self.cmpConst(T.a, @as(u64, @intCast(growth)) * 32);
;;   |             try self.bcond(.lo, exit_overflow);
;;   |         }
;;   |     }
;; --- src/jit/codegen.zig:474 (emitHeaderEntry)
;;   |     fn emitHeaderEntry(self: *Codegen, header: HeaderEntry) Error!void {
;;   |         const block = self.an.blocks.items[header.index];
;;   |         self.bind(blockLabel(header.index));
;;   |         try self.blockChecks(block, block.min_stack, block.max_growth);
;;   |         for (0..block.carry) |position| {
;;   |             try self.vs.loadInto(vstack.carryRegs(position), 32 * @as(i32, @intCast(position)));
;;   |         }
;;   |         try self.b(header.body);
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
; codegen.zig blockChecks on materialized entry: compare base - sp with min_stack * 32
(define-fun nativeUnderflow () Bool
  (bvult (bvmul depth #x0000000000000020) (bvmul ((_ zero_extend 32) minStack) #x0000000000000020)))
; codegen.zig blockChecks on materialized entry: compare sp - limit with max_growth * 32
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
