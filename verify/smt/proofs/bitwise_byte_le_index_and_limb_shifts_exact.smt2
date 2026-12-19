;; ==========================================================================
;; Theorem : bitwise_byte_le_index_and_limb_shifts_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit `(idx_or_shift, val)` split into 4 little-endian 64-bit limbs:
;;   1) `handlers_bitwise.byte` / `tco_tier0.opByte`: checking `(t1|t2|t3) == 0 and t0 < 32` and
;;      reading little-endian byte `31 - t0` equals exact EVM `BYTE(idx, val)` (`(val >> (248 - 8*idx)) & 0xff`, or 0 for `idx >= 32`).
;;   2) `handlers_bitwise.{shl,shr,sar}` / `tco_tier0.{opShl,opShr,opSar}`: checking `(t1|t2|t3) == 0 and t0 < 256`
;;      for the `< 256` limb shift guard is identically equivalent to `shift < 256`, and on `shift >= 256`
;;      `SHL`/`SHR` return 0 while `SAR` replicates bit 255 (`val[3] >>s 63`) across all 4 limbs.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_bitwise.zig:130 (byte)
;;   |         pub fn byte(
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
;;   |             N.before(self, .BYTE, cursor, s, gas);
;;   |             if (comptime WordType == u256 and builtin.cpu.arch.endian() == .little) {
;;   |                 const res: u64 = if ((t1 | t2 | t3) == 0 and t0 < 32)
;;   |                     @as(*const [32]u8, @ptrCast(&sp[1]))[31 - @as(usize, @intCast(t0))]
;;   |                 else
;;   |                     0;
;;   |                 s.sp = sp + 1;
;;   |                 s.tos = res;
;;   |                 return N.next(self, .BYTE, cursor, s, gas);
;;   |             }
;;   |             const byte_index = s.pop_unsafe(); // Top of stack - byte index
;;   |             const value = s.peek_unsafe(); // Second from top - value to extract from
;;   |             // `verified_ops.byteFast` is the form the proofs cover (`byte_fast_equiv`).
;;   |             s.set_top_unsafe(verified_ops.byteFast(byte_index, value));
;;   |             return N.next(self, .BYTE, cursor, s, gas);
;;   |         }
;; --- src/instructions/handlers_bitwise.zig:159 (shl)
;;   |         pub fn shl(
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
;;   |             N.before(self, .SHL, cursor, s, gas);
;;   |             if (comptime WordType == u256) {
;;   |                 const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
;;   |                     fused_limb_ops.shlLimbs(handler_abi.toLimbs(u256, sp[1]), @truncate(t0))
;;   |                 else
;;   |                     .{ 0, 0, 0, 0 };
;;   |                 s.sp = sp + 1;
;;   |                 s.tos = handler_abi.fromLimbs(u256, out[0], out[1], out[2], out[3]);
;;   |                 return N.next(self, .SHL, cursor, s, gas);
;;   |             }
;;   |             const shift = s.pop_unsafe(); // Top of stack - shift amount
;;   |             const value = s.peek_unsafe(); // Second from top - value to shift
;;   |             const result = if (shift >= 256) 0 else value << @intCast(shift);
;;   |             s.set_top_unsafe(result);
;;   |             return N.next(self, .SHL, cursor, s, gas);
;;   |         }
;; --- src/instructions/handlers_bitwise.zig:188 (shr)
;;   |         pub fn shr(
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
;;   |             N.before(self, .SHR, cursor, s, gas);
;;   |             if (comptime WordType == u256) {
;;   |                 const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
;;   |                     fused_limb_ops.shrLimbs(handler_abi.toLimbs(u256, sp[1]), @truncate(t0))
;;   |                 else
;;   |                     .{ 0, 0, 0, 0 };
;;   |                 s.sp = sp + 1;
;;   |                 s.tos = handler_abi.fromLimbs(u256, out[0], out[1], out[2], out[3]);
;;   |                 return N.next(self, .SHR, cursor, s, gas);
;;   |             }
;;   |             const shift = s.pop_unsafe(); // Top of stack - shift amount
;;   |             const value = s.peek_unsafe(); // Second from top - value to shift
;;   |             const result = if (shift >= 256) 0 else value >> @intCast(shift);
;;   |             s.set_top_unsafe(result);
;;   |             return N.next(self, .SHR, cursor, s, gas);
;;   |         }
;; --- src/instructions/handlers_bitwise.zig:218 (sar)
;;   |         pub fn sar(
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
;;   |             N.before(self, .SAR, cursor, s, gas);
;;   |             if (comptime WordType == u256) {
;;   |                 const val = handler_abi.toLimbs(u256, sp[1]);
;;   |                 const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
;;   |                     fused_limb_ops.sarLimbs(val, @truncate(t0))
;;   |                 else blk: {
;;   |                     const sign: u64 = @bitCast(@as(i64, @bitCast(val[3])) >> 63);
;;   |                     break :blk .{ sign, sign, sign, sign };
;;   |                 };
;;   |                 s.sp = sp + 1;
;;   |                 s.tos = handler_abi.fromLimbs(u256, out[0], out[1], out[2], out[3]);
;;   |                 return N.next(self, .SAR, cursor, s, gas);
;;   |             }
;;   |             const shift = s.pop_unsafe(); // Top of stack - shift amount
;;   |             const value = s.peek_unsafe(); // Second from top - value to shift
;;   |             // `verified_ops.sarFast` is the branchless form the proofs cover (`sar_branchless_equiv`):
;;   |             // clamping the shift to 255 yields all sign bits for any shift >= 256.
;;   |             s.set_top_unsafe(verified_ops.sarFast(shift, value));
;;   |             return N.next(self, .SAR, cursor, s, gas);
;;   |         }
;; --- src/frame/tco_tier0.zig:383 (opByte)
;;   |         fn opByte(
;;   |             ctx: *Context,
;;   |             pc: [*]const u8,
;;   |             sp: [*]Word,
;;   |             gas_in: Gas,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) ExitCode {
;;   |             const gas = checkGas(0x1A, gas_in);
;;   |             if (gas < 0) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |             }
;;   |             if (underflows(0x1A, ctx, sp)) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |             }
;;   |             if (comptime Word == u256 and builtin.cpu.arch.endian() == .little) {
;;   |                 const res: u64 = if ((t1 | t2 | t3) == 0 and t0 < 32)
;;   |                     @as(*const [32]u8, @ptrCast(&sp[1]))[31 - @as(usize, @intCast(t0))]
;;   |                 else
;;   |                     0;
;;   |                 return nextLimbs(ctx, pc + 1, sp + 1, gas, res, 0, 0, 0);
;;   |             }
;;   |             const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
;;   |             return next(ctx, pc + 1, sp + 1, gas, verified_ops.byteFast(tos, sp[1]));
;;   |         }
;; --- src/frame/tco_tier0.zig:417 (opShl)
;;   |         fn opShl(
;;   |             ctx: *Context,
;;   |             pc: [*]const u8,
;;   |             sp: [*]Word,
;;   |             gas_in: Gas,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) ExitCode {
;;   |             const gas = checkGas(0x1B, gas_in);
;;   |             if (gas < 0) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |             }
;;   |             if (underflows(0x1B, ctx, sp)) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |             }
;;   |             if (comptime Word == u256) {
;;   |                 const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
;;   |                     fused_limb_ops.shlLimbs(handler_abi.toLimbs(u256, sp[1]), @truncate(t0))
;;   |                 else
;;   |                     .{ 0, 0, 0, 0 };
;;   |                 return nextLimbs(ctx, pc + 1, sp + 1, gas, out[0], out[1], out[2], out[3]);
;;   |             }
;;   |             const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
;;   |             return next(ctx, pc + 1, sp + 1, gas, if (tos >= 256) 0 else sp[1] << @as(u8, @intCast(tos)));
;;   |         }
;; --- src/frame/tco_tier0.zig:447 (opShr)
;;   |         fn opShr(
;;   |             ctx: *Context,
;;   |             pc: [*]const u8,
;;   |             sp: [*]Word,
;;   |             gas_in: Gas,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) ExitCode {
;;   |             const gas = checkGas(0x1C, gas_in);
;;   |             if (gas < 0) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |             }
;;   |             if (underflows(0x1C, ctx, sp)) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |             }
;;   |             if (comptime Word == u256) {
;;   |                 const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
;;   |                     fused_limb_ops.shrLimbs(handler_abi.toLimbs(u256, sp[1]), @truncate(t0))
;;   |                 else
;;   |                     .{ 0, 0, 0, 0 };
;;   |                 return nextLimbs(ctx, pc + 1, sp + 1, gas, out[0], out[1], out[2], out[3]);
;;   |             }
;;   |             const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
;;   |             return next(ctx, pc + 1, sp + 1, gas, if (tos >= 256) 0 else sp[1] >> @as(u8, @intCast(tos)));
;;   |         }
;; --- src/frame/tco_tier0.zig:477 (opSar)
;;   |         fn opSar(
;;   |             ctx: *Context,
;;   |             pc: [*]const u8,
;;   |             sp: [*]Word,
;;   |             gas_in: Gas,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) ExitCode {
;;   |             const gas = checkGas(0x1D, gas_in);
;;   |             if (gas < 0) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |             }
;;   |             if (underflows(0x1D, ctx, sp)) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |             }
;;   |             if (comptime Word == u256) {
;;   |                 const val = handler_abi.toLimbs(u256, sp[1]);
;;   |                 const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
;;   |                     fused_limb_ops.sarLimbs(val, @truncate(t0))
;;   |                 else blk: {
;;   |                     const sign: u64 = @bitCast(@as(i64, @bitCast(val[3])) >> 63);
;;   |                     break :blk .{ sign, sign, sign, sign };
;;   |                 };
;;   |                 return nextLimbs(ctx, pc + 1, sp + 1, gas, out[0], out[1], out[2], out[3]);
;;   |             }
;;   |             const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
;;   |             return next(ctx, pc + 1, sp + 1, gas, verified_ops.sarFast(tos, sp[1]));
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
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const s Word)
(declare-const v Word)
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) s))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) s))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) s))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) s))
(define-fun hi_zero () Bool (= (bvor (bvor t1 t2) t3) #x0000000000000000))
(define-fun guard_32 () Bool (and hi_zero (bvult t0 #x0000000000000020)))
(define-fun guard_256 () Bool (and hi_zero (bvult t0 #x0000000000000100)))
; Little-endian byte at offset (31 - t0) is bits [8*(31-t0)+7 : 8*(31-t0)] = (v >> (8*(31-t0))) & 0xff.
(define-fun le_shift () Word (bvshl (bvsub #x000000000000000000000000000000000000000000000000000000000000001f ((_ zero_extend 192) t0)) #x0000000000000000000000000000000000000000000000000000000000000003))
(define-fun byte_le () Word (ite guard_32 (bvand (bvlshr v le_shift) #x00000000000000000000000000000000000000000000000000000000000000ff) #x0000000000000000000000000000000000000000000000000000000000000000))
(define-fun byte_spec () Word
  (ite (bvuge s #x0000000000000000000000000000000000000000000000000000000000000020) #x0000000000000000000000000000000000000000000000000000000000000000
    (bvand (bvlshr v (bvsub #x00000000000000000000000000000000000000000000000000000000000000f8 (bvshl s #x0000000000000000000000000000000000000000000000000000000000000003))) #x00000000000000000000000000000000000000000000000000000000000000ff)))
(define-fun sign64 () (_ BitVec 64) (bvashr ((_ extract 255 192) v) #x000000000000003f))
(define-fun sar_ge256 () Word (concat sign64 sign64 sign64 sign64))
(define-fun sar_spec_ge256 () Word (bvashr v #x00000000000000000000000000000000000000000000000000000000000000ff))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (= guard_32 (bvult s #x0000000000000000000000000000000000000000000000000000000000000020))
     (= guard_256 (bvult s #x0000000000000000000000000000000000000000000000000000000000000100))
     (= byte_le byte_spec)
     (= sar_ge256 sar_spec_ge256))))
(check-sat)
(exit)
