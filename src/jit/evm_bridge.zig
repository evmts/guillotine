//! Wires the native JIT into `Evm` (`EvmConfig.enable_jit`).
//!
//! `JitBridge(EvmType, policy)` owns the cache of compiled programs.
//! `Evm.execute_frame` builds its `Frame` as usual and offers it to
//! `tryExecute`. When the code is hot and compiles, the native program runs
//! directly on that frame's stack buffer and memory, and `tryExecute` returns
//! the status `Frame.interpret` would have returned; the frame then holds the
//! gas left and the output, exactly as after `interpret`. Otherwise it
//! returns null and the EVM interprets.
//!
//! Stateful opcodes: host trampolines default to running the interpreter's own
//! opcode handler on the frame (`runOp`), while ~25 hot opcodes (memory
//! load/store/copy, keccak256, sload/sstore, tload/tstore, logs, call/staticcall/
//! delegatecall, extcode*, balance/selfbalance, blockhash/blobhash, returndata*)
//! use specialized direct fast-path trampolines that match Tier 1 gas, access-
//! list, and fork rules and fall back to `runOp` on cold or exceptional edges.
//! The handler's static gas, which the interpreter charges per basic block, is
//! charged by the trampoline (`static_gas`); native code reaches each trampoline
//! with the exact gas left, as the interpreter does for the opcodes that observe
//! it (SSTORE, the CALL family, CREATE, GAS).
//!
//! No fallback: once a frame runs natively it finishes natively. A trampoline
//! completes or reports the handler's halt, so no side effect runs twice.

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root.zig");
const fork_gas = @import("../frame/fork_gas.zig");
const opcode_data = @import("../opcodes/opcode_data.zig");
const handler_abi = @import("../preprocessor/handler_abi.zig");
const wide_arith = @import("../core/wide_arith.zig");
const verified_ops = @import("../core/verified_ops.zig");
const memory_mod = @import("../memory/memory.zig");
const slot_hash = @import("../storage/slot_hash.zig");
const slot_key = @import("../storage/slot_key.zig");
const address_utils = @import("../instructions/address_utils.zig");
const keccak_fast = @import("crypto").keccak_fast;
const keccak_cache = @import("../instructions/keccak_cache.zig");
const primitives = @import("voltaire");
const precompiles = @import("precompiles");
const log = @import("../log.zig");

const JitContext = root.JitContext;

pub const TierPolicy = root.TierPolicy;

pub const Stats = struct {
    /// Frames that ran as native code.
    native_frames: u64 = 0,
    /// Frames of deployed code that the interpreter ran instead: code still
    /// below the hot threshold, ineligible code, or a full cache.
    interpreted_frames: u64 = 0,
    /// Frames of code that has no hash to cache under (init code, EIP-7702
    /// delegation designators). They always interpret.
    unhashed_frames: u64 = 0,
    /// Compilations that failed with an error (not merely ineligible code).
    compile_failures: u64 = 0,
};

pub fn JitBridge(comptime EvmType: type, comptime policy: TierPolicy) type {
    comptime policy.validateComptime();
    return struct {
        const Self = @This();
        const Frame = EvmType.Frame;
        const Item = Frame.Dispatch.Item;
        const Word = Frame.WordType;
        const hardfork = Frame.config.hardfork;
        /// Total gas of a cold storage slot access on this EVM (EIP-2929: 2100).
        const cold_sload_cost: u64 = EvmType.AccessList.COLD_SLOAD_COST;
        /// Total gas of a cold account access on this EVM (EIP-2929: 2600).
        const cold_account_cost: u64 = EvmType.AccessList.COLD_ACCOUNT_ACCESS_COST;
        /// Total gas of a warm account/slot access on this EVM (EIP-2929: 100).
        const warm_access_cost: u64 = EvmType.AccessList.WARM_ACCOUNT_ACCESS_COST;
        const is_evmc_db = @hasDecl(EvmType.Db, "evmc_call") and
            @hasDecl(EvmType.Db, "evmc_access_storage_bytes32") and
            @hasDecl(EvmType.Db, "evmc_get_storage_bytes32") and
            @hasDecl(EvmType.Db, "evmc_set_storage_bytes32");

        pub const jit = root;

        /// True when this EVM configuration can run native code: an AArch64
        /// host, 256-bit words on the standard 1024-item stack, flat frame
        /// memory, gas checks on, and no tracer or inspector watching
        /// individual instructions.
        pub const supported = root.compiler.native_supported and
            Word == u256 and
            Frame.Stack.stack_capacity == root.stack_capacity and
            Frame.Memory.is_flat and
            @bitSizeOf(Frame.GasType) <= 64 and
            !Frame.gas_checks_disabled and
            !EvmType.tracing_enabled and
            EvmType.Inspector == void;

        const inline_storage_abi_compat = has_warm_slots and
            @hasField(EvmType.Db, "transient_cache") and
            @hasField(EvmType.Db, "transient_epoch") and
            @hasField(EvmType.Db, "snapshot_epoch") and
            @hasDecl(EvmType.Db, "get_transient_storage") and
            @hasDecl(EvmType.Db, "set_transient_storage") and
            fork_gas.hasAccessLists(hardfork) and
            fork_gas.sstoreHasSentry(hardfork) and
            fork_gas.sstoreNoopGas(hardfork) == 100 and
            static_gas[0x54] == 100 and
            static_gas[0x5C] == 100 and
            static_gas[0x5D] == 100;

        /// Inline storage probes are emitted only by the x86-64 backend (`x86_64_fast.zig`).
        /// Gating on `x86_64` avoids 128B+ of dead `JitContext` storage setup on AArch64 while
        /// keeping the comptime ABI check active across all architectures.
        const inline_storage_supported = builtin.cpu.arch == .x86_64 and inline_storage_abi_compat;

        comptime {
            if (inline_storage_abi_compat) {
                const TEntry = EvmType.Db.TransientCacheEntry;
                const TAbi = root.TransientCacheEntryAbi;
                if (@sizeOf(TEntry) != @sizeOf(TAbi) or
                    @offsetOf(TEntry, "key_limbs") != @offsetOf(TAbi, "key_limbs") or
                    @offsetOf(TEntry, "epoch") != @offsetOf(TAbi, "epoch") or
                    @offsetOf(TEntry, "undo_snap_ver") != @offsetOf(TAbi, "undo_snap_ver") or
                    @offsetOf(TEntry, "value_ptr") != @offsetOf(TAbi, "value_ptr") or
                    @offsetOf(TEntry, "address") != @offsetOf(TAbi, "address"))
                {
                    @compileError("Database.TransientCacheEntry drifted from TransientCacheEntryAbi");
                }
                const WEntry = EvmType.WarmSlotEntry;
                const WAbi = root.WarmSlotEntryAbi;
                if (@sizeOf(WEntry) != @sizeOf(WAbi) or
                    @offsetOf(WEntry, "slot_limbs") != @offsetOf(WAbi, "slot_limbs") or
                    @offsetOf(WEntry, "original_limbs") != @offsetOf(WAbi, "original_limbs") or
                    @offsetOf(WEntry, "journal_ver") != @offsetOf(WAbi, "journal_ver") or
                    @offsetOf(WEntry, "access_ver") != @offsetOf(WAbi, "access_ver") or
                    @offsetOf(WEntry, "db_epoch") != @offsetOf(WAbi, "db_epoch") or
                    @offsetOf(WEntry, "undo_snapshot_ver") != @offsetOf(WAbi, "undo_snapshot_ver") or
                    @offsetOf(WEntry, "slot_ptr") != @offsetOf(WAbi, "slot_ptr") or
                    @offsetOf(WEntry, "address") != @offsetOf(WAbi, "address") or
                    @offsetOf(WEntry, "has_original") != @offsetOf(WAbi, "has_original") or
                    @offsetOf(WEntry, "original_recorded") != @offsetOf(WAbi, "original_recorded") or
                    @offsetOf(WEntry, "writable") != @offsetOf(WAbi, "writable") or
                    EvmType.warm_slots_bits != 8 or
                    EvmType.Db.transient_cache_len != 16)
                {
                    @compileError("EvmWarmSlotEntry drifted from WarmSlotEntryAbi");
                }
            }
        }

        /// The options native code is compiled with for this EVM's fork.
        pub const options: root.Options = blk: {
            var o = root.Options.forFork(jitFork());
            o.stateful = true;
            // Gas bounds a run: a block that can repeat starts with a JUMPDEST.
            o.instruction_budget = false;
            o.inline_return = true;
            o.inline_storage = inline_storage_supported;
            o.trampolines_nonnull = true;
            break :blk o;
        };

        cache: ?root.JitCache = null,
        stats: Stats = .{},
        last_compile_event: root.audit.CompileEvent = .{},

        /// The Tier 3 schedule of `policy`. The host never reads the stack
        /// of a finished frame, so LLVM code does not write it back on exit.
        pub const tier3: root.llvm.Config = .{
            .mode = if (policy.llvm_threshold == 0)
                .off
            else if (policy.llvm_workers == 0)
                .sync
            else
                .background,
            .threshold = @max(policy.llvm_threshold, 1),
            .workers = @max(policy.llvm_workers, 1),
            .standalone = policy.llvm_standalone,
            .engine = .{ .preserve_stack = false },
        };

        pub fn deinit(self: *Self) void {
            if (self.cache) |*cache| cache.deinit();
            self.cache = null;
        }

        fn jitFork() root.Fork {
            const steps = [_]struct { from: @TypeOf(hardfork), fork: root.Fork }{
                .{ .from = .BOGOTA, .fork = .bogota },
                .{ .from = .AMSTERDAM, .fork = .amsterdam },
                .{ .from = .OSAKA, .fork = .osaka },
                .{ .from = .PRAGUE, .fork = .prague },
                .{ .from = .CANCUN, .fork = .cancun },
                .{ .from = .SHANGHAI, .fork = .shanghai },
                .{ .from = .MERGE, .fork = .merge },
                .{ .from = .LONDON, .fork = .london },
                .{ .from = .BERLIN, .fork = .berlin },
                .{ .from = .ISTANBUL, .fork = .istanbul },
                .{ .from = .PETERSBURG, .fork = .petersburg },
                .{ .from = .CONSTANTINOPLE, .fork = .constantinople },
                .{ .from = .BYZANTIUM, .fork = .byzantium },
                .{ .from = .SPURIOUS_DRAGON, .fork = .spurious_dragon },
                .{ .from = .TANGERINE_WHISTLE, .fork = .tangerine_whistle },
                .{ .from = .HOMESTEAD, .fork = .homestead },
            };
            for (steps) |step| {
                if (hardfork.isAtLeast(step.from)) return step.fork;
            }
            return .frontier;
        }

        /// What a trampoline needs besides the context: the frame it works
        /// on and how the last handler that ended the frame exited.
        const State = struct {
            frame: *Frame,
            exit: ?handler_abi.ExitCode = null,
        };

        /// Static gas of every opcode on this fork: the amount the
        /// interpreter's block analysis charges for it.
        const static_gas: [256]u32 = blk: {
            @setEvalBranchQuota(20_000);
            var table: [256]u32 = @splat(0);
            for (&table, 0..) |*gas, op| {
                const opcode: u8 = @intCast(op);
                gas.* = if (fork_gas.isOpcodeDefined(hardfork, opcode))
                    @intCast(fork_gas.staticGas(hardfork, opcode, opcode_data.OPCODE_INFO[op].gas_cost))
                else
                    0;
            }
            break :blk table;
        };

        /// Ends a one-opcode run of the handler chain: writes the handler
        /// registers back to the frame and marks the frame as yielded.
        fn yield(
            frame: *Frame,
            cursor: [*]const Item,
            sp: [*]Word,
            gas: Frame.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            frame.stack.stack_ptr = sp;
            frame.gas_remaining = gas;
            frame.dispatch = .{ .cursor = cursor };
            return .stop;
        }

        /// Per opcode, a schedule of that opcode's handler followed by
        /// `yield`. No stateful or memory opcode carries schedule metadata,
        /// so the handler continues at the next item.
        const schedules: [256][3]Item = blk: {
            @setEvalBranchQuota(20_000);
            var table: [256][3]Item = undefined;
            for (&table, 0..) |*schedule, op| {
                schedule.* = .{
                    .{ .opcode_handler = Frame.opcode_handlers[op] },
                    .{ .opcode_handler = &yield },
                    .{ .opcode_handler = &yield },
                };
            }
            break :blk table;
        };

        fn exitCode(code: root.ExitCode) u32 {
            return @backingInt(code);
        }

        /// The native exit code of a handler exit that halts the frame.
        fn haltCode(exit: handler_abi.ExitCode) u32 {
            return exitCode(switch (exit) {
                .out_of_gas, .gas_overflow => .out_of_gas,
                .stack_underflow => .stack_underflow,
                .stack_overflow => .stack_overflow,
                .invalid_jump => .invalid_jump,
                .out_of_bounds, .return_data_not_available => .out_of_bounds,
                else => .invalid_opcode,
            });
        }

        inline fn syncMemoryFromCtx(frame: *Frame, ctx: *const JitContext) void {
            if (ctx.memory_len > frame.memory.flat.len) {
                frame.memory.flat.len = ctx.memory_len;
                frame.memory.buffer_ptr.items.len = ctx.memory_len;
            }
        }

        inline fn syncMemoryToCtx(frame: *const Frame, ctx: *JitContext) void {
            const len = frame.memory.flat.len;
            ctx.memory_ptr = frame.memory.flat.data;
            ctx.memory_len = len;
            ctx.memory_cap = if (frame.memory.checkpoint == 0) frame.memory.buffer_ptr.capacity else len;
            const words: u64 = len >> 5;
            ctx.memory_cost = 3 * words + ((words * words) >> 9);
        }

        inline fn syncReturnDataToCtx(evm: *EvmType, ctx: *JitContext) void {
            ctx.returndata_len = if (evm.get_return_data()) |rd| rd.len else 0;
        }

        inline fn hasGas(gas: i64, cost: u64) bool {
            return gas >= 0 and @as(u64, @intCast(gas)) >= cost;
        }
        /// Runs the interpreter's handler of `op` on the frame behind `ctx`.
        /// Returns 0 when execution continues or the frame ended without a
        /// halt (RETURN, REVERT, SELFDESTRUCT), else the native halt code.
        /// `State.exit` records how a frame-ending handler exited.
        noinline fn runOp(ctx: *JitContext, op: u8, charge_static: bool) u32 {
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const frame = state.frame;
            if (comptime !Frame.gas_checks_disabled) {
                if (ctx.gas_remaining < 0) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
            }
            syncMemoryFromCtx(frame, ctx);
            frame.stack.stack_ptr = @ptrCast(ctx.stack_ptr);
            frame.gas_remaining = @intCast(@max(ctx.gas_remaining, 0));
            if (charge_static and !frame.chargeDynamicGas(static_gas[op])) {
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            const schedule: [*]const Item = &schedules[op];
            frame.dispatch = .{ .cursor = schedule };
            const exit = handler_abi.enter(Frame, frame, schedule);
            ctx.stack_ptr = @ptrCast(@alignCast(frame.stack.stack_ptr));
            ctx.gas_remaining = frame.gas_remaining;
            syncMemoryToCtx(frame, ctx);
            syncReturnDataToCtx(frame.getEvm(), ctx);
            if (frame.dispatch.cursor != schedule) return 0;
            state.exit = exit;
            return switch (exit) {
                .stop, .@"return", .revert, .self_destruct => 0,
                else => haltCode(exit),
            };
        }

        fn HostTrampoline(comptime op: u8) type {
            return struct {
                fn call(ctx: *anyopaque) callconv(.c) u32 {
                    return runOp(@ptrCast(@alignCast(ctx)), op, true);
                }
            };
        }

        /// A memory opcode whose static gas native code has already charged.
        fn MemoryTrampoline(comptime op: u8) type {
            return struct {
                fn call(ctx: *JitContext) callconv(.c) u32 {
                    return runOp(ctx, op, false);
                }
            };
        }

        fn ret(ctx: *JitContext, is_revert: u32) callconv(.c) u32 {
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const sp = ctx.stack_ptr;
            const size = sp[1];
            if (size == 0) {
                state.frame.output_data = &.{};
                state.exit = if (is_revert != 0) .revert else .@"return";
                ctx.stack_ptr = sp + 2;
                return 0;
            }
            const off = sp[0];
            if (off <= ctx.memory_len and size <= ctx.memory_len) {
                const off_u: usize = @intCast(off);
                const len_u: usize = @intCast(size);
                if (off_u + len_u <= ctx.memory_len) {
                    if (ctx.memory_ptr) |mem_ptr| {
                        @branchHint(.likely);
                        state.frame.output_data = mem_ptr[off_u .. off_u + len_u];
                        state.exit = if (is_revert != 0) .revert else .@"return";
                        ctx.stack_ptr = sp + 2;
                        return 0;
                    }
                }
            }
            return runOp(ctx, if (is_revert != 0) 0xFD else 0xF3, false);
        }

        noinline fn keccak256Slow(ctx: *JitContext) callconv(.c) u32 {
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const sp = ctx.stack_ptr;
            const size = sp[1];
            if (size == 0) {
                ctx.stack_ptr = sp + 1;
                sp[1] = keccak_fast.EMPTY_HASH_WORD;
                return 0;
            }
            const off = sp[0];
            if (off <= ctx.memory_len and size <= ctx.memory_len) {
                const off_u: usize = @intCast(off);
                const len_u: usize = @intCast(size);
                if (off_u + len_u <= ctx.memory_len) {
                    if (ctx.memory_ptr) |mem_ptr| {
                        const word_gas: u64 = ((@as(u64, len_u) + 31) >> 5) * 6;
                        if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < word_gas) {
                            @branchHint(.cold);
                            state.exit = .out_of_gas;
                            return exitCode(.out_of_gas);
                        }
                        ctx.gas_remaining -= @intCast(word_gas);
                        ctx.stack_ptr = sp + 1;
                        const slice = mem_ptr[off_u .. off_u + len_u];
                        sp[1] = if (comptime EvmType.Frame.config.enable_keccak_cache)
                            keccak_cache.keccak256Word(slice)
                        else
                            keccak_fast.keccak256Word(slice);
                        return 0;
                    }
                }
            }
            return runOp(ctx, 0x20, false);
        }

        fn keccak256Direct(ctx: *JitContext) callconv(.c) u32 {
            if (comptime !EvmType.Frame.config.enable_keccak_cache and keccak_fast.has_direct_word) {
                const sp = ctx.stack_ptr;
                const off_limbs: [4]u64 = @bitCast(sp[0]);
                const size_limbs: [4]u64 = @bitCast(sp[1]);
                const high_bits = size_limbs[1] | size_limbs[2] | size_limbs[3] |
                    off_limbs[1] | off_limbs[2] | off_limbs[3];
                if (high_bits == 0) {
                    const len_u = size_limbs[0];
                    const off_u = off_limbs[0];
                    const mem_len: u64 = ctx.memory_len;
                    if (len_u == 64) {
                        if (off_u <= mem_len and mem_len - off_u >= 64 and ctx.gas_remaining >= 12) {
                            if (ctx.memory_ptr) |mem_ptr| {
                                ctx.gas_remaining -= 12;
                                ctx.stack_ptr = sp + 1;
                                return keccak_fast.keccak256DirectWord64(mem_ptr[@intCast(off_u)..][0..64], &sp[1]);
                            }
                        }
                    } else if (len_u == 32) {
                        if (off_u <= mem_len and mem_len - off_u >= 32 and ctx.gas_remaining >= 6) {
                            if (ctx.memory_ptr) |mem_ptr| {
                                ctx.gas_remaining -= 6;
                                ctx.stack_ptr = sp + 1;
                                return keccak_fast.keccak256DirectWord32(mem_ptr[@intCast(off_u)..][0..32], &sp[1]);
                            }
                        }
                    }
                }
            }
            return keccak256Slow(ctx);
        }

        inline fn failMemory(state: *State, err: anytype) u32 {
            const exit = handler_abi.exitFromError(Frame.Error, Frame.memoryHalt(err));
            state.exit = exit;
            return haltCode(exit);
        }

        noinline fn mstoreSlow(ctx: *JitContext) callconv(.c) u32 {
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const frame = state.frame;
            syncMemoryFromCtx(frame, ctx);
            const sp = ctx.stack_ptr;
            const off = sp[0];
            if (off > 0x1000_0000) return exitCode(.out_of_gas);
            const off_u: usize = @intCast(off);
            const mem_cost = frame.memory.get_expansion_cost(off_u + 32);
            if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < mem_cost) {
                return exitCode(.out_of_gas);
            }
            frame.memory.ensure_capacity(frame.getEvm().getCallArenaAllocator(), off_u + 32) catch |err| {
                return failMemory(state, err);
            };
            ctx.gas_remaining -= @intCast(mem_cost);
            memory_mod.storeWordBigEndian(frame.memory.flat.data[off_u..][0..32], sp[1]);
            syncMemoryToCtx(frame, ctx);
            ctx.stack_ptr = sp + 2;
            return 0;
        }

        fn mstoreDirect(ctx: *JitContext) callconv(.c) u32 {
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const frame = state.frame;
            syncMemoryFromCtx(frame, ctx);
            const sp = ctx.stack_ptr;
            const off = sp[0];
            if (off <= 0x100000) {
                const off_u: usize = @intCast(off);
                const old_len = frame.memory.flat.len;
                const end_u = off_u + 32;
                const new_len = (end_u + 31) & ~@as(usize, 31);
                const mem_cost: u64 = if (new_len <= old_len) 0 else blk: {
                    const nw: u64 = new_len >> 5;
                    const ow: u64 = old_len >> 5;
                    break :blk (3 * nw + ((nw * nw) >> 9)) - (3 * ow + ((ow * ow) >> 9));
                };
                if (ctx.gas_remaining >= 0 and @as(u64, @intCast(ctx.gas_remaining)) >= mem_cost) {
                    if (frame.memory.growWithinCapacityForWordWrite(off_u)) {
                        @branchHint(.likely);
                        ctx.gas_remaining -= @intCast(mem_cost);
                        memory_mod.storeWordBigEndian(frame.memory.flat.data[off_u..][0..32], sp[1]);
                        syncMemoryToCtx(frame, ctx);
                        ctx.stack_ptr = sp + 2;
                        return 0;
                    }
                }
            }
            return mstoreSlow(ctx);
        }

        fn mloadDirect(ctx: *JitContext) callconv(.c) u32 {
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const frame = state.frame;
            syncMemoryFromCtx(frame, ctx);
            const sp = ctx.stack_ptr;
            const off = sp[0];
            if (off <= 0x100000) {
                const off_u: usize = @intCast(off);
                const old_len = frame.memory.flat.len;
                const new_len = (off_u + 63) & ~@as(usize, 31);
                const mem_cost: u64 = if (new_len <= old_len) 0 else blk: {
                    const nw: u64 = new_len >> 5;
                    const ow: u64 = old_len >> 5;
                    break :blk (3 * nw + ((nw * nw) >> 9)) - (3 * ow + ((ow * ow) >> 9));
                };
                if (ctx.gas_remaining >= 0 and @as(u64, @intCast(ctx.gas_remaining)) >= mem_cost) {
                    if (frame.memory.growWithinCapacityZeroed(off_u + 32)) {
                        @branchHint(.likely);
                        ctx.gas_remaining -= @intCast(mem_cost);
                        sp[0] = memory_mod.loadWordBigEndian(frame.memory.flat.data[off_u..][0..32]);
                        syncMemoryToCtx(frame, ctx);
                        return 0;
                    }
                }
            }
            if (off > 0x1000_0000) return exitCode(.out_of_gas);
            const off_u: usize = @intCast(off);
            const mem_cost = frame.memory.get_expansion_cost(off_u + 32);
            if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < mem_cost) {
                return exitCode(.out_of_gas);
            }
            frame.memory.ensure_capacity(frame.getEvm().getCallArenaAllocator(), off_u + 32) catch |err| {
                return failMemory(state, err);
            };
            ctx.gas_remaining -= @intCast(mem_cost);
            sp[0] = memory_mod.loadWordBigEndian(frame.memory.flat.data[off_u..][0..32]);
            syncMemoryToCtx(frame, ctx);
            return 0;
        }

        fn mstore8Direct(ctx: *JitContext) callconv(.c) u32 {
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const frame = state.frame;
            syncMemoryFromCtx(frame, ctx);
            const sp = ctx.stack_ptr;
            const off = sp[0];
            if (off > 0x1000_0000) return exitCode(.out_of_gas);
            const off_u: usize = @intCast(off);
            const mem_cost = frame.memory.get_expansion_cost(off_u + 1);
            if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < mem_cost) {
                return exitCode(.out_of_gas);
            }
            frame.memory.ensure_capacity(frame.getEvm().getCallArenaAllocator(), off_u + 1) catch |err| {
                return failMemory(state, err);
            };
            ctx.gas_remaining -= @intCast(mem_cost);
            frame.memory.flat.data[off_u] = @truncate(sp[1]);
            syncMemoryToCtx(frame, ctx);
            ctx.stack_ptr = sp + 2;
            return 0;
        }

        fn copyPaddedDirect(ctx: *JitContext, comptime op: u8, source: []const u8, strict_bounds: bool) u32 {
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const frame = state.frame;
            syncMemoryFromCtx(frame, ctx);
            const sp = ctx.stack_ptr;
            const dest = sp[0];
            const src_off = sp[1];
            const len = sp[2];
            if (strict_bounds) {
                const out_of_bounds = src_off > source.len or
                    len > source.len or
                    @as(usize, @intCast(src_off)) + @as(usize, @intCast(len)) > source.len;
                if (out_of_bounds) {
                    return runOp(ctx, op, true);
                }
            }
            const base_gas: u64 = static_gas[op];
            if (len == 0) {
                if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < base_gas) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                ctx.gas_remaining -= @intCast(base_gas);
                ctx.stack_ptr = sp + 3;
                return 0;
            }
            if (dest > 0x100000 or len > 0x100000) return runOp(ctx, op, true);
            const dest_u: usize = @intCast(dest);
            const len_u: usize = @intCast(len);
            const end_u = dest_u + len_u;
            const mem_cost = frame.memory.get_expansion_cost(end_u);
            const copy_cost: u64 = ((@as(u64, len_u) + 31) >> 5) * 3;
            const total_gas = base_gas +| mem_cost +| copy_cost;
            if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < total_gas) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            // Any source offset is legal; bytes past the end of `source` read as zero.
            const off_u: usize = if (src_off < source.len) @intCast(src_off) else source.len;
            // Grow and write in one step: the payload range is written once, never zero-filled first.
            frame.memory.copyPaddedGrowing(frame.getEvm().getCallArenaAllocator(), dest_u, source, off_u, len_u) catch {
                return runOp(ctx, op, true);
            };
            ctx.gas_remaining -= @intCast(total_gas);
            syncMemoryToCtx(frame, ctx);
            ctx.stack_ptr = sp + 3;
            return 0;
        }

        fn calldatacopyDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            return copyPaddedDirect(ctx, 0x37, state.frame.calldata_slice, false);
        }

        fn codecopyDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            return copyPaddedDirect(ctx, 0x39, state.frame.code, false);
        }

        fn returndatacopyDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const ret_data = state.frame.getEvm().get_return_data() orelse &.{};
            return copyPaddedDirect(ctx, 0x3E, ret_data, true);
        }

        fn returndatasizeDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const base_gas: u64 = static_gas[0x3D];
            if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < base_gas) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            ctx.gas_remaining -= @intCast(base_gas);
            const ret_data = state.frame.getEvm().get_return_data() orelse &.{};
            const sp = ctx.stack_ptr - 1;
            sp[0] = ret_data.len;
            ctx.stack_ptr = sp;
            return 0;
        }

        const hashed_storage = @hasDecl(EvmType, "access_storage_slot_hashed") and
            @hasDecl(EvmType, "get_original_storage_hashed") and
            @hasDecl(EvmType, "record_storage_change_hashed") and
            @hasDecl(EvmType.Db, "read_storage_hashed") and
            @hasDecl(EvmType.Db, "set_storage_hashed");

        /// True when a hashed storage read can fail (`SpeculativeDb`).
        const read_can_fail = hashed_storage and slot_hash.readCanFail(EvmType.Db);
        const has_fast_slot_update = @hasDecl(EvmType.Db, "read_storage_entry_hashed") and
            @hasDecl(EvmType.Db, "try_update_slot_fast");
        const has_warm_slots = has_fast_slot_update and
            @hasField(EvmType.Db, "storage_epoch") and
            @hasField(EvmType, "warm_slots");

        fn sloadDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !hashed_storage) return runOp(ctx, 0x54, true);
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const base_gas: u64 = static_gas[0x54];
            if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < base_gas) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            const frame = state.frame;
            const evm = frame.getEvm();
            const sp = ctx.stack_ptr;
            const slot = sp[0];
            const addr = frame.contract_address;
            if (comptime has_warm_slots) {
                if (evm.warm_slots) |ws| {
                    const db = frame.getDatabase();
                    if (evm.warm_slots_db_ptr == @intFromPtr(db)) {
                        const entry = &ws[EvmType.warmSlotIndex(addr.bytes, slot)];
                        if (entry.journal_ver == evm.journal.version and
                            entry.access_ver == evm.access_list.version and
                            entry.db_epoch == db.storage_epoch and entry.slotU256() == slot and
                            slot_key.bytesEqual(20, &entry.address, &addr.bytes))
                        {
                            @branchHint(.likely);
                            ctx.gas_remaining -= @intCast(base_gas);
                            sp[0] = if (entry.slotPtr()) |ptr| ptr.* else 0;
                            return 0;
                        }
                    }
                }
            }
            return sloadMiss(ctx, state, addr, slot, base_gas);
        }

        inline fn populateWarmSlot(
            ctx: *JitContext,
            evm: *EvmType,
            db: *EvmType.Db,
            state: *State,
            addr: primitives.Address,
            slot: u256,
            has_original: bool,
            original_recorded: bool,
            writable: bool,
            undo_snapshot_ver: u64,
            original_value: u256,
            slot_ptr: ?*u256,
        ) bool {
            const ws = evm.getWarmSlotsFor(@intFromPtr(db)) catch {
                @branchHint(.cold);
                state.exit = .allocation_error;
                return false;
            };
            const entry = &ws[EvmType.warmSlotIndex(addr.bytes, slot)];
            entry.* = EvmType.WarmSlotEntry.make(
                slot,
                original_value,
                evm.journal.version,
                evm.access_list.version,
                db.storage_epoch,
                undo_snapshot_ver,
                slot_ptr,
                addr.bytes,
                has_original,
                original_recorded,
                writable,
            );
            if (comptime inline_storage_supported) {
                const partition = if (comptime @hasField(EvmType.Db, "partition_storage")) db.partition_storage else false;
                if (!partition) ctx.warm_slots = @ptrCast(&ws[0]);
            }
            return true;
        }

        noinline fn sloadMiss(
            ctx: *JitContext,
            state: *State,
            addr: primitives.Address,
            slot: u256,
            base_gas: u64,
        ) u32 {
            const frame = state.frame;
            const evm = frame.getEvm();
            const hash = slot_hash.hash(addr.bytes, slot);
            const access_cost = evm.access_storage_slot_hashed(addr, slot, hash) catch {
                @branchHint(.cold);
                state.exit = .allocation_error;
                return haltCode(.allocation_error);
            };
            const total_gas: u64 = if (comptime fork_gas.hasAccessLists(hardfork)) access_cost else base_gas;
            if (!hasGas(ctx.gas_remaining, total_gas)) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            ctx.gas_remaining -= @intCast(total_gas);
            const db = frame.getDatabase();
            if (comptime has_warm_slots) {
                const read_entry = db.read_storage_entry_hashed(addr.bytes, slot, hash);
                if (read_entry.slot_ptr != null or read_entry.value == 0) {
                    const is_cold = if (comptime fork_gas.hasAccessLists(hardfork))
                        access_cost == cold_sload_cost
                    else
                        false;
                    const known_original = is_cold or !evm.journal.original_storage_dirty;
                    if (!populateWarmSlot(
                        ctx,
                        evm,
                        db,
                        state,
                        addr,
                        slot,
                        known_original,
                        false,
                        read_entry.writable,
                        0,
                        if (known_original) read_entry.value else 0,
                        read_entry.slot_ptr,
                    )) return haltCode(.allocation_error);
                }
                ctx.stack_ptr[0] = read_entry.value;
                return 0;
            }
            const loaded = db.read_storage_hashed(addr.bytes, slot, hash);
            ctx.stack_ptr[0] = if (comptime read_can_fail) loaded catch {
                @branchHint(.cold);
                state.exit = .allocation_error;
                return haltCode(.allocation_error);
            } else loaded;
            return 0;
        }

        fn sstoreDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !(hashed_storage and fork_gas.sstoreHasSentry(hardfork))) return runOp(ctx, 0x55, true);
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const frame = state.frame;
            const evm = frame.getEvm();
            if (ctx.gas_remaining <= @as(i64, @intCast(fork_gas.sstore_sentry_gas))) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            if (evm.is_static_context()) {
                @branchHint(.cold);
                state.exit = .write_protection;
                return haltCode(.write_protection);
            }
            const sp = ctx.stack_ptr;
            const slot = sp[0];
            const value = sp[1];
            const addr = frame.contract_address;
            var warm_hit: ?*EvmType.WarmSlotEntry = null;
            if (comptime has_warm_slots) {
                if (evm.warm_slots) |ws| {
                    const db = frame.getDatabase();
                    if (evm.warm_slots_db_ptr == @intFromPtr(db)) {
                        const entry = &ws[EvmType.warmSlotIndex(addr.bytes, slot)];
                        if (entry.has_original and
                            entry.journal_ver == evm.journal.version and
                            entry.access_ver == evm.access_list.version and
                            entry.db_epoch == db.storage_epoch and entry.slotU256() == slot and
                            slot_key.bytesEqual(20, &entry.address, &addr.bytes))
                        {
                            const slot_ptr = entry.slotPtr();
                            const current: u256 = if (slot_ptr) |p| p.* else 0;
                            const can_inplace = (value == current) or
                                (entry.writable and entry.original_recorded and slot_ptr != null and
                                    entry.undo_snapshot_ver == db.snapshot_epoch and
                                    (current == 0) == (value == 0));
                            if (can_inplace) {
                                @branchHint(.likely);
                                const cost = fork_gas.sstoreCostWarmInplace(
                                    hardfork,
                                    entry.originalU256(),
                                    current,
                                    value,
                                );
                                if (!hasGas(ctx.gas_remaining, cost.gas)) {
                                    @branchHint(.cold);
                                    state.exit = .out_of_gas;
                                    return exitCode(.out_of_gas);
                                }
                                ctx.gas_remaining -= @intCast(cost.gas);
                                if (value != current) slot_ptr.?.* = value;
                                if (cost.refund > 0) evm.gas_refund_counter += @intCast(cost.refund);
                                ctx.stack_ptr = sp + 2;
                                return 0;
                            }
                            warm_hit = entry;
                        }
                    }
                }
            }
            return sstoreMiss(ctx, state, addr, slot, value, warm_hit);
        }

        noinline fn sstoreMiss(
            ctx: *JitContext,
            state: *State,
            addr: primitives.Address,
            slot: u256,
            value: u256,
            warm_hit: ?*EvmType.WarmSlotEntry,
        ) u32 {
            const frame = state.frame;
            const evm = frame.getEvm();
            const db = frame.getDatabase();
            const hash = slot_hash.hash(addr.bytes, slot);
            if (comptime has_warm_slots) {
                if (warm_hit) |entry| {
                    const current: u256 = if (entry.slotPtr()) |p| p.* else 0;
                    const cost = fork_gas.sstoreCostFor(hardfork, .{
                        .original = entry.originalU256(),
                        .current = current,
                        .new = value,
                        .is_cold = false,
                    });
                    if (!hasGas(ctx.gas_remaining, cost.gas)) {
                        @branchHint(.cold);
                        state.exit = .out_of_gas;
                        return exitCode(.out_of_gas);
                    }
                    ctx.gas_remaining -= @intCast(cost.gas);
                    if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                        if (cost.state_gas > 0 and !evm.chargeStateGasSigned(i64, cost.state_gas, &ctx.gas_remaining)) {
                            @branchHint(.cold);
                            state.exit = .out_of_gas;
                            return exitCode(.out_of_gas);
                        }
                    }
                    if (value != current) {
                        if (!entry.original_recorded) {
                            evm.record_storage_change_hashed(addr, slot, hash, entry.originalU256()) catch {
                                @branchHint(.cold);
                                state.exit = .allocation_error;
                                return haltCode(.allocation_error);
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
                                @branchHint(.cold);
                                state.exit = if (err == error.WriteProtection) .write_protection else .allocation_error;
                                return haltCode(state.exit.?);
                            };
                            entry.db_epoch = db.storage_epoch;
                            entry.undo_snapshot_ver = snap_ep;
                            entry.setSlotPtr(new_ptr);
                            entry.writable = true;
                        }
                    }
                    if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                        if (cost.state_gas_refund > 0) evm.refundStateGasSigned(i64, cost.state_gas_refund, &ctx.gas_remaining);
                    }
                    if (!applySstoreRefund(evm, state, cost.refund)) return exitCode(.out_of_gas);
                    ctx.stack_ptr = ctx.stack_ptr + 2;
                    return 0;
                }
            }
            const read_entry = if (comptime has_fast_slot_update)
                db.read_storage_entry_hashed(addr.bytes, slot, hash)
            else if (comptime read_can_fail)
                .{
                    .value = db.read_storage_hashed(addr.bytes, slot, hash) catch {
                        @branchHint(.cold);
                        state.exit = .allocation_error;
                        return haltCode(.allocation_error);
                    },
                    .slot_ptr = @as(?*u256, null),
                    .writable = false,
                }
            else
                .{ .value = db.read_storage_hashed(addr.bytes, slot, hash), .slot_ptr = @as(?*u256, null), .writable = false };
            const current = read_entry.value;
            const access_cost = evm.access_storage_slot_hashed(addr, slot, hash) catch {
                @branchHint(.cold);
                state.exit = .allocation_error;
                return haltCode(.allocation_error);
            };
            const original_opt = evm.get_original_storage_hashed(addr, slot, hash);
            const original = original_opt orelse current;
            const cost = fork_gas.sstoreCostFor(hardfork, .{
                .original = original,
                .current = current,
                .new = value,
                .is_cold = access_cost == cold_sload_cost,
                .cold_cost = cold_sload_cost,
            });
            if (!hasGas(ctx.gas_remaining, cost.gas)) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            ctx.gas_remaining -= @intCast(cost.gas);
            if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                if (cost.state_gas > 0 and !evm.chargeStateGasSigned(i64, cost.state_gas, &ctx.gas_remaining)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
            }
            var final_slot_ptr: ?*u256 = read_entry.slot_ptr;
            var final_writable: bool = read_entry.writable;
            if (value != current) {
                if (original_opt == null) {
                    evm.record_storage_change_hashed(addr, slot, hash, original) catch {
                        @branchHint(.cold);
                        state.exit = .allocation_error;
                        return haltCode(.allocation_error);
                    };
                }
                const updated_fast = if (comptime has_fast_slot_update) blk: {
                    if (read_entry.writable) {
                        if (read_entry.slot_ptr) |slot_ptr| {
                            break :blk db.try_update_slot_fast(addr.bytes, slot, hash, slot_ptr, current, value);
                        }
                    }
                    break :blk false;
                } else false;
                if (!updated_fast) {
                    if (comptime has_fast_slot_update and @hasDecl(EvmType.Db, "set_storage_hashed_ptr")) {
                        final_slot_ptr = (if (!read_entry.writable and comptime @hasDecl(EvmType.Db, "set_absent_storage_hashed_ptr"))
                            db.set_absent_storage_hashed_ptr(addr.bytes, slot, hash, value)
                        else
                            db.set_storage_hashed_ptr(addr.bytes, slot, hash, value)) catch |err| {
                            @branchHint(.cold);
                            state.exit = if (err == error.WriteProtection) .write_protection else .allocation_error;
                            return haltCode(state.exit.?);
                        };
                        final_writable = true;
                    } else {
                        db.set_storage_hashed(addr.bytes, slot, hash, value) catch |err| {
                            @branchHint(.cold);
                            state.exit = if (err == error.WriteProtection) .write_protection else .allocation_error;
                            return haltCode(state.exit.?);
                        };
                        final_slot_ptr = null;
                        final_writable = false;
                    }
                }
            }
            if (comptime has_warm_slots) {
                if (final_slot_ptr != null or value == 0) {
                    if (!populateWarmSlot(
                        ctx,
                        evm,
                        db,
                        state,
                        addr,
                        slot,
                        true,
                        original_opt != null or value != current,
                        final_writable,
                        if (value != current) db.snapshot_epoch else 0,
                        original,
                        final_slot_ptr,
                    )) return haltCode(.allocation_error);
                }
            }
            if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                if (cost.state_gas_refund > 0) evm.refundStateGasSigned(i64, cost.state_gas_refund, &ctx.gas_remaining);
            }
            if (!applySstoreRefund(evm, state, cost.refund)) return exitCode(.out_of_gas);
            ctx.stack_ptr = ctx.stack_ptr + 2;
            return 0;
        }

        fn tloadDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !@hasDecl(EvmType.Db, "get_transient_storage")) return runOp(ctx, 0x5C, true);
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const base_gas: u64 = static_gas[0x5C];
            if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < base_gas) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            const frame = state.frame;
            const sp = ctx.stack_ptr;
            const value = frame.getDatabase().get_transient_storage(frame.contract_address.bytes, sp[0]) catch {
                @branchHint(.cold);
                state.exit = .allocation_error;
                return haltCode(.allocation_error);
            };
            ctx.gas_remaining -= @intCast(base_gas);
            sp[0] = value;
            return 0;
        }

        fn tstoreDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !@hasDecl(EvmType.Db, "set_transient_storage")) return runOp(ctx, 0x5D, true);
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const base_gas: u64 = static_gas[0x5D];
            if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < base_gas) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            const frame = state.frame;
            if (frame.getEvm().is_static_context()) {
                @branchHint(.cold);
                state.exit = .write_protection;
                return haltCode(.write_protection);
            }
            const sp = ctx.stack_ptr;
            frame.getDatabase().set_transient_storage(frame.contract_address.bytes, sp[0], sp[1]) catch |err| {
                @branchHint(.cold);
                state.exit = if (err == error.WriteProtection) .write_protection else .allocation_error;
                return haltCode(state.exit.?);
            };
            ctx.gas_remaining -= @intCast(base_gas);
            ctx.stack_ptr = sp + 2;
            return 0;
        }

        inline fn applySstoreRefund(evm: *EvmType, state: *State, refund: i64) bool {
            if (refund > 0) {
                evm.add_gas_refund(@intCast(refund));
            } else if (refund < 0) {
                const taken: u64 = @intCast(-refund);
                if (taken > evm.gas_refund_counter) {
                    @branchHint(.cold);
                    state.exit = .gas_overflow;
                    return false;
                }
                evm.gas_refund_counter -= taken;
            }
            return true;
        }

        fn LogDirect(comptime topic_count: u8) type {
            return struct {
                fn call(raw: *anyopaque) callconv(.c) u32 {
                    const ctx: *JitContext = @ptrCast(@alignCast(raw));
                    const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                    const frame = state.frame;
                    const evm = frame.getEvm();
                    if (evm.is_static_context()) return runOp(ctx, 0xA0 + topic_count, true);
                    const sp = ctx.stack_ptr;
                    const off = sp[0];
                    const size = sp[1];
                    const empty = size == 0;
                    const in_bounds = empty or (off <= ctx.memory_len and size <= ctx.memory_len and
                        @as(usize, @intCast(off)) + @as(usize, @intCast(size)) <= ctx.memory_len);
                    if (!in_bounds) return runOp(ctx, 0xA0 + topic_count, true);
                    const data: []const u8 = if (empty) &.{} else blk: {
                        const mem_ptr = ctx.memory_ptr orelse return runOp(ctx, 0xA0 + topic_count, true);
                        break :blk mem_ptr[@intCast(off)..][0..@intCast(size)];
                    };
                    const log_data_gas = primitives.GasConstants.LogDataGas;
                    const total_gas: u64 = static_gas[0xA0 + topic_count] + @as(u64, data.len) * log_data_gas;
                    if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < total_gas) {
                        @branchHint(.cold);
                        state.exit = .out_of_gas;
                        return exitCode(.out_of_gas);
                    }
                    ctx.gas_remaining -= @intCast(total_gas);
                    const topics_slice: []const u256 = if (comptime topic_count == 0) &.{} else sp[2 .. 2 + topic_count];
                    evm.emit_log_unchecked(frame.contract_address, topics_slice, data) catch {
                        @branchHint(.cold);
                        state.exit = .allocation_error;
                        return haltCode(.allocation_error);
                    };
                    ctx.stack_ptr = sp + 2 + topic_count;
                    return 0;
                }
            };
        }

        /// Frame memory is owned by the frame; the memory trampolines grow
        /// it. The pure-mode growers are never reached.
        fn refuseGrow(ctx: *JitContext, new_len: usize) callconv(.c) u32 {
            _ = ctx;
            _ = new_len;
            return exitCode(.out_of_bounds);
        }

        fn keepMemory(ctx: *JitContext) callconv(.c) void {
            _ = ctx;
        }

        fn fallbackGrow(ctx: *JitContext, new_len: usize) callconv(.c) u32 {
            _ = ctx;
            _ = new_len;
            return exitCode(.fallback);
        }

        /// Fast hardware-backed KECCAK256 helper for pure-leaf frames (`!prog.uses_host`).
        /// Handles in-bounds 32B/64B directly via `keccak_fast` and expands within the
        /// inline leaf buffer via `root.helpers.expand`, returning `.fallback` on >4KiB growth.
        fn keccak256LeafDirect(ctx: *JitContext) callconv(.c) u32 {
            const sp = ctx.stack_ptr;
            const size = sp[1];
            if (size == 0) {
                ctx.stack_ptr = sp + 1;
                sp[1] = keccak_fast.EMPTY_HASH_WORD;
                return 0;
            }
            const off = sp[0];
            if (comptime !EvmType.Frame.config.enable_keccak_cache and keccak_fast.has_direct_word) {
                const off_limbs: [4]u64 = @bitCast(off);
                const size_limbs: [4]u64 = @bitCast(size);
                if ((size_limbs[1] | size_limbs[2] | size_limbs[3] | off_limbs[1] | off_limbs[2] | off_limbs[3]) == 0) {
                    const len_u = size_limbs[0];
                    const off_u = off_limbs[0];
                    const mem_len: u64 = ctx.memory_len;
                    if (len_u == 64) {
                        if (off_u <= mem_len and mem_len - off_u >= 64 and ctx.gas_remaining >= 12) {
                            if (ctx.memory_ptr) |mem_ptr| {
                                ctx.gas_remaining -= 12;
                                ctx.stack_ptr = sp + 1;
                                return keccak_fast.keccak256DirectWord64(mem_ptr[@intCast(off_u)..][0..64], &sp[1]);
                            }
                        }
                    } else if (len_u == 32) {
                        if (off_u <= mem_len and mem_len - off_u >= 32 and ctx.gas_remaining >= 6) {
                            if (ctx.memory_ptr) |mem_ptr| {
                                ctx.gas_remaining -= 6;
                                ctx.stack_ptr = sp + 1;
                                return keccak_fast.keccak256DirectWord32(mem_ptr[@intCast(off_u)..][0..32], &sp[1]);
                            }
                        }
                    }
                }
            }
            if (size > std.math.maxInt(u64)) return exitCode(.out_of_gas);
            const size_u64: u64 = @intCast(size);
            const word_gas: u128 = ((@as(u128, size_u64) + 31) >> 5) * 6;
            if (ctx.gas_remaining < 0 or word_gas > @as(u128, @intCast(ctx.gas_remaining))) {
                return exitCode(.out_of_gas);
            }
            ctx.gas_remaining -= @intCast(word_gas);
            const rc = root.helpers.expand(ctx, off, size);
            if (rc != 0) return rc;
            const mem_ptr = ctx.memory_ptr orelse return exitCode(.fallback);
            const off_u: usize = @intCast(off);
            const len_u: usize = @intCast(size_u64);
            const slice = mem_ptr[off_u .. off_u + len_u];
            ctx.stack_ptr = sp + 1;
            sp[1] = if (comptime EvmType.Frame.config.enable_keccak_cache)
                keccak_cache.keccak256Word(slice)
            else
                keccak_fast.keccak256Word(slice);
            return 0;
        }

        /// Pure runtime helpers for frameless nested pure-leaf JIT execution (`!prog.uses_host`).
        /// Any memory expansion past the inline stack buffer returns `.fallback` with zero side effects.
        const leaf_helpers: root.RuntimeHelpers = blk: {
            var table = root.default_helpers;
            table.div = &arithmetic.div;
            table.mod = &arithmetic.mod;
            table.sdiv = &arithmetic.sdiv;
            table.smod = &arithmetic.smod;
            table.addmod = &arithmetic.addmod;
            table.mulmod = &arithmetic.mulmod;
            table.keccak256 = &keccak256LeafDirect;
            if (EvmType.Frame.config.enable_keccak_cache) {
                table.keccak_word32 = &keccak_cache.keccak256CachedWord32;
                table.keccak_word64 = &keccak_cache.keccak256CachedWord64;
            } else if (keccak_fast.has_direct_word) {
                table.keccak_word32 = &keccak_fast.keccak256DirectWord32;
                table.keccak_word64 = &keccak_fast.keccak256DirectWord64;
            }
            table.memory_grow = &fallbackGrow;
            table.memory_free = &keepMemory;
            break :blk table;
        };

        /// Wide division and modular arithmetic: the routines the interpreter's
        /// handlers use, so both tiers compute these with the same code.
        const arithmetic = struct {
            fn div(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
                out.* = wide_arith.div(a.*, b.*);
            }
            fn mod(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
                out.* = wide_arith.rem(a.*, b.*);
            }
            fn sdiv(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
                const top = a.*;
                const second = b.*;
                const quotient = wide_arith.div(verified_ops.absTwoComp(top), verified_ops.absTwoComp(second));
                out.* = verified_ops.sdivFromUnsignedQuotient(top, second, quotient);
            }
            fn smod(a: *const u256, b: *const u256, out: *u256) callconv(.c) void {
                const top = a.*;
                const remainder = wide_arith.rem(verified_ops.absTwoComp(top), verified_ops.absTwoComp(b.*));
                out.* = verified_ops.smodFromUnsignedRem(top, remainder);
            }
            fn addmod(a: *const u256, b: *const u256, n: *const u256, out: *u256) callconv(.c) void {
                out.* = wide_arith.addmod(a.*, b.*, n.*);
            }
            fn mulmod(a: *const u256, b: *const u256, n: *const u256, out: *u256) callconv(.c) void {
                out.* = wide_arith.mulmod(a.*, b.*, n.*);
            }
        };

        pub const helpers: root.RuntimeHelpers = blk: {
            var table = root.default_helpers;
            table.div = &arithmetic.div;
            table.mod = &arithmetic.mod;
            table.sdiv = &arithmetic.sdiv;
            table.smod = &arithmetic.smod;
            table.addmod = &arithmetic.addmod;
            table.mulmod = &arithmetic.mulmod;
            table.mload = &mloadDirect;
            table.mstore = &mstoreDirect;
            table.mstore8 = &mstore8Direct;
            table.mcopy = &mcopyDirect;
            table.keccak256 = &keccak256Direct;
            if (EvmType.Frame.config.enable_keccak_cache) {
                table.keccak_word32 = &keccak_cache.keccak256CachedWord32;
                table.keccak_word64 = &keccak_cache.keccak256CachedWord64;
            } else if (keccak_fast.has_direct_word) {
                table.keccak_word32 = &keccak_fast.keccak256DirectWord32;
                table.keccak_word64 = &keccak_fast.keccak256DirectWord64;
            }
            table.ret = &ret;
            table.memory_grow = &refuseGrow;
            table.memory_free = &keepMemory;
            for (root.host_trampolines.ops) |entry| {
                @field(table.host, entry.name) = &HostTrampoline(entry.op).call;
            }
            table.host.calldatacopy = &calldatacopyDirect;
            table.host.codecopy = &codecopyDirect;
            table.host.returndatasize = &returndatasizeDirect;
            table.host.returndatacopy = &returndatacopyDirect;
            // EVMC hosts own original values, warmth, logs, call semantics, and
            // refunds. Use dedicated EVMC direct trampolines so Tier 2 native code
            // calls the EVMC host directly without bouncing through `runOp`.
            if (is_evmc_db) {
                table.host.sload = &sloadEvmcDirect;
                table.host.sstore = &sstoreEvmcDirect;
                table.host.tload = &tloadDirect;
                table.host.tstore = &tstoreDirect;
                table.host.log0 = &LogDirect(0).call;
                table.host.log1 = &LogDirect(1).call;
                table.host.log2 = &LogDirect(2).call;
                table.host.log3 = &LogDirect(3).call;
                table.host.log4 = &LogDirect(4).call;
                table.host.blockhash = &blockhashDirect;
                table.host.blobhash = &blobhashDirect;
                table.host.balance = &balanceEvmcDirect;
                table.host.selfbalance = &selfbalanceEvmcDirect;
                table.host.extcodesize = &extcodesizeEvmcDirect;
                table.host.extcodehash = &extcodehashEvmcDirect;
                table.host.extcodecopy = &extcodecopyEvmcDirect;
                table.host.call = &callEvmcDirect;
                table.host.staticcall = &staticcallEvmcDirect;
                table.host.delegatecall = &delegatecallEvmcDirect;
                break :blk table;
            }
            if (@hasDecl(EvmType.Db, "evmc_call")) break :blk table;
            table.host.sload = &sloadDirect;
            table.host.sstore = &sstoreDirect;
            table.host.tload = &tloadDirect;
            table.host.tstore = &tstoreDirect;
            table.host.log0 = &LogDirect(0).call;
            table.host.log1 = &LogDirect(1).call;
            table.host.log2 = &LogDirect(2).call;
            table.host.log3 = &LogDirect(3).call;
            table.host.log4 = &LogDirect(4).call;
            table.host.staticcall = &staticcallDirect;
            table.host.call = &callDirect;
            table.host.delegatecall = &delegatecallDirect;
            table.host.extcodesize = &extcodesizeDirect;
            table.host.extcodecopy = &extcodecopyDirect;
            table.host.extcodehash = &extcodehashDirect;
            table.host.blockhash = &blockhashDirect;
            table.host.blobhash = &blobhashDirect;
            table.host.balance = &balanceDirect;
            table.host.selfbalance = &selfbalanceDirect;
            break :blk table;
        };

        /// EVMC direct SLOAD (0x54): converts slot once, warms via host, charges exact
        /// fork gas, and reads directly from `host.get_storage` without `runOp`.
        fn sloadEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const frame = state.frame;
            const db = frame.getDatabase();
            if (!db.hasHost()) return runOp(ctx, 0x54, true);
            const sp = ctx.stack_ptr;
            const slot = sp[0];
            const c_addr = EvmType.Db.EvmcTypes.EvmcAddress{ .bytes = frame.contract_address.bytes };
            var c_key: EvmType.Db.EvmcTypes.EvmcBytes32 = undefined;
            memory_mod.storeWordBigEndian(&c_key.bytes, slot);
            const total_gas: u64 = if (comptime fork_gas.hasAccessLists(hardfork))
                (if (db.evmc_access_storage_bytes32(&c_addr, &c_key).?) cold_sload_cost else warm_access_cost)
            else
                static_gas[0x54];
            if (!hasGas(ctx.gas_remaining, total_gas)) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            ctx.gas_remaining -= @intCast(total_gas);
            sp[0] = db.evmc_get_storage_bytes32(&c_addr, &c_key, slot).?;
            return 0;
        }

        /// EVMC direct SSTORE (0x55): enforces EIP-214 static check before EIP-2200 sentry,
        /// charges Berlin+ cold surcharge before host write, applies `sstoreCostForEvmcStatus`
        /// and host refund without bouncing through `runOp`.
        fn sstoreEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !fork_gas.sstoreHasSentry(hardfork) or hardfork.isAtLeast(.AMSTERDAM)) {
                return runOp(ctx, 0x55, true);
            }
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const frame = state.frame;
            const evm = frame.getEvm();
            const db = frame.getDatabase();
            if (!db.hasHost()) return runOp(ctx, 0x55, true);
            if (evm.is_static_context()) {
                @branchHint(.cold);
                state.exit = .write_protection;
                return haltCode(.write_protection);
            }
            if (ctx.gas_remaining <= @as(i64, @intCast(fork_gas.sstore_sentry_gas))) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            const sp = ctx.stack_ptr;
            const slot = sp[0];
            const value = sp[1];
            const c_addr = EvmType.Db.EvmcTypes.EvmcAddress{ .bytes = frame.contract_address.bytes };
            var c_key: EvmType.Db.EvmcTypes.EvmcBytes32 = undefined;
            memory_mod.storeWordBigEndian(&c_key.bytes, slot);
            if (comptime fork_gas.hasAccessLists(hardfork)) {
                if (db.evmc_access_storage_bytes32(&c_addr, &c_key).?) {
                    if (!hasGas(ctx.gas_remaining, cold_sload_cost)) {
                        @branchHint(.cold);
                        state.exit = .out_of_gas;
                        return exitCode(.out_of_gas);
                    }
                    ctx.gas_remaining -= @intCast(cold_sload_cost);
                }
            }
            const store_status = (db.evmc_set_storage_bytes32(&c_addr, &c_key, slot, value) catch {
                @branchHint(.cold);
                state.exit = .allocation_error;
                return haltCode(.allocation_error);
            }).?;
            const cost = fork_gas.sstoreCostForEvmcStatus(hardfork, store_status, false) orelse {
                @branchHint(.cold);
                state.exit = .allocation_error;
                return haltCode(.allocation_error);
            };
            if (!hasGas(ctx.gas_remaining, cost.gas)) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            ctx.gas_remaining -= @intCast(cost.gas);
            db.evmc_add_refund(cost.refund);
            ctx.stack_ptr = sp + 2;
            return 0;
        }

        fn balanceEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.BERLIN)) {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const db = state.frame.getDatabase();
                if (!db.hasHost()) return runOp(ctx, 0x31, true);
                const sp = ctx.stack_ptr;
                var addr: primitives.Address = undefined;
                std.mem.writeInt(u160, &addr.bytes, @truncate(sp[0]), .big);
                const access_cost = if (db.evmc_access_account(addr.bytes).?) cold_account_cost else warm_access_cost;
                if (!hasGas(ctx.gas_remaining, access_cost)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                ctx.gas_remaining -= @intCast(access_cost);
                sp[0] = db.get_balance(addr.bytes) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                return 0;
            }
            return runOp(ctx, 0x31, true);
        }

        fn selfbalanceEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.ISTANBUL)) {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const db = state.frame.getDatabase();
                if (!db.hasHost()) return runOp(ctx, 0x47, true);
                if (!hasGas(ctx.gas_remaining, 5)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                ctx.gas_remaining -= 5;
                const bal = db.get_balance(state.frame.contract_address.bytes) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                const new_sp = ctx.stack_ptr - 1;
                new_sp[0] = bal;
                ctx.stack_ptr = new_sp;
                return 0;
            }
            return runOp(ctx, 0x47, true);
        }

        fn extcodesizeEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.BERLIN)) {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const db = state.frame.getDatabase();
                if (!db.hasHost()) return runOp(ctx, 0x3B, true);
                const sp = ctx.stack_ptr;
                var addr: primitives.Address = undefined;
                std.mem.writeInt(u160, &addr.bytes, @truncate(sp[0]), .big);
                const access_cost = if (db.evmc_access_account(addr.bytes).?) cold_account_cost else warm_access_cost;
                if (!hasGas(ctx.gas_remaining, access_cost)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                ctx.gas_remaining -= @intCast(access_cost);
                sp[0] = db.evmc_get_code_size(addr.bytes).?;
                return 0;
            }
            return runOp(ctx, 0x3B, true);
        }

        fn extcodehashEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.BERLIN)) {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const db = state.frame.getDatabase();
                if (!db.hasHost()) return runOp(ctx, 0x3F, true);
                const sp = ctx.stack_ptr;
                var addr: primitives.Address = undefined;
                std.mem.writeInt(u160, &addr.bytes, @truncate(sp[0]), .big);
                const access_cost = if (db.evmc_access_account(addr.bytes).?) cold_account_cost else warm_access_cost;
                if (!hasGas(ctx.gas_remaining, access_cost)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                ctx.gas_remaining -= @intCast(access_cost);
                const host_hash = db.evmc_get_code_hash(addr.bytes).?;
                sp[0] = memory_mod.loadWordBigEndian(&host_hash);
                return 0;
            }
            return runOp(ctx, 0x3F, true);
        }

        fn extcodecopyEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and Frame.Memory.is_flat and hardfork.isAtLeast(.BERLIN)) fast: {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const frame = state.frame;
                const db = frame.getDatabase();
                if (!db.hasHost()) break :fast;
                const sp = ctx.stack_ptr;
                const dest = sp[1];
                const src_off = sp[2];
                const len = sp[3];
                if (len != 0 and (dest > 0x100000 or len > 0x100000)) break :fast;
                var addr: primitives.Address = undefined;
                std.mem.writeInt(u160, &addr.bytes, @truncate(sp[0]), .big);
                const access_cost = if (db.evmc_access_account(addr.bytes).?) cold_account_cost else warm_access_cost;
                if (len == 0) {
                    if (!hasGas(ctx.gas_remaining, access_cost)) {
                        @branchHint(.cold);
                        state.exit = .out_of_gas;
                        return exitCode(.out_of_gas);
                    }
                    ctx.gas_remaining -= @intCast(access_cost);
                    ctx.stack_ptr = sp + 4;
                    return 0;
                }
                syncMemoryFromCtx(frame, ctx);
                const dest_u: usize = @intCast(dest);
                const len_u: usize = @intCast(len);
                const end_u = dest_u + len_u;
                if (end_u > Frame.Memory.MEMORY_LIMIT) {
                    @branchHint(.cold);
                    state.exit = .out_of_bounds;
                    return exitCode(.out_of_bounds);
                }
                const mem_cost = frame.memory.get_expansion_cost(end_u);
                const copy_cost: u64 = ((@as(u64, len_u) + 31) >> 5) * 3;
                const total_gas = access_cost +| mem_cost +| copy_cost;
                if (!hasGas(ctx.gas_remaining, total_gas)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                frame.memory.ensure_capacity(frame.getEvm().getCallArenaAllocator(), end_u) catch |err| {
                    return failMemory(state, err);
                };
                ctx.gas_remaining -= @intCast(total_gas);
                const dst = frame.memory.flat.data[dest_u..end_u];
                if (src_off <= std.math.maxInt(usize)) {
                    const copied = db.evmc_copy_code(addr.bytes, @intCast(src_off), dst).?;
                    if (copied < len_u) @memset(dst[copied..len_u], 0);
                } else {
                    @memset(dst, 0);
                }
                syncMemoryToCtx(frame, ctx);
                ctx.stack_ptr = sp + 4;
                return 0;
            }
            return runOp(ctx, 0x3C, true);
        }

        const EvmcCallKind = enum { call, staticcall, delegatecall };

        inline fn finishEvmcCallDirect(
            ctx: *JitContext,
            state: *State,
            evm: *EvmType,
            db: *EvmType.Db,
            res: *const EvmType.Db.EvmcTypes.EvmcResult,
            rem_after: u64,
            forwarded: u64,
            out_buf: []u8,
            sp: [*]align(32) u256,
            comptime pop_count: usize,
        ) u32 {
            var gas_returned: u64 = 0;
            var succeeded = false;
            if (res.status_code == .out_of_memory) {
                evm.failHost(error.OutOfMemory);
                evm.clear_return_data();
                ctx.returndata_len = 0;
            } else if (res.status_code == .internal_error or res.status_code == .rejected) {
                evm.failHost(error.DatabaseCorrupted);
                evm.clear_return_data();
                ctx.returndata_len = 0;
            } else {
                gas_returned = if (res.gas_left > 0) @intCast(res.gas_left) else 0;
                succeeded = res.status_code == .success;
                const reverted = res.status_code == .revert;
                const raw_out: []const u8 = if (res.output_data) |p| p[0..res.output_size] else &.{};
                if ((succeeded or reverted) and raw_out.len > 0) {
                    const copy_len = @min(raw_out.len, out_buf.len);
                    if (copy_len > 0) @memcpy(out_buf[0..copy_len], raw_out[0..copy_len]);
                    if (raw_out.len <= evm.inline_return.len and evm.simulation_return == null) {
                        @memcpy(evm.inline_return[0..raw_out.len], raw_out);
                        evm.return_data = evm.inline_return[0..raw_out.len];
                    } else {
                        evm.set_return_data(raw_out) catch |err| {
                            evm.failHost(err);
                            evm.clear_return_data();
                            ctx.returndata_len = 0;
                            ctx.gas_remaining = @intCast(rem_after - forwarded);
                            sp[pop_count] = 0;
                            ctx.stack_ptr = sp + pop_count;
                            return 0;
                        };
                    }
                    ctx.returndata_len = raw_out.len;
                } else {
                    evm.clear_return_data();
                    ctx.returndata_len = 0;
                }
                if (succeeded) db.evmc_add_refund(res.gas_refund);
            }
            const new_gas = std.math.cast(i64, (rem_after - forwarded) +| gas_returned) orelse {
                @branchHint(.cold);
                state.exit = .gas_overflow;
                return haltCode(.gas_overflow);
            };
            ctx.gas_remaining = new_gas;
            sp[pop_count] = @intFromBool(succeeded);
            ctx.stack_ptr = sp + pop_count;
            return 0;
        }

        inline fn evmcCallFamilyDirect(ctx: *JitContext, comptime kind: EvmcCallKind) u32 {
            const op: u8 = switch (kind) {
                .call => 0xF1,
                .staticcall => 0xFA,
                .delegatecall => 0xF4,
            };
            if (comptime !Frame.gas_checks_disabled and Frame.Memory.is_flat and
                hardfork.isAtLeast(.BERLIN) and !hardfork.isAtLeast(.AMSTERDAM) and
                fork_gas.hasAllButOne64th(hardfork))
            fast: {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const frame = state.frame;
                const evm = frame.getEvm();
                const db = frame.getDatabase();
                const sp = ctx.stack_ptr;
                if (comptime kind == .call) {
                    if (sp[2] != 0) break :fast;
                }
                if (!db.hasHost() or evm.host_failure != null or evm.depth > EvmType.max_call_depth_const) {
                    break :fast;
                }
                const arg_base: usize = if (comptime kind == .call) 3 else 2;
                const in_off = sp[arg_base];
                const in_size = sp[arg_base + 1];
                const out_off = sp[arg_base + 2];
                const out_size = sp[arg_base + 3];
                const fm = prepareFastCallMemoryJit(ctx, in_off, in_size, out_off, out_size) orelse break :fast;
                var addr: primitives.Address = undefined;
                std.mem.writeInt(u160, &addr.bytes, @truncate(sp[1]), .big);
                var access_cost: u64 = if (db.evmc_access_account(addr.bytes).?) cold_account_cost else warm_access_cost;
                if (comptime hardfork.isAtLeast(.PRAGUE)) {
                    if (db.evmc_get_code_size(addr.bytes).? == 23) {
                        var buf: [23]u8 = undefined;
                        if (db.evmc_copy_code(addr.bytes, 0, &buf).? == 23 and
                            buf[0] == 0xef and buf[1] == 0x01 and buf[2] == 0x00)
                        {
                            const del_cold = db.evmc_access_account(buf[3..23].*).?;
                            access_cost +|= if (del_cold) cold_account_cost else warm_access_cost;
                        }
                    }
                }
                const total_cost = access_cost +| fm.mem_cost;
                if (!hasGas(ctx.gas_remaining, total_cost)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                commitFastCallMemoryJit(frame, ctx, fm);
                const rem_after: u64 = @as(u64, @intCast(ctx.gas_remaining)) - total_cost;
                const requested: u64 = if (sp[0] > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(sp[0]);
                const forwarded = @min(requested, rem_after - rem_after / 64);
                const in_buf: []const u8 = if (fm.in_end == 0) &.{} else ctx.memory_ptr.?[@intCast(in_off)..fm.in_end];
                const out_buf: []u8 = if (fm.out_end == 0) &.{} else ctx.memory_ptr.?[@intCast(out_off)..fm.out_end];
                const evmc_types = EvmType.Db.EvmcTypes;
                var val_be: [32]u8 = @splat(0);
                if (comptime kind == .delegatecall) {
                    if (frame.value != 0) memory_mod.storeWordBigEndian(&val_be, frame.value);
                }
                const sub_msg = evmc_types.EvmcMessage{
                    .kind = if (comptime kind == .delegatecall) .delegatecall else .call,
                    .flags = if (kind == .staticcall or evm.is_static_context()) evmc_types.EVMC_STATIC else 0,
                    .depth = @intCast(evm.depth),
                    .gas = @intCast(@min(forwarded, @as(u64, std.math.maxInt(i64)))),
                    .recipient = .{ .bytes = if (comptime kind == .delegatecall) frame.contract_address.bytes else addr.bytes },
                    .sender = .{ .bytes = if (comptime kind == .delegatecall) frame.caller.bytes else frame.contract_address.bytes },
                    .input_data = if (in_buf.len > 0) in_buf.ptr else null,
                    .input_size = in_buf.len,
                    .value = .{ .bytes = val_be },
                    .create2_salt = .{ .bytes = @splat(0) },
                    .code_address = .{ .bytes = addr.bytes },
                    .code = null,
                    .code_size = 0,
                };
                const res = db.evmc_call(&sub_msg).?;
                defer if (res.release) |rel| rel(&res);
                const pop_count: usize = if (comptime kind == .call) 6 else 5;
                return finishEvmcCallDirect(ctx, state, evm, db, &res, rem_after, forwarded, out_buf, sp, pop_count);
            }
            return runOp(ctx, op, true);
        }

        fn callEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
            return evmcCallFamilyDirect(@ptrCast(@alignCast(raw)), .call);
        }

        fn staticcallEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
            return evmcCallFamilyDirect(@ptrCast(@alignCast(raw)), .staticcall);
        }

        fn delegatecallEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
            return evmcCallFamilyDirect(@ptrCast(@alignCast(raw)), .delegatecall);
        }

        fn mcopyDirect(ctx: *JitContext) callconv(.c) u32 {
            if (comptime Frame.Memory.is_flat) {
                const sp = ctx.stack_ptr;
                const len_word = sp[2];
                if (len_word == 0) {
                    ctx.stack_ptr = sp + 3;
                    return 0;
                }
                const dest_word = sp[0];
                const src_word = sp[1];
                const mem_len = ctx.memory_len;
                if (comptime !Frame.gas_checks_disabled) {
                    if (len_word <= mem_len and dest_word <= mem_len and src_word <= mem_len) {
                        const len: usize = @intCast(len_word);
                        const dest: usize = @intCast(dest_word);
                        const src: usize = @intCast(src_word);
                        if (len <= mem_len - dest and len <= mem_len - src) {
                            if (ctx.memory_ptr) |mem_ptr| {
                                const words: u64 = (@as(u64, len) + 31) >> 5;
                                const copy_gas: u64 = words * 3;
                                if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < copy_gas) {
                                    @branchHint(.cold);
                                    if (ctx.host_ctx) |raw| {
                                        const state: *State = @ptrCast(@alignCast(raw));
                                        state.exit = .out_of_gas;
                                    }
                                    return exitCode(.out_of_gas);
                                }
                                ctx.gas_remaining -= @intCast(copy_gas);
                                copyMemoryRegion(mem_ptr, dest, src, len);
                                ctx.stack_ptr = sp + 3;
                                return 0;
                            }
                        }
                    }
                }
                return mcopySlow(ctx);
            }
            return MemoryTrampoline(0x5E).call(ctx);
        }

        inline fn copyMemoryRegion(mem_ptr: [*]u8, dest: usize, src: usize, len: usize) void {
            if (dest != src and len != 0) {
                @memmove(mem_ptr[dest .. dest + len], mem_ptr[src .. src + len]);
            }
        }

        noinline fn mcopySlow(ctx: *JitContext) u32 {
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const frame = state.frame;
            syncMemoryFromCtx(frame, ctx);
            const sp = ctx.stack_ptr;
            const dest_word = sp[0];
            const src_word = sp[1];
            const len_word = sp[2];
            const limit: u64 = @min(Frame.Memory.MEMORY_LIMIT, std.math.maxInt(u32));
            if (dest_word > limit or src_word > limit or len_word > limit) {
                state.exit = .out_of_bounds;
                return exitCode(.out_of_bounds);
            }
            const dest: usize = @intCast(dest_word);
            const src: usize = @intCast(src_word);
            const len: usize = @intCast(len_word);
            const max_off = @max(dest, src);
            const end_u64: u64 = @as(u64, max_off) + @as(u64, len);
            if (end_u64 > limit) {
                state.exit = .out_of_bounds;
                return exitCode(.out_of_bounds);
            }
            const end: usize = @intCast(end_u64);
            if (comptime !Frame.gas_checks_disabled) {
                const words: u64 = (@as(u64, len) + 31) >> 5;
                const copy_gas: u64 = words *| 3;
                const mem_cost = frame.memory.get_expansion_cost(end);
                const total_gas = copy_gas +| mem_cost;
                if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < total_gas) {
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                frame.memory.ensure_capacity(frame.getEvm().getCallArenaAllocator(), end) catch |err| {
                    return failMemory(state, err);
                };
                ctx.gas_remaining -= @intCast(total_gas);
            } else {
                frame.memory.ensure_capacity(frame.getEvm().getCallArenaAllocator(), end) catch |err| {
                    return failMemory(state, err);
                };
            }
            copyMemoryRegion(frame.memory.flat.data, dest, src, len);
            syncMemoryToCtx(frame, ctx);
            ctx.stack_ptr = sp + 3;
            return 0;
        }

        fn extcodecopyDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and Frame.Memory.is_flat and hardfork.isAtLeast(.BERLIN)) fast: {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const sp = ctx.stack_ptr;
                const dest = sp[1];
                const src_off = sp[2];
                const len = sp[3];
                if (len != 0 and (dest > 0x100000 or len > 0x100000)) break :fast;
                const frame = state.frame;
                const evm = frame.getEvm();
                var addr: primitives.Address = undefined;
                std.mem.writeInt(u160, &addr.bytes, @truncate(sp[0]), .big);
                const access_cost = evm.access_address(addr) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                if (len == 0) {
                    if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < access_cost) {
                        @branchHint(.cold);
                        state.exit = .out_of_gas;
                        return exitCode(.out_of_gas);
                    }
                    ctx.gas_remaining -= @intCast(access_cost);
                    ctx.stack_ptr = sp + 4;
                    return 0;
                }
                syncMemoryFromCtx(frame, ctx);
                const dest_u: usize = @intCast(dest);
                const len_u: usize = @intCast(len);
                const end_u = dest_u + len_u;
                if (end_u > Frame.Memory.MEMORY_LIMIT) {
                    @branchHint(.cold);
                    state.exit = .out_of_bounds;
                    return exitCode(.out_of_bounds);
                }
                const mem_cost = frame.memory.get_expansion_cost(end_u);
                const copy_cost: u64 = ((@as(u64, len_u) + 31) >> 5) * 3;
                const total_gas = access_cost +| mem_cost +| copy_cost;
                if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < total_gas) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                frame.memory.ensure_capacity(evm.getCallArenaAllocator(), end_u) catch |err| {
                    @branchHint(.cold);
                    return switch (Frame.memoryHalt(err)) {
                        error.OutOfBounds => {
                            state.exit = .out_of_bounds;
                            return exitCode(.out_of_bounds);
                        },
                        else => {
                            state.exit = .allocation_error;
                            return haltCode(.allocation_error);
                        },
                    };
                };
                const code = evm.get_code(addr) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                ctx.gas_remaining -= @intCast(total_gas);
                const dst = frame.memory.flat.data[dest_u..end_u];
                if (src_off < code.len) {
                    const off_u: usize = @intCast(src_off);
                    const avail = @min(len_u, code.len - off_u);
                    @memcpy(dst[0..avail], code[off_u .. off_u + avail]);
                    if (avail < len_u) @memset(dst[avail..len_u], 0);
                } else {
                    @memset(dst, 0);
                }
                syncMemoryToCtx(frame, ctx);
                ctx.stack_ptr = sp + 4;
                return 0;
            }
            return runOp(ctx, 0x3C, true);
        }

        fn blockhashDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const base_gas: u64 = static_gas[0x40];
            if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < base_gas) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            ctx.gas_remaining -= @intCast(base_gas);
            const sp = ctx.stack_ptr;
            const hash_opt = if (std.math.cast(u64, sp[0])) |n| state.frame.getEvm().get_block_hash(n) else null;
            sp[0] = if (hash_opt) |h| memory_mod.loadWordBigEndian(&h) else 0;
            return 0;
        }

        fn blobhashDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const base_gas: u64 = static_gas[0x49];
            if (ctx.gas_remaining < 0 or @as(u64, @intCast(ctx.gas_remaining)) < base_gas) {
                @branchHint(.cold);
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            ctx.gas_remaining -= @intCast(base_gas);
            const sp = ctx.stack_ptr;
            sp[0] = if (state.frame.getEvm().get_blob_hash(sp[0])) |h| memory_mod.loadWordBigEndian(&h) else 0;
            return 0;
        }

        fn extcodesizeDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.BERLIN)) {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const frame = state.frame;
                const evm = frame.getEvm();
                const sp = ctx.stack_ptr;
                const addr_int: u160 = @truncate(sp[0]);
                var addr: primitives.Address = undefined;
                std.mem.writeInt(u160, &addr.bytes, addr_int, .big);
                const access_cost = evm.access_address(addr) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                if (!hasGas(ctx.gas_remaining, access_cost)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                ctx.gas_remaining -= @intCast(access_cost);
                const code = evm.get_code(addr) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                sp[0] = code.len;
                return 0;
            }
            return runOp(ctx, 0x3B, true);
        }

        fn extcodehashDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.BERLIN)) {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const frame = state.frame;
                const evm = frame.getEvm();
                const sp = ctx.stack_ptr;
                const addr_int: u160 = @truncate(sp[0]);
                var addr: primitives.Address = undefined;
                std.mem.writeInt(u160, &addr.bytes, addr_int, .big);
                const acc = frame.getDatabase().get_account(addr.bytes) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                if (acc) |a| {
                    if (a.get_effective_code_address() != null) {
                        return runOp(ctx, 0x3F, true);
                    }
                }
                const access_cost = evm.access_address(addr) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                if (!hasGas(ctx.gas_remaining, access_cost)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                ctx.gas_remaining -= @intCast(access_cost);
                if (acc) |a| {
                    const has_code = !std.mem.eql(u8, &a.code_hash, &@as([32]u8, @splat(0))) and
                        !std.mem.eql(u8, &a.code_hash, &primitives.EMPTY_CODE_HASH);
                    if (!has_code) {
                        sp[0] = if (a.nonce == 0 and a.balance == 0) 0 else std.mem.readInt(u256, &primitives.EMPTY_CODE_HASH, .big);
                    } else {
                        sp[0] = std.mem.readInt(u256, &a.code_hash, .big);
                    }
                } else {
                    sp[0] = 0;
                }
                return 0;
            }
            return runOp(ctx, 0x3F, true);
        }

        fn balanceDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.BERLIN)) {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const frame = state.frame;
                const evm = frame.getEvm();
                const sp = ctx.stack_ptr;
                const addr_int: u160 = @truncate(sp[0]);
                var addr: primitives.Address = undefined;
                std.mem.writeInt(u160, &addr.bytes, addr_int, .big);
                const access_cost = evm.access_address(addr) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                if (!hasGas(ctx.gas_remaining, access_cost)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                ctx.gas_remaining -= @intCast(access_cost);
                const acc = frame.getDatabase().get_account(addr.bytes) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                sp[0] = if (acc) |a| a.balance else 0;
                return 0;
            }
            return runOp(ctx, 0x31, true);
        }

        fn selfbalanceDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.ISTANBUL)) {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const frame = state.frame;
                if (!hasGas(ctx.gas_remaining, 5)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                ctx.gas_remaining -= 5;
                const acc = frame.getDatabase().get_account(frame.contract_address.bytes) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                const new_sp = ctx.stack_ptr - 1;
                new_sp[0] = if (acc) |a| a.balance else 0;
                ctx.stack_ptr = new_sp;
                return 0;
            }
            return runOp(ctx, 0x47, true);
        }

        const FastCallMemJit = struct {
            in_end: usize,
            out_end: usize,
            rounded_end: usize,
            new_cost: u64,
            mem_cost: u64,
        };

        inline fn prepareFastCallMemoryJit(
            ctx: *const JitContext,
            in_off: u256,
            in_size: u256,
            out_off: u256,
            out_size: u256,
        ) ?FastCallMemJit {
            const mem_len = ctx.memory_len;
            const cap = @min(ctx.memory_cap, Frame.Memory.MEMORY_LIMIT);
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
            if (max_end > 0 and ctx.memory_ptr == null) return null;
            if (max_end <= mem_len) {
                return .{
                    .in_end = in_end,
                    .out_end = out_end,
                    .rounded_end = mem_len,
                    .new_cost = ctx.memory_cost,
                    .mem_cost = 0,
                };
            }
            const rounded, const ov = @addWithOverflow(max_end, 31);
            if (ov != 0) return null;
            const rounded_end = rounded & ~@as(usize, 31);
            if (rounded_end > cap) return null;
            const new_words: u64 = @intCast(rounded_end >> 5);
            const new_cost: u64 = 3 * new_words + ((new_words * new_words) >> 9);
            return .{
                .in_end = in_end,
                .out_end = out_end,
                .rounded_end = rounded_end,
                .new_cost = new_cost,
                .mem_cost = new_cost - ctx.memory_cost,
            };
        }

        inline fn commitFastCallMemoryJit(frame: *Frame, ctx: *JitContext, fm: FastCallMemJit) void {
            if (fm.rounded_end > ctx.memory_len) {
                @memset(ctx.memory_ptr.?[ctx.memory_len..fm.rounded_end], 0);
                ctx.memory_len = fm.rounded_end;
                ctx.memory_cost = fm.new_cost;
                frame.memory.flat.len = fm.rounded_end;
                frame.memory.buffer_ptr.items.len = fm.rounded_end;
            }
        }

        fn initEnvFieldsDirect(
            mask: root.analysis.EnvMask,
            caller: primitives.Address,
            to: primitives.Address,
            value: u256,
            evm: *EvmType,
            ctx: *JitContext,
        ) void {
            if (mask.address) ctx.address = handler_abi.toLimbs(u256, std.mem.readInt(u160, &to.bytes, .big));
            if (mask.caller) ctx.caller = handler_abi.toLimbs(u256, std.mem.readInt(u160, &caller.bytes, .big));
            if (mask.callvalue) ctx.callvalue = handler_abi.toLimbs(u256, value);
            if (!mask.anyTx()) return;
            const block_info = evm.get_block_info();
            if (mask.timestamp) ctx.timestamp = @intCast(block_info.timestamp);
            if (mask.number) ctx.number = @intCast(block_info.number);
            if (mask.gaslimit) ctx.gaslimit = @intCast(block_info.gas_limit);
            if (mask.chainid) ctx.chainid = @intCast(evm.get_chain_id());
            if (mask.origin) {
                ctx.origin = handler_abi.toLimbs(u256, std.mem.readInt(u160, &evm.get_tx_origin().bytes, .big));
            }
            if (mask.coinbase) {
                ctx.coinbase = handler_abi.toLimbs(u256, std.mem.readInt(u160, &block_info.coinbase.bytes, .big));
            }
            if (mask.gasprice) ctx.gasprice = handler_abi.toLimbs(u256, evm.get_gas_price());
            if (mask.prevrandao) {
                const randao_word: u256 = if (comptime hardfork.isAtLeast(.MERGE))
                    std.mem.readInt(u256, &block_info.prev_randao, .big)
                else
                    block_info.difficulty;
                ctx.prevrandao = handler_abi.toLimbs(u256, randao_word);
            }
            if (mask.basefee) ctx.basefee = handler_abi.toLimbs(u256, block_info.base_fee);
            if (mask.blobbasefee) ctx.blobbasefee = handler_abi.toLimbs(u256, block_info.blob_base_fee);
            if (mask.slotnum) ctx.slotnum = block_info.slot_number;
        }

        const PureLeafResult = union(enum) {
            done: EvmType.NestedCallOutcome,
            stateful: *const root.Program,
            miss,
        };

        /// Executes an already-compiled pure-leaf callee (`!prog.uses_host`) directly on a
        /// 4096-byte stack buffer without creating a `Frame`, pinning `JitCache`, or
        /// checkpointing `access_list`. Returns `.stateful` (carrying the compiled program
        /// pointer to skip a duplicate `JitCache` lookup) or `.miss` with zero side effects.
        fn tryRunPureLeaf(
            evm: *EvmType,
            caller: primitives.Address,
            to: primitives.Address,
            value: u256,
            code_hash: [32]u8,
            code_bytes: []const u8,
            input: []const u8,
            forwarded: u64,
            out_buf: []u8,
        ) PureLeafResult {
            if (comptime !supported or EvmType.jit_audit_enabled) return .miss;
            if (evm.depth >= EvmType.max_call_depth_const or code_bytes.len == 0) return .miss;
            const gas_i64 = std.math.cast(i64, forwarded) orelse return .miss;
            const bridge = evm.activeJit() orelse return .miss;
            const cache = if (bridge.cache) |*c| c else return .miss;
            const prog = cache.lookupCompiledFast(&code_hash, code_bytes) orelse return .miss;
            if (prog.uses_host or prog.replay_exceptional_halts) {
                return .{ .stateful = prog };
            }

            const stack_buf = evm.frame_stacks.acquire() catch return .miss;
            defer evm.frame_stacks.release();
            const stack_words: [*]align(32) u256 = @ptrCast(stack_buf);
            var inline_mem: [4096]u8 align(32) = undefined;
            var child_ctx: JitContext = undefined;
            child_ctx.stack_ptr = stack_words + root.stack_capacity;
            child_ctx.stack_base = stack_words + root.stack_capacity;
            child_ctx.stack_limit = stack_words;
            child_ctx.gas_remaining = gas_i64;
            child_ctx.memory_ptr = &inline_mem;
            child_ctx.memory_len = 0;
            child_ctx.memory_cap = inline_mem.len;
            child_ctx.memory_cost = 0;
            child_ctx.calldata_ptr = input.ptr;
            child_ctx.calldata_len = input.len;
            child_ctx.output_offset = 0;
            child_ctx.output_len = 0;
            child_ctx.exit_code = 0;
            child_ctx._pad = 0;
            child_ctx.helpers = &leaf_helpers;
            child_ctx.host_ctx = null;
            child_ctx.memory_limit = Frame.Memory.MEMORY_LIMIT;
            child_ctx.instruction_budget = std.math.maxInt(u64);
            child_ctx.returndata_len = 0;
            child_ctx.code_ptr = code_bytes.ptr;
            child_ctx.code_len = code_bytes.len;
            if (prog.env_mask.any()) initEnvFieldsDirect(prog.env_mask, caller, to, value, evm, &child_ctx);

            const rc = prog.entry(&child_ctx);
            if (rc == exitCode(.fallback)) return .miss;
            bridge.stats.native_frames += 1;

            if (rc == exitCode(.return_ok) or rc == exitCode(.revert)) {
                const off = child_ctx.output_offset;
                const len = child_ctx.output_len;
                if (off > inline_mem.len or len > inline_mem.len - off) return .miss;
                const ret_slice = inline_mem[off .. off + len];
                if (len == 0) {
                    evm.return_data = &.{};
                } else if (len <= evm.inline_return.len) {
                    const dst = (evm.simulation_return orelse &evm.inline_return)[0..len];
                    @memcpy(dst, ret_slice);
                    evm.return_data = dst;
                } else {
                    evm.set_return_data(ret_slice) catch return .miss;
                }
                const copy_len = @min(len, out_buf.len);
                if (copy_len > 0) @memcpy(out_buf[0..copy_len], ret_slice[0..copy_len]);
                return .{ .done = .{
                    .gas_left = @intCast(@max(child_ctx.gas_remaining, 0)),
                    .success = rc == exitCode(.return_ok),
                } };
            }
            evm.clear_return_data();
            if (rc == exitCode(.stop)) {
                return .{ .done = .{ .gas_left = @intCast(@max(child_ctx.gas_remaining, 0)), .success = true } };
            }
            return .{ .done = .{ .gas_left = 0, .success = false } };
        }

        inline fn isZeroHighAddressBytes(addr: primitives.Address) bool {
            const hi = std.mem.readInt(u128, addr.bytes[0..16], .big) |
                @as(u128, std.mem.readInt(u16, addr.bytes[16..18], .big));
            return hi == 0;
        }

        inline fn isActiveBuiltinPrecompile(addr: primitives.Address) bool {
            if (comptime @hasDecl(EvmType, "isBuiltinPrecompileActive")) {
                return EvmType.isBuiltinPrecompileActive(addr);
            }
            return precompiles.isPrecompile(addr, hardfork);
        }

        fn staticcallDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and Frame.Memory.is_flat and
                hardfork.isAtLeast(.BERLIN) and fork_gas.hasAllButOne64th(hardfork) and
                @hasDecl(EvmType.Db, "cachedCode") and
                @hasDecl(EvmType, "executeNestedStaticCode"))
            fast: {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const frame = state.frame;
                const evm = frame.getEvm();
                if (!evm.canSkipStaticSnapshot() or evm.host_failure != null or
                    evm.depth > EvmType.max_call_depth_const) break :fast;
                const sp = ctx.stack_ptr;
                const in_off = sp[2];
                const in_size = sp[3];
                const out_off = sp[4];
                const out_size = sp[5];
                const fm = prepareFastCallMemoryJit(ctx, in_off, in_size, out_off, out_size) orelse break :fast;
                const addr = address_utils.fromWord(u256, sp[1]);
                if (isZeroHighAddressBytes(addr)) {
                    if (comptime @hasDecl(EvmType, "isFastBuiltinPrecompile")) {
                        if (evm.depth < EvmType.max_call_depth_const and evm.isFastBuiltinPrecompile(addr)) {
                            const total_cost = fork_gas.warm_access_cost +| fm.mem_cost;
                            if (!hasGas(ctx.gas_remaining, total_cost)) {
                                @branchHint(.cold);
                                state.exit = .out_of_gas;
                                return exitCode(.out_of_gas);
                            }
                            commitFastCallMemoryJit(frame, ctx, fm);
                            const rem_after_access: u64 = @as(u64, @intCast(ctx.gas_remaining)) - total_cost;
                            const gas_word = sp[0];
                            const requested: u64 = if (gas_word > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(gas_word);
                            const forwarded = @min(requested, rem_after_access - rem_after_access / 64);
                            const in_buf: []const u8 = if (fm.in_end == 0) &.{} else ctx.memory_ptr.?[@intCast(in_off)..fm.in_end];
                            const out_buf: []u8 = if (fm.out_end == 0) &.{} else ctx.memory_ptr.?[@intCast(out_off)..fm.out_end];
                            const outcome = evm.executeFastBuiltinPrecompile(addr, in_buf, forwarded, out_buf);
                            syncReturnDataToCtx(evm, ctx);
                            ctx.gas_remaining = @intCast((rem_after_access - forwarded) + outcome.gas_left);
                            sp[5] = @intFromBool(outcome.success);
                            ctx.stack_ptr = sp + 5;
                            return 0;
                        }
                    }
                    if (isActiveBuiltinPrecompile(addr)) break :fast;
                }
                const hit = evm.database.cachedCode(addr.bytes) orelse break :fast;
                const access_cost = evm.accessNonPrecompileAddress(addr) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                const total_cost = access_cost +| fm.mem_cost;
                if (!hasGas(ctx.gas_remaining, total_cost)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                commitFastCallMemoryJit(frame, ctx, fm);
                const rem_after_access: u64 = @as(u64, @intCast(ctx.gas_remaining)) - total_cost;
                const gas_word = sp[0];
                const requested: u64 = if (gas_word > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(gas_word);
                const forwarded = @min(requested, rem_after_access - rem_after_access / 64);
                const in_buf: []const u8 = if (fm.in_end == 0) &.{} else ctx.memory_ptr.?[@intCast(in_off)..fm.in_end];
                const out_buf: []u8 = if (fm.out_end == 0) &.{} else ctx.memory_ptr.?[@intCast(out_off)..fm.out_end];
                const outcome = switch (tryRunPureLeaf(
                    evm,
                    frame.contract_address,
                    addr,
                    0,
                    hit.hash,
                    hit.bytes,
                    in_buf,
                    forwarded,
                    out_buf,
                )) {
                    .done => |done| done,
                    .stateful => |prog| evm.executeNestedStaticCodeWithProg(
                        frame.contract_address,
                        addr,
                        hit.hash,
                        hit.bytes,
                        in_buf,
                        forwarded,
                        out_buf,
                        prog,
                    ),
                    .miss => evm.executeNestedStaticCodeWithProg(
                        frame.contract_address,
                        addr,
                        hit.hash,
                        hit.bytes,
                        in_buf,
                        forwarded,
                        out_buf,
                        null,
                    ),
                };
                syncReturnDataToCtx(evm, ctx);
                ctx.gas_remaining = @intCast((rem_after_access - forwarded) + outcome.gas_left);
                sp[5] = @intFromBool(outcome.success);
                ctx.stack_ptr = sp + 5;
                return 0;
            }
            return runOp(ctx, 0xFA, true);
        }

        fn callDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and Frame.Memory.is_flat and
                hardfork.isAtLeast(.BERLIN) and fork_gas.hasAllButOne64th(hardfork) and
                @hasDecl(EvmType.Db, "cachedCode") and
                @hasDecl(EvmType, "executeNestedCallCode"))
            fast: {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const frame = state.frame;
                const evm = frame.getEvm();
                const sp = ctx.stack_ptr;
                if (sp[2] != 0) break :fast;
                if (!evm.canSkipStaticSnapshot() or evm.host_failure != null or
                    evm.depth > EvmType.max_call_depth_const) break :fast;
                const in_off = sp[3];
                const in_size = sp[4];
                const out_off = sp[5];
                const out_size = sp[6];
                const fm = prepareFastCallMemoryJit(ctx, in_off, in_size, out_off, out_size) orelse break :fast;
                const addr = address_utils.fromWord(u256, sp[1]);
                if (isZeroHighAddressBytes(addr)) {
                    if (comptime @hasDecl(EvmType, "isFastBuiltinPrecompile")) {
                        if (evm.depth < EvmType.max_call_depth_const and evm.isFastBuiltinPrecompile(addr)) {
                            const total_cost = fork_gas.warm_access_cost +| fm.mem_cost;
                            if (!hasGas(ctx.gas_remaining, total_cost)) {
                                @branchHint(.cold);
                                state.exit = .out_of_gas;
                                return exitCode(.out_of_gas);
                            }
                            commitFastCallMemoryJit(frame, ctx, fm);
                            const rem_after_access: u64 = @as(u64, @intCast(ctx.gas_remaining)) - total_cost;
                            const gas_word = sp[0];
                            const requested: u64 = if (gas_word > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(gas_word);
                            const forwarded = @min(requested, rem_after_access - rem_after_access / 64);
                            const in_buf: []const u8 = if (fm.in_end == 0) &.{} else ctx.memory_ptr.?[@intCast(in_off)..fm.in_end];
                            const out_buf: []u8 = if (fm.out_end == 0) &.{} else ctx.memory_ptr.?[@intCast(out_off)..fm.out_end];
                            const outcome = evm.executeFastBuiltinPrecompile(addr, in_buf, forwarded, out_buf);
                            syncReturnDataToCtx(evm, ctx);
                            ctx.gas_remaining = @intCast((rem_after_access - forwarded) + outcome.gas_left);
                            sp[6] = @intFromBool(outcome.success);
                            ctx.stack_ptr = sp + 6;
                            return 0;
                        }
                    }
                    if (isActiveBuiltinPrecompile(addr)) break :fast;
                }
                const hit = evm.database.cachedCode(addr.bytes) orelse break :fast;
                const access_cost = evm.accessNonPrecompileAddress(addr) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                const total_cost = access_cost +| fm.mem_cost;
                if (!hasGas(ctx.gas_remaining, total_cost)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                commitFastCallMemoryJit(frame, ctx, fm);
                const rem_after_access: u64 = @as(u64, @intCast(ctx.gas_remaining)) - total_cost;
                const gas_word = sp[0];
                const requested: u64 = if (gas_word > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(gas_word);
                const forwarded = @min(requested, rem_after_access - rem_after_access / 64);
                const in_buf: []const u8 = if (fm.in_end == 0) &.{} else ctx.memory_ptr.?[@intCast(in_off)..fm.in_end];
                const out_buf: []u8 = if (fm.out_end == 0) &.{} else ctx.memory_ptr.?[@intCast(out_off)..fm.out_end];
                const outcome = switch (tryRunPureLeaf(
                    evm,
                    frame.contract_address,
                    addr,
                    0,
                    hit.hash,
                    hit.bytes,
                    in_buf,
                    forwarded,
                    out_buf,
                )) {
                    .done => |done| done,
                    .stateful => |prog| evm.executeNestedCallCodeWithProg(
                        frame.contract_address,
                        addr,
                        hit.hash,
                        hit.bytes,
                        in_buf,
                        forwarded,
                        out_buf,
                        prog,
                    ),
                    .miss => evm.executeNestedCallCodeWithProg(
                        frame.contract_address,
                        addr,
                        hit.hash,
                        hit.bytes,
                        in_buf,
                        forwarded,
                        out_buf,
                        null,
                    ),
                };
                syncReturnDataToCtx(evm, ctx);
                ctx.gas_remaining = @intCast((rem_after_access - forwarded) + outcome.gas_left);
                sp[6] = @intFromBool(outcome.success);
                ctx.stack_ptr = sp + 6;
                return 0;
            }
            return runOp(ctx, 0xF1, true);
        }

        fn delegatecallDirect(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *JitContext = @ptrCast(@alignCast(raw));
            if (comptime !Frame.gas_checks_disabled and Frame.Memory.is_flat and
                hardfork.isAtLeast(.BERLIN) and fork_gas.hasAllButOne64th(hardfork) and
                @hasDecl(EvmType.Db, "cachedCode") and
                @hasDecl(EvmType, "executeNestedDelegateCode"))
            fast: {
                const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
                const frame = state.frame;
                const evm = frame.getEvm();
                if (!evm.canSkipStaticSnapshot() or evm.host_failure != null or
                    evm.depth > EvmType.max_call_depth_const) break :fast;
                const sp = ctx.stack_ptr;
                const in_off = sp[2];
                const in_size = sp[3];
                const out_off = sp[4];
                const out_size = sp[5];
                const fm = prepareFastCallMemoryJit(ctx, in_off, in_size, out_off, out_size) orelse break :fast;
                const addr = address_utils.fromWord(u256, sp[1]);
                if (isZeroHighAddressBytes(addr)) {
                    if (comptime @hasDecl(EvmType, "isFastBuiltinPrecompile")) {
                        if (evm.depth < EvmType.max_call_depth_const and evm.isFastBuiltinPrecompile(addr)) {
                            const total_cost = fork_gas.warm_access_cost +| fm.mem_cost;
                            if (!hasGas(ctx.gas_remaining, total_cost)) {
                                @branchHint(.cold);
                                state.exit = .out_of_gas;
                                return exitCode(.out_of_gas);
                            }
                            commitFastCallMemoryJit(frame, ctx, fm);
                            const rem_after_access: u64 = @as(u64, @intCast(ctx.gas_remaining)) - total_cost;
                            const gas_word = sp[0];
                            const requested: u64 = if (gas_word > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(gas_word);
                            const forwarded = @min(requested, rem_after_access - rem_after_access / 64);
                            const in_buf: []const u8 = if (fm.in_end == 0) &.{} else ctx.memory_ptr.?[@intCast(in_off)..fm.in_end];
                            const out_buf: []u8 = if (fm.out_end == 0) &.{} else ctx.memory_ptr.?[@intCast(out_off)..fm.out_end];
                            const outcome = evm.executeFastBuiltinPrecompile(addr, in_buf, forwarded, out_buf);
                            syncReturnDataToCtx(evm, ctx);
                            ctx.gas_remaining = @intCast((rem_after_access - forwarded) + outcome.gas_left);
                            sp[5] = @intFromBool(outcome.success);
                            ctx.stack_ptr = sp + 5;
                            return 0;
                        }
                    }
                    if (isActiveBuiltinPrecompile(addr)) break :fast;
                }
                const hit = evm.database.cachedCode(addr.bytes) orelse break :fast;
                const access_cost = evm.accessNonPrecompileAddress(addr) catch {
                    @branchHint(.cold);
                    state.exit = .allocation_error;
                    return haltCode(.allocation_error);
                };
                const total_cost = access_cost +| fm.mem_cost;
                if (!hasGas(ctx.gas_remaining, total_cost)) {
                    @branchHint(.cold);
                    state.exit = .out_of_gas;
                    return exitCode(.out_of_gas);
                }
                commitFastCallMemoryJit(frame, ctx, fm);
                const rem_after_access: u64 = @as(u64, @intCast(ctx.gas_remaining)) - total_cost;
                const gas_word = sp[0];
                const requested: u64 = if (gas_word > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(gas_word);
                const forwarded = @min(requested, rem_after_access - rem_after_access / 64);
                const in_buf: []const u8 = if (fm.in_end == 0) &.{} else ctx.memory_ptr.?[@intCast(in_off)..fm.in_end];
                const out_buf: []u8 = if (fm.out_end == 0) &.{} else ctx.memory_ptr.?[@intCast(out_off)..fm.out_end];
                const outcome = switch (tryRunPureLeaf(
                    evm,
                    frame.caller,
                    frame.contract_address,
                    frame.value,
                    hit.hash,
                    hit.bytes,
                    in_buf,
                    forwarded,
                    out_buf,
                )) {
                    .done => |done| done,
                    .stateful => |prog| evm.executeNestedDelegateCodeWithProg(
                        frame.caller,
                        frame.contract_address,
                        addr,
                        frame.value,
                        hit.hash,
                        hit.bytes,
                        in_buf,
                        forwarded,
                        out_buf,
                        prog,
                    ),
                    .miss => evm.executeNestedDelegateCodeWithProg(
                        frame.caller,
                        frame.contract_address,
                        addr,
                        frame.value,
                        hit.hash,
                        hit.bytes,
                        in_buf,
                        forwarded,
                        out_buf,
                        null,
                    ),
                };
                syncReturnDataToCtx(evm, ctx);
                ctx.gas_remaining = @intCast((rem_after_access - forwarded) + outcome.gas_left);
                sp[5] = @intFromBool(outcome.success);
                ctx.stack_ptr = sp + 5;
                return 0;
            }
            return runOp(ctx, 0xF4, true);
        }

        fn ensureCache(self: *Self, allocator: std.mem.Allocator) ?*root.JitCache {
            if (self.cache) |*cache| return cache;
            var cache_config = root.jit_cache.Config.fromPolicy(policy, options);
            // The database stores code under its keccak256.
            cache_config.content_addressed = true;
            cache_config.record_compile_timing = comptime EvmType.jit_audit_enabled;
            cache_config.tier3 = tier3;
            self.cache = root.JitCache.init(allocator, cache_config) catch |err| {
                self.stats.compile_failures += 1;
                log.warn("JIT cache unavailable ({s}); interpreting", .{@errorName(err)});
                return null;
            };
            return if (self.cache) |*cache| cache else null;
        }

        /// True when the active admission policy tracks exclusive interpreted work
        /// (`self_gas` or `ski_rental_ticks`). False in `.call_count` / eager modes.
        pub inline fn tracksWork(self: *const Self) bool {
            if (comptime !supported) return false;
            if (self.cache) |*cache| return cache.config.admission != .call_count;
            return comptime policy.tracksWork();
        }

        /// True when an uncompiled contract of `code_len` bytes should accumulate
        /// exclusive interpreted work under the active admission policy.
        pub inline fn eligibleForWorkTracking(self: *const Self, code_len: usize) bool {
            if (comptime !supported) return false;
            if (code_len == 0 or code_len > root.compiler.max_code_size) return false;
            if (self.cache) |*cache| {
                const limit = cache.config.max_compile_code_bytes;
                if (limit != 0 and code_len > limit) return false;
                return cache.config.admission != .call_count and code_len >= cache.config.min_code_bytes;
            }
            if (comptime !policy.tracksWork()) return false;
            return policy.admitsCodeLen(code_len);
        }

        /// True when the active admission policy measures exclusive interpreter ticks.
        pub inline fn tracksTicks(self: *const Self) bool {
            if (comptime !supported) return false;
            if (self.cache) |*cache| return cache.config.admission == .ski_rental_ticks;
            return comptime policy.tracksTicks();
        }

        /// Records exclusive interpreted work after an uncompiled frame finishes in Tier 0/1.
        pub fn recordInterpretedWork(
            self: *Self,
            allocator: std.mem.Allocator,
            code_hash: [32]u8,
            code_len: usize,
            self_gas: u64,
            self_ticks: u64,
        ) void {
            if (comptime !supported) return;
            const cache = self.ensureCache(allocator) orelse return;
            cache.recordWork(&code_hash, code_len, options, self_gas, self_ticks);
        }

        /// The compiled program for `code`, once it is hot and eligible.
        fn program(
            self: *Self,
            allocator: std.mem.Allocator,
            code: []const u8,
            hash: *const [32]u8,
        ) ?*const root.Program {
            if (code.len > root.compiler.max_code_size) return null;
            const cache = self.ensureCache(allocator) orelse return null;
            return cache.lookup(hash, code) catch |err| {
                self.stats.compile_failures += 1;
                log.warn("JIT compilation failed ({s}); interpreting", .{@errorName(err)});
                return null;
            };
        }

        /// Resolves and pins the compiled native program for `(code, code_hash)`
        /// when eligible and hot. Returns null when the caller must interpret.
        /// Callers must pair every non-null result with `unpin`.
        pub fn acquireProgram(
            self: *Self,
            allocator: std.mem.Allocator,
            code: []const u8,
            code_hash: ?[32]u8,
        ) ?*const root.Program {
            if (comptime !supported) return null;
            if (comptime EvmType.jit_audit_enabled) {
                self.last_compile_event = .{};
            }
            if (code.len == 0) return null;
            const hash = code_hash orelse {
                self.stats.unhashed_frames += 1;
                return null;
            };
            if (comptime !policy.isEager()) {
                if (self.cache == null and !policy.admitsCodeLen(code.len)) {
                    self.stats.interpreted_frames += 1;
                    return null;
                }
            }
            const prev_compiles: u64 = if (comptime EvmType.jit_audit_enabled)
                (if (self.cache) |*c| c.compiles else 0)
            else
                0;
            const prev_evictions: u64 = if (comptime EvmType.jit_audit_enabled)
                (if (self.cache) |*c| c.evictions else 0)
            else
                0;
            const prev_rejects: u64 = if (comptime EvmType.jit_audit_enabled)
                (if (self.cache) |*c| c.admission_rejects else 0)
            else
                0;
            const compiled = self.program(allocator, code, &hash) orelse {
                if (comptime EvmType.jit_audit_enabled) {
                    if (self.cache) |*c| {
                        self.last_compile_event.rejected = c.admission_rejects != prev_rejects;
                    }
                }
                self.stats.interpreted_frames += 1;
                return null;
            };
            const cache = if (self.cache) |*cache| cache else return null;
            if (comptime EvmType.jit_audit_enabled) {
                const did_compile = cache.compiles != prev_compiles;
                self.last_compile_event = .{
                    .compiled = did_compile,
                    .evicted = cache.evictions != prev_evictions,
                    .rejected = cache.admission_rejects != prev_rejects,
                    .compile_ns = if (did_compile) cache.last_compile_ns else 0,
                    .native_len = if (did_compile) cache.last_native_len else 0,
                    .mapped_len = if (did_compile) cache.last_mapped_len else 0,
                };
            }
            cache.pin(compiled);
            return compiled;
        }

        /// Releases a program pin acquired by `acquireProgram`.
        pub inline fn pinAndHit(self: *Self, compiled: *const root.Program) void {
            if (self.cache) |*cache| cache.pinAndHit(compiled);
        }

        pub fn unpin(self: *Self, compiled: *const root.Program) void {
            if (self.cache) |*cache| cache.unpin(compiled);
        }

        /// Credits compute gas burned by an interpreted frame toward JIT admission
        /// (no-op when `gas_weight_shift == 0`).
        pub fn recordGas(self: *Self, code: []const u8, code_hash: ?[32]u8, gas_burned: u64) void {
            if (comptime !supported) return;
            const cache = if (self.cache) |*c| c else return;
            if (cache.config.gas_weight_shift == 0 or gas_burned == 0) return;
            const hash = code_hash orelse return;
            cache.recordGas(&hash, code, gas_burned);
        }

        /// Executes an already-pinned compiled program on `frame`.
        pub fn executePinned(
            self: *Self,
            compiled: *const root.Program,
            frame: *Frame,
            code: []const u8,
        ) Frame.Error {
            self.stats.native_frames += 1;
            return run(compiled, frame, code);
        }

        /// Runs `code` natively on `frame` when it is compiled. Returns the
        /// status `frame.interpret` would return (`frame.gas_remaining` and
        /// `frame.output_data` are set as `interpret` leaves them), or null
        /// when the interpreter must run the frame; the frame is then
        /// untouched.
        pub fn tryExecute(
            self: *Self,
            evm: *EvmType,
            frame: *Frame,
            code: []const u8,
            code_hash: ?[32]u8,
        ) ?Frame.Error {
            const compiled = self.acquireProgram(evm.allocator, code, code_hash) orelse return null;
            defer self.unpin(compiled);
            return self.executePinned(compiled, frame, code);
        }

        fn initEnvFields(mask: root.analysis.EnvMask, frame: *Frame, ctx: *JitContext) void {
            if (mask.address) {
                ctx.address = handler_abi.toLimbs(u256, std.mem.readInt(u160, &frame.contract_address.bytes, .big));
            }
            if (mask.caller) {
                ctx.caller = handler_abi.toLimbs(u256, std.mem.readInt(u160, &frame.caller.bytes, .big));
            }
            if (mask.callvalue) {
                ctx.callvalue = handler_abi.toLimbs(u256, frame.value);
            }
            if (!mask.anyTx()) return;
            const evm = frame.getEvm();
            const block_info = evm.get_block_info();
            if (mask.timestamp) ctx.timestamp = @intCast(block_info.timestamp);
            if (mask.number) ctx.number = @intCast(block_info.number);
            if (mask.gaslimit) ctx.gaslimit = @intCast(block_info.gas_limit);
            if (mask.chainid) ctx.chainid = @intCast(evm.get_chain_id());
            if (mask.origin) {
                ctx.origin = handler_abi.toLimbs(u256, std.mem.readInt(u160, &evm.get_tx_origin().bytes, .big));
            }
            if (mask.coinbase) {
                ctx.coinbase = handler_abi.toLimbs(u256, std.mem.readInt(u160, &block_info.coinbase.bytes, .big));
            }
            if (mask.gasprice) ctx.gasprice = handler_abi.toLimbs(u256, evm.get_gas_price());
            if (mask.prevrandao) {
                const randao_word: u256 = if (comptime hardfork.isAtLeast(.MERGE))
                    std.mem.readInt(u256, &block_info.prev_randao, .big)
                else
                    block_info.difficulty;
                ctx.prevrandao = handler_abi.toLimbs(u256, randao_word);
            }
            if (mask.basefee) ctx.basefee = handler_abi.toLimbs(u256, block_info.base_fee);
            if (mask.blobbasefee) ctx.blobbasefee = handler_abi.toLimbs(u256, block_info.blob_base_fee);
            if (mask.slotnum) ctx.slotnum = block_info.slot_number;
        }

        fn initStorageFields(frame: *Frame, ctx: *JitContext) void {
            if (comptime !inline_storage_supported) {
                ctx.transient_cache = null;
                ctx.warm_slots = null;
                return;
            }
            const evm = frame.getEvm();
            const db = frame.getDatabase();
            const addr = frame.contract_address.bytes;
            const a0 = std.mem.readInt(u64, addr[0..8], .little);
            const a1 = std.mem.readInt(u64, addr[8..16], .little);
            const a2: u64 = std.mem.readInt(u32, addr[16..20], .little);
            ctx.raw_addr_lo = a0;
            ctx.raw_addr_mid = a1;
            ctx.raw_addr_hi = a2;
            ctx.warm_addr_xor = a0 ^ a1 ^ a2;
            ctx.storage_flags = @intFromBool(evm.is_static_context());
            ctx._storage_pad = 0;
            ctx.transient_cache = @ptrCast(&db.transient_cache[0]);
            ctx.transient_epoch_ptr = &db.transient_epoch;
            ctx.snapshot_epoch_ptr = &db.snapshot_epoch;
            const partition = if (comptime @hasField(EvmType.Db, "partition_storage")) db.partition_storage else false;
            ctx.warm_slots = if (!partition) blk: {
                if (evm.warm_slots) |ws| {
                    if (evm.warm_slots_db_ptr == @intFromPtr(db)) break :blk @ptrCast(&ws[0]);
                }
                break :blk null;
            } else null;
            ctx.journal_ver_ptr = &evm.journal.version;
            ctx.access_ver_ptr = &evm.access_list.version;
            ctx.db_epoch_ptr = &db.storage_epoch;
        }

        fn run(compiled: *const root.Program, frame: *Frame, code: []const u8) Frame.Error {
            frame.code = code;
            var state = State{ .frame = frame };
            const buffer: [*]align(32) u256 = frame.stack.buf_ptr;
            const init_len = frame.memory.flat.len;
            const init_words: u64 = init_len >> 5;
            var ctx: JitContext = undefined;
            ctx.stack_ptr = @ptrCast(@alignCast(frame.stack.stack_ptr));
            ctx.stack_base = buffer + root.stack_capacity;
            ctx.stack_limit = buffer;
            ctx.gas_remaining = frame.gas_remaining;
            ctx.memory_ptr = frame.memory.flat.data;
            ctx.memory_len = init_len;
            ctx.memory_cap = if (frame.memory.checkpoint == 0) frame.memory.buffer_ptr.capacity else init_len;
            ctx.memory_cost = 3 * init_words + ((init_words * init_words) >> 9);
            ctx.calldata_ptr = frame.calldata_slice.ptr;
            ctx.calldata_len = frame.calldata_slice.len;
            ctx.output_offset = 0;
            ctx.output_len = 0;
            ctx.exit_code = 0;
            ctx._pad = 0;
            ctx.helpers = &helpers;
            ctx.host_ctx = &state;
            ctx.memory_limit = Frame.Memory.MEMORY_LIMIT;
            ctx.instruction_budget = std.math.maxInt(u64);
            ctx.code_ptr = code.ptr;
            ctx.code_len = code.len;
            if (compiled.env_mask.returndatasize) syncReturnDataToCtx(frame.getEvm(), &ctx);
            if (comptime inline_storage_supported) {
                if (compiled.env_mask.storage) initStorageFields(frame, &ctx);
            }
            if (compiled.env_mask.any()) initEnvFields(compiled.env_mask, frame, &ctx);
            const rc = compiled.entry(&ctx);
            syncMemoryFromCtx(frame, &ctx);
            if (state.exit == null and (rc == exitCode(.return_ok) or rc == exitCode(.revert))) {
                if (ctx.output_len == 0) {
                    frame.output_data = &.{};
                } else if (ctx.memory_ptr) |mem_ptr| {
                    const off_u: usize = @intCast(ctx.output_offset);
                    const len_u: usize = @intCast(ctx.output_len);
                    frame.output_data = mem_ptr[off_u .. off_u + len_u];
                }
            }
            frame.stack.stack_ptr = @ptrCast(ctx.stack_ptr);
            frame.gas_remaining = @intCast(@max(ctx.gas_remaining, 0));
            return status(std.enums.fromInt(root.ExitCode, rc), state.exit);
        }

        /// The frame status for a native exit code and the handler exit that
        /// caused it, if a handler ended the frame.
        fn status(native: ?root.ExitCode, handler: ?handler_abi.ExitCode) Frame.Error {
            const code = native orelse return error.InvalidOpcode;
            if (handler) |exit| {
                // A handler ended the frame; native code only relayed it.
                if (code == .stop or code == .return_ok or code == .revert or code.isExceptional()) {
                    return handler_abi.errorFromExit(Frame.Error, exit);
                }
            }
            return switch (code) {
                .stop => error.Stop,
                .return_ok => error.Return,
                .revert => error.REVERT,
                .out_of_gas => error.OutOfGas,
                .stack_underflow => error.StackUnderflow,
                .stack_overflow => error.StackOverflow,
                .invalid_jump => error.InvalidJump,
                .invalid_opcode => error.InvalidOpcode,
                .out_of_bounds => error.OutOfBounds,
                // Only a missing trampoline ends a stateful run this way, and
                // the bridge installs every one; the run cannot be replayed.
                .fallback => error.SafetyLimitExceeded,
            };
        }
    };
}

test "evm_bridge: hasGas guards negative i64 gas and status maps native + handler exits" {
    const Evm = @import("../evm.zig").Evm(.{ .enable_jit = true, .tier_policy = .eager });
    const B = JitBridge(Evm, .{});
    const testing = std.testing;

    // Negative gas MUST always return false (never panic on @intCast(u64)).
    try testing.expect(!B.hasGas(-1, 0));
    try testing.expect(!B.hasGas(-1, 1));
    try testing.expect(!B.hasGas(std.math.minInt(i64), 0));
    try testing.expect(!B.hasGas(std.math.minInt(i64), std.math.maxInt(u64)));
    // Non-negative boundary checks.
    try testing.expect(B.hasGas(0, 0));
    try testing.expect(!B.hasGas(0, 1));
    try testing.expect(B.hasGas(100, 100));
    try testing.expect(!B.hasGas(99, 100));
    try testing.expect(B.hasGas(std.math.maxInt(i64), @as(u64, std.math.maxInt(i64))));
    try testing.expect(!B.hasGas(std.math.maxInt(i64), @as(u64, std.math.maxInt(i64)) + 1));

    // status() maps native ExitCode and prefers handler_abi ExitCode when a trampoline halted the frame.
    try testing.expectEqual(Evm.Frame.Error.InvalidOpcode, B.status(null, null));
    try testing.expectEqual(Evm.Frame.Error.Stop, B.status(.stop, null));
    try testing.expectEqual(Evm.Frame.Error.Return, B.status(.return_ok, null));
    try testing.expectEqual(Evm.Frame.Error.REVERT, B.status(.revert, null));
    try testing.expectEqual(Evm.Frame.Error.OutOfGas, B.status(.out_of_gas, null));
    try testing.expectEqual(Evm.Frame.Error.SafetyLimitExceeded, B.status(.fallback, null));
    try testing.expectEqual(Evm.Frame.Error.WriteProtection, B.status(.invalid_opcode, .write_protection));
}

test "evm_bridge: Tier 2 JIT direct trampolines match Tier 1 on storage, memory, env, keccak, and nested revert" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const Database = @import("../storage/database.zig").Database;
    const BlockInfo = @import("../block/block_info.zig").BlockInfo(.{});
    const TransactionContext = @import("../block/transaction_context.zig").TransactionContext;

    const JitEvm = @import("../evm.zig").Evm(.{ .enable_jit = true, .tier_policy = .eager });
    const RefEvm = @import("../evm.zig").Evm(.{ .enable_jit = false, .enable_cold_tier0 = false });

    const caller = primitives.Address{ .bytes = [_]u8{0x10} ++ @as([19]u8, @splat(0)) };
    const main_addr = primitives.Address{ .bytes = [_]u8{0x20} ++ @as([19]u8, @splat(0)) };
    const sub_addr = primitives.Address{ .bytes = [_]u8{0x30} ++ @as([19]u8, @splat(0)) };

    // Child contract: writes 0x9999 to slot 0, then REVERTs (tests warm-slot epoch rollback!).
    const sub_code = [_]u8{
        0x61, 0x99, 0x99, 0x5f, 0x55, // SSTORE(0, 0x9999)
        0x5f, 0x5f, 0xfd, // REVERT(0, 0)
    };
    // Main contract exercises:
    //   SSTORE(0, 0x1111) -> CALL(sub_addr, reverts!) -> SLOAD(0) (must see 0x1111, not 0x9999)
    //   + SELFBALANCE + BALANCE(sub_addr) + EXTCODESIZE(sub_addr) + EXTCODEHASH(sub_addr)
    //   + MSTORE + MCOPY + KECCAK256 -> RETURN(0, 32)
    var main_code = std.ArrayList(u8).empty;
    defer main_code.deinit(allocator);
    try main_code.appendSlice(allocator, &[_]u8{
        0x61, 0x11, 0x11, 0x5f, 0x55, // SSTORE(0, 0x1111)
        // CALL(gas=50000, addr=sub_addr, val=0, inOff=0, inLen=0, outOff=0, outLen=0)
        0x5f, 0x5f, 0x5f, 0x5f, 0x5f,
        0x73,
    });
    try main_code.appendSlice(allocator, &sub_addr.bytes);
    try main_code.appendSlice(allocator, &[_]u8{
        0x61, 0xc3, 0x50, 0xf1, 0x50, // CALL; POP
        0x5f, 0x54, // SLOAD(0) -> 0x1111
        0x47, 0x01, // + SELFBALANCE
        0x73,
    });
    try main_code.appendSlice(allocator, &sub_addr.bytes);
    try main_code.appendSlice(allocator, &[_]u8{
        0x31, 0x01, // + BALANCE(sub_addr)
        0x73,
    });
    try main_code.appendSlice(allocator, &sub_addr.bytes);
    try main_code.appendSlice(allocator, &[_]u8{
        0x3b, 0x01, // + EXTCODESIZE(sub_addr)
        0x73,
    });
    try main_code.appendSlice(allocator, &sub_addr.bytes);
    try main_code.appendSlice(allocator, &[_]u8{
        0x3f, 0x18, // ^ EXTCODEHASH(sub_addr)
        0x5f, 0x52, // MSTORE(0, acc)
        0x60, 0x20, 0x5f, 0x60, 0x20, 0x5e, // MCOPY(32, 0, 32)
        0x60, 0x40, 0x5f, 0x20, // KECCAK256(0, 64)
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // MSTORE(0); RETURN(0, 32)
    });

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 24_000_000,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @splat(0),
    };
    const tx_ctx = TransactionContext{
        .gas_limit = 500_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var db_jit = Database.init(allocator);
    defer db_jit.deinit();
    var db_ref = Database.init(allocator);
    defer db_ref.deinit();
    for ([_]*Database{ &db_jit, &db_ref }) |db| {
        const mh = try db.set_code(main_code.items);
        const sh = try db.set_code(&sub_code);
        try db.set_account(
            main_addr.bytes,
            .{ .balance = 7_777, .nonce = 1, .code_hash = mh, .storage_root = @splat(0) },
        );
        try db.set_account(
            sub_addr.bytes,
            .{ .balance = 3_333, .nonce = 1, .code_hash = sh, .storage_root = @splat(0) },
        );
        try db.set_account(
            caller.bytes,
            .{ .balance = 1_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) },
        );
    }

    var vm_jit = try JitEvm.init(allocator, &db_jit, block_info, tx_ctx, 0, caller);
    defer vm_jit.deinit();
    var vm_ref = try RefEvm.init(allocator, &db_ref, block_info, tx_ctx, 0, caller);
    defer vm_ref.deinit();

    // Call twice so the second call is guaranteed hot on Tier 2 JIT even if threshold/compile warms on call 1.
    for (0..2) |_| {
        var r_jit = vm_jit.call(.{ .call = .{
            .caller = caller,
            .to = main_addr,
            .value = 0,
            .input = &.{},
            .gas = 500_000,
        } });
        defer r_jit.deinit(allocator);
        var r_ref = vm_ref.call(.{ .call = .{
            .caller = caller,
            .to = main_addr,
            .value = 0,
            .input = &.{},
            .gas = 500_000,
        } });
        defer r_ref.deinit(allocator);

        try testing.expect(r_ref.success);
        try testing.expectEqual(r_ref.success, r_jit.success);
        try testing.expectEqual(r_ref.gas_left, r_jit.gas_left);
        try testing.expectEqualSlices(u8, r_ref.output, r_jit.output);
        try testing.expectEqual(@as(u256, 0x1111), try db_jit.get_storage(main_addr.bytes, 0));
        try testing.expectEqual(@as(u256, 0), try db_jit.get_storage(sub_addr.bytes, 0));
    }
}

test "evm_bridge: pure-leaf nested STATICCALL/CALL/DELEGATECALL matches reference across return, revert, env, and >512B fallback" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const evm_mod = @import("../evm.zig");
    const Database = @import("../storage/database.zig").Database;
    const BlockInfo = @import("../block/block_info.zig").BlockInfo(.{});
    const TxCtx = @import("../block/transaction_context.zig").TransactionContext;

    const JitEvm = evm_mod.Evm(.{ .enable_jit = true, .tier_policy = .eager });
    const RefEvm = evm_mod.Evm(.{ .enable_jit = false });

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 77,
        .timestamp = 1234,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @splat(0),
    };
    const caller = primitives.Address.fromU256(0x1111);
    const tx_ctx = TxCtx{
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    const main_addr = primitives.Address.fromU256(0xcccc);
    const leaf_ret_addr = primitives.Address.fromU256(0x2222);
    const leaf_env_addr = primitives.Address.fromU256(0x3333);
    const leaf_rev_addr = primitives.Address.fromU256(0x4444);
    const leaf_big_addr = primitives.Address.fromU256(0x5555);

    // 0x2222: PUSH1 42, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN (pure leaf, <=512B)
    const leaf_ret_code = [_]u8{ 0x60, 0x2a, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    // 0x3333: CALLER, ADDRESS, XOR, CALLVALUE, XOR, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN (env forwarding)
    const leaf_env_code = [_]u8{ 0x33, 0x30, 0x18, 0x34, 0x18, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    // 0x4444: PUSH1 0xee, PUSH0, MSTORE, PUSH1 32, PUSH0, REVERT
    const leaf_rev_code = [_]u8{ 0x60, 0xee, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xfd };
    // 0x5555: PUSH1 0x77, PUSH2 0x0400, MSTORE, PUSH1 32, PUSH2 0x0400, KECCAK256,
    //         PUSH2 0x1100, MSTORE, PUSH1 32, PUSH2 0x1100, RETURN (exercises 1KiB keccak + >4KiB fallback)
    const leaf_big_code = [_]u8{
        0x60, 0x77, 0x61, 0x04, 0x00, 0x52,
        0x60, 0x20, 0x61, 0x04, 0x00, 0x20,
        0x61, 0x11, 0x00, 0x52, 0x60, 0x20,
        0x61, 0x11, 0x00, 0xf3,
    };
    // 0x6666: PUSH1 0x99, PUSH2 0x0400, MSTORE, PUSH1 64, PUSH2 0x0400, KECCAK256,
    //         PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN (pure-leaf fast path at 1KiB + 64B keccak)
    const leaf_keccak_addr = primitives.Address.fromU256(0x6666);
    const leaf_keccak_code = [_]u8{
        0x60, 0x99, 0x61, 0x04, 0x00, 0x52,
        0x60, 0x40, 0x61, 0x04, 0x00, 0x20,
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3,
    };

    // Main calls all four twice (call 1 compiles, call 2 hits pure-leaf fast path):
    // STATICCALL(0x2222), DELEGATECALL(0x3333), STATICCALL(0x4444), CALL(0x5555, value=0)
    // and accumulates the 4 outputs + revert success bit + RETURNDATASIZE into slot 0..32.
    const main_code = [_]u8{
        // acc = 0
        0x5f,
        // 1) STATICCALL(50000, 0x2222, 0, 0, 0, 32)
        0x60,
        0x20,
        0x5f,
        0x5f,
        0x5f,
        0x61,
        0x22,
        0x22,
        0x61,
        0xc3,
        0x50,
        0xfa,
        0x5f, 0x51, 0x01, 0x01, // acc += ok + mload(0)
        // 2) DELEGATECALL(50000, 0x3333, 0, 0, 0, 32)
        0x60, 0x20, 0x5f, 0x5f,
        0x5f, 0x61, 0x33, 0x33,
        0x61, 0xc3, 0x50, 0xf4,
        0x5f, 0x51, 0x01, 0x01,
        // 3) STATICCALL(50000, 0x4444, 0, 0, 0, 32) -> reverts with 0xee
        0x60, 0x20, 0x5f, 0x5f,
        0x5f, 0x61, 0x44, 0x44,
        0x61, 0xc3, 0x50, 0xfa,
        0x3d, 0x01, 0x5f, 0x51, 0x01, 0x01, // acc += ok + rds + mload(0)
        // 4) CALL(50000, 0x5555, 0, 0, 0, 0, 32) -> >4KiB fallback
        0x60, 0x20, 0x5f, 0x5f, 0x5f, 0x5f,
        0x61, 0x55, 0x55, 0x61, 0xc3, 0x50,
        0xf1, 0x5f, 0x51, 0x01, 0x01,
        // 5) STATICCALL(50000, 0x6666, 0, 0, 0, 32) -> 1KiB pure-leaf + 64B keccak
        0x60,
        0x20, 0x5f, 0x5f, 0x5f, 0x61, 0x66,
        0x66, 0x61, 0xc3, 0x50, 0xfa, 0x5f,
        0x51, 0x01, 0x01,
        // return acc
        0x5f, 0x52, 0x60,
        0x20, 0x5f, 0xf3,
    };

    var db_jit = Database.init(allocator);
    defer db_jit.deinit();
    var db_ref = Database.init(allocator);
    defer db_ref.deinit();
    for ([_]*Database{ &db_jit, &db_ref }) |db| {
        const mh = try db.set_code(&main_code);
        const h2 = try db.set_code(&leaf_ret_code);
        const h3 = try db.set_code(&leaf_env_code);
        const h4 = try db.set_code(&leaf_rev_code);
        const h5 = try db.set_code(&leaf_big_code);
        const h6 = try db.set_code(&leaf_keccak_code);
        try db.set_account(main_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = mh, .storage_root = @splat(0) });
        try db.set_account(leaf_ret_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = h2, .storage_root = @splat(0) });
        try db.set_account(leaf_env_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = h3, .storage_root = @splat(0) });
        try db.set_account(leaf_rev_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = h4, .storage_root = @splat(0) });
        try db.set_account(leaf_big_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = h5, .storage_root = @splat(0) });
        try db.set_account(leaf_keccak_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = h6, .storage_root = @splat(0) });
        try db.set_account(caller.bytes, .{ .balance = 1_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
    }

    var vm_jit = try JitEvm.init(allocator, &db_jit, block_info, tx_ctx, 0, caller);
    defer vm_jit.deinit();
    var vm_ref = try RefEvm.init(allocator, &db_ref, block_info, tx_ctx, 0, caller);
    defer vm_ref.deinit();

    for (0..3) |_| {
        var r_jit = vm_jit.call(.{ .call = .{
            .caller = caller,
            .to = main_addr,
            .value = 123,
            .input = &.{},
            .gas = 500_000,
        } });
        defer r_jit.deinit(allocator);
        var r_ref = vm_ref.call(.{ .call = .{
            .caller = caller,
            .to = main_addr,
            .value = 123,
            .input = &.{},
            .gas = 500_000,
        } });
        defer r_ref.deinit(allocator);

        try testing.expect(r_ref.success);
        try testing.expectEqual(r_ref.success, r_jit.success);
        try testing.expectEqual(r_ref.gas_left, r_jit.gas_left);
        try testing.expectEqualSlices(u8, r_ref.output, r_jit.output);
    }
}

test "evm_bridge: inline JIT SLOAD/SSTORE/TLOAD/TSTORE matches reference across dirty, restore, clear, spill, static, and revert" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const Database = @import("../storage/database.zig").Database;
    const BlockInfo = @import("../block/block_info.zig").BlockInfo(.{});
    const TransactionContext = @import("../block/transaction_context.zig").TransactionContext;

    const JitEvm = @import("../evm.zig").Evm(.{ .enable_jit = true, .tier_policy = .eager });
    const RefEvm = @import("../evm.zig").Evm(.{ .enable_jit = false, .enable_cold_tier0 = false });

    const caller = primitives.Address.fromU256(0x1111);
    const main_addr = primitives.Address.fromU256(0x2222);
    const child_addr = primitives.Address.fromU256(0x3333);

    // Child: TSTORE(1, 0xdead), SSTORE(1, 0xbeef), REVERT(0, 0)
    const child_code = [_]u8{
        0x61, 0xde, 0xad, 0x60, 0x01, 0x5d,
        0x61, 0xbe, 0xef, 0x60, 0x01, 0x55,
        0x5f, 0x5f, 0xfd,
    };

    // Main exercises:
    // 1. SLOAD(1) [cold -> 7], SSTORE(1, 8) [first dirty], loop 5x (SLOAD(1)+1 -> SSTORE(1)) [inline dirty],
    //    SSTORE(1, 7) [restore to orig -> refund], SSTORE(1, 9) [dirty again], SSTORE(1, 0) [clear -> refund],
    //    SSTORE(2, 0x42) [0->nonzero], SSTORE(2, 0x43) [dirty inline],
    // 2. TSTORE/TLOAD across 10 distinct slots (0..9 -> spills 8-slot inline store mid-loop!),
    //    plus repeated inline TLOAD/TSTORE loop over slots 0..7,
    // 3. CALL(child_addr) that writes SSTORE/TSTORE and REVERTs -> verifies epoch invalidation,
    // 4. STATICCALL(child_addr) -> verifies static write-protection returns 0,
    // 5. Returns SLOAD(1) + SLOAD(2) + TLOAD(0) + TLOAD(9).
    var main_code = std.ArrayList(u8).empty;
    defer main_code.deinit(allocator);
    try main_code.appendSlice(allocator, &[_]u8{
        0x60, 0x01, 0x54, 0x50, // SLOAD(1); POP
        0x60, 0x08, 0x60, 0x01, 0x55, // SSTORE(1, 8)
        0x60, 0x05, // i = 5
        0x5b, // pc=11 JUMPDEST: SLOAD(1)+1 -> SSTORE(1)
        0x60,
        0x01,
        0x54,
        0x60,
        0x01,
        0x01,
        0x60,
        0x01,
        0x55,
        0x60,
        0x01,
        0x90,
        0x03,
        0x80,
        0x60,
        0x0b,
        0x57,
        0x50,
        // Restore to orig (7), dirty (9), clear (0), then slot 2: 0 -> 0x42 -> 0x43
        0x60,
        0x07,
        0x60,
        0x01,
        0x55,
        0x60,
        0x09,
        0x60,
        0x01,
        0x55,
        0x5f,
        0x60,
        0x01,
        0x55,
        0x60,
        0x42,
        0x60,
        0x02,
        0x55,
        0x60,
        0x43,
        0x60,
        0x02,
        0x55,
        // Transient loop: 10 slots (0..9) twice to hit both inline and spilled transient store
        0x60, 0x14, // j = 20
        0x5b, // pc=56 JUMPDEST
        0x80, 0x60, 0x0a, 0x06, // key = j % 10
        0x80, 0x5c, 0x60, 0x03, 0x01, // val = TLOAD(key) + 3
        0x90, 0x5d, // TSTORE(key, val)
        0x60, 0x01,
        0x90, 0x03,
        0x80, 0x60,
        0x38, 0x57,
        0x50,
        // CALL(50000, child_addr, 0, 0, 0, 0, 0) -> reverts
        0x5f,
        0x5f, 0x5f,
        0x5f, 0x5f,
        0x61, 0x33,
        0x33, 0x61,
        0xc3, 0x50,
        0xf1,
        // STATICCALL(50000, child_addr, 0, 0, 0, 0) -> write protection
        0x5f,
        0x5f, 0x5f,
        0x5f, 0x61,
        0x33, 0x33,
        0x61, 0xc3,
        0x50, 0xfa,
        0x01,
        // Accumulate SLOAD(1) + SLOAD(2) + TLOAD(0) + TLOAD(9)
        0x60,
        0x01, 0x54,
        0x01, 0x60,
        0x02, 0x54,
        0x01, 0x5f,
        0x5c, 0x01,
        0x60, 0x09,
        0x5c, 0x01,
        0x5f, 0x52,
        0x60, 0x20,
        0x5f, 0xf3,
    });

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 99,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @splat(0),
    };
    const tx_ctx = TransactionContext{
        .gas_limit = 1_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var db_jit = Database.init(allocator);
    defer db_jit.deinit();
    var db_ref = Database.init(allocator);
    defer db_ref.deinit();
    for ([_]*Database{ &db_jit, &db_ref }) |db| {
        const mh = try db.set_code(main_code.items);
        const ch = try db.set_code(&child_code);
        try db.set_account(main_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = mh, .storage_root = @splat(0) });
        try db.set_account(child_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = ch, .storage_root = @splat(0) });
        try db.set_account(caller.bytes, .{ .balance = 1_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
        try db.set_storage(main_addr.bytes, 1, 7);
    }

    var vm_jit = try JitEvm.init(allocator, &db_jit, block_info, tx_ctx, 0, caller);
    defer vm_jit.deinit();
    var vm_ref = try RefEvm.init(allocator, &db_ref, block_info, tx_ctx, 0, caller);
    defer vm_ref.deinit();

    for (0..3) |_| {
        var r_jit = vm_jit.call(.{ .call = .{
            .caller = caller,
            .to = main_addr,
            .value = 0,
            .input = &.{},
            .gas = 800_000,
        } });
        defer r_jit.deinit(allocator);
        var r_ref = vm_ref.call(.{ .call = .{
            .caller = caller,
            .to = main_addr,
            .value = 0,
            .input = &.{},
            .gas = 800_000,
        } });
        defer r_ref.deinit(allocator);

        try testing.expect(r_ref.success);
        try testing.expectEqual(r_ref.success, r_jit.success);
        try testing.expectEqual(r_ref.gas_left, r_jit.gas_left);
        try testing.expectEqualSlices(u8, r_ref.output, r_jit.output);
        try testing.expectEqual(try db_ref.get_storage(main_addr.bytes, 1), try db_jit.get_storage(main_addr.bytes, 1));
        try testing.expectEqual(try db_ref.get_storage(main_addr.bytes, 2), try db_jit.get_storage(main_addr.bytes, 2));
    }
}
