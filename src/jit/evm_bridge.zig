//! Wires the native JIT into `Evm` (`EvmConfig.enable_jit`).
//!
//! `JitBridge(EvmType, settings)` owns the cache of compiled programs.
//! `Evm.execute_frame` builds its `Frame` as usual and offers it to
//! `tryExecute`. When the code is hot and compiles, the native program runs
//! directly on that frame's stack buffer and memory, and `tryExecute` returns
//! the status `Frame.interpret` would have returned; the frame then holds the
//! gas left and the output, exactly as after `interpret`. Otherwise it
//! returns null and the EVM interprets.
//!
//! Stateful opcodes: every host trampoline runs the interpreter's own opcode
//! handler on the frame (`runOp`). Storage, environment, logs, calls, creates
//! and all memory-expanding operations therefore share one implementation,
//! one gas schedule and one set of fork rules with Tier 1. The handler's
//! static gas, which the interpreter charges per basic block, is charged by
//! the trampoline (`static_gas`); native code reaches each trampoline with
//! the exact gas left, as the interpreter does for the opcodes that observe
//! it (SSTORE, the CALL family, CREATE, GAS).
//!
//! No fallback: once a frame runs natively it finishes natively. A trampoline
//! completes or reports the handler's halt, so no side effect runs twice.

const std = @import("std");
const root = @import("root.zig");
const fork_gas = @import("../frame/fork_gas.zig");
const opcode_data = @import("../opcodes/opcode_data.zig");
const handler_abi = @import("../preprocessor/handler_abi.zig");
const wide_arith = @import("../core/wide_arith.zig");
const verified_ops = @import("../core/verified_ops.zig");
const log = @import("../log.zig");

const JitContext = root.JitContext;

pub const Settings = struct {
    /// Calls of one code hash before it compiles; 0 and 1 compile on first use.
    hot_threshold: u32 = 2,
    /// Compiled programs kept; the least recently used is evicted.
    cache_capacity: usize = 64,
};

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

pub fn JitBridge(comptime EvmType: type, comptime settings: Settings) type {
    return struct {
        const Self = @This();
        const Frame = EvmType.Frame;
        const Item = Frame.Dispatch.Item;
        const Word = Frame.WordType;
        const hardfork = Frame.config.hardfork;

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

        /// The options native code is compiled with for this EVM's fork.
        pub const options: root.Options = blk: {
            var o = root.Options.forFork(jitFork());
            o.stateful = true;
            // Gas bounds a run: a block that can repeat starts with a JUMPDEST.
            o.instruction_budget = false;
            break :blk o;
        };

        cache: ?root.JitCache = null,
        stats: Stats = .{},

        pub fn deinit(self: *Self) void {
            if (self.cache) |*cache| cache.deinit();
            self.cache = null;
        }

        fn jitFork() root.Fork {
            const steps = [_]struct { from: @TypeOf(hardfork), fork: root.Fork }{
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

        /// Runs the interpreter's handler of `op` on the frame behind `ctx`.
        /// Returns 0 when execution continues or the frame ended without a
        /// halt (RETURN, REVERT, SELFDESTRUCT), else the native halt code.
        /// `State.exit` records how a frame-ending handler exited.
        noinline fn runOp(ctx: *JitContext, op: u8, charge_static: bool) u32 {
            const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
            const frame = state.frame;
            frame.stack.stack_ptr = @ptrCast(ctx.stack_ptr);
            frame.gas_remaining = @intCast(ctx.gas_remaining);
            if (charge_static and !frame.chargeDynamicGas(static_gas[op])) {
                state.exit = .out_of_gas;
                return exitCode(.out_of_gas);
            }
            const schedule: [*]const Item = &schedules[op];
            frame.dispatch = .{ .cursor = schedule };
            const exit = handler_abi.enter(Frame, frame, schedule);
            ctx.stack_ptr = @ptrCast(@alignCast(frame.stack.stack_ptr));
            ctx.gas_remaining = frame.gas_remaining;
            ctx.memory_ptr = frame.memory.flat.data;
            ctx.memory_len = frame.memory.flat.len;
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
            return runOp(ctx, if (is_revert != 0) 0xFD else 0xF3, false);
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
            table.mload = &MemoryTrampoline(0x51).call;
            table.mstore = &MemoryTrampoline(0x52).call;
            table.mstore8 = &MemoryTrampoline(0x53).call;
            table.mcopy = &MemoryTrampoline(0x5E).call;
            table.keccak256 = &MemoryTrampoline(0x20).call;
            table.ret = &ret;
            table.memory_grow = &refuseGrow;
            table.memory_free = &keepMemory;
            for (root.host_trampolines.ops) |entry| {
                @field(table.host, entry.name) = &HostTrampoline(entry.op).call;
            }
            break :blk table;
        };

        fn ensureCache(self: *Self, allocator: std.mem.Allocator) ?*root.JitCache {
            if (self.cache) |*cache| return cache;
            self.cache = root.JitCache.init(allocator, .{
                .capacity = settings.cache_capacity,
                .hot_threshold = @max(settings.hot_threshold, 1),
                .options = options,
                // The database stores code under its keccak256.
                .content_addressed = true,
            }) catch |err| {
                self.stats.compile_failures += 1;
                log.warn("JIT cache unavailable ({s}); interpreting", .{@errorName(err)});
                return null;
            };
            return if (self.cache) |*cache| cache else null;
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
            if (comptime !supported) return null;
            // A call to an account without code runs nothing in either tier.
            if (code.len == 0) return null;
            const hash = code_hash orelse {
                self.stats.unhashed_frames += 1;
                return null;
            };
            const compiled = self.program(evm.allocator, code, &hash) orelse {
                self.stats.interpreted_frames += 1;
                return null;
            };
            // A nested call looks up other code; the pin keeps this program
            // mapped until its frame is done.
            const cache = if (self.cache) |*cache| cache else return null;
            cache.pin(compiled);
            defer cache.unpin(compiled);
            self.stats.native_frames += 1;
            return run(compiled, frame, code);
        }

        fn run(compiled: *const root.Program, frame: *Frame, code: []const u8) Frame.Error {
            frame.code = code;
            var state = State{ .frame = frame };
            const buffer: [*]align(32) u256 = frame.stack.buf_ptr;
            var ctx = JitContext{
                .stack_ptr = @ptrCast(@alignCast(frame.stack.stack_ptr)),
                .stack_base = buffer + root.stack_capacity,
                .stack_limit = buffer,
                .gas_remaining = frame.gas_remaining,
                .memory_ptr = frame.memory.flat.data,
                .memory_len = frame.memory.flat.len,
                .memory_cap = frame.memory.flat.len,
                .memory_cost = 0,
                .calldata_ptr = frame.calldata_slice.ptr,
                .calldata_len = frame.calldata_slice.len,
                .output_offset = 0,
                .output_len = 0,
                .exit_code = 0,
                .helpers = &helpers,
                .host_ctx = &state,
                .instruction_budget = std.math.maxInt(u64),
                .address = handler_abi.toLimbs(u256, std.mem.readInt(u160, &frame.contract_address.bytes, .big)),
                .caller = handler_abi.toLimbs(u256, std.mem.readInt(u160, &frame.caller.bytes, .big)),
                .callvalue = handler_abi.toLimbs(u256, frame.value),
            };
            const rc = compiled.entry(&ctx);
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
