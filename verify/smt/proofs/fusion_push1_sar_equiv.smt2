;; ==========================================================================
;; Theorem : fusion_push1_sar_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL one-byte shift immediates (every PUSH0/PUSH1 value) and ALL 3-word stacks:
;;   `PUSH1 shift; SAR` (Yellow Paper arithmetic shift right) leaves a stack bit-for-bit equal
;;   to the one PUSH_SAR_INLINE builds with fused_limb_ops.sarLimbs over the four register limbs.
;; Notes   :
;;   bytecode.zig fusesAfterPush fuses SAR only after PUSH0/PUSH1 (shift < 256) on Constantinople+.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/fused_limb_ops.zig:62 (sarLimbs)
;;   | pub fn sarLimbs(word: Limbs, shift: u8) Limbs {
;;   |     const sign: u64 = @bitCast(@as(i64, @bitCast(word[3])) >> 63);
;;   |     const bits: u6 = @truncate(shift);
;;   |     const back: u6 = 63 - bits;
;;   |     const b0 = (word[0] >> bits) | ((word[1] << 1) << back);
;;   |     const b1 = (word[1] >> bits) | ((word[2] << 1) << back);
;;   |     const b2 = (word[2] >> bits) | ((word[3] << 1) << back);
;;   |     const b3: u64 = @bitCast(@as(i64, @bitCast(word[3])) >> bits);
;;   |     const whole_limbs: u2 = @truncate(shift >> 6);
;;   |     return switch (whole_limbs) {
;;   |         0 => .{ b0, b1, b2, b3 },
;;   |         1 => .{ b1, b2, b3, sign },
;;   |         2 => .{ b2, b3, sign, sign },
;;   |         3 => .{ b3, sign, sign, sign },
;;   |     };
;;   | }
;; --- src/instructions/handlers_bitwise_synthetic.zig:203 (push_sar_inline)
;;   |         pub fn push_sar_inline(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |             N.before(self, .PUSH_SAR_INLINE, cursor, s, gas);
;;   |             const shift: u8 = @truncate(cursor[1].push_inline.value);
;;   |             if (comptime WordType == u256) {
;;   |                 const shifted = fused_limb_ops.sarLimbs(.{ t0, t1, t2, t3 }, shift);
;;   |                 return N.next(self, .PUSH_SAR_INLINE, cursor, N.StackView.init(sp, shifted[0], shifted[1], shifted[2], shifted[3]), gas);
;;   |             }
;;   |             const Signed = @Int(.signed, @bitSizeOf(WordType));
;;   |             const signed_val: Signed = @bitCast(s.tos);
;;   |             const result: WordType = if (shift >= @bitSizeOf(WordType))
;;   |                 @bitCast(signed_val >> (@bitSizeOf(WordType) - 1))
;;   |             else
;;   |                 @bitCast(signed_val >> @intCast(shift));
;;   |             s.set_top_unsafe(result);
;;   |             return N.next(self, .PUSH_SAR_INLINE, cursor, s, gas);
;;   |         }
;; --- src/preprocessor/dispatch.zig:1794 (handleShiftFusion)
;;   |         fn handleShiftFusion(
;;   |             schedule_items: anytype,
;;   |             schedule_allocator: std.mem.Allocator,
;;   |             shift: u256,
;;   |             synthetic: OpcodeSynthetic,
;;   |         ) !void {
;;   |             if (shift > 255) return error.ShiftFusionOutOfRange;
;;   |             try appendSynthetic(schedule_items, schedule_allocator, synthetic);
;;   |             try schedule_items.append(schedule_allocator, .{ .push_inline = .{ .value = @intCast(shift) } });
;;   |         }
;; --- src/bytecode/bytecode.zig:568 (fusesAfterPush)
;;   |         pub fn fusesAfterPush(push_size: u8, opcode: u8) bool {
;;   |             return switch (opcode) {
;;   |                 0x01 => comptime profile.widths(.push_add) != 0 or profile.widths(.push_add_dup1) != 0,
;;   |                 0x02 => comptime profile.widths(.push_mul) != 0,
;;   |                 0x03 => comptime profile.widths(.push_sub) != 0,
;;   |                 0x04 => comptime profile.widths(.push_div) != 0,
;;   |                 0x16 => comptime profile.widths(.push_and) != 0 or profile.has(.AND_MASK160),
;;   |                 0x17 => comptime profile.widths(.push_or) != 0,
;;   |                 0x18 => comptime profile.widths(.push_xor) != 0,
;;   |                 0x51 => comptime profile.has(.PUSH_MLOAD_INLINE) or profile.has(.PUSH_MEMORY_OUT_OF_BOUNDS),
;;   |                 0x52 => comptime profile.has(.PUSH_MSTORE_INLINE) or profile.has(.PUSH_MEMORY_OUT_OF_BOUNDS),
;;   |                 0x53 => comptime profile.has(.PUSH_MSTORE8_INLINE) or profile.has(.PUSH_MEMORY_OUT_OF_BOUNDS),
;;   |                 0x56 => comptime profile.has(.JUMP_TO_STATIC_LOCATION),
;;   |                 0x57 => comptime profile.has(.JUMPI_TO_STATIC_LOCATION),
;;   |                 0x1B => profile.has(.PUSH_SHL_INLINE) and shift_fusable and push_size <= 1,
;;   |                 0x1C => profile.has(.PUSH_SHR_INLINE) and shift_fusable and push_size <= 1,
;;   |                 0x1D => profile.has(.PUSH_SAR_INLINE) and shift_fusable and push_size <= 1,
;;   |                 else => false,
;;   |             };
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const s (_ BitVec 8)) ; the PUSH1 immediate; PUSH0 is s = 0
(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)
(define-fun x () Word s2)
(define-fun x0 () (_ BitVec 64) ((_ extract 63 0) x))
(define-fun x1 () (_ BitVec 64) ((_ extract 127 64) x))
(define-fun x2 () (_ BitVec 64) ((_ extract 191 128) x))
(define-fun x3 () (_ BitVec 64) ((_ extract 255 192) x))
(define-fun shiftWord () Word ((_ zero_extend 248) s))
; fused_limb_ops.zig sarLimbs
(define-fun sign () (_ BitVec 64) (bvashr x3 #x000000000000003f))
(define-fun bits () (_ BitVec 64) ((_ zero_extend 58) ((_ extract 5 0) s)))
(define-fun back () (_ BitVec 64) (bvsub #x000000000000003f bits))
(define-fun whole () (_ BitVec 2) ((_ extract 7 6) s))
(define-fun b0 () (_ BitVec 64) (bvor (bvlshr x0 bits) (bvshl (bvshl x1 #x0000000000000001) back)))
(define-fun b1 () (_ BitVec 64) (bvor (bvlshr x1 bits) (bvshl (bvshl x2 #x0000000000000001) back)))
(define-fun b2 () (_ BitVec 64) (bvor (bvlshr x2 bits) (bvshl (bvshl x3 #x0000000000000001) back)))
(define-fun b3 () (_ BitVec 64) (bvashr x3 bits))
(define-fun r0 () (_ BitVec 64) (ite (= whole #b00) b0 (ite (= whole #b01) b1 (ite (= whole #b10) b2 b3))))
(define-fun r1 () (_ BitVec 64) (ite (= whole #b00) b1 (ite (= whole #b01) b2 (ite (= whole #b10) b3 sign))))
(define-fun r2 () (_ BitVec 64) (ite (= whole #b00) b2 (ite (= whole #b01) b3 sign)))
(define-fun r3 () (_ BitVec 64) (ite (= whole #b00) b3 sign))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult shiftWord #x0000000000000000000000000000000000000000000000000000000000000100)
     (and
    (= s0 s0)
    (= s1 s1)
    (= (ite (bvuge shiftWord #x0000000000000000000000000000000000000000000000000000000000000100) (ite (bvslt x #x0000000000000000000000000000000000000000000000000000000000000000) #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff #x0000000000000000000000000000000000000000000000000000000000000000) (bvashr x shiftWord)) (concat r3 r2 r1 r0))))))
(check-sat)
(exit)
