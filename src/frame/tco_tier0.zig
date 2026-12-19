//! `preserve_none` tail-call (TCO) Tier 0 bytecode interpreter for unseen cold calls.
//!
//! Runs directly on raw bytecode without allocating or emitting a `BlockSchedule`,
//! keeping `(ctx, pc, sp, gas, t0..t3)` pinned in `preserve_none` registers across
//! per-opcode tail calls (`@call(tail_mod, table[pc[0]], ...)`).
//!
//! Cold exits and slow fallbacks are tail-called through `outlined(...)` so hot
//! handlers keep empty prologues and never inline flush/error paths.
const std = @import("std");
const builtin = @import("builtin");
const handler_abi = @import("../preprocessor/handler_abi.zig");
const wide_arith = @import("../core/wide_arith.zig");
const verified_ops = @import("../core/verified_ops.zig");
const memory_mod = @import("../memory/memory.zig");
const fork_gas = @import("fork_gas.zig");
const slot_hash = @import("../storage/slot_hash.zig");
const slot_key = @import("../storage/slot_key.zig");
const baseline_mod = @import("baseline_interpreter.zig");
const GasConstants = @import("voltaire").GasConstants;
const keccak_fast = @import("crypto").keccak_fast;
const keccak_cache = @import("../instructions/keccak_cache.zig");
const handlers_memory = @import("../instructions/handlers_memory.zig");
const address_utils = @import("../instructions/address_utils.zig");
const fused_limb_ops = @import("../instructions/fused_limb_ops.zig");
const precompiles = @import("precompiles");
const primitives = @import("voltaire");

/// Build the `preserve_none` TCO Tier 0 interpreter specialized for `Baseline`.
/// When `single_block` is true, it runs blocks on their first visit and yields to
/// `executeWithSchedule` at the first block visited before, instead of running
/// whole frames or promoting.
pub fn TcoTier0(comptime FrameType: type, comptime Baseline: type, comptime single_block: bool) type {
    return struct {
        const Word = FrameType.WordType;
        const Gas = FrameType.GasType;
        const Item = FrameType.Dispatch.Item;
        const ExitCode = handler_abi.ExitCode;
        const ColdJumpState = Baseline.ColdJumpState;
        const hardfork = FrameType.config.hardfork;
        const op_table = Baseline.op_table;
        /// Total gas of a cold storage slot access on this frame's EVM (EIP-2929: 2100).
        const cold_sload_cost: u64 = if (@hasDecl(FrameType.Evm, "AccessList"))
            FrameType.Evm.AccessList.COLD_SLOAD_COST
        else
            GasConstants.ColdSloadCost;
        const hashed_storage = @hasDecl(FrameType.Evm, "access_storage_slot_hashed") and
            @hasDecl(FrameType.config.DatabaseType, "read_storage_hashed");
        const hashed_sstore = hashed_storage and
            @hasDecl(FrameType.Evm, "get_original_storage_hashed") and
            @hasDecl(FrameType.Evm, "record_storage_change_hashed") and
            @hasDecl(FrameType.config.DatabaseType, "set_storage_hashed");
        const has_warm_slots = hashed_storage and
            @hasDecl(FrameType.config.DatabaseType, "read_storage_entry_hashed") and
            @hasDecl(FrameType.config.DatabaseType, "try_update_slot_fast") and
            @hasField(FrameType.config.DatabaseType, "storage_epoch") and
            @hasDecl(FrameType.Evm, "getOrCreateWarmSlots");
        const jumpdest_gas: Gas = @intCast(op_table[0x5B].gas);

        /// Per-frame execution context passed in register 0. Hot read-only bounds
        /// sit in cache line 0 for single-instruction memory-operand compares.
        pub const Context = struct {
            stack_base: [*]Word,
            stack_limit: [*]Word,
            frame: *FrameType,
            evm: *FrameType.Evm,
            code_ptr: [*]const u8,
            code_len: usize,
            jd_bits: ?[*]const u8 = null,
            shared_jd: if (single_block) void else ?*baseline_mod.JumpDests = if (single_block) {} else null,
            schedule_jd: if (single_block) *baseline_mod.JumpDests else void = if (single_block) undefined else {},
            /// The schedule whose blocks this frame visits (`single_block` only).
            blocks: if (single_block) *Baseline.Blocks else void = if (single_block) undefined else {},
            scratch: std.mem.Allocator,
            allow_promote: bool = false,
            promoted: bool = false,
            promote_pc: usize = 0,
            yielded: bool = false,
            next_pc: usize = 0,
            cold_jumps: if (single_block) void else ColdJumpState = if (single_block) {} else .{},
            bridge: [2]Item,
        };

        const Handler = *const fn (
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode;

        inline fn outlined(comptime h: Handler) Handler {
            if (comptime !handler_abi.has_preserve_none) return h;
            return switch (builtin.cpu.arch) {
                .x86_64 => asm (""
                    : [_] "={rax}" (-> Handler),
                    : [_] "{rax}" (h),
                ),
                .aarch64, .aarch64_be => asm (""
                    : [_] "={x16}" (-> Handler),
                    : [_] "{x16}" (h),
                ),
                else => h,
            };
        }

        inline fn flush(ctx: *Context, sp: [*]Word, gas: Gas, tos: Word) void {
            handler_abi.spill(Word, &sp[0], tos);
            ctx.frame.stack.stack_ptr = sp;
            ctx.frame.gas_remaining = gas;
        }

        inline fn yieldBlock(ctx: *Context, next_pc: usize, sp: [*]Word, gas: Gas, tos: Word) ExitCode {
            flush(ctx, sp, gas, tos);
            ctx.yielded = true;
            ctx.next_pc = next_pc;
            return .stop;
        }

        /// Leave the current block for the one entered at `next_off` (`single_block` only).
        /// A block on its first visit runs on in this handler chain, with no return to
        /// the driver; any other block yields to the driver, which publishes it or
        /// runs it in Tier 1. The caller validated `next_off`
        /// as a jump target when it is one.
        inline fn enterBlock(ctx: *Context, next_off: usize, sp: [*]Word, gas: Gas, tos: Word) ExitCode {
            if (next_off < ctx.code_len and ctx.blocks.noteFirstVisit(next_off)) {
                var target = ctx.code_ptr + next_off;
                var gas_after = gas;
                if (target[0] == 0x5B) {
                    gas_after -= jumpdest_gas;
                    if (gas_after < 0) {
                        @branchHint(.cold);
                        flush(ctx, sp, 0, tos);
                        return .out_of_gas;
                    }
                    target += 1;
                }
                return next(ctx, target, sp, gas_after, tos);
            }
            return yieldBlock(ctx, next_off, sp, gas, tos);
        }

        inline fn nextAfterBlockOp(ctx: *Context, pc: [*]const u8, sp: [*]Word, gas: Gas, tos: Word) ExitCode {
            if (comptime single_block) {
                const next_off = @intFromPtr(pc + 1) - @intFromPtr(ctx.code_ptr);
                return enterBlock(ctx, next_off, sp, gas, tos);
            }
            return next(ctx, pc + 1, sp, gas, tos);
        }

        fn makeExit(comptime code: ExitCode, comptime zero_gas: bool) Handler {
            return &struct {
                fn run(
                    ctx: *Context,
                    _: [*]const u8,
                    sp: [*]Word,
                    gas: Gas,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) ExitCode {
                    @branchHint(.cold);
                    flush(ctx, sp, if (comptime zero_gas) 0 else gas, handler_abi.fromLimbs(Word, t0, t1, t2, t3));
                    return code;
                }
            }.run;
        }

        const exitStop = makeExit(.stop, false);
        const exitOog = makeExit(.out_of_gas, true);
        const exitUnderflow = makeExit(.stack_underflow, false);
        const exitOverflow = makeExit(.stack_overflow, false);
        const exitInvalidOp = makeExit(.invalid_opcode, true);
        const exitUndefinedOp = makeExit(.undefined_opcode, true);

        /// Dispatch to the next opcode. Every bytecode buffer entering Tier 0 is
        /// followed by `code_pad.len` zero bytes, so neither a sequential `+1`
        /// advance nor a PUSH that runs past the last code byte needs a
        /// `pc < code_end` branch: the pad supplies zero push data and a `STOP`.
        inline fn next(ctx: *Context, pc: [*]const u8, sp: [*]Word, gas: Gas, tos: Word) ExitCode {
            const limbs = handler_abi.toLimbs(Word, tos);
            return @call(
                handler_abi.tail_mod,
                table[pc[0]],
                .{ ctx, pc, sp, gas, limbs[0], limbs[1], limbs[2], limbs[3] },
            );
        }

        inline fn nextLimbs(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) ExitCode {
            return @call(handler_abi.tail_mod, table[pc[0]], .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        inline fn checkGas(comptime op: u8, gas_in: Gas) Gas {
            return gas_in - comptime @as(Gas, @intCast(op_table[op].gas));
        }

        inline fn underflows(comptime op: u8, ctx: *Context, sp: [*]Word) bool {
            const need_bytes = comptime @as(usize, op_table[op].need) * @sizeOf(Word);
            if (comptime need_bytes == 0) return false;
            return @intFromPtr(ctx.stack_base) - @intFromPtr(sp) < need_bytes;
        }

        inline fn overflows(comptime op: u8, ctx: *Context, sp: [*]Word) bool {
            if (comptime op_table[op].grow == 0) return false;
            return @intFromPtr(sp) <= @intFromPtr(ctx.stack_limit);
        }

        /// Read a 20-byte big-endian immediate as three native loads + bswaps.
        inline fn loadU160BigEndian(bytes: *const [20]u8) Word {
            const hi32: u64 = std.mem.bigToNative(u32, @bitCast(bytes[0..4].*));
            const mid64: u64 = std.mem.bigToNative(u64, @bitCast(bytes[4..12].*));
            const lo64: u64 = std.mem.bigToNative(u64, @bitCast(bytes[12..20].*));
            return (@as(Word, hi32) << 128) | (@as(Word, mid64) << 64) | @as(Word, lo64);
        }

        /// Outlined slow path for an instruction whose static gas and stack bounds
        /// were already checked: delegates to the Tier 1 handler and resumes at `pc + 1`.
        fn delegateCharged(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            const op = pc[0];
            var cur_sp = sp;
            var cur_gas = gas;
            handler_abi.spill(Word, &cur_sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            if (Baseline.delegateOp(ctx.frame, &ctx.bridge, op, &cur_sp, &cur_gas)) |code_exit| {
                return code_exit;
            }
            if (comptime single_block) {
                if (op_table[op].ends_block) {
                    const next_off = @intFromPtr(pc + 1) - @intFromPtr(ctx.code_ptr);
                    return enterBlock(ctx, next_off, cur_sp, cur_gas, cur_sp[0]);
                }
            }
            return next(ctx, pc + 1, cur_sp, cur_gas, cur_sp[0]);
        }

        /// Outlined slow path for RETURN/REVERT when output needs memory expansion.
        fn delegateHaltCharged(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            var cur_sp = sp;
            var cur_gas = gas;
            handler_abi.spill(Word, &cur_sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            if (Baseline.delegateOp(ctx.frame, &ctx.bridge, pc[0], &cur_sp, &cur_gas)) |code_exit| {
                return code_exit;
            }
            return if (pc[0] == 0xF3) .@"return" else .revert;
        }

        /// Shared handler for all valid opcodes delegated to Tier 1.
        fn opDelegate(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const op = pc[0];
            const info = op_table[op];
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            var cur_gas = gas - @as(Gas, @intCast(info.gas));
            if (cur_gas < 0) {
                @branchHint(.cold);
                flush(ctx, sp, 0, tos);
                return .out_of_gas;
            }
            if (@intFromPtr(ctx.stack_base) - @intFromPtr(sp) < @as(usize, info.need) * @sizeOf(Word)) {
                @branchHint(.cold);
                flush(ctx, sp, cur_gas, tos);
                return .stack_underflow;
            }
            if (info.grow != 0 and @intFromPtr(sp) <= @intFromPtr(ctx.stack_limit)) {
                @branchHint(.cold);
                flush(ctx, sp, cur_gas, tos);
                return .stack_overflow;
            }
            var cur_sp = sp;
            handler_abi.spill(Word, &cur_sp[0], tos);
            if (Baseline.delegateOp(ctx.frame, &ctx.bridge, op, &cur_sp, &cur_gas)) |code_exit| {
                return code_exit;
            }
            if (comptime single_block) {
                if (info.ends_block) {
                    const next_off = @intFromPtr(pc + 1) - @intFromPtr(ctx.code_ptr);
                    return enterBlock(ctx, next_off, cur_sp, cur_gas, cur_sp[0]);
                }
            }
            return next(ctx, pc + 1, cur_sp, cur_gas, cur_sp[0]);
        }

        fn makeBinary(comptime op: u8, comptime func: fn (Word, Word) Word) Handler {
            return &struct {
                fn run(
                    ctx: *Context,
                    pc: [*]const u8,
                    sp: [*]Word,
                    gas_in: Gas,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) ExitCode {
                    const gas = checkGas(op, gas_in);
                    if (gas < 0) {
                        @branchHint(.cold);
                        return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                    }
                    if (underflows(op, ctx, sp)) {
                        @branchHint(.cold);
                        return @call(
                            handler_abi.tail_mod,
                            outlined(exitUnderflow),
                            .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                        );
                    }
                    const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
                    return next(ctx, pc + 1, sp + 1, gas, func(tos, sp[1]));
                }
            }.run;
        }

        fn opAddFn(a: Word, b: Word) Word {
            return a +% b;
        }
        fn opSubFn(a: Word, b: Word) Word {
            return a -% b;
        }
        fn opLtFn(a: Word, b: Word) Word {
            return @intFromBool(a < b);
        }
        fn opGtFn(a: Word, b: Word) Word {
            return @intFromBool(a > b);
        }
        fn opSltFn(a: Word, b: Word) Word {
            return @intFromBool(@as(i256, @bitCast(a)) < @as(i256, @bitCast(b)));
        }
        fn opSgtFn(a: Word, b: Word) Word {
            return @intFromBool(@as(i256, @bitCast(a)) > @as(i256, @bitCast(b)));
        }
        fn opEqFn(a: Word, b: Word) Word {
            return @intFromBool(a == b);
        }
        fn opAndFn(a: Word, b: Word) Word {
            return a & b;
        }
        fn opOrFn(a: Word, b: Word) Word {
            return a | b;
        }
        fn opXorFn(a: Word, b: Word) Word {
            return a ^ b;
        }
        fn opByte(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x1A, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x1A, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime Word == u256 and builtin.cpu.arch.endian() == .little) {
                const res: u64 = if ((t1 | t2 | t3) == 0 and t0 < 32)
                    @as(*const [32]u8, @ptrCast(&sp[1]))[31 - @as(usize, @intCast(t0))]
                else
                    0;
                return nextLimbs(ctx, pc + 1, sp + 1, gas, res, 0, 0, 0);
            }
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            return next(ctx, pc + 1, sp + 1, gas, verified_ops.byteFast(tos, sp[1]));
        }

        fn opSignextendFn(a: Word, b: Word) Word {
            return verified_ops.signextendFast(a, b);
        }

        fn opShl(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x1B, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x1B, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime Word == u256) {
                const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
                    fused_limb_ops.shlLimbs(handler_abi.toLimbs(u256, sp[1]), @truncate(t0))
                else
                    .{ 0, 0, 0, 0 };
                return nextLimbs(ctx, pc + 1, sp + 1, gas, out[0], out[1], out[2], out[3]);
            }
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            return next(ctx, pc + 1, sp + 1, gas, if (tos >= 256) 0 else sp[1] << @as(u8, @intCast(tos)));
        }

        fn opShr(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x1C, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x1C, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime Word == u256) {
                const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
                    fused_limb_ops.shrLimbs(handler_abi.toLimbs(u256, sp[1]), @truncate(t0))
                else
                    .{ 0, 0, 0, 0 };
                return nextLimbs(ctx, pc + 1, sp + 1, gas, out[0], out[1], out[2], out[3]);
            }
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            return next(ctx, pc + 1, sp + 1, gas, if (tos >= 256) 0 else sp[1] >> @as(u8, @intCast(tos)));
        }

        fn opSar(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x1D, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x1D, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime Word == u256) {
                const val = handler_abi.toLimbs(u256, sp[1]);
                const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
                    fused_limb_ops.sarLimbs(val, @truncate(t0))
                else blk: {
                    const sign: u64 = @bitCast(@as(i64, @bitCast(val[3])) >> 63);
                    break :blk .{ sign, sign, sign, sign };
                };
                return nextLimbs(ctx, pc + 1, sp + 1, gas, out[0], out[1], out[2], out[3]);
            }
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            return next(ctx, pc + 1, sp + 1, gas, verified_ops.sarFast(tos, sp[1]));
        }

        inline fn fitsI64Limbs(l: [4]u64) bool {
            const sign: u64 = @bitCast(@as(i64, @bitCast(l[0])) >> 63);
            return ((l[1] ^ sign) | (l[2] ^ sign) | (l[3] ^ sign)) == 0;
        }

        fn opMulWide(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            const a = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            const b = sp[1];
            const al = [4]u64{ t0, t1, t2, t3 };
            const bl = handler_abi.toLimbs(Word, b);
            const res: Word = if (fitsI64Limbs(al) and fitsI64Limbs(bl))
                @bitCast(@as(i256, @as(i128, @as(i64, @bitCast(t0))) * @as(i128, @as(i64, @bitCast(bl[0])))))
            else if ((t1 | t2 | t3) == 0)
                @as(Word, t0) *% b
            else if ((bl[1] | bl[2] | bl[3]) == 0)
                a *% @as(Word, bl[0])
            else
                a *% b;
            return next(ctx, pc + 1, sp + 1, gas, res);
        }

        fn opMul(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x02, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x02, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const bl = handler_abi.toLimbs(Word, sp[1]);
            if ((t1 | t2 | t3 | bl[1] | bl[2] | bl[3]) == 0) {
                @branchHint(.likely);
                const prod: u128 = @as(u128, t0) * @as(u128, bl[0]);
                return nextLimbs(ctx, pc + 1, sp + 1, gas, @truncate(prod), @truncate(prod >> 64), 0, 0);
            }
            return @call(handler_abi.tail_mod, outlined(&opMulWide), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn makeDivMod(comptime op: u8, comptime is_rem: bool, comptime is_signed: bool) Handler {
            const slow = &struct {
                fn run(
                    ctx: *Context,
                    pc: [*]const u8,
                    sp: [*]Word,
                    gas: Gas,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) ExitCode {
                    const a = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
                    const b = sp[1];
                    if (comptime is_signed) {
                        if (b == 0) return nextLimbs(ctx, pc + 1, sp + 1, gas, 0, 0, 0, 0);
                        const al = [4]u64{ t0, t1, t2, t3 };
                        const bl = handler_abi.toLimbs(Word, b);
                        if (fitsI64Limbs(al) and fitsI64Limbs(bl)) {
                            const a64: i64 = @bitCast(t0);
                            const b64: i64 = @bitCast(bl[0]);
                            if (!(a64 == std.math.minInt(i64) and b64 == -1)) {
                                const r64: i64 = if (comptime is_rem) @rem(a64, b64) else @divTrunc(a64, b64);
                                return next(ctx, pc + 1, sp + 1, gas, @bitCast(@as(i256, r64)));
                            }
                        }
                    }
                    const res = if (comptime !is_signed and !is_rem)
                        wide_arith.div(a, b)
                    else if (comptime is_signed and !is_rem)
                        verified_ops.sdivFromUnsignedQuotient(
                            a,
                            b,
                            wide_arith.div(verified_ops.absTwoComp(a), verified_ops.absTwoComp(b)),
                        )
                    else if (comptime !is_signed and is_rem)
                        wide_arith.rem(a, b)
                    else
                        verified_ops.smodFromUnsignedRem(
                            a,
                            wide_arith.rem(verified_ops.absTwoComp(a), verified_ops.absTwoComp(b)),
                        );
                    return next(ctx, pc + 1, sp + 1, gas, res);
                }
            }.run;
            return &struct {
                fn run(
                    ctx: *Context,
                    pc: [*]const u8,
                    sp: [*]Word,
                    gas_in: Gas,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) ExitCode {
                    const gas = checkGas(op, gas_in);
                    if (gas < 0) {
                        @branchHint(.cold);
                        return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                    }
                    if (underflows(op, ctx, sp)) {
                        @branchHint(.cold);
                        return @call(
                            handler_abi.tail_mod,
                            outlined(exitUnderflow),
                            .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                        );
                    }
                    const b_limbs = handler_abi.toLimbs(Word, sp[1]);
                    if ((t1 | t2 | t3 | b_limbs[1] | b_limbs[2] | b_limbs[3]) == 0) {
                        @branchHint(.likely);
                        const q: u64 = if (comptime is_rem) wide_arith.rem64(t0, b_limbs[0]) else wide_arith.div64(t0, b_limbs[0]);
                        return nextLimbs(ctx, pc + 1, sp + 1, gas, q, 0, 0, 0);
                    }
                    return @call(handler_abi.tail_mod, outlined(slow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                }
            }.run;
        }

        fn opAddmodSlow(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            return next(ctx, pc + 1, sp + 2, gas, wide_arith.addmod(tos, sp[1], sp[2]));
        }

        fn opAddmod(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x08, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x08, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const b = sp[1];
            const m = sp[2];
            const b_limbs = handler_abi.toLimbs(Word, b);
            const m_limbs = handler_abi.toLimbs(Word, m);
            if ((t1 | t2 | t3 | b_limbs[1] | b_limbs[2] | b_limbs[3] | m_limbs[1] | m_limbs[2] | m_limbs[3]) == 0) {
                return nextLimbs(ctx, pc + 1, sp + 2, gas, wide_arith.addmod64(t0, b_limbs[0], m_limbs[0]), 0, 0, 0);
            }
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            if (verified_ops.addmodOperandsReduced(tos, b, m)) {
                return next(ctx, pc + 1, sp + 2, gas, verified_ops.addmodReduced(tos, b, m));
            }
            return @call(handler_abi.tail_mod, outlined(opAddmodSlow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opMulmodSlow(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            return next(ctx, pc + 1, sp + 2, gas, wide_arith.mulmod(tos, sp[1], sp[2]));
        }

        fn opMulmod(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x09, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x09, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const b_limbs = handler_abi.toLimbs(Word, sp[1]);
            const m_limbs = handler_abi.toLimbs(Word, sp[2]);
            if ((t1 | t2 | t3 | b_limbs[1] | b_limbs[2] | b_limbs[3] | m_limbs[1] | m_limbs[2] | m_limbs[3]) == 0) {
                return nextLimbs(ctx, pc + 1, sp + 2, gas, wide_arith.mulmod64(t0, b_limbs[0], m_limbs[0]), 0, 0, 0);
            }
            return @call(handler_abi.tail_mod, outlined(opMulmodSlow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opIszero(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x15, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x15, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const z: u64 = @intFromBool((t0 | t1 | t2 | t3) == 0);
            return nextLimbs(ctx, pc + 1, sp, gas, z, 0, 0, 0);
        }

        fn opNot(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x19, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x19, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            return nextLimbs(ctx, pc + 1, sp, gas, ~t0, ~t1, ~t2, ~t3);
        }

        fn opKeccak(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x20, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x20, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime FrameType.Memory.is_flat) {
                const size = sp[1];
                if (size == 0) {
                    @branchHint(.unlikely);
                    return next(ctx, pc + 1, sp + 1, gas, keccak_fast.EMPTY_HASH_WORD);
                }
                const sl = handler_abi.toLimbs(Word, size);
                if ((t1 | t2 | t3 | (t0 >> 32) | sl[1] | sl[2] | sl[3] | (sl[0] >> 32)) == 0) {
                    if (t0 + sl[0] <= @as(u64, ctx.frame.memory.flat.len)) {
                        @branchHint(.likely);
                        const off: usize = @intCast(t0);
                        const len: usize = @intCast(sl[0]);
                        const word_gas: u64 = ((@as(u64, len) + 31) >> 5) * 6;
                        const gas_after = verified_ops.chargeGasChecked(Gas, gas, word_gas) orelse {
                            @branchHint(.cold);
                            return @call(
                                handler_abi.tail_mod,
                                outlined(exitOog),
                                .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                            );
                        };
                        const slice = ctx.frame.memory.flat.data[off .. off + len];
                        const hash = if (comptime FrameType.config.enable_keccak_cache)
                            keccak_cache.keccak256Word(slice)
                        else
                            keccak_fast.keccak256Word(slice);
                        return next(ctx, pc + 1, sp + 1, gas_after, hash);
                    }
                }
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opAddress(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x30, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x30, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return next(ctx, pc + 1, sp - 1, gas, loadU160BigEndian(&ctx.frame.contract_address.bytes));
        }

        fn opOrigin(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x32, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x32, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            const origin = ctx.evm.get_tx_origin();
            return next(ctx, pc + 1, sp - 1, gas, loadU160BigEndian(&origin.bytes));
        }

        fn opCaller(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x33, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x33, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return next(ctx, pc + 1, sp - 1, gas, loadU160BigEndian(&ctx.frame.caller.bytes));
        }

        fn opCallvalue(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x34, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x34, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return next(ctx, pc + 1, sp - 1, gas, ctx.frame.value);
        }

        fn opCalldataloadSlow(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            return next(ctx, pc + 1, sp, gas, Baseline.calldataLoadWord(ctx.frame.calldata_slice, tos));
        }

        fn opCalldataload(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x35, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x35, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const cd = ctx.frame.calldata_slice;
            if ((t1 | t2 | t3 | (t0 >> 32)) == 0 and t0 + 32 <= cd.len) {
                @branchHint(.likely);
                return next(ctx, pc + 1, sp, gas, memory_mod.loadWordBigEndian(cd[@as(usize, @intCast(t0))..][0..32]));
            }
            return @call(handler_abi.tail_mod, outlined(&opCalldataloadSlow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opCalldatasize(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x36, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x36, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return nextLimbs(ctx, pc + 1, sp - 1, gas, ctx.frame.calldata_slice.len, 0, 0, 0);
        }

        fn opCalldatacopySlow(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            var gas = gas_in;
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            if (Baseline.calldatacopyInline(ctx.frame, &gas, tos, sp[1], sp[2])) {
                const new_sp = sp + 3;
                return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opCalldatacopy(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x37, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x37, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (sp[2] == 0) {
                const new_sp = sp + 3;
                return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
            }
            return @call(handler_abi.tail_mod, outlined(&opCalldatacopySlow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opCodesize(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x38, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x38, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return nextLimbs(ctx, pc + 1, sp - 1, gas, ctx.code_len, 0, 0, 0);
        }

        fn opCodecopy(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x39, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x39, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const len_word = sp[2];
            if (len_word == 0) {
                const new_sp = sp + 3;
                return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
            }
            if (comptime FrameType.Memory.is_flat) {
                const ol = handler_abi.toLimbs(Word, sp[1]);
                const ll = handler_abi.toLimbs(Word, len_word);
                // Fast check: destination, code offset, and copy length all fit in u32.
                const all_u32 = (t1 | t2 | t3 | (t0 >> 32) |
                    ol[1] | ol[2] | ol[3] | (ol[0] >> 32) |
                    ll[1] | ll[2] | ll[3] | (ll[0] >> 32)) == 0;
                if (all_u32) {
                    if (t0 + ll[0] <= @as(u64, ctx.frame.memory.flat.len) and ol[0] + ll[0] <= @as(u64, ctx.code_len)) {
                        @branchHint(.likely);
                        const dst: usize = @intCast(t0);
                        const src: usize = @intCast(ol[0]);
                        const len: usize = @intCast(ll[0]);
                        const copy_gas: u64 = ((@as(u64, len) + 31) >> 5) * 3;
                        const gas_after = verified_ops.chargeGasChecked(Gas, gas, copy_gas) orelse {
                            @branchHint(.cold);
                            return @call(
                                handler_abi.tail_mod,
                                outlined(exitOog),
                                .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                            );
                        };
                        @memcpy(ctx.frame.memory.flat.data[dst .. dst + len], ctx.code_ptr[src .. src + len]);
                        const new_sp = sp + 3;
                        return next(ctx, pc + 1, new_sp, gas_after, new_sp[0]);
                    }
                }
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opExtcodesize(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x3B, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x3B, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime @hasDecl(FrameType.config.DatabaseType, "cachedCode") and
                !@hasDecl(FrameType.config.DatabaseType, "evmc_get_code_size"))
            {
                const addr = address_utils.fromWord(Word, handler_abi.fromLimbs(Word, t0, t1, t2, t3));
                if (ctx.frame.getDatabase().cachedCode(addr.bytes)) |hit| {
                    const access_cost = ctx.evm.access_address(addr) catch {
                        @branchHint(.cold);
                        flush(ctx, sp, gas, handler_abi.fromLimbs(Word, t0, t1, t2, t3));
                        return .allocation_error;
                    };
                    const surcharge: u64 = if (comptime fork_gas.hasAccessLists(hardfork))
                        access_cost -| op_table[0x3B].gas
                    else
                        0;
                    const gas_after = if (surcharge == 0)
                        gas
                    else
                        verified_ops.chargeGasChecked(Gas, gas, surcharge) orelse {
                            @branchHint(.cold);
                            return @call(
                                handler_abi.tail_mod,
                                outlined(exitOog),
                                .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                            );
                        };
                    return nextLimbs(ctx, pc + 1, sp, gas_after, hit.bytes.len, 0, 0, 0);
                }
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opExtcodehash(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x3F, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x3F, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime @hasDecl(FrameType.config.DatabaseType, "cachedCode") and
                !@hasDecl(FrameType.config.DatabaseType, "evmc_get_code_hash"))
            {
                const addr = address_utils.fromWord(Word, handler_abi.fromLimbs(Word, t0, t1, t2, t3));
                if (ctx.frame.getDatabase().cachedCode(addr.bytes)) |hit| {
                    if (hit.bytes.len != 0) {
                        const access_cost = ctx.evm.access_address(addr) catch {
                            @branchHint(.cold);
                            flush(ctx, sp, gas, handler_abi.fromLimbs(Word, t0, t1, t2, t3));
                            return .allocation_error;
                        };
                        const surcharge: u64 = if (comptime fork_gas.hasAccessLists(hardfork))
                            access_cost -| op_table[0x3F].gas
                        else
                            0;
                        const gas_after = if (surcharge == 0)
                            gas
                        else
                            verified_ops.chargeGasChecked(Gas, gas, surcharge) orelse {
                                @branchHint(.cold);
                                return @call(
                                    handler_abi.tail_mod,
                                    outlined(exitOog),
                                    .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                                );
                            };
                        return next(ctx, pc + 1, sp, gas_after, memory_mod.loadWordBigEndian(&hit.hash));
                    }
                }
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opReturndatasize(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x3D, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x3D, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            const len: u64 = if (ctx.evm.get_return_data()) |d| d.len else 0;
            return nextLimbs(ctx, pc + 1, sp - 1, gas, len, 0, 0, 0);
        }

        fn opReturndatacopySlow(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            var gas = gas_in;
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            if (Baseline.returndatacopyInline(ctx.frame, ctx.evm, &gas, tos, sp[1], sp[2])) {
                const new_sp = sp + 3;
                return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opReturndatacopy(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x3E, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x3E, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            return @call(handler_abi.tail_mod, outlined(&opReturndatacopySlow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opGasprice(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x3A, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x3A, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return next(ctx, pc + 1, sp - 1, gas, ctx.evm.get_gas_price());
        }

        fn opCoinbase(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x41, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x41, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return next(ctx, pc + 1, sp - 1, gas, loadU160BigEndian(&ctx.evm.get_block_info().coinbase.bytes));
        }

        fn opPrevrandao(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x44, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x44, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            const block_info = ctx.evm.get_block_info();
            const val: Word = if (comptime hardfork.isAtLeast(.MERGE))
                std.mem.readInt(u256, &block_info.prev_randao, .big)
            else
                block_info.difficulty;
            return next(ctx, pc + 1, sp - 1, gas, val);
        }

        fn opGaslimit(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x45, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x45, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return nextLimbs(ctx, pc + 1, sp - 1, gas, ctx.evm.get_block_info().gas_limit, 0, 0, 0);
        }

        fn opTimestamp(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x42, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x42, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return nextLimbs(ctx, pc + 1, sp - 1, gas, ctx.evm.get_block_info().timestamp, 0, 0, 0);
        }

        fn opNumber(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x43, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x43, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return nextLimbs(ctx, pc + 1, sp - 1, gas, ctx.evm.get_block_info().number, 0, 0, 0);
        }

        fn opChainid(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x46, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x46, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return next(ctx, pc + 1, sp - 1, gas, ctx.evm.get_chain_id());
        }

        fn opSelfbalance(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x47, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x47, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return next(ctx, pc + 1, sp - 1, gas, ctx.evm.get_balance(ctx.frame.contract_address));
        }

        fn opBasefee(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x48, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x48, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return next(ctx, pc + 1, sp - 1, gas, ctx.evm.get_block_info().base_fee);
        }

        fn opSlotnum(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x4B, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x4B, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return next(ctx, pc + 1, sp - 1, gas, @as(Word, ctx.evm.get_block_info().slot_number));
        }

        fn opPop(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x50, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x50, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const new_sp = sp + 1;
            return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
        }

        fn opMloadGrow(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            var gas = gas_in;
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            if (Baseline.mloadInline(ctx.frame, &gas, tos)) |val| {
                return next(ctx, pc + 1, sp, gas, val);
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opMload(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x51, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x51, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime FrameType.Memory.is_flat) {
                const mem_len = ctx.frame.memory.flat.len;
                if ((t1 | t2 | t3 | (t0 >> 32)) == 0 and t0 + 32 <= mem_len) {
                    @branchHint(.likely);
                    const ptr: *const [32]u8 = @ptrCast(ctx.frame.memory.flat.data + @as(usize, @intCast(t0)));
                    return next(ctx, pc + 1, sp, gas, memory_mod.loadWordBigEndian(ptr));
                }
            } else {
                const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
                if (ctx.frame.memory.word_in_bounds(tos)) {
                    @branchHint(.likely);
                    return next(
                        ctx,
                        pc + 1,
                        sp,
                        gas,
                        memory_mod.loadWordBigEndian(ctx.frame.memory.word_ptr_unchecked(tos)),
                    );
                }
            }
            return @call(handler_abi.tail_mod, outlined(&opMloadGrow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opMstoreGrow(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            var gas = gas_in;
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            if (Baseline.mstoreInline(ctx.frame, &gas, tos, sp[1])) {
                const new_sp = sp + 2;
                return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opMstore(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x52, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x52, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime FrameType.Memory.is_flat) {
                const mem_len = ctx.frame.memory.flat.len;
                if ((t1 | t2 | t3 | (t0 >> 32)) == 0 and t0 + 32 <= mem_len) {
                    @branchHint(.likely);
                    const ptr: *[32]u8 = @ptrCast(ctx.frame.memory.flat.data + @as(usize, @intCast(t0)));
                    memory_mod.storeWordBigEndian(ptr, sp[1]);
                    const new_sp = sp + 2;
                    return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
                }
            } else {
                const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
                if (ctx.frame.memory.word_in_bounds(tos)) {
                    @branchHint(.likely);
                    memory_mod.storeWordBigEndian(ctx.frame.memory.word_ptr_unchecked(tos), sp[1]);
                    const new_sp = sp + 2;
                    return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
                }
            }
            return @call(handler_abi.tail_mod, outlined(&opMstoreGrow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opMstore8(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x53, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x53, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime FrameType.Memory.is_flat) {
                const mem_len = ctx.frame.memory.flat.len;
                if ((t1 | t2 | t3) == 0 and t0 < mem_len) {
                    @branchHint(.likely);
                    ctx.frame.memory.flat.data[@as(usize, @intCast(t0))] = @truncate(sp[1]);
                    const new_sp = sp + 2;
                    return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
                }
            } else {
                const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
                if (ctx.frame.memory.byte_in_bounds(tos)) {
                    @branchHint(.likely);
                    ctx.frame.memory.byte_ptr_unchecked(tos).* = @truncate(sp[1]);
                    const new_sp = sp + 2;
                    return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
                }
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opSloadMiss(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            var gas = gas_in;
            var slot = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            if (comptime has_warm_slots) {
                const contract_addr = ctx.frame.contract_address;
                const evm = ctx.evm;
                const database = ctx.frame.getDatabase();
                const hash = slot_hash.hash(contract_addr.bytes, slot);
                const ws = evm.getWarmSlotsFor(@intFromPtr(database)) catch {
                    flush(ctx, sp, gas, slot);
                    return .allocation_error;
                };
                const access_cost = evm.access_storage_slot_hashed(contract_addr, slot, hash) catch {
                    flush(ctx, sp, gas, slot);
                    return .allocation_error;
                };
                const surcharge: u64 = if (comptime fork_gas.hasAccessLists(hardfork))
                    access_cost -| @as(u64, op_table[0x54].gas)
                else
                    0;
                if (surcharge != 0) {
                    gas = verified_ops.chargeGasChecked(Gas, gas, surcharge) orelse {
                        flush(ctx, sp, 0, slot);
                        return .out_of_gas;
                    };
                }
                const read_entry = database.read_storage_entry_hashed(contract_addr.bytes, slot, hash);
                if (read_entry.slot_ptr != null or read_entry.value == 0) {
                    const known_original = (surcharge > 0) or !evm.journal.original_storage_dirty;
                    const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
                    entry.* = FrameType.Evm.WarmSlotEntry.make(
                        slot,
                        if (known_original) read_entry.value else 0,
                        evm.journal.version,
                        evm.access_list.version,
                        database.storage_epoch,
                        0,
                        read_entry.slot_ptr,
                        contract_addr.bytes,
                        known_original,
                        false,
                        read_entry.writable,
                    );
                }
                return next(ctx, pc + 1, sp, gas, read_entry.value);
            }
            if (Baseline.sloadInline(ctx.frame, ctx.evm, &gas, &slot)) |halt| {
                flush(ctx, sp, gas, slot);
                return halt;
            }
            return next(ctx, pc + 1, sp, gas, slot);
        }

        const has_evmc_storage = @hasDecl(FrameType.config.DatabaseType, "evmc_access_storage_bytes32") and
            @hasDecl(FrameType.config.DatabaseType, "evmc_get_storage_bytes32") and
            @hasDecl(FrameType.config.DatabaseType, "evmc_set_storage_bytes32");

        fn opSloadEvmc(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const db = ctx.frame.getDatabase();
            if (!db.hasHost()) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
            }
            var gas = gas_in;
            const slot = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            const EvmcAddr = FrameType.config.DatabaseType.EvmcTypes.EvmcAddress;
            const c_addr = EvmcAddr{ .bytes = ctx.frame.contract_address.bytes };
            var c_key: FrameType.config.DatabaseType.EvmcTypes.EvmcBytes32 = undefined;
            memory_mod.storeWordBigEndian(&c_key.bytes, slot);
            if (comptime fork_gas.hasAccessLists(hardfork)) {
                if (db.evmc_access_storage_bytes32(&c_addr, &c_key).?) {
                    const surcharge: u64 = cold_sload_cost -| @as(u64, op_table[0x54].gas);
                    if (surcharge != 0) {
                        gas = verified_ops.chargeGasChecked(Gas, gas, surcharge) orelse {
                            flush(ctx, sp, 0, slot);
                            return .out_of_gas;
                        };
                    }
                }
            }
            const value = db.evmc_get_storage_bytes32(&c_addr, &c_key, slot).?;
            return next(ctx, pc + 1, sp, gas, value);
        }

        fn opSload(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x54, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x54, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime has_evmc_storage) {
                return @call(handler_abi.tail_mod, outlined(&opSloadEvmc), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime has_warm_slots) {
                const evm = ctx.evm;
                if (evm.warm_slots) |ws| {
                    const database = ctx.frame.getDatabase();
                    if (evm.warm_slots_db_ptr == @intFromPtr(database)) {
                        const slot = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
                        const contract_addr = ctx.frame.contract_address;
                        const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
                        if (entry.journal_ver == evm.journal.version and entry.access_ver == evm.access_list.version and
                            entry.db_epoch == database.storage_epoch and entry.slotU256() == slot and
                            slot_key.bytesEqual(20, &entry.address, &contract_addr.bytes))
                        {
                            @branchHint(.likely);
                            return next(ctx, pc + 1, sp, gas, if (entry.slotPtr()) |ptr| ptr.* else 0);
                        }
                    }
                }
                return @call(handler_abi.tail_mod, outlined(&opSloadMiss), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (comptime hashed_storage) {
                return @call(handler_abi.tail_mod, outlined(&opSloadMiss), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opSstoreMiss(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            const slot = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            const value = sp[1];
            const new_sp = sp + 2;
            const addr = ctx.frame.contract_address;
            const db = ctx.frame.getDatabase();
            const hash = slot_hash.hash(addr.bytes, slot);
            if (comptime has_warm_slots) {
                const evm = ctx.evm;
                if (evm.warm_slots) |ws| {
                    if (evm.warm_slots_db_ptr == @intFromPtr(db)) {
                        const entry = &ws[FrameType.Evm.warmSlotIndex(addr.bytes, slot)];
                        if (entry.has_original and
                            entry.journal_ver == evm.journal.version and entry.access_ver == evm.access_list.version and
                            entry.db_epoch == db.storage_epoch and entry.slotU256() == slot and
                            slot_key.bytesEqual(20, &entry.address, &addr.bytes))
                        {
                            const current: u256 = if (entry.slotPtr()) |p| p.* else 0;
                            const cost = fork_gas.sstoreCostFor(hardfork, .{
                                .original = entry.originalU256(),
                                .current = current,
                                .new = value,
                                .is_cold = false,
                            });
                            var gas_after = verified_ops.chargeGasChecked(Gas, gas_in, cost.gas) orelse {
                                flush(ctx, new_sp, 0, new_sp[0]);
                                return .out_of_gas;
                            };
                            if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                                if (cost.state_gas > 0 and !evm.chargeStateGasSigned(Gas, cost.state_gas, &gas_after)) {
                                    flush(ctx, new_sp, 0, new_sp[0]);
                                    return .out_of_gas;
                                }
                            }
                            if (evm.is_static_context()) {
                                flush(ctx, new_sp, gas_after, new_sp[0]);
                                return .write_protection;
                            }
                            if (value != current) {
                                if (!entry.original_recorded) {
                                    evm.record_storage_change_hashed(addr, slot, hash, entry.originalU256()) catch {
                                        flush(ctx, new_sp, gas_after, new_sp[0]);
                                        return .allocation_error;
                                    };
                                    entry.original_recorded = true;
                                }
                                const snap_ep = db.snapshot_epoch;
                                const fast_ok = if (entry.writable) blk: {
                                    if (entry.slotPtr()) |slot_ptr| {
                                        if (entry.undo_snapshot_ver == snap_ep and (current == 0) == (value == 0)) {
                                            @branchHint(.likely);
                                            slot_ptr.* = value;
                                            break :blk true;
                                        }
                                        const ok = db.try_update_slot_fast(addr.bytes, slot, hash, slot_ptr, current, value);
                                        if (ok) entry.undo_snapshot_ver = snap_ep;
                                        break :blk ok;
                                    }
                                    break :blk false;
                                } else false;
                                if (!fast_ok) {
                                    const new_ptr = db.set_storage_hashed_ptr(addr.bytes, slot, hash, value) catch |err| {
                                        flush(ctx, new_sp, gas_after, new_sp[0]);
                                        return if (err == error.WriteProtection) .write_protection else .allocation_error;
                                    };
                                    entry.db_epoch = db.storage_epoch;
                                    entry.undo_snapshot_ver = snap_ep;
                                    entry.setSlotPtr(new_ptr);
                                    entry.writable = true;
                                }
                            }
                            if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                                if (cost.state_gas_refund > 0) evm.refundStateGasSigned(Gas, cost.state_gas_refund, &gas_after);
                            }
                            if (cost.refund > 0) {
                                evm.add_gas_refund(@intCast(cost.refund));
                            } else if (cost.refund < 0) {
                                const taken: u64 = @intCast(-cost.refund);
                                if (taken > evm.gas_refund_counter) {
                                    flush(ctx, new_sp, gas_after, new_sp[0]);
                                    return .gas_overflow;
                                }
                                evm.gas_refund_counter -= taken;
                            }
                            return nextAfterBlockOp(ctx, pc, new_sp, gas_after, new_sp[0]);
                        }
                    }
                }
            }
            const read_entry = if (comptime has_warm_slots)
                db.read_storage_entry_hashed(addr.bytes, slot, hash)
            else blk: {
                const loaded = db.read_storage_hashed(addr.bytes, slot, hash);
                const cur = if (comptime Baseline.read_can_fail) loaded catch {
                    flush(ctx, new_sp, gas_in, new_sp[0]);
                    return .allocation_error;
                } else loaded;
                break :blk .{ .value = cur, .slot_ptr = @as(?*u256, null), .writable = false };
            };
            const current = read_entry.value;
            const access_cost = ctx.evm.access_storage_slot_hashed(addr, slot, hash) catch {
                flush(ctx, new_sp, gas_in, new_sp[0]);
                return .allocation_error;
            };
            const original_opt = ctx.evm.get_original_storage_hashed(addr, slot, hash);
            const original = original_opt orelse current;
            const cost = fork_gas.sstoreCostFor(hardfork, .{
                .original = original,
                .current = current,
                .new = value,
                .is_cold = access_cost == cold_sload_cost,
                .cold_cost = cold_sload_cost,
            });
            var gas_after = verified_ops.chargeGasChecked(Gas, gas_in, cost.gas) orelse {
                flush(ctx, new_sp, 0, new_sp[0]);
                return .out_of_gas;
            };
            if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                if (cost.state_gas > 0 and !ctx.evm.chargeStateGasSigned(Gas, cost.state_gas, &gas_after)) {
                    flush(ctx, new_sp, 0, new_sp[0]);
                    return .out_of_gas;
                }
            }
            if (ctx.evm.is_static_context()) {
                flush(ctx, new_sp, gas_after, new_sp[0]);
                return .write_protection;
            }
            var final_slot_ptr: ?*u256 = read_entry.slot_ptr;
            var final_writable: bool = read_entry.writable;
            if (value != current) {
                if (original_opt == null) {
                    ctx.evm.record_storage_change_hashed(addr, slot, hash, original) catch {
                        flush(ctx, new_sp, gas_after, new_sp[0]);
                        return .allocation_error;
                    };
                }
                const updated_fast = if (comptime has_warm_slots) blk: {
                    if (read_entry.writable) {
                        if (read_entry.slot_ptr) |slot_ptr| {
                            break :blk db.try_update_slot_fast(addr.bytes, slot, hash, slot_ptr, current, value);
                        }
                    }
                    break :blk false;
                } else false;
                if (!updated_fast) {
                    if (comptime has_warm_slots and @hasDecl(FrameType.config.DatabaseType, "set_storage_hashed_ptr")) {
                        final_slot_ptr = (if (!read_entry.writable and comptime @hasDecl(FrameType.config.DatabaseType, "set_absent_storage_hashed_ptr"))
                            db.set_absent_storage_hashed_ptr(addr.bytes, slot, hash, value)
                        else
                            db.set_storage_hashed_ptr(addr.bytes, slot, hash, value)) catch |err| {
                            flush(ctx, new_sp, gas_after, new_sp[0]);
                            return if (err == error.WriteProtection) .write_protection else .allocation_error;
                        };
                        final_writable = true;
                    } else {
                        db.set_storage_hashed(addr.bytes, slot, hash, value) catch |err| {
                            flush(ctx, new_sp, gas_after, new_sp[0]);
                            return if (err == error.WriteProtection) .write_protection else .allocation_error;
                        };
                        final_slot_ptr = null;
                        final_writable = false;
                    }
                }
            }
            if (comptime has_warm_slots) {
                if (final_slot_ptr != null or value == 0) {
                    const ws = ctx.evm.getWarmSlotsFor(@intFromPtr(db)) catch {
                        flush(ctx, new_sp, gas_after, new_sp[0]);
                        return .allocation_error;
                    };
                    const entry = &ws[FrameType.Evm.warmSlotIndex(addr.bytes, slot)];
                    entry.* = FrameType.Evm.WarmSlotEntry.make(
                        slot,
                        original,
                        ctx.evm.journal.version,
                        ctx.evm.access_list.version,
                        db.storage_epoch,
                        if (value != current) db.snapshot_epoch else 0,
                        final_slot_ptr,
                        addr.bytes,
                        true,
                        original_opt != null or value != current,
                        final_writable,
                    );
                }
            }
            if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                if (cost.state_gas_refund > 0) ctx.evm.refundStateGasSigned(Gas, cost.state_gas_refund, &gas_after);
            }
            if (cost.refund > 0) {
                ctx.evm.add_gas_refund(@intCast(cost.refund));
            } else if (cost.refund < 0) {
                const taken: u64 = @intCast(-cost.refund);
                if (taken > ctx.evm.gas_refund_counter) {
                    flush(ctx, new_sp, gas_after, new_sp[0]);
                    return .gas_overflow;
                }
                ctx.evm.gas_refund_counter -= taken;
            }
            return nextAfterBlockOp(ctx, pc, new_sp, gas_after, new_sp[0]);
        }

        fn opSstoreEvmc(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const db = ctx.frame.getDatabase();
            if (!db.hasHost()) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
            }
            const new_sp = sp + 2;
            if (ctx.evm.is_static_context()) {
                @branchHint(.cold);
                flush(ctx, new_sp, gas_in, new_sp[0]);
                return .write_protection;
            }
            if (gas_in <= @as(Gas, @intCast(fork_gas.sstore_sentry_gas))) {
                @branchHint(.cold);
                flush(ctx, new_sp, 0, new_sp[0]);
                return .out_of_gas;
            }
            var gas = gas_in;
            const slot = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            const value = sp[1];
            const EvmcAddr = FrameType.config.DatabaseType.EvmcTypes.EvmcAddress;
            const c_addr = EvmcAddr{ .bytes = ctx.frame.contract_address.bytes };
            var c_key: FrameType.config.DatabaseType.EvmcTypes.EvmcBytes32 = undefined;
            memory_mod.storeWordBigEndian(&c_key.bytes, slot);
            if (comptime fork_gas.hasAccessLists(hardfork)) {
                if (db.evmc_access_storage_bytes32(&c_addr, &c_key).?) {
                    gas = verified_ops.chargeGasChecked(Gas, gas, cold_sload_cost) orelse {
                        flush(ctx, new_sp, 0, new_sp[0]);
                        return .out_of_gas;
                    };
                }
            }
            const status = (db.evmc_set_storage_bytes32(&c_addr, &c_key, slot, value) catch {
                flush(ctx, new_sp, gas, new_sp[0]);
                return .allocation_error;
            }).?;
            const cost = fork_gas.sstoreCostForEvmcStatus(hardfork, status, false) orelse {
                flush(ctx, new_sp, gas, new_sp[0]);
                return .allocation_error;
            };
            gas = verified_ops.chargeGasChecked(Gas, gas, cost.gas) orelse {
                flush(ctx, new_sp, 0, new_sp[0]);
                return .out_of_gas;
            };
            db.evmc_add_refund(cost.refund);
            return nextAfterBlockOp(ctx, pc, new_sp, gas, new_sp[0]);
        }

        fn opSstore(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            if (underflows(0x55, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
            }
            if (comptime has_evmc_storage and fork_gas.sstoreHasSentry(hardfork) and !hardfork.isAtLeast(.AMSTERDAM)) {
                return @call(handler_abi.tail_mod, outlined(&opSstoreEvmc), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
            }
            if (comptime hashed_sstore and fork_gas.sstoreHasSentry(hardfork)) {
                if (gas_in <= @as(Gas, @intCast(fork_gas.sstore_sentry_gas))) {
                    @branchHint(.cold);
                    return @call(
                        handler_abi.tail_mod,
                        outlined(&delegateCharged),
                        .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 },
                    );
                }
                if (comptime has_warm_slots) {
                    const evm = ctx.evm;
                    if (evm.warm_slots) |ws| {
                        const database = ctx.frame.getDatabase();
                        if (evm.warm_slots_db_ptr == @intFromPtr(database)) {
                            const slot = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
                            const value = sp[1];
                            const contract_addr = ctx.frame.contract_address;
                            const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
                            if (entry.has_original and
                                entry.journal_ver == evm.journal.version and entry.access_ver == evm.access_list.version and
                                entry.db_epoch == database.storage_epoch and entry.slotU256() == slot and
                                slot_key.bytesEqual(20, &entry.address, &contract_addr.bytes) and !evm.is_static_context())
                            {
                                const slot_ptr = entry.slotPtr();
                                const current_value: u256 = if (slot_ptr) |p| p.* else 0;
                                const can_inplace = (value == current_value) or
                                    (entry.writable and entry.original_recorded and slot_ptr != null and
                                        entry.undo_snapshot_ver == database.snapshot_epoch and
                                        (current_value == 0) == (value == 0));
                                if (can_inplace) {
                                    @branchHint(.likely);
                                    const new_sp = sp + 2;
                                    const cost = fork_gas.sstoreCostWarmInplace(
                                        hardfork,
                                        entry.originalU256(),
                                        current_value,
                                        value,
                                    );
                                    const gas_after = verified_ops.chargeGasChecked(Gas, gas_in, cost.gas) orelse {
                                        @branchHint(.cold);
                                        flush(ctx, new_sp, 0, new_sp[0]);
                                        return .out_of_gas;
                                    };
                                    if (value != current_value) {
                                        slot_ptr.?.* = value;
                                    }
                                    if (cost.refund > 0) {
                                        evm.gas_refund_counter += @intCast(cost.refund);
                                    }
                                    return nextAfterBlockOp(ctx, pc, new_sp, gas_after, new_sp[0]);
                                }
                            }
                        }
                    }
                }
                return @call(handler_abi.tail_mod, outlined(&opSstoreMiss), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
        }

        fn opTload(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x5C, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x5C, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const slot = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            const value = ctx.frame.getDatabase().get_transient_storage(ctx.frame.contract_address.bytes, slot) catch {
                @branchHint(.cold);
                flush(ctx, sp, gas, slot);
                return .allocation_error;
            };
            return next(ctx, pc + 1, sp, gas, value);
        }

        fn opTstore(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x5D, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x5D, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const slot = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            const value = sp[1];
            const new_sp = sp + 2;
            if (ctx.evm.is_static_context()) {
                @branchHint(.cold);
                flush(ctx, new_sp, gas, new_sp[0]);
                return .write_protection;
            }
            ctx.frame.getDatabase().set_transient_storage(ctx.frame.contract_address.bytes, slot, value) catch |err| {
                @branchHint(.cold);
                flush(ctx, new_sp, gas, new_sp[0]);
                return if (err == error.WriteProtection) .write_protection else .allocation_error;
            };
            return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
        }

        /// Outlined cold jump validator + loop promoter. Called only on first visit to
        /// a JUMPDEST, before bitmap spill, on promotion, or on invalid targets.
        fn makeJumpSlow(comptime pop_count: usize) Handler {
            return &struct {
                fn run(
                    ctx: *Context,
                    pc: [*]const u8,
                    sp: [*]Word,
                    gas: Gas,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) ExitCode {
                    @branchHint(.cold);
                    const dest = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
                    const new_sp = sp + pop_count;
                    const new_tos = new_sp[0];
                    if (dest >= ctx.code_len) {
                        flush(ctx, new_sp, gas, new_tos);
                        return .invalid_jump;
                    }
                    const target: usize = @intCast(dest);
                    if (comptime single_block) {
                        if (!ctx.schedule_jd.contains(ctx.code_ptr[0..ctx.code_len], target)) {
                            flush(ctx, new_sp, gas, new_tos);
                            return .invalid_jump;
                        }
                        return enterBlock(ctx, target, new_sp, gas, new_tos);
                    }
                    const cur_pc = @intFromPtr(pc) - @intFromPtr(ctx.code_ptr);
                    var looping = false;
                    if (ctx.shared_jd) |jd| {
                        if (!jd.contains(ctx.code_ptr[0..ctx.code_len], target)) {
                            flush(ctx, new_sp, gas, new_tos);
                            return .invalid_jump;
                        }
                        if (target <= cur_pc) ctx.cold_jumps.noteBackJump(cur_pc, target, ctx.code_len, &looping);
                    } else {
                        switch (ctx.cold_jumps.validate(
                            ctx.code_ptr[0..ctx.code_len],
                            target,
                            cur_pc,
                            ctx.scratch,
                            &looping,
                        )) {
                            .valid => {},
                            .invalid => {
                                flush(ctx, new_sp, gas, new_tos);
                                return .invalid_jump;
                            },
                            .allocation_error => {
                                flush(ctx, new_sp, gas, new_tos);
                                return .allocation_error;
                            },
                        }
                        if (ctx.jd_bits == null) {
                            if (ctx.cold_jumps.own_jumpdests) |jd| ctx.jd_bits = jd.bits.ptr;
                        }
                    }
                    if (looping and ctx.allow_promote) {
                        ctx.promoted = true;
                        ctx.promote_pc = target;
                        flush(ctx, new_sp, gas, new_tos);
                        return .stop;
                    }
                    const limbs = handler_abi.toLimbs(Word, new_tos);
                    return @call(
                        handler_abi.tail_mod,
                        opJumpdest,
                        .{ ctx, ctx.code_ptr + target, new_sp, gas, limbs[0], limbs[1], limbs[2], limbs[3] },
                    );
                }
            }.run;
        }

        const jumpSlow = makeJumpSlow(1);
        const jumpiSlow = makeJumpSlow(2);

        /// Fast inline bitmap check for `JUMP`/`JUMPI`: zero stack frame on cached targets.
        inline fn fastBitmapJump(
            comptime slow_handler: Handler,
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            new_sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) ExitCode {
            if (comptime single_block) {
                if ((t1 | t2 | t3) == 0 and t0 < ctx.code_len) {
                    const target: usize = @intCast(t0);
                    if (ctx.schedule_jd.contains(ctx.code_ptr[0..ctx.code_len], target)) {
                        return enterBlock(ctx, target, new_sp, gas, new_sp[0]);
                    }
                }
                flush(ctx, new_sp, gas, new_sp[0]);
                return .invalid_jump;
            }
            if ((t1 | t2 | t3) == 0 and t0 < ctx.code_len) {
                if (ctx.jd_bits) |bits| {
                    const target: usize = @intCast(t0);
                    const is_valid_jumpdest = ctx.code_ptr[target] == 0x5B and
                        (bits[target >> 3] & (@as(u8, 1) << @as(u3, @truncate(target)))) != 0;
                    if (is_valid_jumpdest) {
                        const target_ptr = ctx.code_ptr + target;
                        const gas_after_jd = checkGas(0x5B, gas);
                        if (gas_after_jd >= 0) {
                            if (@intFromPtr(target_ptr) > @intFromPtr(pc)) {
                                @branchHint(.likely);
                                return next(ctx, target_ptr + 1, new_sp, gas_after_jd, new_sp[0]);
                            }
                            var looping = false;
                            const cur_pc = @intFromPtr(pc) - @intFromPtr(ctx.code_ptr);
                            ctx.cold_jumps.noteBackJump(cur_pc, target, ctx.code_len, &looping);
                            if (!looping or !ctx.allow_promote) {
                                return next(ctx, target_ptr + 1, new_sp, gas_after_jd, new_sp[0]);
                            }
                        }
                    }
                }
            }
            return @call(handler_abi.tail_mod, outlined(slow_handler), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opJump(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x56, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x56, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            return fastBitmapJump(jumpSlow, ctx, pc, sp, sp + 1, gas, t0, t1, t2, t3);
        }

        fn opJumpi(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x57, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x57, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const new_sp = sp + 2;
            if (sp[1] == 0) return nextAfterBlockOp(ctx, pc, new_sp, gas, new_sp[0]);
            return fastBitmapJump(jumpiSlow, ctx, pc, sp, new_sp, gas, t0, t1, t2, t3);
        }

        fn opPc(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x58, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x58, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            const offset: u64 = @intFromPtr(pc) - @intFromPtr(ctx.code_ptr);
            return nextLimbs(ctx, pc + 1, sp - 1, gas, offset, 0, 0, 0);
        }

        fn opMsize(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x59, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x59, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return nextLimbs(ctx, pc + 1, sp - 1, gas, ctx.frame.memory.size(), 0, 0, 0);
        }

        fn opGas(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x5A, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x5A, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            const val: u64 = @intCast(gas);
            if (comptime single_block) {
                const next_off = @intFromPtr(pc + 1) - @intFromPtr(ctx.code_ptr);
                return enterBlock(ctx, next_off, sp - 1, gas, val);
            }
            return nextLimbs(ctx, pc + 1, sp - 1, gas, val, 0, 0, 0);
        }

        fn opJumpdest(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            if (comptime single_block) {
                const cur_off = @intFromPtr(pc) - @intFromPtr(ctx.code_ptr);
                return enterBlock(ctx, cur_off, sp, gas_in, handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            }
            const gas = gas_in - jumpdest_gas;
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            return nextLimbs(ctx, pc + 1, sp, gas, t0, t1, t2, t3);
        }

        fn opMcopySlow(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            var gas = gas_in;
            const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
            if (Baseline.mcopyInline(ctx.frame, &gas, tos, sp[1], sp[2])) {
                const new_sp = sp + 3;
                return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
            }
            return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opMcopy(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x5E, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (underflows(0x5E, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const len_word = sp[2];
            if (len_word == 0) {
                const new_sp = sp + 3;
                return next(ctx, pc + 1, new_sp, gas, new_sp[0]);
            }
            if (comptime FrameType.Memory.is_flat) {
                const sl = handler_abi.toLimbs(Word, sp[1]);
                const ll = handler_abi.toLimbs(Word, len_word);
                if ((t1 | t2 | t3 | (t0 >> 32) | sl[1] | sl[2] | sl[3] | (sl[0] >> 32) | ll[1] | ll[2] | ll[3]) == 0 and
                    ll[0] <= handlers_memory.small_copy_max)
                {
                    const mem_len: u64 = ctx.frame.memory.flat.len;
                    const l: usize = @intCast(ll[0]);
                    if (t0 + ll[0] <= mem_len and sl[0] + ll[0] <= mem_len) {
                        @branchHint(.likely);
                        const copy_gas: u64 = ((ll[0] + 31) >> 5) * 3;
                        const gas_after = verified_ops.chargeGasChecked(Gas, gas, copy_gas) orelse {
                            @branchHint(.cold);
                            return @call(
                                handler_abi.tail_mod,
                                outlined(exitOog),
                                .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                            );
                        };
                        const data = ctx.frame.memory.flat.data;
                        const d: usize = @intCast(t0);
                        const s_off: usize = @intCast(sl[0]);
                        if (d != s_off) handlers_memory.copySmall(data + d, data + s_off, l);
                        const new_sp = sp + 3;
                        return next(ctx, pc + 1, new_sp, gas_after, new_sp[0]);
                    }
                }
            }
            return @call(handler_abi.tail_mod, outlined(&opMcopySlow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
        }

        fn opPush0(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x5F, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x5F, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return nextLimbs(ctx, pc + 1, sp - 1, gas, 0, 0, 0, 0);
        }

        /// Check whether `imm` is a bitmap-cached JUMPDEST that does not trigger OSR promotion.
        inline fn canTakeCachedJump(ctx: *Context, jump_pc: [*]const u8, imm: usize) ?[*]const u8 {
            if (imm >= ctx.code_len) return null;
            const bits = ctx.jd_bits orelse return null;
            if (ctx.code_ptr[imm] != 0x5B or (bits[imm >> 3] & (@as(u8, 1) << @as(u3, @truncate(imm)))) == 0) return null;
            const target_ptr = ctx.code_ptr + imm;
            if (@intFromPtr(target_ptr) > @intFromPtr(jump_pc)) return target_ptr;
            var looping = false;
            const cur_pc = @intFromPtr(jump_pc) - @intFromPtr(ctx.code_ptr);
            ctx.cold_jumps.noteBackJump(cur_pc, imm, ctx.code_len, &looping);
            if (looping and ctx.allow_promote) return null;
            return target_ptr;
        }

        /// Fast-path `PUSH1/PUSH2 + JUMP/JUMPI` directly in Tier 0 without spilling
        /// or adjusting the stack. Falls through to normal `PUSH` on any cold/error case.
        inline fn pushImmWithJumpFusion(
            ctx: *Context,
            next_pc: [*]const u8,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
            imm: u64,
        ) ExitCode {
            const next_op = next_pc[0];
            if (comptime !single_block and FrameType.config.fusion_profile.tier0_jumps) {
                if (next_op == 0x56) {
                    const g_after = checkGas(0x5B, checkGas(0x56, gas));
                    if (g_after >= 0) {
                        if (canTakeCachedJump(ctx, next_pc, @intCast(imm))) |target_ptr| {
                            return nextLimbs(ctx, target_ptr + 1, sp, g_after, t0, t1, t2, t3);
                        }
                    }
                } else if (next_op == 0x57 and @intFromPtr(sp) < @intFromPtr(ctx.stack_base)) {
                    const g_jumpi = checkGas(0x57, gas);
                    if ((t0 | t1 | t2 | t3) == 0) {
                        if (g_jumpi >= 0) {
                            const new_sp = sp + 1;
                            return next(ctx, next_pc + 1, new_sp, g_jumpi, new_sp[0]);
                        }
                    } else {
                        const g_after = checkGas(0x5B, g_jumpi);
                        if (g_after >= 0) {
                            if (canTakeCachedJump(ctx, next_pc, @intCast(imm))) |target_ptr| {
                                const new_sp = sp + 1;
                                return next(ctx, target_ptr + 1, new_sp, g_after, new_sp[0]);
                            }
                        }
                    }
                }
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return @call(handler_abi.tail_mod, table[next_op], .{ ctx, next_pc, sp - 1, gas, imm, 0, 0, 0 });
        }

        fn makePush(comptime size: usize) Handler {
            const op: u8 = @intCast(0x5F + size);
            return &struct {
                fn run(
                    ctx: *Context,
                    pc: [*]const u8,
                    sp: [*]Word,
                    gas_in: Gas,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) ExitCode {
                    const gas = checkGas(op, gas_in);
                    if (gas < 0) {
                        @branchHint(.cold);
                        return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                    }
                    if (overflows(op, ctx, sp)) {
                        @branchHint(.cold);
                        return @call(
                            handler_abi.tail_mod,
                            outlined(exitOverflow),
                            .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                        );
                    }
                    const next_pc = pc + (1 + size);
                    if (comptime size == 1) {
                        return pushImmWithJumpFusion(ctx, next_pc, sp, gas, t0, t1, t2, t3, pc[1]);
                    } else if (comptime size == 2) {
                        const imm: u64 = std.mem.bigToNative(u16, @bitCast(pc[1..][0..2].*));
                        return pushImmWithJumpFusion(ctx, next_pc, sp, gas, t0, t1, t2, t3, imm);
                    }
                    handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
                    if (comptime size == 4) {
                        return @call(
                            handler_abi.tail_mod,
                            table[next_pc[0]],
                            .{ ctx, next_pc, sp - 1, gas, std.mem.bigToNative(u32, @bitCast(pc[1..][0..4].*)), 0, 0, 0 },
                        );
                    } else if (comptime size == 20) {
                        const limbs = handler_abi.toLimbs(Word, loadU160BigEndian(pc[1..][0..20]));
                        return @call(
                            handler_abi.tail_mod,
                            table[next_pc[0]],
                            .{ ctx, next_pc, sp - 1, gas, limbs[0], limbs[1], limbs[2], limbs[3] },
                        );
                    } else {
                        const limbs = handler_abi.toLimbs(Word, memory_mod.loadWordBigEndian(pc[1..][0..32]));
                        return @call(
                            handler_abi.tail_mod,
                            table[next_pc[0]],
                            .{ ctx, next_pc, sp - 1, gas, limbs[0], limbs[1], limbs[2], limbs[3] },
                        );
                    }
                }
            }.run;
        }

        /// Shared handler for PUSH3 and PUSH5..PUSH8 using one 8-byte big-endian load + shift.
        fn opPushShort(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x64, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x64, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const size: usize = pc[0] - 0x5F;
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            const next_pc = pc + (1 + size);
            const w64 = std.mem.bigToNative(u64, @bitCast(pc[1..][0..8].*)) >> @intCast((8 - size) * 8);
            return @call(handler_abi.tail_mod, table[next_pc[0]], .{ ctx, next_pc, sp - 1, gas, w64, 0, 0, 0 });
        }

        /// Shared handler for PUSH9..PUSH19 and PUSH21..PUSH31 using four 64-bit bswaps + shift.
        fn opPushWide(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x68, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            if (overflows(0x68, ctx, sp)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOverflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const size: usize = pc[0] - 0x5F;
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            const next_pc = pc + (1 + size);
            const w256 = memory_mod.loadWordBigEndian(pc[1..][0..32]) >> @intCast((32 - size) * 8);
            const limbs = handler_abi.toLimbs(Word, w256);
            return @call(
                handler_abi.tail_mod,
                table[next_pc[0]],
                .{ ctx, next_pc, sp - 1, gas, limbs[0], limbs[1], limbs[2], limbs[3] },
            );
        }

        fn makeDup(comptime n: u8) Handler {
            const op: u8 = 0x7F + n;
            const need_bytes: usize = @as(usize, n) * @sizeOf(Word);
            const cap_bytes: usize = @as(usize, FrameType.Stack.stack_capacity) * @sizeOf(Word);
            return &struct {
                fn run(
                    ctx: *Context,
                    pc: [*]const u8,
                    sp: [*]Word,
                    gas_in: Gas,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) ExitCode {
                    const gas = checkGas(op, gas_in);
                    if (gas < 0) {
                        @branchHint(.cold);
                        return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                    }
                    const used = @intFromPtr(ctx.stack_base) - @intFromPtr(sp);
                    if (used -% need_bytes >= cap_bytes - need_bytes) {
                        @branchHint(.cold);
                        const exit_fn = if (used < need_bytes) outlined(exitUnderflow) else outlined(exitOverflow);
                        return @call(handler_abi.tail_mod, exit_fn, .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                    }
                    handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
                    if (comptime n == 1) {
                        return nextLimbs(ctx, pc + 1, sp - 1, gas, t0, t1, t2, t3);
                    }
                    return next(ctx, pc + 1, sp - 1, gas, sp[n - 1]);
                }
            }.run;
        }

        /// Shared handler for DUP5..DUP16 to keep icache and compile footprint compact.
        fn opDupN(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x84, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const n: usize = pc[0] - 0x7F;
            const need_bytes = n * @sizeOf(Word);
            const cap_bytes: usize = @as(usize, FrameType.Stack.stack_capacity) * @sizeOf(Word);
            const used = @intFromPtr(ctx.stack_base) - @intFromPtr(sp);
            if (used -% need_bytes >= cap_bytes - need_bytes) {
                @branchHint(.cold);
                const exit_fn = if (used < need_bytes) outlined(exitUnderflow) else outlined(exitOverflow);
                return @call(handler_abi.tail_mod, exit_fn, .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return next(ctx, pc + 1, sp - 1, gas, sp[n - 1]);
        }

        fn makeSwap(comptime n: u8) Handler {
            const op: u8 = 0x8F + n;
            return &struct {
                fn run(
                    ctx: *Context,
                    pc: [*]const u8,
                    sp: [*]Word,
                    gas_in: Gas,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) ExitCode {
                    const gas = checkGas(op, gas_in);
                    if (gas < 0) {
                        @branchHint(.cold);
                        return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                    }
                    if (underflows(op, ctx, sp)) {
                        @branchHint(.cold);
                        return @call(
                            handler_abi.tail_mod,
                            outlined(exitUnderflow),
                            .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                        );
                    }
                    const tmp = sp[n];
                    handler_abi.spill(Word, &sp[n], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
                    return next(ctx, pc + 1, sp, gas, tmp);
                }
            }.run;
        }

        /// Shared handler for SWAP5..SWAP16 to keep icache and compile footprint compact.
        fn opSwapN(
            ctx: *Context,
            pc: [*]const u8,
            sp: [*]Word,
            gas_in: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const gas = checkGas(0x94, gas_in);
            if (gas < 0) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const n: usize = pc[0] - 0x8F;
            if (@intFromPtr(ctx.stack_base) - @intFromPtr(sp) < (n + 1) * @sizeOf(Word)) {
                @branchHint(.cold);
                return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
            }
            const tmp = sp[n];
            handler_abi.spill(Word, &sp[n], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            return next(ctx, pc + 1, sp, gas, tmp);
        }

        fn makeLog(comptime topic_count: u8) Handler {
            const op: u8 = 0xA0 + topic_count;
            return &struct {
                fn run(
                    ctx: *Context,
                    pc: [*]const u8,
                    sp: [*]Word,
                    gas_in: Gas,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) ExitCode {
                    const gas = checkGas(op, gas_in);
                    if (gas < 0) {
                        @branchHint(.cold);
                        return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                    }
                    if (underflows(op, ctx, sp)) {
                        @branchHint(.cold);
                        return @call(
                            handler_abi.tail_mod,
                            outlined(exitUnderflow),
                            .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                        );
                    }
                    if (comptime FrameType.Memory.is_flat) {
                        if (!ctx.evm.is_static_context()) {
                            const length = sp[1];
                            const ll = handler_abi.toLimbs(Word, length);
                            const empty = length == 0;
                            const in_bounds = empty or
                                ((t1 | t2 | t3 | (t0 >> 32) | ll[1] | ll[2] | ll[3] | (ll[0] >> 32)) == 0 and
                                    t0 + ll[0] <= @as(u64, ctx.frame.memory.flat.len));
                            if (in_bounds) {
                                @branchHint(.likely);
                                const len_usize: usize = if (empty) 0 else @intCast(ll[0]);
                                const data_gas: u64 = @as(u64, len_usize) * GasConstants.LogDataGas;
                                const gas_after = verified_ops.chargeGasChecked(Gas, gas, data_gas) orelse {
                                    @branchHint(.cold);
                                    return @call(
                                        handler_abi.tail_mod,
                                        outlined(exitOog),
                                        .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                                    );
                                };
                                const off_usize: usize = if (empty) 0 else @intCast(t0);
                                const topics_slice: []const u256 = if (comptime topic_count == 0) &.{} else sp[2 .. 2 + topic_count];
                                const new_sp = sp + (2 + topic_count);
                                const data: []const u8 = if (empty) &.{} else ctx.frame.memory.flat.data[off_usize .. off_usize + len_usize];
                                ctx.evm.emit_log_unchecked(ctx.frame.contract_address, topics_slice, data) catch {
                                    @branchHint(.cold);
                                    flush(ctx, new_sp, gas_after, new_sp[0]);
                                    return .allocation_error;
                                };
                                return next(ctx, pc + 1, new_sp, gas_after, new_sp[0]);
                            }
                        }
                    }
                    return @call(
                        handler_abi.tail_mod,
                        outlined(&delegateCharged),
                        .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                    );
                }
            }.run;
        }

        const FastCallMem = struct {
            in_end: usize,
            out_end: usize,
            max_end: usize,
            mem_cost: u64,
        };

        inline fn prepareFastCallMemory(
            frame: *FrameType,
            in_off: Word,
            in_size: Word,
            out_off: Word,
            out_size: Word,
        ) ?FastCallMem {
            const mem_len = frame.memory.flat.len;
            const cap = if (frame.memory.checkpoint == 0)
                @min(frame.memory.buffer_ptr.capacity, FrameType.Memory.MEMORY_LIMIT)
            else
                mem_len;
            const in_end: usize = if (in_size == 0) 0 else blk: {
                if (in_off > cap or in_size > cap) return null;
                const o: usize = @intCast(in_off);
                const s: usize = @intCast(in_size);
                if (s > cap - o) return null;
                break :blk o + s;
            };
            const out_end: usize = if (out_size == 0) 0 else blk: {
                if (out_off > cap or out_size > cap) return null;
                const o: usize = @intCast(out_off);
                const s: usize = @intCast(out_size);
                if (s > cap - o) return null;
                break :blk o + s;
            };
            const max_end = @max(in_end, out_end);
            if (max_end <= mem_len) {
                return .{ .in_end = in_end, .out_end = out_end, .max_end = max_end, .mem_cost = 0 };
            }
            const rounded, const ov = @addWithOverflow(max_end, 31);
            if (ov != 0) return null;
            const rounded_end = rounded & ~@as(usize, 31);
            if (rounded_end > cap) return null;
            return .{
                .in_end = in_end,
                .out_end = out_end,
                .max_end = max_end,
                .mem_cost = frame.memory.get_expansion_cost(max_end),
            };
        }

        inline fn isZeroHighAddressBytes(addr: primitives.Address) bool {
            const hi = std.mem.readInt(u128, addr.bytes[0..16], .big) |
                @as(u128, std.mem.readInt(u16, addr.bytes[16..18], .big));
            return hi == 0;
        }

        inline fn isActiveBuiltinPrecompile(addr: primitives.Address) bool {
            if (comptime @hasDecl(FrameType.Evm, "isBuiltinPrecompileActive")) {
                return FrameType.Evm.isBuiltinPrecompileActive(addr);
            }
            return precompiles.isPrecompile(addr, hardfork);
        }

        const FastCallKind = enum { call, delegatecall, staticcall };

        fn makeCallFast(comptime op: u8, comptime kind: FastCallKind) Handler {
            const pop_count: usize = if (kind == .call) 6 else 5;
            const arg_base: usize = if (kind == .call) 3 else 2;
            return &struct {
                fn run(
                    ctx: *Context,
                    pc: [*]const u8,
                    sp: [*]Word,
                    gas_in: Gas,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) ExitCode {
                    const gas = checkGas(op, gas_in);
                    if (gas < 0) {
                        @branchHint(.cold);
                        return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                    }
                    if (underflows(op, ctx, sp)) {
                        @branchHint(.cold);
                        return @call(
                            handler_abi.tail_mod,
                            outlined(exitUnderflow),
                            .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                        );
                    }
                    if (comptime !FrameType.gas_checks_disabled and FrameType.Memory.is_flat and
                        hardfork.isAtLeast(.BERLIN) and fork_gas.hasAllButOne64th(hardfork) and
                        @hasDecl(FrameType.config.DatabaseType, "cachedCode") and
                        @hasDecl(FrameType.Evm, "executeNestedCallCode") and
                        @hasDecl(FrameType.Evm, "executeNestedDelegateCode") and
                        @hasDecl(FrameType.Evm, "executeNestedStaticCode"))
                    fast: {
                        if (comptime kind == .call) {
                            if (sp[2] != 0) break :fast;
                        }
                        const evm = ctx.evm;
                        if (!evm.canSkipStaticSnapshot() or evm.host_failure != null or
                            evm.depth > FrameType.Evm.max_call_depth_const) break :fast;
                        const frame = ctx.frame;
                        const in_off = sp[arg_base];
                        const in_size = sp[arg_base + 1];
                        const out_off = sp[arg_base + 2];
                        const out_size = sp[arg_base + 3];
                        const fm = prepareFastCallMemory(frame, in_off, in_size, out_off, out_size) orelse break :fast;
                        const addr = address_utils.fromWord(Word, sp[1]);
                        if (isZeroHighAddressBytes(addr)) {
                            if (comptime @hasDecl(FrameType.Evm, "isFastBuiltinPrecompile")) {
                                if (evm.depth < FrameType.Evm.max_call_depth_const and evm.isFastBuiltinPrecompile(addr)) {
                                    var rem_gas = gas;
                                    if (fm.mem_cost > 0) {
                                        rem_gas = verified_ops.chargeGasChecked(Gas, rem_gas, fm.mem_cost) orelse {
                                            @branchHint(.cold);
                                            return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                                        };
                                        _ = frame.memory.growWithinCapacityZeroed(fm.max_end);
                                    }
                                    const available: u64 = @intCast(rem_gas);
                                    const requested: u64 = if ((t1 | t2 | t3) != 0) std.math.maxInt(u64) else t0;
                                    const forwarded = @min(requested, available - available / 64);
                                    const in_buf: []const u8 = if (fm.in_end == 0) &.{} else frame.memory.flat.data[@intCast(in_off)..fm.in_end];
                                    const out_buf: []u8 = if (fm.out_end == 0) &.{} else frame.memory.flat.data[@intCast(out_off)..fm.out_end];
                                    const outcome = evm.executeFastBuiltinPrecompile(addr, in_buf, forwarded, out_buf);
                                    rem_gas = rem_gas - @as(Gas, @intCast(forwarded)) + @as(Gas, @intCast(outcome.gas_left));
                                    const res_u64: u64 = @intFromBool(outcome.success);
                                    if (comptime single_block and op_table[op].ends_block) {
                                        return nextAfterBlockOp(ctx, pc, sp + pop_count, rem_gas, res_u64);
                                    }
                                    return nextLimbs(ctx, pc + 1, sp + pop_count, rem_gas, res_u64, 0, 0, 0);
                                }
                            }
                            if (isActiveBuiltinPrecompile(addr)) break :fast;
                        }
                        const hit = evm.database.cachedCode(addr.bytes) orelse break :fast;
                        const access_cost = evm.accessNonPrecompileAddress(addr) catch {
                            @branchHint(.cold);
                            flush(ctx, sp, gas, handler_abi.fromLimbs(Word, t0, t1, t2, t3));
                            return .allocation_error;
                        };
                        const extra_gas = verified_ops.saturatingGasSum(access_cost -| fork_gas.warm_access_cost, fm.mem_cost);
                        var rem_gas = gas;
                        if (extra_gas > 0) {
                            rem_gas = verified_ops.chargeGasChecked(Gas, rem_gas, extra_gas) orelse {
                                @branchHint(.cold);
                                return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                            };
                        }
                        if (fm.max_end > frame.memory.flat.len) {
                            _ = frame.memory.growWithinCapacityZeroed(fm.max_end);
                        }
                        const available: u64 = @intCast(rem_gas);
                        const requested: u64 = if ((t1 | t2 | t3) != 0) std.math.maxInt(u64) else t0;
                        const forwarded = @min(requested, available - available / 64);
                        rem_gas -= @intCast(forwarded);
                        const in_buf: []const u8 = if (fm.in_end == 0) &.{} else frame.memory.flat.data[@intCast(in_off)..fm.in_end];
                        const out_buf: []u8 = if (fm.out_end == 0) &.{} else frame.memory.flat.data[@intCast(out_off)..fm.out_end];
                        const outcome = switch (kind) {
                            .call => evm.executeNestedCallCode(
                                frame.contract_address,
                                addr,
                                hit.hash,
                                hit.bytes,
                                in_buf,
                                forwarded,
                                out_buf,
                            ),
                            .delegatecall => evm.executeNestedDelegateCode(
                                frame.caller,
                                frame.contract_address,
                                addr,
                                frame.value,
                                hit.hash,
                                hit.bytes,
                                in_buf,
                                forwarded,
                                out_buf,
                            ),
                            .staticcall => evm.executeNestedStaticCode(
                                frame.contract_address,
                                addr,
                                hit.hash,
                                hit.bytes,
                                in_buf,
                                forwarded,
                                out_buf,
                            ),
                        };
                        rem_gas += @intCast(outcome.gas_left);
                        const res_u64: u64 = @intFromBool(outcome.success);
                        if (comptime single_block and op_table[op].ends_block) {
                            return nextAfterBlockOp(ctx, pc, sp + pop_count, rem_gas, res_u64);
                        }
                        return nextLimbs(ctx, pc + 1, sp + pop_count, rem_gas, res_u64, 0, 0, 0);
                    }
                    return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                }
            }.run;
        }

        fn makeHalt(comptime op: u8, comptime code: ExitCode) Handler {
            return &struct {
                fn run(
                    ctx: *Context,
                    pc: [*]const u8,
                    sp: [*]Word,
                    gas_in: Gas,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) ExitCode {
                    const gas = checkGas(op, gas_in);
                    if (gas < 0) {
                        @branchHint(.cold);
                        return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
                    }
                    if (underflows(op, ctx, sp)) {
                        @branchHint(.cold);
                        return @call(
                            handler_abi.tail_mod,
                            outlined(exitUnderflow),
                            .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                        );
                    }
                    const tos = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
                    if (Baseline.haltInline(ctx.frame, tos, sp[1], code)) |exit_code| {
                        @branchHint(.likely);
                        const new_sp = sp + 2;
                        flush(ctx, new_sp, gas, new_sp[0]);
                        return exit_code;
                    }
                    return @call(
                        handler_abi.tail_mod,
                        outlined(&delegateHaltCharged),
                        .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
                    );
                }
            }.run;
        }

        const table: [256]Handler = blk: {
            @setEvalBranchQuota(200_000);
            var t: [256]Handler = undefined;
            for (&t, 0..) |*slot, byte| {
                const op: u8 = @intCast(byte);
                if (op_table[op].invalid) {
                    slot.* = if (op == 0xFE) exitInvalidOp else exitUndefinedOp;
                    continue;
                }
                slot.* = switch (op) {
                    0x00 => exitStop,
                    0x01 => makeBinary(0x01, opAddFn),
                    0x02 => &opMul,
                    0x03 => makeBinary(0x03, opSubFn),
                    0x04 => makeDivMod(0x04, false, false),
                    0x05 => makeDivMod(0x05, false, true),
                    0x06 => makeDivMod(0x06, true, false),
                    0x07 => makeDivMod(0x07, true, true),
                    0x08 => &opAddmod,
                    0x09 => &opMulmod,
                    0x0B => makeBinary(0x0B, opSignextendFn),
                    0x10 => makeBinary(0x10, opLtFn),
                    0x11 => makeBinary(0x11, opGtFn),
                    0x12 => makeBinary(0x12, opSltFn),
                    0x13 => makeBinary(0x13, opSgtFn),
                    0x14 => makeBinary(0x14, opEqFn),
                    0x15 => &opIszero,
                    0x16 => makeBinary(0x16, opAndFn),
                    0x17 => makeBinary(0x17, opOrFn),
                    0x18 => makeBinary(0x18, opXorFn),
                    0x19 => &opNot,
                    0x1A => &opByte,
                    0x1B => &opShl,
                    0x1C => &opShr,
                    0x1D => &opSar,
                    0x20 => &opKeccak,
                    0x30 => &opAddress,
                    0x32 => &opOrigin,
                    0x33 => &opCaller,
                    0x34 => &opCallvalue,
                    0x35 => &opCalldataload,
                    0x36 => &opCalldatasize,
                    0x37 => &opCalldatacopy,
                    0x38 => &opCodesize,
                    0x39 => &opCodecopy,
                    0x3A => &opGasprice,
                    0x3B => &opExtcodesize,
                    0x3D => &opReturndatasize,
                    0x3E => &opReturndatacopy,
                    0x3F => &opExtcodehash,
                    0x41 => &opCoinbase,
                    0x42 => &opTimestamp,
                    0x43 => &opNumber,
                    0x44 => &opPrevrandao,
                    0x45 => &opGaslimit,
                    0x46 => &opChainid,
                    0x47 => &opSelfbalance,
                    0x48 => &opBasefee,
                    0x4B => &opSlotnum,
                    0x50 => &opPop,
                    0x51 => &opMload,
                    0x52 => &opMstore,
                    0x53 => &opMstore8,
                    0x54 => &opSload,
                    0x55 => &opSstore,
                    0x56 => &opJump,
                    0x57 => &opJumpi,
                    0x58 => &opPc,
                    0x59 => &opMsize,
                    0x5A => &opGas,
                    0x5B => &opJumpdest,
                    0x5C => &opTload,
                    0x5D => &opTstore,
                    0x5E => &opMcopy,
                    0x5F => &opPush0,
                    0x60 => makePush(1),
                    0x61 => makePush(2),
                    0x62 => &opPushShort,
                    0x63 => makePush(4),
                    0x64...0x67 => &opPushShort,
                    0x68...0x72 => &opPushWide,
                    0x73 => makePush(20),
                    0x74...0x7E => &opPushWide,
                    0x7F => makePush(32),
                    0x80...0x83 => makeDup(op - 0x7F),
                    0x84...0x8F => &opDupN,
                    0x90...0x93 => makeSwap(op - 0x8F),
                    0x94...0x9F => &opSwapN,
                    0xA0...0xA4 => makeLog(op - 0xA0),
                    0xF1 => makeCallFast(0xF1, .call),
                    0xF3 => makeHalt(0xF3, .@"return"),
                    0xF4 => makeCallFast(0xF4, .delegatecall),
                    0xFA => makeCallFast(0xFA, .staticcall),
                    0xFD => makeHalt(0xFD, .revert),
                    else => &opDelegate,
                };
            }
            break :blk t;
        };

        /// Enter the TCO Tier 0 handler chain from ordinary code.
        pub fn run(ctx: *Context) ExitCode {
            if (ctx.code_len == 0) return .stop;
            const sp = ctx.frame.stack.stack_ptr;
            const tos = handler_abi.toLimbs(Word, sp[0]);
            return @call(
                .never_inline,
                table[ctx.code_ptr[0]],
                .{ ctx, ctx.code_ptr, sp, ctx.frame.gas_remaining, tos[0], tos[1], tos[2], tos[3] },
            );
        }

        /// Execute the Visit #1 basic block starting at `start_pc` in `single_block`
        /// mode, and every block after it that is on its first visit too.
        pub fn runBlock(ctx: *Context, start_pc: usize) ExitCode {
            ctx.yielded = false;
            var pc_off = start_pc;
            var gas = ctx.frame.gas_remaining;
            if (ctx.code_ptr[pc_off] == 0x5B) {
                gas -= jumpdest_gas;
                if (gas < 0) {
                    ctx.frame.gas_remaining = 0;
                    return .out_of_gas;
                }
                pc_off += 1;
            }
            if (pc_off >= ctx.code_len) {
                ctx.frame.gas_remaining = gas;
                return .stop;
            }
            const sp = ctx.frame.stack.stack_ptr;
            const tos = handler_abi.toLimbs(Word, sp[0]);
            return @call(
                .never_inline,
                table[ctx.code_ptr[pc_off]],
                .{ ctx, ctx.code_ptr + pc_off, sp, gas, tos[0], tos[1], tos[2], tos[3] },
            );
        }
    };
}

test "TcoTier0 exact 1024 stack boundary, underflow, invalid jump, and OOG match Tier 1" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const Database = @import("../storage/database.zig").Database;
    const BlockInfo = @import("../block/block_info.zig").BlockInfo(.{});
    const TransactionContext = @import("../block/transaction_context.zig").TransactionContext;

    const T0Evm = @import("../evm.zig").Evm(.{ .enable_cold_tier0 = true, .enable_fusion = true });
    const T1Evm = @import("../evm.zig").Evm(.{ .enable_cold_tier0 = false, .enable_fusion = false });

    const caller = primitives.Address{ .bytes = [_]u8{0x10} ++ @as([19]u8, @splat(0)) };
    const contract = primitives.Address{ .bytes = [_]u8{0x20} ++ @as([19]u8, @splat(0)) };

    // Build exact 1024 PUSH0s (succeeds) and 1025 PUSH0s (stack overflow).
    var push1024: [1025]u8 = @splat(0x5f);
    push1024[1024] = 0x00;
    var push1025: [1026]u8 = @splat(0x5f);
    push1025[1025] = 0x00;

    // Loop jumping 5 times to exercise Tier 0 single_block / promotion across JUMPDEST.
    const loop_code = [_]u8{
        0x60, 0x05, // PUSH1 5 (counter)
        0x5b, // JUMPDEST (PC 2)
        0x60, 0x01, 0x90, 0x03, // PUSH1 1; SWAP1; SUB (counter - 1)
        0x80, 0x60, 0x02, 0x57, // DUP1; PUSH1 2; JUMPI
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // MSTORE(0); RETURN(0, 32)
    };

    const Case = struct { code: []const u8, gas: u64, expect_ok: bool };
    const cases = [_]Case{
        .{ .code = &push1024, .gas = 100_000, .expect_ok = true },
        .{ .code = &push1025, .gas = 100_000, .expect_ok = false },
        .{ .code = &[_]u8{ 0x01, 0x00 }, .gas = 100_000, .expect_ok = false }, // underflow
        .{ .code = &[_]u8{ 0x60, 0x04, 0x56, 0x00, 0x00 }, .gas = 100_000, .expect_ok = false }, // invalid jump
        .{ .code = &loop_code, .gas = 100_000, .expect_ok = true },
        .{ .code = &loop_code, .gas = 21_030, .expect_ok = false }, // OOG mid-loop
    };

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @splat(0),
    };
    const tx_ctx = TransactionContext{
        .gas_limit = 100_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    for (cases) |c| {
        var db0 = Database.init(allocator);
        defer db0.deinit();
        var db1 = Database.init(allocator);
        defer db1.deinit();
        for ([_]*Database{ &db0, &db1 }) |db| {
            const h = try db.set_code(c.code);
            try db.set_account(
                contract.bytes,
                .{ .balance = 0, .nonce = 1, .code_hash = h, .storage_root = @splat(0) },
            );
            try db.set_account(
                caller.bytes,
                .{ .balance = 1_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) },
            );
        }
        var vm0 = try T0Evm.init(allocator, &db0, block_info, tx_ctx, 0, caller);
        defer vm0.deinit();
        var vm1 = try T1Evm.init(allocator, &db1, block_info, tx_ctx, 0, caller);
        defer vm1.deinit();

        var r0 = vm0.call(.{ .call = .{ .caller = caller, .to = contract, .value = 0, .input = &.{}, .gas = c.gas } });
        defer r0.deinit(allocator);
        var r1 = vm1.call(.{ .call = .{ .caller = caller, .to = contract, .value = 0, .input = &.{}, .gas = c.gas } });
        defer r1.deinit(allocator);

        try testing.expectEqual(c.expect_ok, r0.success);
        try testing.expectEqual(r1.success, r0.success);
        try testing.expectEqual(r1.gas_left, r0.gas_left);
        try testing.expectEqualSlices(u8, r1.output, r0.output);
    }
}

test "Tier 0 call admission and block continuation match Tier 1 on every call" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const Database = @import("../storage/database.zig").Database;
    const BlockInfo = @import("../block/block_info.zig").BlockInfo(.{});
    const TransactionContext = @import("../block/transaction_context.zig").TransactionContext;

    const T0Evm = @import("../evm.zig").Evm(.{ .enable_cold_tier0 = true, .enable_fusion = true });
    const T1Evm = @import("../evm.zig").Evm(.{ .enable_cold_tier0 = false, .enable_fusion = false });

    const caller = primitives.Address{ .bytes = [_]u8{0x10} ++ @as([19]u8, @splat(0)) };
    const contract = primitives.Address{ .bytes = [_]u8{0x20} ++ @as([19]u8, @splat(0)) };

    // Branchy code without a loop: calldata word 0 picks the path. Blocks end at
    // JUMPI (both ways), GAS, SSTORE, a fall into a JUMPDEST and a dynamic JUMP.
    const code = [_]u8{
        0x5f, 0x35, // PUSH0; CALLDATALOAD
        0x80, 0x60, 0x0e, 0x57, // DUP1; PUSH1 14; JUMPI
        0x5a, 0x50, // GAS; POP
        0x60, 0x01, 0x5f, 0x55, // PUSH1 1; PUSH0; SSTORE
        0x60, 0x14, // PUSH1 20
        0x5b, // JUMPDEST (PC 14): from the JUMPI with x on top, by falling with 20 on top
        0x60, 0x18, 0x56, // PUSH1 24; JUMP
        0xfe, 0xfe, 0xfe, 0xfe, 0xfe, 0xfe, // unreachable
        0x5b, // JUMPDEST (PC 24)
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // MSTORE(0, top); RETURN(0, 32)
    };

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @splat(0),
    };
    const tx_ctx = TransactionContext{
        .gas_limit = 100_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var db0 = Database.init(allocator);
    defer db0.deinit();
    var db1 = Database.init(allocator);
    defer db1.deinit();
    for ([_]*Database{ &db0, &db1 }) |db| {
        const h = try db.set_code(&code);
        try db.set_account(
            contract.bytes,
            .{ .balance = 0, .nonce = 1, .code_hash = h, .storage_root = @splat(0) },
        );
        try db.set_account(
            caller.bytes,
            .{ .balance = 1_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) },
        );
    }
    var vm0 = try T0Evm.init(allocator, &db0, block_info, tx_ctx, 0, caller);
    defer vm0.deinit();
    var vm1 = try T1Evm.init(allocator, &db1, block_info, tx_ctx, 0, caller);
    defer vm1.deinit();

    const admit = T0Evm.Baseline.Blocks.tier0_admit_calls;
    try testing.expect(admit > 0);
    // Two uncached calls, `admit` calls in pure Tier 0 on the cached schedule, a
    // call that visits every block once, and calls that publish and run Tier 1.
    const calls = 2 + @as(usize, admit) + 6;
    var published_at: ?usize = null;
    for (0..calls) |call| {
        // Alternate the path; gas 2_300 runs out inside the SSTORE path.
        var input: [32]u8 = @splat(0);
        input[31] = @intCast(call % 2);
        const gas: u64 = if (call % 5 == 4) 2_300 else 90_000;
        var r0 = vm0.call(.{ .call = .{ .caller = caller, .to = contract, .value = 0, .input = &input, .gas = gas } });
        defer r0.deinit(allocator);
        var r1 = vm1.call(.{ .call = .{ .caller = caller, .to = contract, .value = 0, .input = &input, .gas = gas } });
        defer r1.deinit(allocator);
        try testing.expectEqual(r1.success, r0.success);
        try testing.expectEqual(r1.gas_left, r0.gas_left);
        try testing.expectEqualSlices(u8, r1.output, r0.output);
        if (published_at == null and vm0.dispatch_cache.blockStats().ready_blocks != 0) published_at = call;
    }
    // No block is published while the code's first calls stay in pure Tier 0.
    try testing.expect(published_at != null);
    try testing.expect(published_at.? >= 1 + @as(usize, admit));
}

test "TcoTier0 fast paths: cold inline JUMPDEST cache, expanding MLOAD, <=64B MCOPY, cold SSTORE, EXTCODESIZE/HASH" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const Database = @import("../storage/database.zig").Database;
    const BlockInfo = @import("../block/block_info.zig").BlockInfo(.{});
    const TransactionContext = @import("../block/transaction_context.zig").TransactionContext;

    const T0Evm = @import("../evm.zig").Evm(.{ .enable_cold_tier0 = true, .enable_fusion = true });
    const T1Evm = @import("../evm.zig").Evm(.{ .enable_cold_tier0 = false, .enable_fusion = false });

    const caller = primitives.Address.fromU256(0x1010);
    const main_addr = primitives.Address.fromU256(0x2020);
    const target_addr = primitives.Address.fromU256(0x3030);
    const empty_addr = primitives.Address.fromU256(0x4040);

    const target_code = [_]u8{ 0x60, 0x2a, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    // Exercises:
    // 1. Expanding MLOAD at 0x60 (grows memory inside inline capacity, reads 0)
    // 2. MSTORE(0, 0x11223344) + overlapping MCOPY(16, 0, 48) + MLOAD(16)
    // 3. Cold SSTORE(5, 0xbeef) via set_absent_storage_hashed_ptr + SLOAD(5)
    // 4. EXTCODESIZE(target) + EXTCODEHASH(target) + EXTCODESIZE(empty) + EXTCODEHASH(empty)
    // 5. Cold <=8-JUMPDEST inline cache across 3 repeats of a small loop (no bitmap spill!)
    const main_code = [_]u8{
        0x60, 0x60, 0x51, // MLOAD(0x60) -> expands to 0x80, reads 0
        0x63, 0x11, 0x22, 0x33, 0x44, 0x5f, 0x52, // MSTORE(0, 0x11223344)
        0x60, 0x30, 0x5f, 0x60, 0x10, 0x5e, // MCOPY(16, 0, 48)
        0x60, 0x10, 0x51, 0x01, // + MLOAD(16)
        0x61, 0xbe, 0xef, 0x60, 0x05, 0x55, // SSTORE(5, 0xbeef)
        0x60, 0x05, 0x54, 0x01, // + SLOAD(5)
        0x61, 0x30, 0x30, 0x3b, 0x01, // + EXTCODESIZE(0x3030) (cached contract)
        0x61, 0x30, 0x30, 0x3f, 0x18, // ^ EXTCODEHASH(0x3030)
        0x61, 0x40, 0x40, 0x3b, 0x01, // + EXTCODESIZE(0x4040) (existing EOA, empty code)
        0x61, 0x40, 0x40, 0x3f, 0x18, // ^ EXTCODEHASH(0x4040)
        0x61, 0x50, 0x50, 0x3b, 0x01, // + EXTCODESIZE(0x5050) (nonexistent account)
        0x61, 0x50, 0x50, 0x3f, 0x18, // ^ EXTCODEHASH(0x5050)
        // Loop 3 times hitting 1 JUMPDEST (cold inline_jd cache)
        0x60, 0x03, // counter = 3
        0x5b, // pc=62 (0x3e) JUMPDEST
        0x60, 0x01, 0x90, 0x03, // counter -= 1
        0x90, 0x60, 0x07, 0x01, 0x90, // acc += 7
        0x80, 0x60, 0x3e, 0x57, // if counter != 0 goto pc=62
        0x50, // pop counter
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // RETURN(0, 32)
    };

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 10,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @splat(0),
    };
    const tx_ctx = TransactionContext{
        .gas_limit = 500_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var db0 = Database.init(allocator);
    defer db0.deinit();
    var db1 = Database.init(allocator);
    defer db1.deinit();
    for ([_]*Database{ &db0, &db1 }) |db| {
        const mh = try db.set_code(&main_code);
        const th = try db.set_code(&target_code);
        try db.set_account(main_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = mh, .storage_root = @splat(0) });
        try db.set_account(target_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = th, .storage_root = @splat(0) });
        try db.set_account(empty_addr.bytes, .{ .balance = 1, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
        try db.set_account(caller.bytes, .{ .balance = 1_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
        db.rememberCode(target_addr.bytes, th, &target_code);
    }

    var vm0 = try T0Evm.init(allocator, &db0, block_info, tx_ctx, 0, caller);
    defer vm0.deinit();
    var vm1 = try T1Evm.init(allocator, &db1, block_info, tx_ctx, 0, caller);
    defer vm1.deinit();

    for (0..3) |_| {
        var r0 = vm0.call(.{ .call = .{ .caller = caller, .to = main_addr, .value = 0, .input = &.{}, .gas = 200_000 } });
        defer r0.deinit(allocator);
        var r1 = vm1.call(.{ .call = .{ .caller = caller, .to = main_addr, .value = 0, .input = &.{}, .gas = 200_000 } });
        defer r1.deinit(allocator);
        try testing.expect(r1.success);
        try testing.expectEqual(r1.success, r0.success);
        try testing.expectEqual(r1.gas_left, r0.gas_left);
        try testing.expectEqualSlices(u8, r1.output, r0.output);
        try testing.expectEqual(try db1.get_storage(main_addr.bytes, 5), try db0.get_storage(main_addr.bytes, 5));
    }
}
