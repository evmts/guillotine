;; ==========================================================================
;; Theorem : fusion_push_mstore_inline_grow_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit `offset`, `mem_limit` (>= 32, <= 2^32 - 1), and `flat_len` (<= mem_limit):
;;   1) `offset <= mem_limit - 32` iff `offset + 32 <= mem_limit` with zero 64-bit wrap;
;;   2) `word_in_bounds` (`32 <= flat_len && offset <= flat_len - 32`) guarantees
;;      `offset + 32 <= flat_len <= mem_limit` with zero wrap;
;;   3) `byte_in_bounds` (`offset < flat_len`) guarantees `offset + 1 <= flat_len <= mem_limit`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_memory_synthetic.zig:29 (push_mload_inline)
;;   |         pub fn push_mload_inline(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             if (self.memory.word_in_bounds(cursor[1].push_inline.value)) {
;;   |                 @branchHint(.likely);
;;   |                 const word = self.memory.word_ptr_unchecked(cursor[1].push_inline.value);
;;   |                 var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |                 N.before(self, .PUSH_MLOAD_INLINE, cursor, s, gas);
;;   |                 s.push_unsafe(@truncate(memory_mod.loadWordBigEndian(word)));
;;   |                 return N.next(self, .PUSH_MLOAD_INLINE, cursor, s, gas);
;;   |             }
;;   |             return @call(handler_abi.tail_mod, N.outlined(&push_mload_inline_grow), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
;;   |         }
;; --- src/instructions/handlers_memory_synthetic.zig:83 (push_mstore_inline)
;;   |         pub fn push_mstore_inline(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             if (self.memory.word_in_bounds(cursor[1].push_inline.value)) {
;;   |                 @branchHint(.likely);
;;   |                 const word = self.memory.word_ptr_unchecked(cursor[1].push_inline.value);
;;   |                 var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |                 N.before(self, .PUSH_MSTORE_INLINE, cursor, s, gas);
;;   |                 memory_mod.storeWordBigEndian(word, s.pop_unsafe());
;;   |                 return N.next(self, .PUSH_MSTORE_INLINE, cursor, s, gas);
;;   |             }
;;   |             return @call(handler_abi.tail_mod, N.outlined(&push_mstore_inline_grow), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
;;   |         }
;; --- src/instructions/handlers_memory_synthetic.zig:106 (push_mstore_inline_grow)
;;   |         fn push_mstore_inline_grow(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             if (comptime !N.traced) grown: {
;;   |                 const offset: u64 = cursor[1].push_inline.value;
;;   |                 if (offset > MEMORY_LIMIT - 32) break :grown;
;;   |                 const offset_usize: usize = @intCast(offset);
;;   |                 const end = offset_usize + 32;
;;   |                 const cost = self.memory.get_expansion_cost(end);
;;   |                 const gas_after = if (comptime FrameType.gas_checks_disabled)
;;   |                     gas
;;   |                 else
;;   |                     verified_ops.chargeGasChecked(FrameType.GasType, gas, cost) orelse break :grown;
;;   |                 if (!self.memory.growWithinCapacityForWordWrite(offset_usize)) {
;;   |                     self.memory.ensure_capacity(self.getEvm().getCallArenaAllocator(), end) catch break :grown;
;;   |                     if (!self.memory.word_in_bounds(offset)) break :grown;
;;   |                 }
;;   |                 var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |                 memory_mod.storeWordBigEndian(self.memory.word_ptr_unchecked(offset), s.pop_unsafe());
;;   |                 return N.next(self, .PUSH_MSTORE_INLINE, cursor, s, gas_after);
;;   |             }
;;   |             return @call(handler_abi.tail_mod, push_mstore_inline_general_handler, .{ self, cursor, sp, gas, t0, t1, t2, t3 });
;;   |         }
;; --- src/instructions/handlers_memory_synthetic.zig:138 (push_mstore8_inline)
;;   |         pub fn push_mstore8_inline(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             if (self.memory.byte_in_bounds(cursor[1].push_inline.value)) {
;;   |                 @branchHint(.likely);
;;   |                 const byte = self.memory.byte_ptr_unchecked(cursor[1].push_inline.value);
;;   |                 var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |                 N.before(self, .PUSH_MSTORE8_INLINE, cursor, s, gas);
;;   |                 byte.* = @truncate(s.pop_unsafe());
;;   |                 return N.next(self, .PUSH_MSTORE8_INLINE, cursor, s, gas);
;;   |             }
;;   |             return @call(handler_abi.tail_mod, N.outlined(push_mstore8_inline_general_handler), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const offset (_ BitVec 64))
(declare-const mem_limit (_ BitVec 64))
(declare-const flat_len (_ BitVec 64))
(define-fun grow_guard () Bool (bvule offset (bvsub mem_limit #x0000000000000020)))
(define-fun grow_spec () Bool
  (bvule (bvadd ((_ zero_extend 1) offset) #b00000000000000000000000000000000000000000000000000000000000100000)
         ((_ zero_extend 1) mem_limit)))
(define-fun word_ok () Bool
  (and (bvuge flat_len #x0000000000000020)
       (bvule offset (bvsub flat_len #x0000000000000020))))
(define-fun byte_ok () Bool (bvult offset flat_len))

;; ---- Hypotheses
; 32 <= mem_limit <= 2^32 - 1
(assert (and (bvuge mem_limit #x0000000000000020) (bvule mem_limit #x00000000ffffffff)))
; flat_len <= mem_limit
(assert (bvule flat_len mem_limit))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= grow_guard grow_spec)
     (=> word_ok (and (bvuge (bvadd offset #x0000000000000020) offset)
                      (bvule (bvadd offset #x0000000000000020) flat_len)
                      (bvule (bvadd offset #x0000000000000020) mem_limit)))
     (=> byte_ok (and (bvuge (bvadd offset #x0000000000000001) offset)
                      (bvule (bvadd offset #x0000000000000001) flat_len))))))
(check-sat)
(exit)
