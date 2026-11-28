;; ==========================================================================
;; Theorem : block_stack_guard_span_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u32 size, u16 min_stack, u16 max_stack, and ALL stack capacities
;;   cap < 65535 (blockEntrySpan's comptime bound; FrameConfig.stack_size is a u12):
;;     blockStackGuardSpan(size, min_stack, blockEntrySpan(min_stack, max_stack, cap))
;;       = blockStackGuardRef(size, min_stack, max_stack, cap),
;;   so the span JumpDestMetadata.init precomputes gives every block entry (checkBlock)
;;   the proven guard's ok / underflow / overflow. Also: the u16 @intCast of the span
;;   never truncates, and min_stack + max_stack cannot wrap u32.
;; Notes   :
;;   The schedule stores min_stack and the span (JumpDestMetadata.init); the
;;   handler's hot path is one wrapping subtraction and one unsigned compare.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:102 (blockStackGuardRefCode)
;;   | pub inline fn blockStackGuardRefCode(
;;   |     size: u32,
;;   |     min_stack: u16,
;;   |     max_stack: u16,
;;   |     comptime stack_capacity: u32,
;;   | ) u8 {
;;   |     if (size < @as(u32, min_stack)) return 1;
;;   |     if (@as(u64, size) + @as(u64, max_stack) > @as(u64, stack_capacity)) return 2;
;;   |     return 0;
;;   | }
;; --- src/core/verified_ops.zig:715 (blockEntrySpan)
;;   | pub inline fn blockEntrySpan(min_stack: u16, max_stack: u16, comptime stack_capacity: u32) u16 {
;;   |     comptime {
;;   |         if (stack_capacity >= std.math.maxInt(u16)) @compileError("stack_capacity + 1 must fit in u16");
;;   |     }
;;   |     const needed: u32 = @as(u32, min_stack) + @as(u32, max_stack);
;;   |     if (needed > stack_capacity) return 0;
;;   |     return @intCast(stack_capacity - needed + 1);
;;   | }
;; --- src/core/verified_ops.zig:730 (blockStackGuardSpanCode)
;;   | pub inline fn blockStackGuardSpanCode(size: u32, min_stack: u16, span: u16) u8 {
;;   |     if (size -% @as(u32, min_stack) < @as(u32, span)) {
;;   |         @branchHint(.likely);
;;   |         return 0;
;;   |     }
;;   |     return if (size < min_stack) 1 else 2;
;;   | }
;; --- src/core/verified_ops.zig:739 (blockStackGuardSpan)
;;   | pub inline fn blockStackGuardSpan(size: u32, min_stack: u16, span: u16) BlockStackResult {
;;   |     return @fromBackingInt(@intCast(blockStackGuardSpanCode(size, min_stack, span)));
;;   | }
;; --- src/preprocessor/dispatch_metadata.zig:36 (init)
;;   |             pub fn init(gas: u32, min_stack: i16, max_stack: i16) JumpDestMetadata {
;;   |                 const min_u: u16 = if (min_stack > 0) @intCast(min_stack) else 0;
;;   |                 const max_u: u16 = if (max_stack > 0) @intCast(max_stack) else 0;
;;   |                 return .{
;;   |                     .gas = gas,
;;   |                     .min_stack = min_u,
;;   |                     .entry_span = verified_ops.blockEntrySpan(min_u, max_u, stack_capacity),
;;   |                 };
;;   |             }
;; --- src/instructions/handlers_jump.zig:87 (checkBlock)
;;   |         pub inline fn checkBlock(
;;   |             self: *FrameType,
;;   |             meta: Dispatch.JumpDestMetadata,
;;   |             s: N.StackView,
;;   |             gas_before: FrameType.GasType,
;;   |         ) BlockCheck {
;;   |             // With `FrameType.gas_checks_disabled` a block charges nothing, the same
;;   |             // as the first block and every dynamic charge; its stack bounds are still
;;   |             // validated.
;;   |             // A u32 block charge fits directly in i64. On narrower targets the
;;   |             // comparison must precede the signed conversion.
;;   |             const gas = if (comptime FrameType.gas_checks_disabled)
;;   |                 gas_before
;;   |             else if (@bitSizeOf(FrameType.GasType) > @bitSizeOf(@TypeOf(meta.gas))) blk: {
;;   |                 const remaining = gas_before - @as(FrameType.GasType, meta.gas);
;;   |                 if (remaining < 0) {
;;   |                     @branchHint(.unlikely);
;;   |                     return .{ .halt = .{ .gas = remaining, .code = .out_of_gas } };
;;   |                 }
;;   |                 break :blk remaining;
;;   |             } else verified_ops.chargeGasChecked(FrameType.GasType, gas_before, meta.gas) orelse {
;;   |                 @branchHint(.unlikely);
;;   |                 return .{ .halt = .{ .gas = 0, .code = .out_of_gas } };
;;   |             };
;;   | 
;;   |             const size: u32 = @intCast(s.size(self));
;;   |             switch (verified_ops.blockStackGuardSpan(size, meta.min_stack, meta.entry_span)) {
;;   |                 .ok => {},
;;   |                 .underflow => {
;;   |                     @branchHint(.unlikely);
;;   |                     return .{ .halt = .{ .gas = gas, .code = .stack_underflow } };
;;   |                 },
;;   |                 .overflow => {
;;   |                     @branchHint(.unlikely);
;;   |                     return .{ .halt = .{ .gas = gas, .code = .stack_overflow } };
;;   |                 },
;;   |             }
;;   |             return .{ .ok = gas };
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const size (_ BitVec 32))
(declare-const min_stack (_ BitVec 16))
(declare-const max_stack (_ BitVec 16))
; BlockStackResult encoding: ok = 0, underflow = 1, overflow = 2
(define-fun OK () (_ BitVec 2) #b00)
(define-fun UNDERFLOW () (_ BitVec 2) #b01)
(define-fun OVERFLOW () (_ BitVec 2) #b10)
; verified_ops.zig blockStackGuardRef
(define-fun blockStackGuardRef ((size (_ BitVec 32)) (min_stack (_ BitVec 16)) (max_stack (_ BitVec 16)) (cap (_ BitVec 32))) (_ BitVec 2)
  (ite (bvult size ((_ zero_extend 16) min_stack)) UNDERFLOW
  (ite (bvugt (bvadd ((_ zero_extend 32) size) ((_ zero_extend 48) max_stack)) ((_ zero_extend 32) cap)) OVERFLOW
    OK)))
; verified_ops.zig blockStackGuardFast
(define-fun blockStackGuardFast ((size (_ BitVec 32)) (min_stack (_ BitVec 16)) (max_stack (_ BitVec 16)) (cap (_ BitVec 32))) (_ BitVec 2)
  (let ((min_u ((_ zero_extend 16) min_stack)) (max_u ((_ zero_extend 16) max_stack)))
  (let ((needed (bvadd min_u max_u)))
  (ite (and (bvule needed cap) (bvule (bvsub size min_u) (bvsub cap needed))) OK
    (ite (bvult size min_u) UNDERFLOW OVERFLOW)))))
(declare-const cap (_ BitVec 32))
; verified_ops.zig blockEntrySpan (the @intCast to u16 is checked separately)
(define-fun spanNeeded ((min_stack (_ BitVec 16)) (max_stack (_ BitVec 16))) (_ BitVec 32)
  (bvadd ((_ zero_extend 16) min_stack) ((_ zero_extend 16) max_stack)))
(define-fun blockEntrySpan32 ((min_stack (_ BitVec 16)) (max_stack (_ BitVec 16)) (cap (_ BitVec 32))) (_ BitVec 32)
  (ite (bvugt (spanNeeded min_stack max_stack) cap) #x00000000
    (bvadd (bvsub cap (spanNeeded min_stack max_stack)) #x00000001)))
(define-fun blockEntrySpan ((min_stack (_ BitVec 16)) (max_stack (_ BitVec 16)) (cap (_ BitVec 32))) (_ BitVec 16)
  ((_ extract 15 0) (blockEntrySpan32 min_stack max_stack cap)))
; verified_ops.zig blockStackGuardSpanCode
(define-fun blockStackGuardSpan ((size (_ BitVec 32)) (min_stack (_ BitVec 16)) (span (_ BitVec 16))) (_ BitVec 2)
  (let ((min_u ((_ zero_extend 16) min_stack)))
  (ite (bvult (bvsub size min_u) ((_ zero_extend 16) span)) OK
    (ite (bvult size min_u) UNDERFLOW OVERFLOW))))

;; ---- Hypotheses
; domain: cap < 65535 (comptime check in blockEntrySpan)
(assert (bvult cap #x0000FFFF))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (blockStackGuardSpan size min_stack (blockEntrySpan min_stack max_stack cap))
        (blockStackGuardRef size min_stack max_stack cap))
     (bvule (blockEntrySpan32 min_stack max_stack cap) #x0000FFFF)
     (bvuge (spanNeeded min_stack max_stack) ((_ zero_extend 16) min_stack)))))
(check-sat)
(exit)
