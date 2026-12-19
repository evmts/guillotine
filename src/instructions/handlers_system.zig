//! System, call, create, and termination opcode handlers (STOP, RETURN, REVERT, INVALID, SELFDESTRUCT, CALL*, CREATE*).
const std = @import("std");
const log = @import("../log.zig");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const primitives = @import("voltaire");
const precompiles = @import("precompiles");
const Address = primitives.Address;
// Access to call params through the call params module
const call_params_mod = @import("../frame/call_params.zig");
const Opcode = @import("../opcodes/opcode_data.zig").Opcode;
const verified_ops = @import("../core/verified_ops.zig");
// u256 is now a built-in type in Zig 0.14+

/// System opcode handlers for the EVM stack frame.
/// These handle calls, contract creation, and execution control.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);

        /// The call parameters of the EVM this frame belongs to, so a handler builds
        /// exactly the type `Evm.inner_call` accepts whatever the configuration.
        const CallParams = FrameType.Evm.CallParams;
        const address_utils = @import("address_utils.zig");

        const dispatch_next = @import("dispatch_next.zig");
        const fork_gas = @import("../frame/fork_gas.zig");
        const GasConstants = primitives.GasConstants;
        /// True when CREATE and CREATE2 halt in a frame whose account is EIP-7702 delegated.
        const forbid_create_in_delegated: bool = @hasDecl(FrameType.Evm, "forbid_create_in_delegated") and
            FrameType.Evm.forbid_create_in_delegated;
        /// Total gas of a cold account access on this frame's EVM (EIP-2929: 2600).
        /// Test doubles without an access list use the Ethereum price.
        const cold_account_access_cost: u64 = if (@hasDecl(FrameType.Evm, "AccessList"))
            FrameType.Evm.AccessList.COLD_ACCOUNT_ACCESS_COST
        else
            fork_gas.cold_account_access_cost;
        const hardfork = FrameType.config.hardfork;

        const CallKind = enum { call, callcode, delegatecall, staticcall };

        const TargetResolution = enum { empty_non_precompile, other };

        const ExtraGasResult = struct {
            gas: u64,
            state_gas: u64 = 0,
            target: TargetResolution,
        };

        /// End (exclusive) of the memory range `[offset, offset + size)`, or 0 for an empty
        /// range, whatever its offset. Null when the range lies beyond the memory limit:
        /// no gas limit can pay for such an expansion, so callers halt with OutOfGas.
        fn memoryEnd(offset: WordType, size: WordType) ?u32 {
            if (size == 0) return 0;
            // MemoryConfig.validate bounds the limit by maxInt(u32), so the sum of two
            // operands at most the limit fits in u64 and the result fits in u32.
            const limit: u64 = FrameType.Memory.MEMORY_LIMIT;
            if (offset > limit or size > limit) return null;
            const end: u64 = @as(u64, @intCast(offset)) + @as(u64, @intCast(size));
            if (end > limit) return null;
            return @intCast(end);
        }

        /// Deduct `amount` from the gas left. False when the frame cannot pay.
        fn chargeGas(self: *FrameType, amount: u64) bool {
            return self.chargeDynamicGas(amount);
        }

        /// True when `addr` does not exist or is empty (EIP-161 "dead").
        fn isDeadAccount(self: *FrameType, addr: Address) Error!bool {
            const db = self.getEvm().database;
            if (comptime @hasDecl(@TypeOf(db.*), "evmc_account_exists")) {
                if (db.evmc_account_exists(addr.bytes)) |exists| return !exists;
            }
            const account = db.get_account(addr.bytes) catch return Error.AllocationError;
            if (account) |existing| return existing.is_empty();
            return true;
        }

        inline fn isZeroHighAddressBytes(addr: Address) bool {
            const hi = std.mem.readInt(u128, addr.bytes[0..16], .big) |
                @as(u128, std.mem.readInt(u16, addr.bytes[16..18], .big));
            return hi == 0;
        }

        inline fn isActiveBuiltinPrecompile(addr: Address) bool {
            if (comptime @hasDecl(FrameType.Evm, "isBuiltinPrecompileActive")) {
                return FrameType.Evm.isBuiltinPrecompileActive(addr);
            }
            return precompiles.isPrecompile(addr, hardfork);
        }

        /// The address a delegated EOA (EIP-7702) runs the code of, or null, plus
        /// whether `addr` is provably an empty non-precompile account and whether it
        /// is EIP-161 dead (`null` if unknown via EVMC-only path).
        fn resolveTarget(self: *FrameType, addr: Address) Error!struct { delegate: ?Address, empty: bool, dead: ?bool } {
            const db = self.getEvm().database;
            if (comptime @hasDecl(@TypeOf(db.*), "evmc_get_code_size")) {
                if (db.evmc_get_code_size(addr.bytes)) |code_len| {
                    if (code_len == 23) {
                        var buf: [23]u8 = undefined;
                        if (db.evmc_copy_code(addr.bytes, 0, &buf).? == 23 and
                            buf[0] == 0xef and buf[1] == 0x01 and buf[2] == 0x00)
                        {
                            return .{ .delegate = .{ .bytes = buf[3..23].* }, .empty = false, .dead = false };
                        }
                    }
                    return .{ .delegate = null, .empty = false, .dead = null };
                }
            }
            // Base-layer cached code only stores non-delegated deployed contracts and is
            // invalidated on any account mutation, so a hit proves there is no delegation
            // and the account is non-empty (has deployed code).
            if (comptime @hasDecl(@TypeOf(db.*), "cachedCode")) {
                if (db.cachedCode(addr.bytes) != null) return .{ .delegate = null, .empty = false, .dead = false };
            }
            const account = db.get_account(addr.bytes) catch return Error.AllocationError;
            const existing = account orelse {
                const empty = !isZeroHighAddressBytes(addr) or !isActiveBuiltinPrecompile(addr);
                return .{ .delegate = null, .empty = empty, .dead = true };
            };
            if (existing.get_effective_code_address()) |delegate| {
                return .{ .delegate = delegate, .empty = false, .dead = existing.is_empty() };
            }
            const empty = !existing.has_code() and (!isZeroHighAddressBytes(addr) or !isActiveBuiltinPrecompile(addr));
            return .{ .delegate = null, .empty = empty, .dead = existing.is_empty() };
        }

        inline fn computeCallExtraGas(
            self: *FrameType,
            comptime kind: CallKind,
            comptime opcode: Dispatch.UnifiedOpcode,
            addr: Address,
            value: WordType,
        ) Error!ExtraGasResult {
            const evm = self.getEvm();
            const access_cost = evm.access_address(addr) catch {
                @branchHint(.cold);
                self.afterComplete(opcode);
                return Error.AllocationError;
            };
            var extra_gas: u64 = access_cost -| fork_gas.warm_access_cost;
            var target_kind: TargetResolution = .other;
            var resolved_dead: ?bool = null;

            if (comptime hardfork.isAtLeast(.PRAGUE)) {
                const resolved = resolveTarget(self, addr) catch |err| {
                    @branchHint(.cold);
                    self.afterComplete(opcode);
                    return err;
                };
                resolved_dead = resolved.dead;
                if (resolved.delegate) |delegate| {
                    extra_gas +|= evm.access_address(delegate) catch {
                        @branchHint(.cold);
                        self.afterComplete(opcode);
                        return Error.AllocationError;
                    };
                } else if (resolved.empty) {
                    target_kind = .empty_non_precompile;
                }
            }
            if (value != 0) extra_gas +|= GasConstants.CallValueTransferGas;

            var state_gas: u64 = 0;
            if (comptime kind == .call) {
                const charge_new_account = if (comptime fork_gas.newAccountNeedsValue(hardfork)) blk: {
                    if (value == 0) break :blk false;
                    if (resolved_dead) |dead| break :blk dead;
                    break :blk isDeadAccount(self, addr) catch |err| {
                        @branchHint(.cold);
                        self.afterComplete(opcode);
                        return err;
                    };
                } else !evm.database.account_exists(addr.bytes);
                if (charge_new_account) {
                    if (comptime hardfork.isAtLeast(.AMSTERDAM) and @hasDecl(FrameType.Evm, "chargeStateGasSigned")) {
                        state_gas = fork_gas.eip8037_new_account_state_gas;
                    } else {
                        extra_gas +|= fork_gas.new_account_gas;
                    }
                }
            }
            return .{ .gas = extra_gas, .state_gas = state_gas, .target = target_kind };
        }

        inline fn computeForwardedGas(
            self: *FrameType,
            comptime opcode: Dispatch.UnifiedOpcode,
            gas_param: WordType,
        ) Error!u64 {
            const available: u64 = @intCast(self.gas_remaining);
            if (comptime fork_gas.hasAllButOne64th(hardfork)) {
                const requested: u64 = if (gas_param > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(gas_param);
                return @min(requested, available - available / 64);
            }
            if (gas_param > available) {
                @branchHint(.cold);
                self.afterComplete(opcode);
                return Error.OutOfGas;
            }
            return @intCast(gas_param);
        }

        inline fn buildCallParams(
            self: *FrameType,
            comptime kind: CallKind,
            addr: Address,
            value: WordType,
            input: []const u8,
            forwarded: u64,
        ) CallParams {
            const stipend: u64 = if (value != 0) GasConstants.CallStipend else 0;
            return switch (kind) {
                .call => .{ .call = .{
                    .caller = self.contract_address,
                    .to = addr,
                    .value = value,
                    .input = input,
                    .gas = forwarded + stipend,
                } },
                .callcode => .{ .callcode = .{
                    .caller = self.contract_address,
                    .to = addr,
                    .value = value,
                    .input = input,
                    .gas = forwarded + stipend,
                } },
                .delegatecall => .{ .delegatecall = .{
                    .caller = self.caller,
                    .to = addr,
                    .input = input,
                    .gas = forwarded,
                    .context_address = self.contract_address,
                } },
                .staticcall => .{ .staticcall = .{
                    .caller = self.contract_address,
                    .to = addr,
                    .input = input,
                    .gas = forwarded,
                } },
            };
        }

        /// CALL, CALLCODE, DELEGATECALL and STATICCALL (execution-specs `vm/instructions/system.py`).
        fn callFamily(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            comptime kind: CallKind,
        ) Error![*]const FrameType.Dispatch.Item {
            const opcode: Dispatch.UnifiedOpcode = comptime switch (kind) {
                .call => .CALL,
                .callcode => .CALLCODE,
                .delegatecall => .DELEGATECALL,
                .staticcall => .STATICCALL,
            };
            const has_value_argument = comptime (kind == .call or kind == .callcode);

            self.beforeInstruction(opcode, cursor);
            (&self.getEvm().tracer).assert(
                self.stack.size() >= (if (has_value_argument) 7 else 6),
                "CALL-family opcode requires its stack arguments",
            );

            const gas_param = self.stack.pop_unsafe();
            const addr = address_utils.fromWord(WordType, self.stack.pop_unsafe());
            const value: WordType = if (has_value_argument) self.stack.pop_unsafe() else 0;
            const input_offset = self.stack.pop_unsafe();
            const input_size = self.stack.pop_unsafe();
            const output_offset = self.stack.pop_unsafe();
            const output_size = self.stack.pop_unsafe();

            const evm = self.getEvm();
            const input_end = memoryEnd(input_offset, input_size) orelse {
                @branchHint(.cold);
                self.afterComplete(opcode);
                return Error.OutOfGas;
            };
            const output_end = memoryEnd(output_offset, output_size) orelse {
                @branchHint(.cold);
                self.afterComplete(opcode);
                return Error.OutOfGas;
            };
            const memory_end = @max(input_end, output_end);
            const memory_cost: u64 = if (memory_end > 0) self.memory.get_expansion_cost(memory_end) else 0;
            const extra = try computeCallExtraGas(self, kind, opcode, addr, value);

            // The memory cost saturates at maxInt(u64) for a range no gas can pay.
            if (!chargeGas(self, verified_ops.saturatingGasSum(memory_cost, extra.gas))) {
                @branchHint(.cold);
                self.afterComplete(opcode);
                return Error.OutOfGas;
            }
            if (comptime hardfork.isAtLeast(.AMSTERDAM) and @hasDecl(FrameType.Evm, "chargeStateGasSigned")) {
                if (extra.state_gas > 0 and !evm.chargeStateGasSigned(FrameType.GasType, extra.state_gas, &self.gas_remaining)) {
                    @branchHint(.cold);
                    self.afterComplete(opcode);
                    return Error.OutOfGas;
                }
            }
            if (comptime kind == .call) {
                if (value != 0 and evm.is_static_context()) {
                    @branchHint(.cold);
                    self.afterComplete(opcode);
                    return Error.WriteProtection;
                }
            }
            if (memory_end > 0) {
                self.memory.ensure_capacity(evm.getCallArenaAllocator(), memory_end) catch |err| {
                    @branchHint(.cold);
                    self.afterComplete(opcode);
                    return FrameType.memoryHalt(err);
                };
            }

            // Fast path for a zero-value call to an empty non-precompile account
            // (notably minimal proxies delegating to an empty address): skips nested
            // snapshots, CallParams/CallResult marshalling, and duplicate DB lookups.
            if (extra.target == .empty_non_precompile and value == 0 and
                evm.canSkipStaticSnapshot() and evm.host_failure == null and
                evm.depth <= FrameType.Evm.max_call_depth_const)
            {
                const forwarded = try computeForwardedGas(self, opcode, gas_param);
                if (!chargeGas(self, forwarded)) {
                    @branchHint(.cold);
                    self.afterComplete(opcode);
                    return Error.OutOfGas;
                }
                if (comptime kind == .call or kind == .staticcall) {
                    evm.touchForPruning(addr) catch {
                        @branchHint(.cold);
                        self.afterComplete(opcode);
                        return Error.AllocationError;
                    };
                }
                evm.clear_return_data();
                const returned = std.math.cast(FrameType.GasType, forwarded) orelse {
                    @branchHint(.cold);
                    self.afterComplete(opcode);
                    return Error.GasOverflow;
                };
                self.gas_remaining += returned;
                (&evm.tracer).assert(
                    self.stack.size() < @TypeOf(self.stack).stack_capacity,
                    "Stack must have space for push",
                );
                self.stack.push_unsafe(1);
                return dispatch_next.nextInstruction(FrameType, self, cursor, opcode);
            }

            const forwarded = try computeForwardedGas(self, opcode, gas_param);
            if (!chargeGas(self, forwarded)) {
                @branchHint(.cold);
                self.afterComplete(opcode);
                return Error.OutOfGas;
            }

            const input: []const u8 = if (input_size != 0)
                self.memory.get_slice(@intCast(input_offset), @intCast(input_size)) catch {
                    @branchHint(.cold);
                    self.afterComplete(opcode);
                    return Error.OutOfBounds;
                }
            else
                &.{};

            var result = evm.inner_call(buildCallParams(self, kind, addr, value, input, forwarded));
            defer if (result.trace) |*trace| trace.deinit();

            const returned = std.math.cast(FrameType.GasType, result.gas_left) orelse {
                @branchHint(.cold);
                self.afterComplete(opcode);
                return Error.GasOverflow;
            };
            self.gas_remaining += returned;

            const copy_len: usize = @min(@as(usize, @intCast(output_size)), result.output.len);
            if (copy_len > 0) {
                if (comptime FrameType.Memory.is_flat) {
                    @memcpy(self.memory.flat.data[@intCast(output_offset)..][0..copy_len], result.output[0..copy_len]);
                } else {
                    self.memory.set_data(
                        evm.getCallArenaAllocator(),
                        @intCast(output_offset),
                        result.output[0..copy_len],
                    ) catch |err| {
                        @branchHint(.cold);
                        self.afterComplete(opcode);
                        return FrameType.memoryHalt(err);
                    };
                }
            }

            (&evm.tracer).assert(
                self.stack.size() < @TypeOf(self.stack).stack_capacity,
                "Stack must have space for push",
            );
            self.stack.push_unsafe(if (result.success) 1 else 0);
            return dispatch_next.nextInstruction(FrameType, self, cursor, opcode);
        }

        fn call_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            return callFamily(self, cursor, .call);
        }

        const FastCallMem = struct {
            in_end: usize,
            out_end: usize,
            max_end: usize,
            mem_cost: u64,
        };

        /// Bounds-check CALL/DELEGATECALL/STATICCALL input & output slices against the
        /// frame's already-available flat memory capacity (inline 4 KiB buffer or
        /// committed reservation), computing expansion gas without mutating memory.
        inline fn prepareFastCallMemory(
            self: *FrameType,
            in_off: WordType,
            in_size: WordType,
            out_off: WordType,
            out_size: WordType,
        ) ?FastCallMem {
            const mem_len = self.memory.flat.len;
            const cap = if (self.memory.checkpoint == 0)
                @min(self.memory.buffer_ptr.capacity, FrameType.Memory.MEMORY_LIMIT)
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
                .mem_cost = self.memory.get_expansion_cost(max_end),
            };
        }

        /// CALL opcode (0xf1) - Message-call into an account.
        /// Stack: [gas, address, value, input_offset, input_size, output_offset, output_size] → [success]
        /// Native register-ABI fast path for zero-value calls to cached contracts (including
        /// in-capacity memory expansion such as fresh proxy/diamond frames).
        pub fn call(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime !N.traced and !FrameType.gas_checks_disabled and FrameType.Memory.is_flat and
                fork_gas.hasAllButOne64th(hardfork) and
                @hasDecl(@TypeOf(self.getEvm().database.*), "cachedCode") and
                @hasDecl(FrameType.Evm, "executeNestedCallCode"))
            fast: {
                const base: [*]WordType = self.stack.buf_ptr + FrameType.Stack.stack_capacity;
                if (@intFromPtr(sp) + 6 * @sizeOf(WordType) >= @intFromPtr(base)) break :fast;
                if (sp[2] != 0) break :fast;
                const evm = self.getEvm();
                if (!evm.canSkipStaticSnapshot() or evm.host_failure != null or
                    evm.depth > FrameType.Evm.max_call_depth_const) break :fast;
                const in_off = sp[3];
                const in_size = sp[4];
                const out_off = sp[5];
                const out_size = sp[6];
                const fm = prepareFastCallMemory(self, in_off, in_size, out_off, out_size) orelse break :fast;
                const addr = address_utils.fromWord(WordType, sp[1]);
                if (isZeroHighAddressBytes(addr)) {
                    if (comptime @hasDecl(FrameType.Evm, "isFastBuiltinPrecompile")) {
                        if (evm.depth < FrameType.Evm.max_call_depth_const and evm.isFastBuiltinPrecompile(addr)) {
                            var rem_gas = gas;
                            if (fm.mem_cost > 0) {
                                rem_gas = verified_ops.chargeGasChecked(FrameType.GasType, rem_gas, fm.mem_cost) orelse {
                                    @branchHint(.cold);
                                    const s = N.StackView.init(sp, t0, t1, t2, t3);
                                    return N.exit(self, .CALL, s, gas, .out_of_gas);
                                };
                                _ = self.memory.growWithinCapacityZeroed(fm.max_end);
                            }
                            const available: u64 = @intCast(rem_gas);
                            const requested: u64 = if ((t1 | t2 | t3) != 0) std.math.maxInt(u64) else t0;
                            const forwarded = @min(requested, available - available / 64);
                            const in_buf: []const u8 = if (fm.in_end == 0) &.{} else self.memory.flat.data[@intCast(in_off)..fm.in_end];
                            const out_buf: []u8 = if (fm.out_end == 0) &.{} else self.memory.flat.data[@intCast(out_off)..fm.out_end];
                            const outcome = evm.executeFastBuiltinPrecompile(addr, in_buf, forwarded, out_buf);
                            rem_gas = rem_gas - @as(FrameType.GasType, @intCast(forwarded)) + @as(FrameType.GasType, @intCast(outcome.gas_left));
                            const next = cursor + 1;
                            return @call(
                                handler_abi.tail_mod,
                                next[0].opcode_handler,
                                .{ self, next, sp + 6, rem_gas, @as(u64, @intFromBool(outcome.success)), 0, 0, 0 },
                            );
                        }
                    }
                    if (isActiveBuiltinPrecompile(addr)) break :fast;
                }
                const hit = evm.database.cachedCode(addr.bytes) orelse break :fast;
                const access_cost = evm.accessNonPrecompileAddress(addr) catch {
                    @branchHint(.cold);
                    const s = N.StackView.init(sp, t0, t1, t2, t3);
                    return N.exit(self, .CALL, s, gas, .allocation_error);
                };
                const extra_gas = verified_ops.saturatingGasSum(access_cost -| fork_gas.warm_access_cost, fm.mem_cost);
                var rem_gas = gas;
                if (extra_gas > 0) {
                    rem_gas = verified_ops.chargeGasChecked(FrameType.GasType, rem_gas, extra_gas) orelse {
                        @branchHint(.cold);
                        const s = N.StackView.init(sp, t0, t1, t2, t3);
                        return N.exit(self, .CALL, s, gas, .out_of_gas);
                    };
                }
                if (fm.max_end > self.memory.flat.len) {
                    _ = self.memory.growWithinCapacityZeroed(fm.max_end);
                }
                const available: u64 = @intCast(rem_gas);
                const requested: u64 = if ((t1 | t2 | t3) != 0) std.math.maxInt(u64) else t0;
                const forwarded = @min(requested, available - available / 64);
                rem_gas -= @intCast(forwarded);
                const in_buf: []const u8 = if (fm.in_end == 0) &.{} else self.memory.flat.data[@intCast(in_off)..fm.in_end];
                const out_buf: []u8 = if (fm.out_end == 0) &.{} else self.memory.flat.data[@intCast(out_off)..fm.out_end];
                const outcome = evm.executeNestedCallCode(
                    self.contract_address,
                    addr,
                    hit.hash,
                    hit.bytes,
                    in_buf,
                    forwarded,
                    out_buf,
                );
                rem_gas += @intCast(outcome.gas_left);
                const next = cursor + 1;
                return @call(
                    handler_abi.tail_mod,
                    next[0].opcode_handler,
                    .{ self, next, sp + 6, rem_gas, @as(u64, @intFromBool(outcome.success)), 0, 0, 0 },
                );
            }
            return @call(handler_abi.tail_mod, N.outlined(call_general_handler), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// CALLCODE opcode (0xf2) - Message-call with alternative account's code but current context.
        /// Stack: [gas, address, value, input_offset, input_size, output_offset, output_size] → [success]
        pub fn callcode(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            return callFamily(self, cursor, .callcode);
        }

        const call_general_handler = handler_abi.wrap(FrameType, call_general);
        const delegatecall_general_handler = handler_abi.wrap(FrameType, delegatecall_general);
        const staticcall_general_handler = handler_abi.wrap(FrameType, staticcall_general);
        const return_general_handler = handler_abi.wrap(FrameType, return_general);
        const revert_general_handler = handler_abi.wrap(FrameType, revert_general);

        fn delegatecall_general(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
        ) Error![*]const FrameType.Dispatch.Item {
            return callFamily(self, cursor, .delegatecall);
        }

        /// DELEGATECALL opcode (0xf4) - Message-call with alternative account's code, keeping sender and value.
        /// Stack: [gas, address, input_offset, input_size, output_offset, output_size] → [success]
        /// Native register-ABI fast path for warm cached contracts (including in-capacity memory
        /// expansion) and empty non-precompile targets.
        pub fn delegatecall(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime !N.traced and !FrameType.gas_checks_disabled and FrameType.Memory.is_flat and
                fork_gas.hasAllButOne64th(hardfork) and
                @hasDecl(@TypeOf(self.getEvm().database.*), "cachedCode"))
            fast: {
                const base: [*]WordType = self.stack.buf_ptr + FrameType.Stack.stack_capacity;
                if (@intFromPtr(sp) + 5 * @sizeOf(WordType) >= @intFromPtr(base)) break :fast;
                const evm = self.getEvm();
                if (!evm.canSkipStaticSnapshot() or evm.host_failure != null or
                    evm.depth > FrameType.Evm.max_call_depth_const) break :fast;
                const in_off = sp[2];
                const in_size = sp[3];
                const out_off = sp[4];
                const out_size = sp[5];
                const fm = prepareFastCallMemory(self, in_off, in_size, out_off, out_size) orelse break :fast;
                const addr = address_utils.fromWord(WordType, sp[1]);
                if (isZeroHighAddressBytes(addr)) {
                    if (comptime @hasDecl(FrameType.Evm, "isFastBuiltinPrecompile")) {
                        if (evm.depth < FrameType.Evm.max_call_depth_const and evm.isFastBuiltinPrecompile(addr)) {
                            var rem_gas = gas;
                            if (fm.mem_cost > 0) {
                                rem_gas = verified_ops.chargeGasChecked(FrameType.GasType, rem_gas, fm.mem_cost) orelse {
                                    @branchHint(.cold);
                                    const s = N.StackView.init(sp, t0, t1, t2, t3);
                                    return N.exit(self, .DELEGATECALL, s, gas, .out_of_gas);
                                };
                                _ = self.memory.growWithinCapacityZeroed(fm.max_end);
                            }
                            const available: u64 = @intCast(rem_gas);
                            const requested: u64 = if ((t1 | t2 | t3) != 0) std.math.maxInt(u64) else t0;
                            const forwarded = @min(requested, available - available / 64);
                            const in_buf: []const u8 = if (fm.in_end == 0) &.{} else self.memory.flat.data[@intCast(in_off)..fm.in_end];
                            const out_buf: []u8 = if (fm.out_end == 0) &.{} else self.memory.flat.data[@intCast(out_off)..fm.out_end];
                            const outcome = evm.executeFastBuiltinPrecompile(addr, in_buf, forwarded, out_buf);
                            rem_gas = rem_gas - @as(FrameType.GasType, @intCast(forwarded)) + @as(FrameType.GasType, @intCast(outcome.gas_left));
                            const next = cursor + 1;
                            return @call(
                                handler_abi.tail_mod,
                                next[0].opcode_handler,
                                .{ self, next, sp + 5, rem_gas, @as(u64, @intFromBool(outcome.success)), 0, 0, 0 },
                            );
                        }
                    }
                    if (isActiveBuiltinPrecompile(addr)) break :fast;
                }
                if (comptime @hasDecl(FrameType.Evm, "executeNestedDelegateCode")) {
                    if (evm.database.cachedCode(addr.bytes)) |hit| {
                        const access_cost = evm.accessNonPrecompileAddress(addr) catch {
                            @branchHint(.cold);
                            const s = N.StackView.init(sp, t0, t1, t2, t3);
                            return N.exit(self, .DELEGATECALL, s, gas, .allocation_error);
                        };
                        const extra_gas = verified_ops.saturatingGasSum(access_cost -| fork_gas.warm_access_cost, fm.mem_cost);
                        var rem_gas = gas;
                        if (extra_gas > 0) {
                            rem_gas = verified_ops.chargeGasChecked(FrameType.GasType, rem_gas, extra_gas) orelse {
                                @branchHint(.cold);
                                const s = N.StackView.init(sp, t0, t1, t2, t3);
                                return N.exit(self, .DELEGATECALL, s, gas, .out_of_gas);
                            };
                        }
                        if (fm.max_end > self.memory.flat.len) {
                            _ = self.memory.growWithinCapacityZeroed(fm.max_end);
                        }
                        const available: u64 = @intCast(rem_gas);
                        const requested: u64 = if ((t1 | t2 | t3) != 0) std.math.maxInt(u64) else t0;
                        const forwarded = @min(requested, available - available / 64);
                        rem_gas -= @intCast(forwarded);
                        const in_buf: []const u8 = if (fm.in_end == 0) &.{} else self.memory.flat.data[@intCast(in_off)..fm.in_end];
                        const out_buf: []u8 = if (fm.out_end == 0) &.{} else self.memory.flat.data[@intCast(out_off)..fm.out_end];
                        const outcome = evm.executeNestedDelegateCode(
                            self.caller,
                            self.contract_address,
                            addr,
                            self.value,
                            hit.hash,
                            hit.bytes,
                            in_buf,
                            forwarded,
                            out_buf,
                        );
                        rem_gas += @intCast(outcome.gas_left);
                        const next = cursor + 1;
                        return @call(
                            handler_abi.tail_mod,
                            next[0].opcode_handler,
                            .{ self, next, sp + 5, rem_gas, @as(u64, @intFromBool(outcome.success)), 0, 0, 0 },
                        );
                    }
                }
                if (comptime !hardfork.isAtLeast(.PRAGUE)) break :fast;
                if (sp[3] != 0 or sp[5] != 0) break :fast;
                const acc = evm.database.get_account(addr.bytes) catch break :fast;
                if (acc) |existing| {
                    if (existing.has_code() or existing.get_effective_code_address() != null) break :fast;
                }
                const access_cost = evm.accessNonPrecompileAddress(addr) catch {
                    @branchHint(.cold);
                    const s = N.StackView.init(sp, t0, t1, t2, t3);
                    return N.exit(self, .DELEGATECALL, s, gas, .allocation_error);
                };
                const extra_gas = access_cost -| fork_gas.warm_access_cost;
                var rem_gas = gas;
                if (extra_gas > 0) {
                    rem_gas = verified_ops.chargeGasChecked(FrameType.GasType, rem_gas, extra_gas) orelse {
                        @branchHint(.cold);
                        const s = N.StackView.init(sp, t0, t1, t2, t3);
                        return N.exit(self, .DELEGATECALL, s, gas, .out_of_gas);
                    };
                }
                evm.clear_return_data();
                const next = cursor + 1;
                return @call(
                    handler_abi.tail_mod,
                    next[0].opcode_handler,
                    .{ self, next, sp + 5, rem_gas, 1, 0, 0, 0 },
                );
            }
            return @call(
                handler_abi.tail_mod,
                N.outlined(delegatecall_general_handler),
                .{ self, cursor, sp, gas, t0, t1, t2, t3 },
            );
        }

        fn staticcall_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            return callFamily(self, cursor, .staticcall);
        }

        /// STATICCALL opcode (0xfa) - Static message-call into an account.
        /// Stack: [gas, address, input_offset, input_size, output_offset, output_size] → [success]
        /// Native register-ABI fast path for calls to cached contracts (including in-capacity
        /// memory expansion such as fresh proxy/diamond frames).
        pub fn staticcall(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime !N.traced and !FrameType.gas_checks_disabled and FrameType.Memory.is_flat and
                fork_gas.hasAllButOne64th(hardfork) and
                @hasDecl(@TypeOf(self.getEvm().database.*), "cachedCode") and
                @hasDecl(FrameType.Evm, "executeNestedStaticCode"))
            fast: {
                const base: [*]WordType = self.stack.buf_ptr + FrameType.Stack.stack_capacity;
                if (@intFromPtr(sp) + 5 * @sizeOf(WordType) >= @intFromPtr(base)) break :fast;
                const evm = self.getEvm();
                if (!evm.canSkipStaticSnapshot() or evm.host_failure != null or
                    evm.depth > FrameType.Evm.max_call_depth_const) break :fast;
                const in_off = sp[2];
                const in_size = sp[3];
                const out_off = sp[4];
                const out_size = sp[5];
                const fm = prepareFastCallMemory(self, in_off, in_size, out_off, out_size) orelse break :fast;
                const addr = address_utils.fromWord(WordType, sp[1]);
                if (isZeroHighAddressBytes(addr)) {
                    if (comptime @hasDecl(FrameType.Evm, "isFastBuiltinPrecompile")) {
                        if (evm.depth < FrameType.Evm.max_call_depth_const and evm.isFastBuiltinPrecompile(addr)) {
                            var rem_gas = gas;
                            if (fm.mem_cost > 0) {
                                rem_gas = verified_ops.chargeGasChecked(FrameType.GasType, rem_gas, fm.mem_cost) orelse {
                                    @branchHint(.cold);
                                    const s = N.StackView.init(sp, t0, t1, t2, t3);
                                    return N.exit(self, .STATICCALL, s, gas, .out_of_gas);
                                };
                                _ = self.memory.growWithinCapacityZeroed(fm.max_end);
                            }
                            const available: u64 = @intCast(rem_gas);
                            const requested: u64 = if ((t1 | t2 | t3) != 0) std.math.maxInt(u64) else t0;
                            const forwarded = @min(requested, available - available / 64);
                            const in_buf: []const u8 = if (fm.in_end == 0) &.{} else self.memory.flat.data[@intCast(in_off)..fm.in_end];
                            const out_buf: []u8 = if (fm.out_end == 0) &.{} else self.memory.flat.data[@intCast(out_off)..fm.out_end];
                            const outcome = evm.executeFastBuiltinPrecompile(addr, in_buf, forwarded, out_buf);
                            rem_gas = rem_gas - @as(FrameType.GasType, @intCast(forwarded)) + @as(FrameType.GasType, @intCast(outcome.gas_left));
                            const next = cursor + 1;
                            return @call(
                                handler_abi.tail_mod,
                                next[0].opcode_handler,
                                .{ self, next, sp + 5, rem_gas, @as(u64, @intFromBool(outcome.success)), 0, 0, 0 },
                            );
                        }
                    }
                    if (isActiveBuiltinPrecompile(addr)) break :fast;
                }
                const hit = evm.database.cachedCode(addr.bytes) orelse break :fast;
                const access_cost = evm.accessNonPrecompileAddress(addr) catch {
                    @branchHint(.cold);
                    const s = N.StackView.init(sp, t0, t1, t2, t3);
                    return N.exit(self, .STATICCALL, s, gas, .allocation_error);
                };
                const extra_gas = verified_ops.saturatingGasSum(access_cost -| fork_gas.warm_access_cost, fm.mem_cost);
                var rem_gas = gas;
                if (extra_gas > 0) {
                    rem_gas = verified_ops.chargeGasChecked(FrameType.GasType, rem_gas, extra_gas) orelse {
                        @branchHint(.cold);
                        const s = N.StackView.init(sp, t0, t1, t2, t3);
                        return N.exit(self, .STATICCALL, s, gas, .out_of_gas);
                    };
                }
                if (fm.max_end > self.memory.flat.len) {
                    _ = self.memory.growWithinCapacityZeroed(fm.max_end);
                }
                const available: u64 = @intCast(rem_gas);
                const requested: u64 = if ((t1 | t2 | t3) != 0) std.math.maxInt(u64) else t0;
                const forwarded = @min(requested, available - available / 64);
                rem_gas -= @intCast(forwarded);
                const in_buf: []const u8 = if (fm.in_end == 0) &.{} else self.memory.flat.data[@intCast(in_off)..fm.in_end];
                const out_buf: []u8 = if (fm.out_end == 0) &.{} else self.memory.flat.data[@intCast(out_off)..fm.out_end];
                const outcome = evm.executeNestedStaticCode(
                    self.contract_address,
                    addr,
                    hit.hash,
                    hit.bytes,
                    in_buf,
                    forwarded,
                    out_buf,
                );
                rem_gas += @intCast(outcome.gas_left);
                const next = cursor + 1;
                return @call(
                    handler_abi.tail_mod,
                    next[0].opcode_handler,
                    .{ self, next, sp + 5, rem_gas, @as(u64, @intFromBool(outcome.success)), 0, 0, 0 },
                );
            }
            return @call(handler_abi.tail_mod, N.outlined(staticcall_general_handler), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// CREATE and CREATE2 (execution-specs `vm/instructions/system.py`).
        ///
        /// The opcode's whole charge is dynamic: memory expansion, CreateGas, the
        /// EIP-3860 init code word cost (Shanghai+) and, for CREATE2, the hash cost. A
        /// frame that cannot pay it, that runs in a static context, or whose init code
        /// exceeds the EIP-3860 limit halts exceptionally. It does not push 0 and go on.
        fn createFamily(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            comptime is_create2: bool,
        ) Error![*]const FrameType.Dispatch.Item {
            const opcode: Dispatch.UnifiedOpcode = comptime if (is_create2) .CREATE2 else .CREATE;

            self.beforeInstruction(opcode, cursor);
            (&self.getEvm().tracer).assert(
                self.stack.size() >= (if (is_create2) 4 else 3),
                "CREATE-family opcode requires its stack arguments",
            );

            const value = self.stack.pop_unsafe();
            const offset = self.stack.pop_unsafe();
            const size = self.stack.pop_unsafe();
            const salt: WordType = if (is_create2) self.stack.pop_unsafe() else 0;

            const evm = self.getEvm();

            // Memory for the init code is charged like any other memory access. A
            // zero-size init code touches no memory, whatever the offset.
            const memory_end = memoryEnd(offset, size) orelse {
                self.afterComplete(opcode);
                return Error.OutOfGas;
            };
            const memory_cost: u64 = if (memory_end > 0) self.memory.get_expansion_cost(memory_end) else 0;
            if (!chargeGas(self, memory_cost)) {
                self.afterComplete(opcode);
                return Error.OutOfGas;
            }

            // EIP-3860 (Shanghai+): init code longer than max_initcode_size is an out-of-gas halt
            // of the creating frame.
            const init_code_len: u64 = @intCast(size);
            if (comptime hardfork.isAtLeast(.SHANGHAI)) {
                if (init_code_len > FrameType.config.max_initcode_size) {
                    self.afterComplete(opcode);
                    return Error.OutOfGas;
                }
            }

            // CreateGas, the init code word cost and the CREATE2 hash cost are deducted by
            // Evm.executeCreate / executeCreate2 from the gas passed in. The frame must be
            // able to pay them, otherwise it halts out of gas here.
            const words: u64 = (init_code_len + 31) / 32;
            var overhead: u64 = GasConstants.CreateGas;
            if (comptime hardfork.isAtLeast(.SHANGHAI)) overhead +|= words *| GasConstants.InitcodeWordGas;
            if (is_create2) overhead +|= words *| GasConstants.Keccak256WordGas;
            const available: u64 = @intCast(self.gas_remaining);
            if (available < overhead) {
                self.afterComplete(opcode);
                return Error.OutOfGas;
            }

            // EIP-214: creation in a static context is an exceptional halt.
            if (evm.is_static_context()) {
                self.afterComplete(opcode);
                return Error.WriteProtection;
            }

            // Chains that forbid creation from code running as an EIP-7702 delegated
            // account (Monad `can_create_inside_delegated` is false) halt the frame.
            if (comptime forbid_create_in_delegated) {
                const executing = evm.database.get_account(self.contract_address.bytes) catch {
                    self.afterComplete(opcode);
                    return Error.AllocationError;
                };
                if (executing) |account| {
                    if (account.get_effective_code_address() != null) {
                        self.afterComplete(opcode);
                        return Error.WriteProtection;
                    }
                }
            }

            var init_code: []const u8 = &.{};
            if (memory_end > 0) {
                self.memory.ensure_capacity(evm.getCallArenaAllocator(), memory_end) catch |err| {
                    self.afterComplete(opcode);
                    return FrameType.memoryHalt(err);
                };
                init_code = self.memory.get_slice(@intCast(offset), @intCast(size)) catch {
                    self.afterComplete(opcode);
                    return Error.OutOfBounds;
                };
            }

            const params: CallParams = if (is_create2) .{ .create2 = .{
                .caller = self.contract_address,
                .value = value,
                .init_code = init_code,
                .salt = salt,
                .gas = available,
            } } else .{ .create = .{
                .caller = self.contract_address,
                .value = value,
                .init_code = init_code,
                .gas = available,
            } };

            // The result's output lives in the call arena; only the trace owns memory.
            // Evm.inner_call maintains the EIP-211 return data buffer.
            var result = evm.inner_call(params);
            defer if (result.trace) |*trace| trace.deinit();

            self.gas_remaining = std.math.cast(FrameType.GasType, result.gas_left) orelse {
                self.afterComplete(opcode);
                return Error.GasOverflow;
            };

            // Push created contract address or 0 on failure
            (&evm.tracer).assert(
                self.stack.size() < @TypeOf(self.stack).stack_capacity,
                "Stack must have space for push",
            );
            if (result.success and result.created_address != null) {
                self.stack.push_unsafe(address_utils.toWord(WordType, result.created_address.?));
            } else {
                self.stack.push_unsafe(0);
            }
            return dispatch_next.nextInstruction(FrameType, self, cursor, opcode);
        }

        /// CREATE opcode (0xf0) - Create a new account with associated code.
        /// Stack: [value, offset, size] → [address]
        pub fn create(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            return createFamily(self, cursor, false);
        }

        /// CREATE2 opcode (0xf5) - Create a new account with deterministic address.
        /// Stack: [value, offset, size, salt] → [address]
        pub fn create2(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            return createFamily(self, cursor, true);
        }

        /// Pop `[offset, size]` and copy that memory range into the call arena as the
        /// frame's output, charging memory expansion. Shared by RETURN and REVERT.
        /// The caller has checked that the stack holds two items.
        fn captureHaltOutput(self: *FrameType) Error!void {
            const offset = self.stack.pop_unsafe(); // Top of stack
            const size = self.stack.pop_unsafe(); // Second from top

            // A zero-size range neither touches nor expands memory, so the offset is
            // ignored (execution-specs `calculate_gas_extend_memory` skips size 0).
            if (size == 0) {
                self.output_data = &.{};
                return;
            }

            const limit = FrameType.Memory.MEMORY_LIMIT;
            if (offset > std.math.maxInt(usize) or size > std.math.maxInt(usize)) return Error.OutOfBounds;
            const offset_usize = @as(usize, @intCast(offset));
            const size_usize = @as(usize, @intCast(size));
            const memory_end = std.math.add(usize, offset_usize, size_usize) catch return Error.OutOfBounds;
            // Every value must lie within the configured memory limit.
            if (offset_usize > limit or size_usize > limit or memory_end > limit) return Error.OutOfBounds;

            const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(memory_end)));
            if (!chargeGas(self, memory_expansion_cost)) return Error.OutOfGas;

            // memory_end is within MEMORY_LIMIT, so it fits in u32. A host that cannot
            // grow the memory has failed; that is not an out-of-bounds halt.
            const arena = self.getEvm().getCallArenaAllocator();
            self.memory.ensure_capacity(arena, @as(u32, @intCast(memory_end))) catch |err| {
                return FrameType.memoryHalt(err);
            };

            // Point `output_data` directly at frame memory (still alive until the host
            // finishes `execute_frame` and copies it out), avoiding a call-arena copy.
            const range = self.memory.get_slice(
                @as(u32, @intCast(offset_usize)),
                @as(u32, @intCast(size_usize)),
            ) catch {
                return Error.OutOfBounds;
            };
            self.output_data = range;
        }

        fn return_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.RETURN, cursor);
            if (self.stack.size() < 2) {
                self.afterComplete(.RETURN);
                return Error.StackUnderflow;
            }
            const halt: Error = if (captureHaltOutput(self)) |_| Error.Return else |err| err;
            self.afterComplete(.RETURN);
            return halt;
        }

        fn revert_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.REVERT, cursor);
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 2, "REVERT requires 2 stack items");
            }
            const halt: Error = if (captureHaltOutput(self)) |_| Error.REVERT else |err| err;
            self.afterComplete(.REVERT);
            return halt;
        }

        inline fn haltFast(
            self: *FrameType,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
            comptime exit_code: handler_abi.ExitCode,
        ) ?handler_abi.ExitCode {
            if (comptime N.traced or !FrameType.Memory.is_flat) return null;
            const base: [*]WordType = self.stack.buf_ptr + FrameType.Stack.stack_capacity;
            if (@intFromPtr(sp) + @sizeOf(WordType) >= @intFromPtr(base)) return null;
            const size = sp[1];
            if (size == 0) {
                self.output_data = &.{};
                self.stack.stack_ptr = sp + 2;
                self.gas_remaining = gas;
                return exit_code;
            }
            if ((t1 | t2 | t3) != 0) return null;
            const mem_len = self.memory.flat.len;
            if (t0 > mem_len or size > mem_len) return null;
            const off: usize = @intCast(t0);
            const sz: usize = @intCast(size);
            if (sz > mem_len - off) return null;
            self.output_data = self.memory.flat.data[off .. off + sz];
            self.stack.stack_ptr = sp + 2;
            self.gas_remaining = gas;
            return exit_code;
        }

        /// RETURN opcode (0xf3) - Halt execution returning output data.
        /// Stack: [offset, size] → []
        pub fn @"return"(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (haltFast(self, sp, gas, t0, t1, t2, t3, .@"return")) |code| return code;
            return @call(handler_abi.tail_mod, N.outlined(return_general_handler), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// REVERT opcode (0xfd) - Halt execution reverting state changes.
        /// Stack: [offset, size] → []
        pub fn revert(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (haltFast(self, sp, gas, t0, t1, t2, t3, .revert)) |code| return code;
            return @call(handler_abi.tail_mod, N.outlined(revert_general_handler), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// SELFDESTRUCT opcode (0xff) - Halt execution and mark account for later deletion.
        /// Stack: [recipient] → []
        /// EIP-214: STATICCALL prevents SELFDESTRUCT via null self_destruct and static host
        pub fn selfdestruct(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.SELFDESTRUCT, cursor);
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 1, "SELFDESTRUCT requires 1 stack item");
            }
            const recipient_u256 = self.stack.pop_unsafe();
            const recipient = address_utils.fromWord(WordType, recipient_u256);
            const evm = self.getEvm();
            if (evm.is_static_context()) {
                self.afterComplete(.SELFDESTRUCT);
                return Error.WriteProtection;
            }

            // The flat price (0 before Tangerine Whistle, 5000 after) is static gas. The
            // dynamic part follows execution-specs `selfdestruct`.
            var extra_gas: u64 = 0;

            // EIP-2929 (Berlin+): a cold beneficiary costs the full cold access price.
            // SELFDESTRUCT has no warm access charge.
            const access_cost = evm.access_address(recipient) catch {
                self.afterComplete(.SELFDESTRUCT);
                return Error.AllocationError;
            };
            if (comptime fork_gas.hasAccessLists(hardfork)) {
                if (access_cost > fork_gas.warm_access_cost) extra_gas += cold_account_access_cost;
            }

            var sd_state_gas: u64 = 0;
            // New-account surcharge (EIP-150), restricted by EIP-161 to a dead beneficiary
            // that actually receives a balance. On Amsterdam+ (EIP-8037) charged as state gas.
            if (comptime hardfork.isAtLeast(.TANGERINE_WHISTLE)) {
                const charge_new_account = if (comptime fork_gas.newAccountNeedsValue(hardfork)) blk: {
                    const balance = evm.database.get_balance(self.contract_address.bytes) catch {
                        self.afterComplete(.SELFDESTRUCT);
                        return Error.AllocationError;
                    };
                    const dead = isDeadAccount(self, recipient) catch |err| {
                        self.afterComplete(.SELFDESTRUCT);
                        return err;
                    };
                    break :blk balance != 0 and dead;
                } else !evm.database.account_exists(recipient.bytes);
                if (charge_new_account) {
                    if (comptime hardfork.isAtLeast(.AMSTERDAM) and @hasDecl(FrameType.Evm, "chargeStateGasSigned")) {
                        sd_state_gas = fork_gas.eip8037_new_account_state_gas;
                    } else {
                        extra_gas +|= fork_gas.new_account_gas;
                    }
                }
            }

            if (!chargeGas(self, extra_gas)) {
                self.afterComplete(.SELFDESTRUCT);
                return Error.OutOfGas;
            }
            if (comptime hardfork.isAtLeast(.AMSTERDAM) and @hasDecl(FrameType.Evm, "chargeStateGasSigned")) {
                if (sd_state_gas > 0 and !evm.chargeStateGasSigned(FrameType.GasType, sd_state_gas, &self.gas_remaining)) {
                    self.afterComplete(.SELFDESTRUCT);
                    return Error.OutOfGas;
                }
            }

            // Refund (removed by EIP-3529 in London): once per destroyed contract.
            const refund = comptime fork_gas.selfdestructRefund(hardfork);
            if (comptime @hasDecl(@TypeOf(evm.database.*), "evmc_selfdestruct")) {
                if (evm.database.evmc_selfdestruct(self.contract_address.bytes, recipient.bytes)) |first_reg| {
                    if (refund > 0 and first_reg) evm.database.evmc_add_refund(@intCast(refund));
                    self.afterComplete(.SELFDESTRUCT);
                    return Error.SelfDestruct;
                }
            }
            const first_destruction = !evm.self_destruct.is_marked_for_destruction(self.contract_address);

            evm.mark_for_destruction(self.contract_address, recipient) catch |err| switch (err) {
                error.StaticCallViolation => {
                    self.afterComplete(.SELFDESTRUCT);
                    return Error.WriteProtection;
                },
                // The transaction's own doing: the beneficiary cannot hold the sum.
                // The frame halts. It is not a failure of the host, which is what
                // `AllocationError` below reports.
                error.BalanceOverflow => {
                    @branchHint(.cold);
                    self.afterComplete(.SELFDESTRUCT);
                    return Error.InvalidAmount;
                },
                else => {
                    @branchHint(.unlikely);
                    log.debug("SELFDESTRUCT failed with error: {}", .{err});
                    self.afterComplete(.SELFDESTRUCT);
                    return Error.AllocationError;
                },
            };
            if (refund > 0 and first_destruction) evm.add_gas_refund(refund);

            // According to EIP-6780 (Cancun hardfork), SELFDESTRUCT only actually destroys
            // the contract if it was created in the same transaction. This is handled by the host.
            // SELFDESTRUCT always stops execution
            self.afterComplete(.SELFDESTRUCT);
            return Error.SelfDestruct;
        }

        /// STOP opcode (0x00) - Halt execution.
        /// Stack: [] → []
        ///
        /// Written against the register ABI: STOP does no host work, so it only writes
        /// the live stack pointer and gas back to the frame and returns its exit code.
        /// EIP-3529 gas refund is applied at the transaction level in evm.zig, not
        /// within individual frames.
        pub fn stop(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .STOP, cursor, s, gas);
            return N.exit(self, .STOP, s, gas, .stop);
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const TestEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });
const test_address_utils = @import("address_utils.zig");

fn testAddress(tag: u8) Address {
    return .{ .bytes = [_]u8{tag} ++ @as([19]u8, @splat(0)) };
}

fn wordAddress(value: u256) Address {
    return test_address_utils.fromWord(u256, value);
}

fn hexAddress(hex: []const u8) !Address {
    var bytes: [20]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, hex);
    return .{ .bytes = bytes };
}

const test_caller = testAddress(0x10);
const test_contract = testAddress(0x20);
const test_other = testAddress(0x30);
const test_library = testAddress(0x50);
const test_gas: u64 = 1_000_000;
const max_u256 = std.math.maxInt(u256);
/// Memory offsets of the call report appended by `TestProgram.report`.
const report_flag = 0x200;
const report_size = 0x220;
const report_data = 0x240;

/// Test-only bytecode builder. Pushes use the narrowest PUSHn (every PUSHn costs 3 gas).
const TestProgram = struct {
    code: [16384]u8 = undefined,
    len: usize = 0,

    const CallArgs = struct {
        /// Null forwards all gas with the GAS opcode.
        gas: ?u256 = null,
        to: Address,
        value: u256 = 0,
        in_offset: u256 = 0,
        in_size: u256 = 0,
        out_offset: u256 = 0,
        out_size: u256 = 0,
    };

    fn byte(self: *TestProgram, value: u8) !void {
        if (self.len == self.code.len) return error.ProgramTooLong;
        self.code[self.len] = value;
        self.len += 1;
    }

    fn op(self: *TestProgram, opcode: Opcode) !void {
        try self.byte(@backingInt(opcode));
    }

    fn push(self: *TestProgram, value: u256) !void {
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        var first: usize = 0;
        while (first < 31 and bytes[first] == 0) first += 1;
        try self.byte(@backingInt(Opcode.PUSH1) + @as(u8, @intCast(31 - first)));
        for (bytes[first..]) |b| try self.byte(b);
    }

    fn pushAddress(self: *TestProgram, address: Address) !void {
        try self.push(test_address_utils.toWord(u256, address));
    }

    /// Writes `data` to memory at `dest` with MSTOREs of 32-byte chunks; the last chunk is
    /// zero padded.
    fn storeBytes(self: *TestProgram, dest: u256, data: []const u8) !void {
        var start: usize = 0;
        while (start < data.len) : (start += 32) {
            var chunk: [32]u8 = @splat(0);
            const end = @min(start + 32, data.len);
            @memcpy(chunk[0 .. end - start], data[start..end]);
            try self.push(std.mem.readInt(u256, &chunk, .big));
            try self.push(dest + start);
            try self.op(.MSTORE);
        }
    }

    /// Ends execution with RETURN or REVERT of `data`.
    fn finishWith(self: *TestProgram, opcode: Opcode, data: []const u8) !void {
        try self.storeBytes(0, data);
        try self.push(data.len);
        try self.push(0);
        try self.op(opcode);
    }

    /// CALL, CALLCODE, DELEGATECALL or STATICCALL; leaves the success flag on the stack.
    fn callWith(self: *TestProgram, opcode: Opcode, args: CallArgs) !void {
        try self.callOperands(opcode, args);
        try self.op(opcode);
    }

    /// Pushes the operands of `opcode` for `args`, the gas operand on top.
    fn callOperands(self: *TestProgram, opcode: Opcode, args: CallArgs) !void {
        try self.push(args.out_size);
        try self.push(args.out_offset);
        try self.push(args.in_size);
        try self.push(args.in_offset);
        if (opcode == .CALL or opcode == .CALLCODE) try self.push(args.value);
        try self.pushAddress(args.to);
        if (args.gas) |gas| try self.push(gas) else try self.op(.GAS);
    }

    /// Appends code that returns the top `count` stack items, the top item first.
    fn returnTop(self: *TestProgram, count: u8) !void {
        for (0..count) |index| {
            try self.push(index * 32);
            try self.op(.MSTORE);
        }
        try self.push(@as(u256, count) * 32);
        try self.push(0);
        try self.op(.RETURN);
    }

    /// Consumes the call flag on the stack and returns memory [0, report_flag), the flag at
    /// `report_flag`, RETURNDATASIZE at `report_size` and the return data at `report_data`.
    fn report(self: *TestProgram) !void {
        try self.push(report_flag);
        try self.op(.MSTORE);
        try self.op(.RETURNDATASIZE);
        try self.push(report_size);
        try self.op(.MSTORE);
        try self.op(.RETURNDATASIZE);
        try self.push(0);
        try self.push(report_data);
        try self.op(.RETURNDATACOPY);
        try self.op(.RETURNDATASIZE);
        try self.push(report_data);
        try self.op(.ADD);
        try self.push(0);
        try self.op(.RETURN);
    }

    fn slice(self: *const TestProgram) []const u8 {
        return self.code[0..self.len];
    }
};

const Outcome = struct {
    result: TestEvm.CallResult,
    /// Gas charged to the transaction, including the 21000 intrinsic gas.
    gas_used: u64,

    fn wordAt(self: *const Outcome, offset: usize) !u256 {
        if (offset + 32 > self.result.output.len) return error.WordNotReturned;
        return std.mem.readInt(u256, self.result.output[offset..][0..32], .big);
    }

    /// The `index`-th returned word; word 0 is the item that was on top of the stack.
    fn word(self: *const Outcome, index: usize) !u256 {
        return self.wordAt(index * 32);
    }

    fn bytes(self: *const Outcome, offset: usize, len: usize) ![]const u8 {
        if (offset + len > self.result.output.len) return error.BytesNotReturned;
        return self.result.output[offset..][0..len];
    }

    /// The return data copied by `TestProgram.report`.
    fn returnData(self: *const Outcome) ![]const u8 {
        if (self.result.output.len < report_data) return error.BytesNotReturned;
        return self.result.output[report_data..];
    }

    /// An exceptional halt: neither success nor REVERT, and all gas consumed.
    fn halted(self: *const Outcome) bool {
        return !self.result.success and !self.result.reverted and self.result.gas_left == 0;
    }

    fn deinit(self: *Outcome) void {
        self.result.deinit(testing.allocator);
    }
};

/// Test-only state: a database with funded accounts and contracts, and transactions run
/// against it from `test_caller`.
const TestWorld = struct {
    db: TestEvm.Db,

    fn init() TestWorld {
        return .{ .db = TestEvm.Db.init(testing.allocator) };
    }

    fn deinit(self: *TestWorld) void {
        self.db.deinit();
    }

    /// A contract account with nonce 1 (EIP-161) holding `balance`.
    fn deploy(self: *TestWorld, address: Address, code: []const u8, balance: u256) !void {
        const code_hash = try self.db.set_code(code);
        try self.db.set_account(address.bytes, .{
            .balance = balance,
            .nonce = 1,
            .code_hash = code_hash,
            .storage_root = @as([32]u8, @splat(0)),
        });
    }

    fn fund(self: *TestWorld, address: Address, balance: u256) !void {
        try self.db.set_account(address.bytes, .{
            .balance = balance,
            .nonce = 0,
            .code_hash = @as([32]u8, @splat(0)),
            .storage_root = @as([32]u8, @splat(0)),
        });
    }

    fn balanceOf(self: *TestWorld, address: Address) !u256 {
        return self.db.get_balance(address.bytes);
    }

    fn nonceOf(self: *TestWorld, address: Address) !u64 {
        const account = (try self.db.get_account(address.bytes)) orelse return error.AccountMissing;
        return account.nonce;
    }

    fn run(self: *TestWorld, to: Address, value: u256, input: []const u8, gas: u64) !Outcome {
        var evm = try TestEvm.init(testing.allocator, &self.db, .{
            .number = 1,
            .timestamp = 1000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = primitives.ZERO_ADDRESS,
            .base_fee = 0,
            .prev_randao = @as([32]u8, @splat(0)),
        }, .{
            .gas_limit = gas,
            .coinbase = primitives.ZERO_ADDRESS,
            .chain_id = 1,
            .allow_gas_price_below_base_fee = true,
        }, 0, test_caller);
        defer evm.deinit();
        const result = evm.call(.{ .call = .{
            .caller = test_caller,
            .to = to,
            .value = value,
            .input = input,
            .gas = gas,
        } });
        return .{ .result = result, .gas_used = gas - result.gas_left };
    }

    /// Deploys `program` at `test_contract` and calls it without value or calldata.
    fn runProgram(self: *TestWorld, program: *const TestProgram) !Outcome {
        try self.deploy(test_contract, program.slice(), 0);
        return self.run(test_contract, 0, &.{}, test_gas);
    }
};

/// Deploys `program` in a fresh world and expects its transaction to halt exceptionally.
fn expectHalt(program: *const TestProgram) !void {
    var world = TestWorld.init();
    defer world.deinit();
    var outcome = try world.runProgram(program);
    defer outcome.deinit();
    try testing.expect(outcome.halted());
}

/// Runs `inner` (deployed at `test_other` with `balance`) as the target of a STATICCALL
/// from `test_contract` and returns the STATICCALL success flag.
fn staticCallFlag(world: *TestWorld, inner: *const TestProgram, balance: u256) !u256 {
    try world.deploy(test_other, inner.slice(), balance);
    var outer = TestProgram{};
    try outer.callWith(.STATICCALL, .{ .to = test_other });
    try outer.returnTop(1);
    var outcome = try world.runProgram(&outer);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    return outcome.word(0);
}

test "STOP opcode" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.op(.STOP);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(usize, 0), outcome.result.output.len);
    try testing.expectEqual(@as(u64, 21000), outcome.gas_used);
}

test "RETURN opcode - empty return" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.push(0);
    try program.push(0);
    try program.op(.RETURN);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(usize, 0), outcome.result.output.len);
    try testing.expectEqual(@as(u64, 21000 + 6), outcome.gas_used);
}

test "RETURN opcode - with data" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.finishWith(.RETURN, &.{ 0xDE, 0xAD, 0xBE, 0xEF });
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqualSlices(u8, &.{ 0xDE, 0xAD, 0xBE, 0xEF }, outcome.result.output);
}

test "RETURN opcode - 32 bytes with 0x42" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.push(0x42);
    try program.push(0);
    try program.op(.MSTORE);
    try program.push(32);
    try program.push(0);
    try program.op(.RETURN);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    var expected: [32]u8 = @splat(0);
    expected[31] = 0x42;
    try testing.expectEqualSlices(u8, &expected, outcome.result.output);
}

test "REVERT opcode - empty revert" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.push(0);
    try program.push(0);
    try program.op(.REVERT);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(!outcome.result.success);
    try testing.expect(outcome.result.reverted);
    try testing.expectEqual(@as(usize, 0), outcome.result.output.len);
    // REVERT returns the unused gas.
    try testing.expectEqual(@as(u64, 21000 + 6), outcome.gas_used);
}

test "REVERT opcode - with error data" {
    var world = TestWorld.init();
    defer world.deinit();
    const message = "Error: Insufficient balance";
    var program = TestProgram{};
    try program.finishWith(.REVERT, message);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.reverted);
    try testing.expectEqualSlices(u8, message, outcome.result.output);
}

test "SELFDESTRUCT opcode - normal execution" {
    var world = TestWorld.init();
    defer world.deinit();
    const recipient = wordAddress(0x1234);
    var program = TestProgram{};
    try program.pushAddress(recipient);
    try program.op(.SELFDESTRUCT);
    try world.deploy(test_contract, program.slice(), 1000);
    var outcome = try world.run(test_contract, 0, &.{}, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1000), try world.balanceOf(recipient));
    try testing.expectEqual(@as(u256, 0), try world.balanceOf(test_contract));
    // EIP-6780: a contract not created in this transaction keeps its code.
    try testing.expectEqualSlices(u8, program.slice(), try world.db.get_code_by_address(test_contract.bytes));
    // 5000 + 2600 (cold beneficiary) + 25000 (value sent to an account that does not exist).
    try testing.expectEqual(@as(u64, 21000 + 3 + 5000 + 2600 + 25000), outcome.gas_used);
}

test "SELFDESTRUCT opcode - static context error" {
    var world = TestWorld.init();
    defer world.deinit();
    const recipient = wordAddress(0x1234);
    var inner = TestProgram{};
    try inner.pushAddress(recipient);
    try inner.op(.SELFDESTRUCT);
    try testing.expectEqual(@as(u256, 0), try staticCallFlag(&world, &inner, 1000));
    try testing.expectEqual(@as(u256, 1000), try world.balanceOf(test_other));
    try testing.expectEqual(@as(u256, 0), try world.balanceOf(recipient));
}

test "CALL opcode - basic structure" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.callWith(.CALL, .{ .gas = 100000, .to = wordAddress(0x1234) });
    try program.report();
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
    try testing.expectEqual(@as(u256, 0), try outcome.wordAt(report_size));
}

test "CREATE opcode - static context error" {
    var world = TestWorld.init();
    defer world.deinit();
    var inner = TestProgram{};
    try inner.push(0);
    try inner.push(0);
    try inner.push(0);
    try inner.op(.CREATE);
    try inner.op(.STOP);
    try testing.expectEqual(@as(u256, 0), try staticCallFlag(&world, &inner, 0));
    try testing.expectEqual(@as(u64, 1), try world.nonceOf(test_other));
}

test "RETURN opcode - large data" {
    var world = TestWorld.init();
    defer world.deinit();
    var data: [1024]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i);
    var program = TestProgram{};
    try program.finishWith(.RETURN, &data);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqualSlices(u8, &data, outcome.result.output);
}

test "RETURN opcode - offset at memory boundary" {
    var world = TestWorld.init();
    defer world.deinit();
    const data = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    var program = TestProgram{};
    try program.storeBytes(100, &data);
    try program.push(data.len);
    try program.push(100);
    try program.op(.RETURN);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqualSlices(u8, &data, outcome.result.output);
}

test "RETURN opcode - out of bounds offset" {
    var program = TestProgram{};
    try program.push(32);
    try program.push(max_u256);
    try program.op(.RETURN);
    try expectHalt(&program);
}

test "RETURN opcode - out of bounds size" {
    var program = TestProgram{};
    try program.push(max_u256);
    try program.push(0);
    try program.op(.RETURN);
    try expectHalt(&program);
}

test "RETURN opcode - memory expansion" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.push(32);
    try program.push(10000);
    try program.op(.RETURN);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    const zeros: [32]u8 = @splat(0);
    try testing.expectEqualSlices(u8, &zeros, outcome.result.output);
    // 10032 bytes are 314 words: 3 * 314 + 314 * 314 / 512 = 1134.
    try testing.expectEqual(@as(u64, 21000 + 6 + 1134), outcome.gas_used);
}

test "REVERT opcode - patterns" {
    const patterns = [_][]const u8{
        "Error",
        "Panic(uint256)",
        "InsufficientBalance()",
        &[_]u8{ 0x08, 0xc3, 0x79, 0xa0 },
    };
    for (patterns) |pattern| {
        var world = TestWorld.init();
        defer world.deinit();
        var program = TestProgram{};
        try program.finishWith(.REVERT, pattern);
        var outcome = try world.runProgram(&program);
        defer outcome.deinit();
        try testing.expect(outcome.result.reverted);
        try testing.expectEqualSlices(u8, pattern, outcome.result.output);
    }
}

test "REVERT opcode - max size revert data" {
    var world = TestWorld.init();
    defer world.deinit();
    const data: [10240]u8 = @splat(0xFF);
    var program = TestProgram{};
    try program.finishWith(.REVERT, &data);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.reverted);
    try testing.expectEqualSlices(u8, &data, outcome.result.output);
}

test "SELFDESTRUCT opcode - to self" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.op(.ADDRESS);
    try program.op(.SELFDESTRUCT);
    try world.deploy(test_contract, program.slice(), 1000);
    var outcome = try world.run(test_contract, 0, &.{}, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // EIP-6780: an existing contract sending its balance to itself keeps balance and code.
    try testing.expectEqual(@as(u256, 1000), try world.balanceOf(test_contract));
    try testing.expectEqualSlices(u8, program.slice(), try world.db.get_code_by_address(test_contract.bytes));
}

test "SELFDESTRUCT opcode - to max address" {
    var world = TestWorld.init();
    defer world.deinit();
    const recipient = Address{ .bytes = @splat(0xFF) };
    var program = TestProgram{};
    try program.push(std.math.maxInt(u160));
    try program.op(.SELFDESTRUCT);
    try world.deploy(test_contract, program.slice(), 1000);
    var outcome = try world.run(test_contract, 0, &.{}, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1000), try world.balanceOf(recipient));
    try testing.expectEqual(@as(u256, 0), try world.balanceOf(test_contract));
}

test "SELFDESTRUCT opcode - contract created in the same transaction is deleted" {
    var world = TestWorld.init();
    defer world.deinit();
    const recipient = wordAddress(0x1234);
    // Init code: PUSH2 0x1234 SELFDESTRUCT.
    const init_code = [_]u8{ 0x61, 0x12, 0x34, 0xFF };
    var program = TestProgram{};
    try program.storeBytes(0, &init_code);
    try program.push(init_code.len);
    try program.push(0);
    try program.push(500);
    try program.op(.CREATE);
    try program.returnTop(1);
    try world.deploy(test_contract, program.slice(), 1000);
    var outcome = try world.run(test_contract, 0, &.{}, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // keccak256(rlp([test_contract, 1]))[12:]
    const created = try hexAddress("65c5a75a9a2ee647a8775ef5e154105b4be25b6f");
    try testing.expectEqual(test_address_utils.toWord(u256, created), try outcome.word(0));
    try testing.expectEqual(@as(u256, 500), try world.balanceOf(recipient));
    try testing.expectEqual(@as(u256, 500), try world.balanceOf(test_contract));
    try testing.expect((try world.db.get_account(created.bytes)) == null);
}

test "Address conversion - from_u256 edge cases" {
    try testing.expectEqual(primitives.ZERO_ADDRESS, test_address_utils.fromWord(u256, 0));
    const max_address = Address{ .bytes = @splat(0xFF) };
    try testing.expectEqual(max_address, test_address_utils.fromWord(u256, std.math.maxInt(u160)));
    // Only the low 160 bits are kept.
    const large: u256 = (@as(u256, 1) << 200) | 0x1234567890ABCDEF1234567890ABCDEF12345678;
    const expected = try hexAddress("1234567890abcdef1234567890abcdef12345678");
    try testing.expectEqual(expected, test_address_utils.fromWord(u256, large));
}

test "Address conversion - to_u256 edge cases" {
    try testing.expectEqual(@as(u256, 0), test_address_utils.toWord(u256, primitives.ZERO_ADDRESS));
    const max_address = Address{ .bytes = @splat(0xFF) };
    try testing.expectEqual(@as(u256, std.math.maxInt(u160)), test_address_utils.toWord(u256, max_address));
    const pattern = try hexAddress("1234567890abcdef1234567890abcdef12345678");
    const expected: u256 = 0x1234567890ABCDEF1234567890ABCDEF12345678;
    try testing.expectEqual(expected, test_address_utils.toWord(u256, pattern));
}

test "CALL opcode - with value in static context" {
    var world = TestWorld.init();
    defer world.deinit();
    const recipient = wordAddress(0x1234);
    var inner = TestProgram{};
    try inner.callWith(.CALL, .{ .gas = 100000, .to = recipient, .value = 1 });
    try inner.op(.STOP);
    try testing.expectEqual(@as(u256, 0), try staticCallFlag(&world, &inner, 10));
    try testing.expectEqual(@as(u256, 10), try world.balanceOf(test_other));
    try testing.expectEqual(@as(u256, 0), try world.balanceOf(recipient));
}

test "CALL opcode - zero value in static context" {
    var world = TestWorld.init();
    defer world.deinit();
    var inner = TestProgram{};
    try inner.callWith(.CALL, .{ .gas = 100000, .to = wordAddress(0x1234) });
    try inner.returnTop(1);
    try world.deploy(test_other, inner.slice(), 10);
    var outer = TestProgram{};
    try outer.callWith(.STATICCALL, .{ .to = test_other });
    try outer.report();
    var outcome = try world.runProgram(&outer);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
    try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_data));
}

test "CALL opcode - max gas" {
    // EIP-150 caps the forwarded gas at all but 1/64 of the remaining gas.
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.callWith(.CALL, .{ .gas = std.math.maxInt(u64), .to = wordAddress(0x1234) });
    try program.report();
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
}

test "CALL opcode - gas overflow" {
    // A gas operand above 64 bits is capped like any other (execution-specs
    // `max_message_call_gas`); the call proceeds.
    for ([_]u256{ @as(u256, std.math.maxInt(u64)) + 1, max_u256 }) |gas| {
        var world = TestWorld.init();
        defer world.deinit();
        var program = TestProgram{};
        try program.callWith(.CALL, .{ .gas = gas, .to = wordAddress(0x1234) });
        try program.report();
        var outcome = try world.runProgram(&program);
        defer outcome.deinit();
        try testing.expect(outcome.result.success);
        try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
    }
}

test "CALL opcode - with input and output data" {
    var world = TestWorld.init();
    defer world.deinit();
    const input = "test input";
    const reply = "Hello World!";
    var callee = TestProgram{};
    try callee.push(0);
    try callee.op(.CALLDATALOAD);
    try callee.push(0);
    try callee.op(.SSTORE);
    try callee.op(.CALLDATASIZE);
    try callee.push(1);
    try callee.op(.SSTORE);
    try callee.finishWith(.RETURN, reply);
    try world.deploy(test_other, callee.slice(), 0);
    var program = TestProgram{};
    try program.storeBytes(0, input);
    try program.callWith(.CALL, .{ .to = test_other, .in_size = input.len, .out_offset = 100, .out_size = 32 });
    try program.report();
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
    try testing.expectEqual(@as(u256, reply.len), try outcome.wordAt(report_size));
    try testing.expectEqualSlices(u8, reply, try outcome.returnData());
    try testing.expectEqualSlices(u8, reply, try outcome.bytes(100, reply.len));
    const zeros: [32 - reply.len]u8 = @splat(0);
    try testing.expectEqualSlices(u8, &zeros, try outcome.bytes(100 + reply.len, zeros.len));
    var input_word: [32]u8 = @splat(0);
    @memcpy(input_word[0..input.len], input);
    const expected_word = std.mem.readInt(u256, &input_word, .big);
    try testing.expectEqual(expected_word, try world.db.get_storage(test_other.bytes, 0));
    try testing.expectEqual(@as(u256, input.len), try world.db.get_storage(test_other.bytes, 1));
}

test "CALL opcode - output size limiting" {
    var world = TestWorld.init();
    defer world.deinit();
    const reply = "Very long output data that exceeds requested size";
    var callee = TestProgram{};
    try callee.finishWith(.RETURN, reply);
    try world.deploy(test_other, callee.slice(), 0);
    var program = TestProgram{};
    try program.push(max_u256);
    try program.push(0);
    try program.op(.MSTORE);
    try program.callWith(.CALL, .{ .to = test_other, .out_size = 10 });
    try program.report();
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
    // RETURNDATASIZE sees the whole output; memory receives only the requested 10 bytes.
    try testing.expectEqual(@as(u256, reply.len), try outcome.wordAt(report_size));
    try testing.expectEqualSlices(u8, reply, try outcome.returnData());
    try testing.expectEqualSlices(u8, "Very long ", try outcome.bytes(0, 10));
    const untouched: [22]u8 = @splat(0xFF);
    try testing.expectEqualSlices(u8, &untouched, try outcome.bytes(10, 22));
}

test "CALL opcode - failed call" {
    var world = TestWorld.init();
    defer world.deinit();
    const reason = "Revert reason";
    var callee = TestProgram{};
    try callee.finishWith(.REVERT, reason);
    try world.deploy(test_other, callee.slice(), 0);
    var program = TestProgram{};
    try program.callWith(.CALL, .{ .to = test_other, .out_size = 32 });
    try program.report();
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0), try outcome.wordAt(report_flag));
    try testing.expectEqualSlices(u8, reason, try outcome.returnData());
    // The reverted output is still copied to the output area.
    try testing.expectEqualSlices(u8, reason, try outcome.bytes(0, reason.len));
}

test "CALL opcode - value transfer" {
    var world = TestWorld.init();
    defer world.deinit();
    const recipient = wordAddress(0x1234);
    var program = TestProgram{};
    try program.callWith(.CALL, .{ .gas = 0, .to = recipient, .value = 300 });
    try program.returnTop(1);
    try world.deploy(test_contract, program.slice(), 1000);
    var outcome = try world.run(test_contract, 0, &.{}, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // The 2300 stipend lets a zero-gas value call succeed.
    try testing.expectEqual(@as(u256, 1), try outcome.word(0));
    try testing.expectEqual(@as(u256, 700), try world.balanceOf(test_contract));
    try testing.expectEqual(@as(u256, 300), try world.balanceOf(recipient));
}

test "CALL opcode - value above the balance fails without transfer" {
    var world = TestWorld.init();
    defer world.deinit();
    const recipient = wordAddress(0x1234);
    var program = TestProgram{};
    try program.callWith(.CALL, .{ .to = recipient, .value = 1001 });
    try program.returnTop(1);
    try world.deploy(test_contract, program.slice(), 1000);
    var outcome = try world.run(test_contract, 0, &.{}, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0), try outcome.word(0));
    try testing.expectEqual(@as(u256, 1000), try world.balanceOf(test_contract));
    try testing.expectEqual(@as(u256, 0), try world.balanceOf(recipient));
}

test "DELEGATECALL opcode - basic" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.callWith(.DELEGATECALL, .{ .gas = 100000, .to = wordAddress(0x5678) });
    try program.report();
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
}

test "DELEGATECALL opcode - preserves context" {
    var world = TestWorld.init();
    defer world.deinit();
    const input = "delegate input";
    const reply = "delegated output";
    var library = TestProgram{};
    for ([_]Opcode{ .CALLER, .ADDRESS, .CALLVALUE }, 0..) |opcode, slot| {
        try library.op(opcode);
        try library.push(slot);
        try library.op(.SSTORE);
    }
    try library.finishWith(.RETURN, reply);
    try world.deploy(test_library, library.slice(), 0);
    var program = TestProgram{};
    try program.storeBytes(0, input);
    // Three cold SSTOREs cost 66300, so the call forwards all gas.
    try program.callWith(.DELEGATECALL, .{
        .to = test_library,
        .in_size = input.len,
        .out_offset = 100,
        .out_size = 32,
    });
    try program.report();
    try world.deploy(test_contract, program.slice(), 0);
    try world.fund(test_caller, 100);
    var outcome = try world.run(test_contract, 7, &.{}, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
    try testing.expectEqualSlices(u8, reply, try outcome.bytes(100, reply.len));
    // The library code ran with the caller, address, value and storage of `test_contract`.
    const caller_word = test_address_utils.toWord(u256, test_caller);
    try testing.expectEqual(caller_word, try world.db.get_storage(test_contract.bytes, 0));
    const contract_word = test_address_utils.toWord(u256, test_contract);
    try testing.expectEqual(contract_word, try world.db.get_storage(test_contract.bytes, 1));
    try testing.expectEqual(@as(u256, 7), try world.db.get_storage(test_contract.bytes, 2));
    try testing.expectEqual(@as(u256, 0), try world.db.get_storage(test_library.bytes, 0));
    try testing.expectEqual(@as(u256, 7), try world.balanceOf(test_contract));
}

test "CALLCODE opcode - runs the callee code in the caller's storage" {
    var world = TestWorld.init();
    defer world.deinit();
    var library = TestProgram{};
    for ([_]Opcode{ .CALLER, .ADDRESS, .CALLVALUE }, 0..) |opcode, slot| {
        try library.op(opcode);
        try library.push(slot);
        try library.op(.SSTORE);
    }
    try library.op(.STOP);
    try world.deploy(test_library, library.slice(), 0);
    var program = TestProgram{};
    try program.callWith(.CALLCODE, .{ .to = test_library, .value = 9 });
    try program.returnTop(1);
    try world.deploy(test_contract, program.slice(), 1000);
    var outcome = try world.run(test_contract, 0, &.{}, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1), try outcome.word(0));
    // Unlike DELEGATECALL, CALLER is the calling contract and CALLVALUE is the CALLCODE value.
    const contract_word = test_address_utils.toWord(u256, test_contract);
    try testing.expectEqual(contract_word, try world.db.get_storage(test_contract.bytes, 0));
    try testing.expectEqual(contract_word, try world.db.get_storage(test_contract.bytes, 1));
    try testing.expectEqual(@as(u256, 9), try world.db.get_storage(test_contract.bytes, 2));
    try testing.expectEqual(@as(u256, 0), try world.db.get_storage(test_library.bytes, 0));
    // The value goes from the contract to itself.
    try testing.expectEqual(@as(u256, 1000), try world.balanceOf(test_contract));
    try testing.expectEqual(@as(u256, 0), try world.balanceOf(test_library));
}

test "STATICCALL opcode - basic" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.callWith(.STATICCALL, .{ .gas = 100000, .to = wordAddress(0x9999) });
    try program.report();
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
}

test "STATICCALL opcode - enforces no value" {
    // The outer frame receives value 5; the static callee sees CALLVALUE 0.
    var world = TestWorld.init();
    defer world.deinit();
    const reply = "static result";
    var callee = TestProgram{};
    try callee.storeBytes(0, reply);
    try callee.op(.CALLVALUE);
    try callee.push(32);
    try callee.op(.MSTORE);
    try callee.push(64);
    try callee.push(0);
    try callee.op(.RETURN);
    try world.deploy(test_other, callee.slice(), 0);
    var program = TestProgram{};
    try program.callWith(.STATICCALL, .{ .gas = 75000, .to = test_other, .out_offset = 50, .out_size = 20 });
    try program.report();
    try world.deploy(test_contract, program.slice(), 0);
    try world.fund(test_caller, 5);
    var outcome = try world.run(test_contract, 5, &.{}, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
    try testing.expectEqualSlices(u8, reply, try outcome.bytes(50, reply.len));
    try testing.expectEqual(@as(u256, 64), try outcome.wordAt(report_size));
    try testing.expectEqual(@as(u256, 0), try outcome.wordAt(report_data + 32));
}

test "CREATE opcode - empty init code" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.push(0);
    try program.push(0);
    try program.push(0);
    try program.op(.CREATE);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // keccak256(rlp([test_contract, 1]))[12:]
    const created = try hexAddress("65c5a75a9a2ee647a8775ef5e154105b4be25b6f");
    try testing.expectEqual(test_address_utils.toWord(u256, created), try outcome.word(0));
    try testing.expectEqual(@as(u64, 2), try world.nonceOf(test_contract));
    try testing.expectEqual(@as(u64, 1), try world.nonceOf(created));
    try testing.expectEqual(@as(usize, 0), (try world.db.get_code_by_address(created.bytes)).len);
}

test "CREATE opcode - with init code" {
    var world = TestWorld.init();
    defer world.deinit();
    // PUSH1 0 PUSH1 0 RETURN
    const init_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xF3 };
    var program = TestProgram{};
    try program.storeBytes(0, &init_code);
    try program.push(init_code.len);
    try program.push(0);
    try program.push(1000);
    try program.op(.CREATE);
    try program.returnTop(1);
    try world.deploy(test_contract, program.slice(), 5000);
    var outcome = try world.run(test_contract, 0, &.{}, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    const created = try hexAddress("65c5a75a9a2ee647a8775ef5e154105b4be25b6f");
    try testing.expectEqual(test_address_utils.toWord(u256, created), try outcome.word(0));
    try testing.expectEqual(@as(u256, 1000), try world.balanceOf(created));
    try testing.expectEqual(@as(u256, 4000), try world.balanceOf(test_contract));
}

test "CREATE opcode - deploys the returned runtime code" {
    var world = TestWorld.init();
    defer world.deinit();
    // PUSH1 0x2A PUSH1 0 MSTORE8 PUSH1 1 PUSH1 0 RETURN: deploys the single byte 0x2A.
    const init_code = [_]u8{ 0x60, 0x2A, 0x60, 0x00, 0x53, 0x60, 0x01, 0x60, 0x00, 0xF3 };
    var program = TestProgram{};
    try program.storeBytes(0, &init_code);
    try program.push(init_code.len);
    try program.push(0);
    try program.push(0);
    try program.op(.CREATE);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    const created = try hexAddress("65c5a75a9a2ee647a8775ef5e154105b4be25b6f");
    try testing.expectEqual(test_address_utils.toWord(u256, created), try outcome.word(0));
    try testing.expectEqualSlices(u8, &.{0x2A}, try world.db.get_code_by_address(created.bytes));
}

test "CREATE opcode - failed creation" {
    var world = TestWorld.init();
    defer world.deinit();
    // PUSH1 0 PUSH1 0 REVERT
    const init_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xFD };
    var program = TestProgram{};
    try program.storeBytes(0, &init_code);
    try program.push(init_code.len);
    try program.push(0);
    try program.push(0);
    try program.op(.CREATE);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0), try outcome.word(0));
    // The creator's nonce moves even though the creation reverted.
    try testing.expectEqual(@as(u64, 2), try world.nonceOf(test_contract));
    const created = try hexAddress("65c5a75a9a2ee647a8775ef5e154105b4be25b6f");
    try testing.expect((try world.db.get_account(created.bytes)) == null);
}

test "CREATE opcode - out of bounds" {
    // Expanding memory to the init code range runs the creating frame out of gas.
    var program = TestProgram{};
    try program.push(32);
    try program.push(max_u256);
    try program.push(0);
    try program.op(.CREATE);
    try program.op(.STOP);
    try expectHalt(&program);
}

test "CREATE2 opcode - deterministic address" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.push(0xDEADBEEF);
    try program.push(0);
    try program.push(0);
    try program.push(0);
    try program.op(.CREATE2);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // keccak256(0xff ++ test_contract ++ salt ++ keccak256(""))[12:]
    const created = try hexAddress("cb2f0b2b626c7d3cb920fca58bda3246726e07a5");
    try testing.expectEqual(test_address_utils.toWord(u256, created), try outcome.word(0));
    try testing.expectEqual(@as(u64, 1), try world.nonceOf(created));
}

test "CREATE2 opcode - different salts" {
    const salts = [_]u256{ 0, 1, max_u256, 0x123456789ABCDEF };
    // keccak256(0xff ++ test_contract ++ salt ++ keccak256(""))[12:] for each salt.
    const expected = [_][]const u8{
        "a157a595e656fa529b053a7707c4dc3129804a04",
        "e713b744ee3503bb09f7f05a6d7b53ab393f592f",
        "be65d264612f82158e6196822ae6c3a3da228bb3",
        "afa0726302d3c2f73e0b208743bc989c04694e2a",
    };
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    for (salts) |salt| {
        try program.push(salt);
        try program.push(0);
        try program.push(0);
        try program.push(0);
        try program.op(.CREATE2);
    }
    try program.returnTop(salts.len);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    for (expected, 0..) |hex, i| {
        const created = try hexAddress(hex);
        try testing.expectEqual(test_address_utils.toWord(u256, created), try outcome.word(salts.len - 1 - i));
    }
    // CREATE2 increments the creator's nonce like CREATE.
    try testing.expectEqual(@as(u64, 1 + salts.len), try world.nonceOf(test_contract));
}

test "CREATE2 opcode - static context" {
    var world = TestWorld.init();
    defer world.deinit();
    var inner = TestProgram{};
    try inner.push(0);
    try inner.push(0);
    try inner.push(0);
    try inner.push(0);
    try inner.op(.CREATE2);
    try inner.op(.STOP);
    try testing.expectEqual(@as(u256, 0), try staticCallFlag(&world, &inner, 0));
    try testing.expectEqual(@as(u64, 1), try world.nonceOf(test_other));
}

test "DELEGATECALL - comprehensive tests" {
    const input = "test input";
    {
        var world = TestWorld.init();
        defer world.deinit();
        const reply = "delegated result";
        var library = TestProgram{};
        try library.finishWith(.RETURN, reply);
        try world.deploy(test_library, library.slice(), 0);
        var program = TestProgram{};
        try program.storeBytes(0, input);
        try program.callWith(.DELEGATECALL, .{
            .gas = 75000,
            .to = test_library,
            .in_size = input.len,
            .out_offset = 100,
            .out_size = 32,
        });
        try program.report();
        var outcome = try world.runProgram(&program);
        defer outcome.deinit();
        try testing.expect(outcome.result.success);
        try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
        try testing.expectEqualSlices(u8, reply, try outcome.returnData());
        try testing.expectEqualSlices(u8, reply, try outcome.bytes(100, reply.len));
    }
    {
        var world = TestWorld.init();
        defer world.deinit();
        const reason = "failure reason";
        var library = TestProgram{};
        try library.finishWith(.REVERT, reason);
        try world.deploy(wordAddress(0xDEAD), library.slice(), 0);
        var program = TestProgram{};
        try program.callWith(.DELEGATECALL, .{ .gas = 50000, .to = wordAddress(0xDEAD) });
        try program.report();
        var outcome = try world.runProgram(&program);
        defer outcome.deinit();
        try testing.expect(outcome.result.success);
        try testing.expectEqual(@as(u256, 0), try outcome.wordAt(report_flag));
        // Return data is kept when the delegated call reverts.
        try testing.expectEqualSlices(u8, reason, try outcome.returnData());
    }
}

test "STATICCALL - comprehensive tests" {
    {
        var world = TestWorld.init();
        defer world.deinit();
        const input = "query data";
        const reply = "static result";
        var callee = TestProgram{};
        try callee.finishWith(.RETURN, reply);
        try world.deploy(test_other, callee.slice(), 0);
        var program = TestProgram{};
        try program.storeBytes(0, input);
        try program.callWith(.STATICCALL, .{
            .gas = 60000,
            .to = test_other,
            .in_size = input.len,
            .out_offset = 50,
            .out_size = 20,
        });
        try program.report();
        var outcome = try world.runProgram(&program);
        defer outcome.deinit();
        try testing.expect(outcome.result.success);
        try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
        try testing.expectEqualSlices(u8, reply, try outcome.returnData());
        try testing.expectEqualSlices(u8, reply, try outcome.bytes(50, reply.len));
    }
    {
        var world = TestWorld.init();
        defer world.deinit();
        var program = TestProgram{};
        try program.callWith(.STATICCALL, .{ .gas = 50000, .to = wordAddress(0x1234) });
        try program.report();
        var outcome = try world.runProgram(&program);
        defer outcome.deinit();
        try testing.expect(outcome.result.success);
        try testing.expectEqual(@as(u256, 1), try outcome.wordAt(report_flag));
        try testing.expectEqual(@as(u256, 0), try outcome.wordAt(report_size));
    }
}

test "System opcodes - stack underflow" {
    // Each opcode gets one operand fewer than it needs.
    const Case = struct { opcode: Opcode, operands: u8 };
    const cases = [_]Case{
        .{ .opcode = .CALL, .operands = 6 },
        .{ .opcode = .CALLCODE, .operands = 6 },
        .{ .opcode = .DELEGATECALL, .operands = 5 },
        .{ .opcode = .STATICCALL, .operands = 5 },
        .{ .opcode = .CREATE, .operands = 2 },
        .{ .opcode = .CREATE2, .operands = 3 },
        .{ .opcode = .RETURN, .operands = 1 },
        .{ .opcode = .REVERT, .operands = 1 },
        .{ .opcode = .SELFDESTRUCT, .operands = 0 },
    };
    for (cases) |case| {
        var program = TestProgram{};
        for (0..case.operands) |_| try program.push(0);
        try program.op(case.opcode);
        try program.op(.STOP);
        try expectHalt(&program);
    }
}

/// Gas used by a program that pushes the seven CALL operands for `args` and then either
/// runs `calls` CALLs (popping each flag) or, with `calls` = 0, pops the operands.
fn callGasUsed(args: TestProgram.CallArgs, calls: u8, balance: u256) !u64 {
    var program = TestProgram{};
    if (calls == 0) {
        try program.callOperands(.CALL, args);
        for (0..7) |_| try program.op(.POP);
    }
    for (0..calls) |_| {
        try program.callWith(.CALL, args);
        try program.op(.POP);
    }
    try program.op(.STOP);
    var world = TestWorld.init();
    defer world.deinit();
    try world.deploy(test_contract, program.slice(), balance);
    var outcome = try world.run(test_contract, 0, &.{}, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    return outcome.gas_used;
}

test "System opcodes - gas consumption" {
    const args = TestProgram.CallArgs{ .gas = 100000, .to = wordAddress(0x1234) };
    const baseline = try callGasUsed(args, 0, 0);
    const one = try callGasUsed(args, 1, 0);
    const two = try callGasUsed(args, 2, 0);
    // The CALL replaces 7 POPs (14) with one POP (2). EIP-2929: cold 2600, then warm 100.
    try testing.expectEqual(@as(u64, 2600), one - baseline + 12);
    // The second CALL adds 7 pushes (21), the CALL and a POP (2).
    try testing.expectEqual(@as(u64, 100), two - one - 23);
    // Value to an account that does not exist: 2600 + 9000 + 25000, less the 2300 stipend
    // the empty callee hands back.
    const value_args = TestProgram.CallArgs{ .gas = 100000, .to = wordAddress(0x1234), .value = 1 };
    const value_baseline = try callGasUsed(value_args, 0, 10);
    const value_call = try callGasUsed(value_args, 1, 10);
    try testing.expectEqual(@as(u64, 2600 + 9000 + 25000 - 2300), value_call - value_baseline + 12);
}

test "System opcodes - memory boundary checks" {
    const Case = struct { offset: u256, size: u256, memory_cost: u64 };
    const cases = [_]Case{
        .{ .offset = 0, .size = 0, .memory_cost = 0 },
        .{ .offset = 0, .size = 32, .memory_cost = 3 },
        .{ .offset = 32, .size = 32, .memory_cost = 6 },
        // 0x1100 bytes are 136 words: 3 * 136 + 136 * 136 / 512 = 444.
        .{ .offset = 0x1000, .size = 0x100, .memory_cost = 444 },
    };
    const callee = wordAddress(0x1234);
    var base_gas: u64 = 0;
    for (cases, 0..) |case, i| {
        const args = TestProgram.CallArgs{
            .gas = 100000,
            .to = callee,
            .in_offset = case.offset,
            .in_size = case.size,
            .out_offset = case.offset,
            .out_size = case.size,
        };
        const gas_used = try callGasUsed(args, 1, 0);
        if (i == 0) base_gas = gas_used;
        try testing.expectEqual(case.memory_cost, gas_used - base_gas);
    }
    // A 4 GiB memory range costs far more than the transaction's gas.
    var program = TestProgram{};
    try program.callWith(.CALL, .{
        .gas = 100000,
        .to = callee,
        .in_offset = std.math.maxInt(u32),
        .in_size = 1,
        .out_offset = std.math.maxInt(u32),
        .out_size = 1,
    });
    try program.op(.STOP);
    try expectHalt(&program);
}

test "CALLCODE opcode - overflowing input range halts" {
    var program = TestProgram{};
    try program.callWith(.CALLCODE, .{
        .gas = 100000,
        .to = wordAddress(0x1234),
        .in_offset = std.math.maxInt(u64),
        .in_size = std.math.maxInt(u64),
    });
    try program.op(.STOP);
    try expectHalt(&program);
}

test "CALLCODE opcode - input past the memory limit halts" {
    const memory_limit = (@import("../evm_config.zig").EvmConfig{}).memory_limit;
    var program = TestProgram{};
    try program.callWith(.CALLCODE, .{
        .gas = 100000,
        .to = wordAddress(0x1234),
        .in_offset = memory_limit + 1,
        .in_size = 1,
    });
    try program.op(.STOP);
    try expectHalt(&program);
}

test "CALL/STATICCALL/DELEGATECALL fast path - low non-precompile contracts below 2^16" {
    const FastVm = @import("../evm.zig").Evm(.{
        .enable_cold_tier0 = false,
        .enable_fusion = true,
        .eips = .{ .hardfork = .OSAKA },
    });
    const low_addrs = [_]Address{
        Address.fromU256(0x0000),
        Address.fromU256(0x0012),
        Address.fromU256(0x00ff),
        Address.fromU256(0x0101),
        Address.fromU256(0x2601),
        Address.fromU256(0xffff),
    };
    const callee_code = [_]u8{ 0x30, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    for ([_]Opcode{ .CALL, .STATICCALL, .DELEGATECALL }) |call_op| {
        for (low_addrs) |target| {
            var db = FastVm.Db.init(testing.allocator);
            defer db.deinit();
            try db.set_account(test_caller.bytes, .{ .balance = 1_000_000_000, .nonce = 1, .code_hash = @splat(0), .storage_root = @splat(0) });
            const callee_hash = try db.set_code(&callee_code);
            try db.set_account(target.bytes, .{ .balance = 1, .nonce = 1, .code_hash = callee_hash, .storage_root = @splat(0) });

            var prog = TestProgram{};
            for (0..4) |_| {
                try prog.callWith(call_op, .{ .gas = 50_000, .to = target, .out_offset = 0, .out_size = 32 });
                try prog.op(.POP);
            }
            try prog.push(32);
            try prog.push(0);
            try prog.op(.RETURN);
            const caller_hash = try db.set_code(prog.code[0..prog.len]);
            try db.set_account(test_contract.bytes, .{ .balance = 1, .nonce = 1, .code_hash = caller_hash, .storage_root = @splat(0) });

            var evm = try FastVm.init(testing.allocator, &db, .{
                .number = 1,
                .timestamp = 1000,
                .difficulty = 0,
                .gas_limit = 30_000_000,
                .coinbase = primitives.ZERO_ADDRESS,
                .base_fee = 0,
                .prev_randao = @as([32]u8, @splat(0)),
            }, .{
                .gas_limit = test_gas,
                .coinbase = primitives.ZERO_ADDRESS,
                .chain_id = 1,
                .allow_gas_price_below_base_fee = true,
            }, 0, test_caller);
            defer evm.deinit();
            var res = evm.call(.{ .call = .{ .caller = test_caller, .to = test_contract, .value = 0, .input = &.{}, .gas = test_gas } });
            defer res.deinit(testing.allocator);
            try testing.expect(res.success);
            try testing.expectEqual(@as(usize, 32), res.output.len);
            const expected_addr = if (call_op == .DELEGATECALL) test_contract else target;
            try testing.expectEqual(test_address_utils.toWord(u256, expected_addr), std.mem.readInt(u256, res.output[0..32], .big));
        }
    }
}

test "CALL/STATICCALL/DELEGATECALL fast path - active precompile overrides deployed code" {
    const FastVm = @import("../evm.zig").Evm(.{
        .enable_cold_tier0 = false,
        .enable_fusion = true,
        .eips = .{ .hardfork = .OSAKA },
    });
    const identity_addr = Address.fromU256(0x0004);
    const decoy_code = [_]u8{ 0x63, 0xde, 0xad, 0xbe, 0xef, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };

    var db = FastVm.Db.init(testing.allocator);
    defer db.deinit();
    try db.set_account(test_caller.bytes, .{ .balance = 1_000_000_000, .nonce = 1, .code_hash = @splat(0), .storage_root = @splat(0) });
    const decoy_hash = try db.set_code(&decoy_code);
    try db.set_account(identity_addr.bytes, .{ .balance = 1, .nonce = 1, .code_hash = decoy_hash, .storage_root = @splat(0) });
    db.rememberCode(identity_addr.bytes, decoy_hash, try db.get_code(decoy_hash));

    var prog = TestProgram{};
    try prog.push(0x11223344);
    try prog.push(0);
    try prog.op(.MSTORE);
    for ([_]Opcode{ .CALL, .STATICCALL, .DELEGATECALL }) |call_op| {
        try prog.callWith(call_op, .{ .gas = 50_000, .to = identity_addr, .in_offset = 0, .in_size = 32, .out_offset = 32, .out_size = 32 });
        try prog.op(.POP);
    }
    try prog.push(32);
    try prog.push(32);
    try prog.op(.RETURN);
    const caller_hash = try db.set_code(prog.code[0..prog.len]);
    try db.set_account(test_contract.bytes, .{ .balance = 1, .nonce = 1, .code_hash = caller_hash, .storage_root = @splat(0) });

    var evm = try FastVm.init(testing.allocator, &db, .{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    }, .{
        .gas_limit = test_gas,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    }, 0, test_caller);
    defer evm.deinit();
    var res = evm.call(.{ .call = .{ .caller = test_caller, .to = test_contract, .value = 0, .input = &.{}, .gas = test_gas } });
    defer res.deinit(testing.allocator);
    try testing.expect(res.success);
    try testing.expectEqual(@as(usize, 32), res.output.len);
    try testing.expectEqual(@as(u256, 0x11223344), std.mem.readInt(u256, res.output[0..32], .big));
}

test "CALL fast path - fork boundary precompiles 0x000a and 0x0100" {
    const ShanghaiVm = @import("../evm.zig").Evm(.{ .enable_cold_tier0 = false, .enable_fusion = true, .eips = .{ .hardfork = .SHANGHAI } });
    const PragueVm = @import("../evm.zig").Evm(.{ .enable_cold_tier0 = false, .enable_fusion = true, .eips = .{ .hardfork = .PRAGUE } });
    const OsakaVm = @import("../evm.zig").Evm(.{ .enable_cold_tier0 = false, .enable_fusion = true, .eips = .{ .hardfork = .OSAKA } });
    const marker_code = [_]u8{ 0x60, 0x42, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };

    {
        var db = ShanghaiVm.Db.init(testing.allocator);
        defer db.deinit();
        const addr_a = Address.fromU256(0x000a);
        const h = try db.set_code(&marker_code);
        try db.set_account(addr_a.bytes, .{ .balance = 1, .nonce = 1, .code_hash = h, .storage_root = @splat(0) });
        var prog = TestProgram{};
        for (0..3) |_| {
            try prog.callWith(.STATICCALL, .{ .gas = 50_000, .to = addr_a, .out_offset = 0, .out_size = 32 });
            try prog.op(.POP);
        }
        try prog.push(32);
        try prog.push(0);
        try prog.op(.RETURN);
        try db.set_account(test_contract.bytes, .{ .balance = 1, .nonce = 1, .code_hash = try db.set_code(prog.code[0..prog.len]), .storage_root = @splat(0) });
        var evm = try ShanghaiVm.init(testing.allocator, &db, .{
            .number = 1,
            .timestamp = 1000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = primitives.ZERO_ADDRESS,
            .base_fee = 0,
            .prev_randao = @as([32]u8, @splat(0)),
        }, .{
            .gas_limit = test_gas,
            .coinbase = primitives.ZERO_ADDRESS,
            .chain_id = 1,
            .allow_gas_price_below_base_fee = true,
        }, 0, test_caller);
        defer evm.deinit();
        var res = evm.call(.{ .call = .{ .caller = test_caller, .to = test_contract, .value = 0, .input = &.{}, .gas = test_gas } });
        defer res.deinit(testing.allocator);
        try testing.expect(res.success);
        try testing.expectEqual(@as(u256, 0x42), std.mem.readInt(u256, res.output[0..32], .big));
    }

    const addr_100 = Address.fromU256(0x0100);
    inline for (.{ .{ PragueVm, true }, .{ OsakaVm, false } }) |pair| {
        const Vm = pair[0];
        const expect_bytecode = pair[1];
        var db = Vm.Db.init(testing.allocator);
        defer db.deinit();
        const h = try db.set_code(&marker_code);
        try db.set_account(addr_100.bytes, .{ .balance = 1, .nonce = 1, .code_hash = h, .storage_root = @splat(0) });
        var prog = TestProgram{};
        for (0..3) |_| {
            try prog.callWith(.STATICCALL, .{ .gas = 50_000, .to = addr_100, .out_offset = 0, .out_size = 32 });
            try prog.op(.POP);
        }
        try prog.op(.RETURNDATASIZE);
        try prog.push(0);
        try prog.op(.MSTORE);
        try prog.push(32);
        try prog.push(0);
        try prog.op(.RETURN);
        try db.set_account(test_contract.bytes, .{ .balance = 1, .nonce = 1, .code_hash = try db.set_code(prog.code[0..prog.len]), .storage_root = @splat(0) });
        var evm = try Vm.init(testing.allocator, &db, .{
            .number = 1,
            .timestamp = 1000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = primitives.ZERO_ADDRESS,
            .base_fee = 0,
            .prev_randao = @as([32]u8, @splat(0)),
        }, .{
            .gas_limit = test_gas,
            .coinbase = primitives.ZERO_ADDRESS,
            .chain_id = 1,
            .allow_gas_price_below_base_fee = true,
        }, 0, test_caller);
        defer evm.deinit();
        var res = evm.call(.{ .call = .{ .caller = test_caller, .to = test_contract, .value = 0, .input = &.{}, .gas = test_gas } });
        defer res.deinit(testing.allocator);
        try testing.expect(res.success);
        const rds = std.mem.readInt(u256, res.output[0..32], .big);
        try testing.expectEqual(@as(u256, if (expect_bytecode) 32 else 0), rds);
    }
}
