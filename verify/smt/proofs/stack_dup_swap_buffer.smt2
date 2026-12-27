;; ==========================================================================
;; Theorem : stack_dup_swap_buffer
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For every u12 capacity, valid stack pointer, byte operand and buffer of
;;   u256 words, checked DUPn and SWAPn implement a bottom-indexed sequence model.
;;   A failed check preserves the pointer and every slot, including unused space
;;   and the sentinel. A successful DUP writes one new top. A successful SWAP
;;   exchanges exactly the indicated slots. All accessed slots are below capacity.
;; Notes   :
;;   Model aligned, live pointers as word offsets from the start of one
;;   buffer. SWAP leaves sp alone. As in stack_checked_dup_swap_index, widen n before
;;   arithmetic. Sixteen bits suffice for all in-domain sums (4095 + 255). Array reads
;;   outside the active range in unselected ite arms do not model actual accesses.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:588 (checkedDupIndex)
;;   | pub inline fn checkedDupIndex(n: u8, height: usize) ?usize {
;;   |     if (n == 0) return null;
;;   |     const depth: usize = n;
;;   |     if (depth > height) return null;
;;   |     return depth - 1;
;;   | }
;; --- src/core/verified_ops.zig:599 (checkedSwapIndex)
;;   | pub inline fn checkedSwapIndex(n: u8, height: usize) ?usize {
;;   |     if (n == 0) return null;
;;   |     const depth: usize = n;
;;   |     if (depth >= height) return null;
;;   |     return depth;
;;   | }
;; --- src/stack/stack.zig:350 (size_internal)
;;   |         inline fn size_internal(self: *const Self) usize {
;;   |             self.assert(@intFromPtr(self.stack_ptr) <= @intFromPtr(self.stack_base()), "Stack: sp above base");
;;   |             self.assert(@intFromPtr(self.stack_ptr) >= @intFromPtr(self.stack_limit()), "Stack: sp below limit");
;;   |             const bytes_used = @intFromPtr(self.stack_base()) - @intFromPtr(self.stack_ptr);
;;   |             return bytes_used / @sizeOf(WordType);
;;   |         }
;; --- src/stack/stack.zig:200 (dup_n)
;;   |         pub fn dup_n(self: *Self, n: u8) Error!void {
;;   |             const index = verified_ops.checkedDupIndex(n, self.size_internal()) orelse {
;;   |                 @branchHint(.cold);
;;   |                 return Error.StackUnderflow;
;;   |             };
;;   |             // Check if we have room for one more
;;   |             if (@intFromPtr(self.stack_ptr) <= @intFromPtr(self.stack_limit())) {
;;   |                 @branchHint(.cold);
;;   |                 return Error.StackOverflow;
;;   |             }
;;   |             self.assert(index < self.size_internal(), "Stack.dup_n: checked index exceeds stack size");
;;   |             const value = self.stack_ptr[index];
;;   |             self.push_unsafe(value);
;;   |         }
;; --- src/stack/stack.zig:130 (push_unsafe)
;;   |         pub inline fn push_unsafe(self: *Self, value: WordType) void {
;;   |             @branchHint(.likely);
;;   |             self.assert(@intFromPtr(self.stack_ptr) > @intFromPtr(self.stack_limit()), "Stack overflow in push_unsafe");
;;   |             self.stack_ptr -= 1;
;;   |             self.stack_ptr[0] = value;
;;   |         }
;; --- src/stack/stack.zig:282 (swap_n)
;;   |         pub fn swap_n(self: *Self, n: u8) Error!void {
;;   |             const index = verified_ops.checkedSwapIndex(n, self.size_internal()) orelse {
;;   |                 @branchHint(.cold);
;;   |                 return Error.StackUnderflow;
;;   |             };
;;   |             self.assert(index > 0 and index < self.size_internal(), "Stack.swap_n: checked index out of bounds");
;;   |             std.mem.swap(WordType, &self.stack_ptr[0], &self.stack_ptr[index]);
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
(declare-const operand (_ BitVec 8))
(declare-const slot Index)
(declare-const before Buffer)
(define-fun cap () Index ((_ zero_extend 4) capacity))
(define-fun n () Index ((_ zero_extend 8) operand))
(define-fun height () Index (bvsub cap sp))
; Downward-growing implementation. Check the operand before checking room.
(define-fun dupUnder () Bool (or (= n #x0000) (bvugt n height)))
(define-fun dupOver () Bool (and (not dupUnder) (= sp #x0000)))
(define-fun dupOk () Bool (not (or dupUnder dupOver)))
(define-fun dupRead () Index (bvadd sp (bvsub n #x0001)))
(define-fun dupSp () Index (ite dupOk (bvsub sp #x0001) sp))
(define-fun dupBuf () Buffer
  (ite dupOk (store before dupSp (select before dupRead)) before))
(define-fun swapOk () Bool (and (distinct n #x0000) (bvult n height)))
(define-fun target () Index (bvadd sp n))
(define-fun swapBuf () Buffer
  (ite swapOk (store (store before sp (select before target)) target (select before sp)) before))
; Specification: one-based rank from the bottom. Rank 0 is the sentinel.
(define-fun rank () Index (bvsub cap slot))
(define-fun item ((r Index)) Word (select before (bvsub cap r)))
(define-fun existsNth () Bool (and (bvuge n #x0001) (bvule n height)))
(define-fun nextHeight () Index (bvadd height #x0001))
(define-fun canDup () Bool (and existsNth (bvule nextHeight cap)))
(define-fun canSwap () Bool (and (bvuge n #x0001) (bvule (bvadd n #x0001) height)))
(define-fun other () Index (bvsub height n))

;; ---- Hypotheses
; stack pointer in buffer, possibly at the sentinel
(assert (bvule sp cap))
; arbitrary physical slot, including unused space and sentinel
(assert (bvule slot cap))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (= dupUnder (not existsNth))
  (= dupOver (and existsNth (= height cap)))
  (= (bvsub cap dupSp) (ite canDup nextHeight height))
  (=> canDup (and (bvult dupSp sp) (bvuge dupRead sp) (bvult dupRead cap)))
  (= (select dupBuf slot)
     (ite (and canDup (= rank nextHeight)) (item (bvsub nextHeight n)) (item rank)))
  (= swapOk canSwap)
  (=> canSwap (and (bvult sp target) (bvult target cap)))
  (= (select swapBuf slot)
     (ite (and canSwap (= rank height)) (item other)
     (ite (and canSwap (= rank other)) (item height) (item rank)))))))
(check-sat)
(exit)
