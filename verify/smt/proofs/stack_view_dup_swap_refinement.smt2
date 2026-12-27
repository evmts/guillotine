;; ==========================================================================
;; Theorem : stack_view_dup_swap_refinement
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For any admissible DUP1..16 or SWAP1..16, materializing the register
;;   stack after the operation gives exactly the buffer produced by materializing
;;   first and using Stack's prevalidated operation. The incoming spill slot can
;;   hold any stale word, even for DUP1. Unused slots and the sentinel agree too.
;; Notes   :
;;   Assume valid word-aligned stack storage, spill as an exact u256 store,
;;   and entry height validated by the block planner. DUP decrements sp and SWAP
;;   leaves it unchanged in both models. Offsets are in words, with room to widen
;;   the u12 capacity and add the opcode depth without overflow.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/preprocessor/handler_abi.zig:299 (dup_n_unsafe)
;;   |             pub inline fn dup_n_unsafe(self: *StackView, n: u8) void {
;;   |                 const value = if (n == 1) self.tos else self.sp[n - 1];
;;   |                 self.push_unsafe(value);
;;   |             }
;; --- src/preprocessor/handler_abi.zig:263 (push_unsafe)
;;   |             pub inline fn push_unsafe(self: *StackView, value: Word) void {
;;   |                 spill(Word, &self.sp[0], self.tos);
;;   |                 self.sp -= 1;
;;   |                 self.tos = value;
;;   |             }
;; --- src/preprocessor/handler_abi.zig:304 (swap_n_unsafe)
;;   |             pub inline fn swap_n_unsafe(self: *StackView, n: u8) void {
;;   |                 const tmp = self.sp[n];
;;   |                 spill(Word, &self.sp[n], self.tos);
;;   |                 self.tos = tmp;
;;   |             }
;; --- src/preprocessor/handler_abi.zig:333 (flush)
;;   |         pub inline fn flush(frame: *FrameType, s: StackView, gas: Gas) void {
;;   |             spill(Word, &s.sp[0], s.tos);
;;   |             frame.stack.stack_ptr = s.sp;
;;   |             frame.gas_remaining = gas;
;;   |         }
;; --- src/preprocessor/handler_abi.zig:162 (spill)
;;   | pub inline fn spill(comptime Word: type, slot: *Word, value: Word) void {
;;   |     if (comptime (Word != u256 or builtin.cpu.arch.endian() != .little)) {
;;   |         slot.* = value;
;;   |         return;
;;   |     }
;;   |     const limbs = toLimbs(Word, value);
;;   |     if (comptime builtin.cpu.arch == .aarch64) {
;;   |         asm volatile (
;;   |             \\stp %[l0], %[l1], [%[p]]
;;   |             \\stp %[l2], %[l3], [%[p], #16]
;;   |             :
;;   |             : [l0] "r" (limbs[0]),
;;   |               [l1] "r" (limbs[1]),
;;   |               [l2] "r" (limbs[2]),
;;   |               [l3] "r" (limbs[3]),
;;   |               [p] "r" (slot),
;;   |             : .{ .memory = true });
;;   |         return;
;;   |     }
;;   |     const dst: *volatile [tos_limb_count]u64 = @ptrCast(slot);
;;   |     inline for (limbs, 0..) |limb, index| dst[index] = limb;
;;   | }
;; --- src/stack/stack.zig:216 (dup_n_unsafe)
;;   |         pub inline fn dup_n_unsafe(self: *Self, n: u8) void {
;;   |             self.assert(self.size_internal() >= n, "Insufficient stack items for dup_n_unsafe");
;;   |             self.assert(
;;   |                 @intFromPtr(self.stack_ptr) > @intFromPtr(self.stack_limit()),
;;   |                 "Stack overflow in dup_n_unsafe",
;;   |             );
;;   |             // In downward stack, nth-from-top is at index n-1
;;   |             const value = self.stack_ptr[n - 1];
;;   |             self.push_unsafe(value);
;;   |         }
;; --- src/stack/stack.zig:130 (push_unsafe)
;;   |         pub inline fn push_unsafe(self: *Self, value: WordType) void {
;;   |             @branchHint(.likely);
;;   |             self.assert(@intFromPtr(self.stack_ptr) > @intFromPtr(self.stack_limit()), "Stack overflow in push_unsafe");
;;   |             self.stack_ptr -= 1;
;;   |             self.stack_ptr[0] = value;
;;   |         }
;; --- src/stack/stack.zig:292 (swap_n_unsafe)
;;   |         pub inline fn swap_n_unsafe(self: *Self, n: u8) void {
;;   |             self.assert(self.size_internal() >= @as(usize, n) + 1, "Insufficient stack items for swap_n_unsafe");
;;   |             const tmp = self.stack_ptr[0];
;;   |             self.stack_ptr[0] = self.stack_ptr[n];
;;   |             self.stack_ptr[n] = tmp;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_ABV)
(define-sort Word () (_ BitVec 256))

(define-sort Index () (_ BitVec 16))
(define-sort Buffer () (Array Index Word))
(declare-const capacity (_ BitVec 12))
(declare-const sp Index)
(declare-const n Index)
(declare-const tos Word)
(declare-const incoming Buffer)
(define-fun cap () Index ((_ zero_extend 4) capacity))
(define-fun height () Index (bvsub cap sp))
(define-fun dupRead () Index (bvadd sp (bvsub n #x0001)))
(define-fun dupSp () Index (bvsub sp #x0001))
(define-fun other () Index (bvadd sp n))
; Native.StackView: old top lives in a register until spilled.
(define-fun dupTop () Word (ite (= n #x0001) tos (select incoming dupRead)))
(define-fun afterDup () Buffer (store incoming sp tos))
(define-fun afterSwap () Buffer (store incoming other tos))
(define-fun swapTop () Word (select incoming other))
; Stack: start with the register materialized by Native.flush.
(define-fun before () Buffer (store incoming sp tos))
(define-fun dupBuf () Buffer (store before dupSp (select before dupRead)))
(define-fun swapBuf () Buffer
  (store (store before sp (select before other)) other (select before sp)))

;; ---- Hypotheses
; valid nonempty stack
(assert (bvult sp cap))
; opcode operand
(assert (and (bvuge n #x0001) (bvule n #x0010)))
; depth does not exceed height
(assert (bvule n height))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  ; DUP needs one free slot. DUP1 uses the register instead of the stale spill.
  (=> (bvugt sp #x0000)
      (and (bvult dupSp sp) (bvult dupRead cap)
           (= (store afterDup dupSp dupTop) dupBuf)))
  ; SWAP needs one additional item.
  (=> (bvult n height)
      (and (bvult sp other) (bvult other cap)
           (= (store afterSwap sp swapTop) swapBuf))))))
(check-sat)
(exit)
