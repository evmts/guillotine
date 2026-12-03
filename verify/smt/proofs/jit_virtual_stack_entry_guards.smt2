;; ==========================================================================
;; Theorem : jit_virtual_stack_entry_guards
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For a valid incoming virtual stack window and previously checked free space,
;;   the continued-window underflow and overflow checks decide exactly like checking the
;;   logical stack. A carried edge can skip the overflow check only if the new block fits.
;;   A carried header can omit its underflow check when its carried values meet the need.
;; Notes   :
;;   The model assumes the incoming window and checked headroom invariants.
;;   It checks the guard arithmetic, not register transfers or the complete code generator.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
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
;; --- src/jit/codegen.zig:389 (carryTo)
;;   |     fn carryTo(self: *const Codegen, index: usize) u8 {
;;   |         const carry = self.an.blocks.items[index].carry;
;;   |         return if (self.vs.len() >= carry) carry else 0;
;;   |     }
;; --- src/jit/codegen.zig:396 (leaveTo)
;;   |     fn leaveTo(self: *Codegen, index: usize, adjacent: bool) Error!void {
;;   |         const carry = self.carryTo(index);
;;   |         const sp_growth: i64 = @as(i64, @intCast(self.vs.len())) - @as(i64, self.vs.depth);
;;   |         const skip_overflow = carry > 0 and !adjacent and
;;   |             self.checked_growth - sp_growth >= @as(i64, self.an.blocks.items[index].max_growth);
;;   |         try self.vs.transfer(carry);
;;   |         self.checked_growth = 0;
;;   |         if (carry > 0) {
;;   |             // A loop header starts with its register entry.
;;   |             if (!adjacent) try self.b(if (skip_overflow) self.carryCheckedLabel(index) else self.carryLabel(index));
;;   |             return;
;;   |         }
;;   |         if (!adjacent or self.an.blocks.items[index].carry > 0) try self.b(blockLabel(index));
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
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const physical Int)
(declare-const depth Int)
(declare-const len Int)
(declare-const checked Int)
(declare-const itemsMin Int)
(declare-const growthMax Int)
(declare-const carry Int)
(define-fun delta () Int (- len depth))
(define-fun logical () Int (+ physical delta))
(define-fun extra () Int (- itemsMin len))
(define-fun items () Int (ite (> extra 0) (+ depth extra) 0))
(define-fun needed () Int (+ growthMax delta))
(define-fun growth () Int (ite (<= needed checked) 0 needed))
(define-fun free () Int (- 1024 physical))
(define-fun skipOverflow () Bool (>= (- checked delta) growthMax))

;; ---- Hypotheses
; physical stack is in bounds
(assert (<= 0 physical 1024))
; the window covers existing stack items
(assert (and (<= 0 depth physical) (<= 0 len 1024)))
; logical stack is in bounds
(assert (<= 0 logical 1024))
; known headroom was checked at this physical top
(assert (<= 0 checked free))
; requirements are capped
(assert (and (<= 0 itemsMin 1025) (<= 0 growthMax 1025)))
; the edge supplies its carried values
(assert (<= 0 carry len))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (< physical items) (< logical itemsMin))
     (= (< free growth) (> (+ logical growthMax) 1024))
     (=> skipOverflow (<= (+ logical growthMax) 1024))
     (= (< logical (ite (> itemsMin carry) itemsMin 0)) (< logical itemsMin)))))
(check-sat)
(exit)
