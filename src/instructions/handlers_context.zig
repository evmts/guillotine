//! Execution environment and context opcode handlers (ADDRESS, BALANCE, ORIGIN, CALLER, CALLDATA*, EXTCODE*, etc.).
const std = @import("std");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const primitives = @import("voltaire");
const Address = primitives.Address;
const GasConstants = primitives.GasConstants;
// u256 is a built-in type in Zig 0.14+
const keccak_asm = @import("crypto").keccak_asm;
const memory_mod = @import("../memory/memory.zig");
const eips = @import("../eips_and_hardforks/eips.zig");
const Opcode = @import("../opcodes/opcode_data.zig").Opcode;
const OPCODE_INFO = @import("../opcodes/opcode_data.zig").OPCODE_INFO;
const verified_ops = @import("../core/verified_ops.zig");

/// EIP-2929 account access gas still owed by a handler. The warm cost (100) is the
/// opcode's static gas, already charged with its basic block, so the handler charges
/// only the cold surcharge (2600 - 100) on first access.
inline fn accessSurcharge(comptime opcode: Opcode, access_cost: u64) u64 {
    return access_cost -| OPCODE_INFO[@backingInt(opcode)].gas_cost;
}

/// Context opcode handlers for the EVM stack frame.
/// These handle execution context queries (caller, value, gas, etc).
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const dispatch_next = @import("dispatch_next.zig");
        const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");
        const address_utils = @import("address_utils.zig");
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);

        /// Push `value` and continue with the handler after `opcode`. The handlers that
        /// only read frame or block context are native: they keep the stack pointer and
        /// gas counter in registers. Stack bounds are validated per basic block, so the
        /// check here is a development aid that exists only in traced builds.
        inline fn pushWord(
            self: *FrameType,
            comptime opcode: Dispatch.UnifiedOpcode,
            cursor: [*]const Dispatch.Item,
            s_in: N.StackView,
            gas_left: FrameType.GasType,
            value: WordType,
            comptime message: []const u8,
        ) handler_abi.ExitCode {
            var s = s_in;
            if (comptime N.traced) {
                (&self.getEvm().tracer).assert(s.size(self) < FrameType.Stack.stack_capacity, message);
            }
            s.push_unsafe(value);
            return N.next(self, opcode, cursor, s, gas_left);
        }

        /// The word CALLDATALOAD reads from the last `tail.len` (< 32) bytes of calldata,
        /// zero-padded on the right. Kept out of line so the common full-word load needs
        /// no stack frame.
        noinline fn loadCalldataTail(tail: []const u8) u256 {
            @branchHint(.cold);
            var padded: [32]u8 = @splat(0);
            @memcpy(padded[0..tail.len], tail);
            return memory_mod.loadWordBigEndian(&padded);
        }

        /// ADDRESS opcode (0x30) - Get address of currently executing account.
        /// Stack: [] → [address]
        pub fn address(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .ADDRESS, cursor, s, gas_left);
            return pushWord(
                self,
                .ADDRESS,
                cursor,
                s,
                gas_left,
                address_utils.toWord(WordType, self.contract_address),
                "ADDRESS requires stack space",
            );
        }

        /// BALANCE opcode (0x31) - Get balance of the given account.
        /// Stack: [address] → [balance]
        pub fn balance(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.BALANCE, cursor);
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 1, "BALANCE requires 1 stack item");
            }
            const address_u256 = self.stack.peek_unsafe();
            const addr = address_utils.fromWord(WordType, address_u256);

            // Access the address for warm/cold accounting (EIP-2929)
            const evm = self.getEvm();
            const access_cost = evm.access_address(addr) catch |err| switch (err) {
                else => {
                    self.afterComplete(.BALANCE);
                    return Error.AllocationError;
                },
            };

            if (!self.chargeDynamicGas(accessSurcharge(.BALANCE, access_cost))) {
                self.afterComplete(.BALANCE);
                return Error.OutOfGas;
            }

            const bal = evm.get_balance(addr);
            const balance_word = @as(WordType, @truncate(bal));
            self.stack.set_top_unsafe(balance_word);
            return dispatch_next.nextInstruction(FrameType, self, cursor, .BALANCE);
        }

        /// ORIGIN opcode (0x32) - Get execution origination address.
        /// Stack: [] → [origin]
        pub fn origin(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .ORIGIN, cursor, s, gas_left);
            return pushWord(
                self,
                .ORIGIN,
                cursor,
                s,
                gas_left,
                address_utils.toWord(WordType, self.getEvm().get_tx_origin()),
                "ORIGIN requires stack space",
            );
        }

        /// CALLER opcode (0x33) - Get caller address.
        /// Stack: [] → [caller]
        pub fn caller(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .CALLER, cursor, s, gas_left);
            return pushWord(
                self,
                .CALLER,
                cursor,
                s,
                gas_left,
                address_utils.toWord(WordType, self.caller),
                "CALLER requires stack space",
            );
        }

        /// CALLVALUE opcode (0x34) - Get deposited value by the instruction/transaction responsible for this execution.
        /// Stack: [] → [value]
        pub fn callvalue(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .CALLVALUE, cursor, s, gas_left);
            return pushWord(self, .CALLVALUE, cursor, s, gas_left, self.value, "CALLVALUE requires stack space");
        }

        /// CALLDATALOAD opcode (0x35) - Get input data of current environment.
        /// Stack: [offset] → [data]
        pub fn calldataload(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .CALLDATALOAD, cursor, s, gas_left);
            if (comptime N.traced) {
                (&self.getEvm().tracer).assert(s.size(self) >= 1, "CALLDATALOAD requires 1 stack item");
            }
            const offset = s.peek_unsafe();
            const calldata = self.calldata_slice;
            // Load 32 bytes big-endian. Bytes past the end of calldata read as zero, so an
            // offset at or beyond its length (including one wider than usize) loads zero.
            // `full_words_end` is the last offset whose whole word lies inside calldata;
            // one comparison against it decides the common case.
            var word: u256 = 0;
            const full_words_end = calldata.len -| 32;
            if (calldata.len >= 32 and offset <= full_words_end) {
                @branchHint(.likely);
                const start: usize = @intCast(offset);
                word = memory_mod.loadWordBigEndian(calldata[start..][0..32]);
            } else if (offset < calldata.len) {
                const start: usize = @intCast(offset);
                word = loadCalldataTail(calldata[start..]);
            }
            // Truncates for word types narrower than 256 bits.
            s.set_top_unsafe(@truncate(word));
            return N.next(self, .CALLDATALOAD, cursor, s, gas_left);
        }

        /// CALLDATASIZE opcode (0x36) - Get size of input data in current environment.
        /// Stack: [] → [size]
        pub fn calldatasize(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .CALLDATASIZE, cursor, s, gas_left);
            return pushWord(
                self,
                .CALLDATASIZE,
                cursor,
                s,
                gas_left,
                @truncate(@as(u256, self.calldata_slice.len)),
                "CALLDATASIZE requires stack space",
            );
        }

        /// CALLDATACOPY opcode (0x37) - Copy input data in current environment to memory.
        /// Stack: [destOffset, offset, length] → []
        const calldatacopy_general_handler = handler_abi.wrap(FrameType, calldatacopy_general);
        const returndatacopy_general_handler = handler_abi.wrap(FrameType, returndatacopy_general);

        pub fn calldatacopy(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime !N.traced) {
                const base: [*]WordType = self.stack.buf_ptr + FrameType.Stack.stack_capacity;
                if (@intFromPtr(sp) + 2 * @sizeOf(WordType) < @intFromPtr(base) and sp[2] == 0) {
                    const next_sp = sp + 3;
                    const tos = handler_abi.toLimbs(WordType, next_sp[0]);
                    const next = cursor + 1;
                    return @call(
                        handler_abi.tail_mod,
                        next[0].opcode_handler,
                        .{ self, next, next_sp, gas_left, tos[0], tos[1], tos[2], tos[3] },
                    );
                }
            }
            return @call(
                handler_abi.tail_mod,
                calldatacopy_general_handler,
                .{ self, cursor, sp, gas_left, t0, t1, t2, t3 },
            );
        }

        pub fn calldatacopy_general(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
        ) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.CALLDATACOPY, cursor);
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 3, "CALLDATACOPY requires 3 stack items");
            }
            // Yellow Paper: μs[0] = destOffset (top), μs[1] = offset, μs[2] = size.
            const dest_offset = self.stack.pop_unsafe(); // Top of stack
            const offset = self.stack.pop_unsafe(); // Second from top
            const length = self.stack.pop_unsafe(); // Third from top

            // A zero-length copy touches no memory and charges no dynamic gas, whatever
            // the offsets are.
            if (length == 0) {
                return dispatch_next.nextInstruction(FrameType, self, cursor, .CALLDATACOPY);
            }

            // Memory cannot reach beyond usize: such a copy could never pay for expansion.
            if (dest_offset > std.math.maxInt(usize) or length > std.math.maxInt(usize)) {
                self.afterComplete(.CALLDATACOPY);
                return Error.OutOfBounds;
            }

            const dest_offset_usize = @as(usize, @intCast(dest_offset));
            const length_usize = @as(usize, @intCast(length));
            // Any source offset is legal; bytes past the end of calldata read as zero.
            const offset_usize: usize = std.math.cast(usize, offset) orelse std.math.maxInt(usize);

            // Calculate gas cost for memory expansion and copy operation
            const new_size = std.math.add(usize, dest_offset_usize, length_usize) catch {
                self.afterComplete(.CALLDATACOPY);
                return Error.OutOfBounds;
            };
            if (new_size > FrameType.Memory.MEMORY_LIMIT) {
                self.afterComplete(.CALLDATACOPY);
                return Error.OutOfBounds;
            }
            const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(new_size)));

            // Dynamic gas cost: 3 gas per word (32 bytes) copied
            const copy_cost: u64 = (@as(u64, length_usize) + 31) / 32 * 3;
            // The expansion cost saturates at maxInt(u64) for a size no gas can pay.
            const total_gas = verified_ops.saturatingGasSum(memory_expansion_cost, copy_cost);

            if (!self.chargeDynamicGas(total_gas)) {
                self.afterComplete(.CALLDATACOPY);
                return Error.OutOfGas;
            }

            // Grow and write in one step: the payload range is written once, never zero-filled first.
            const arena = self.getEvm().getCallArenaAllocator();
            const calldata = self.calldata_slice;
            self.memory.copyPaddedGrowing(arena, dest_offset_usize, calldata, offset_usize, length_usize) catch |err| {
                self.afterComplete(.CALLDATACOPY);
                return FrameType.memoryHalt(err);
            };

            return dispatch_next.nextInstruction(FrameType, self, cursor, .CALLDATACOPY);
        }

        /// CODESIZE opcode (0x38) - Get size of code running in current environment.
        /// Stack: [] → [size]
        pub fn codesize(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .CODESIZE, cursor, s, gas_left);
            return pushWord(
                self,
                .CODESIZE,
                cursor,
                s,
                gas_left,
                @intCast(self.code.len),
                "CODESIZE requires stack space",
            );
        }

        /// CODECOPY opcode (0x39) - Copy code running in current environment to memory.
        /// Stack: [destOffset, offset, length] → []
        pub fn codecopy(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.CODECOPY, cursor);
            // EVM stack order: [destOffset, offset, length] with dest on top
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 3, "CODECOPY requires 3 stack items");
            }
            const dest_offset = self.stack.pop_unsafe(); // Top of stack
            const offset = self.stack.pop_unsafe(); // Next
            const length = self.stack.pop_unsafe(); // Next

            // A zero-length copy touches no memory and charges no dynamic gas, whatever
            // the offsets are.
            if (length == 0) {
                return dispatch_next.nextInstruction(FrameType, self, cursor, .CODECOPY);
            }

            // Memory cannot reach beyond usize: such a copy could never pay for expansion.
            if (dest_offset > std.math.maxInt(usize) or length > std.math.maxInt(usize)) {
                self.afterComplete(.CODECOPY);
                return Error.OutOfBounds;
            }

            const dest_offset_usize = @as(usize, @intCast(dest_offset));
            const length_usize = @as(usize, @intCast(length));
            // Any source offset is legal; bytes past the end of the code read as zero.
            const offset_usize: usize = std.math.cast(usize, offset) orelse std.math.maxInt(usize);

            // Calculate gas cost for memory expansion and copy operation
            const new_size = std.math.add(usize, dest_offset_usize, length_usize) catch {
                self.afterComplete(.CODECOPY);
                return Error.OutOfBounds;
            };
            if (new_size > FrameType.Memory.MEMORY_LIMIT) {
                self.afterComplete(.CODECOPY);
                return Error.OutOfBounds;
            }
            const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(new_size)));

            // Dynamic gas cost: 3 gas per word (32 bytes) copied
            const copy_cost: u64 = (@as(u64, length_usize) + 31) / 32 * 3;
            // The expansion cost saturates at maxInt(u64) for a size no gas can pay.
            const total_gas = verified_ops.saturatingGasSum(memory_expansion_cost, copy_cost);

            if (!self.chargeDynamicGas(total_gas)) {
                self.afterComplete(.CODECOPY);
                return Error.OutOfGas;
            }

            // Grow and write in one step: the payload range is written once, never zero-filled first.
            const arena = self.getEvm().getCallArenaAllocator();
            self.memory.copyPaddedGrowing(arena, dest_offset_usize, self.code, offset_usize, length_usize) catch |err| {
                self.afterComplete(.CODECOPY);
                return FrameType.memoryHalt(err);
            };

            return dispatch_next.nextInstruction(FrameType, self, cursor, .CODECOPY);
        }

        /// GASPRICE opcode (0x3A) - Get price of gas in current environment.
        /// Stack: [] → [gas_price]
        pub fn gasprice(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .GASPRICE, cursor, s, gas_left);
            return pushWord(
                self,
                .GASPRICE,
                cursor,
                s,
                gas_left,
                @truncate(self.getEvm().get_gas_price()),
                "GASPRICE requires stack space",
            );
        }

        /// EXTCODESIZE opcode (0x3B) - Get size of an account's code.
        /// Stack: [address] → [size]
        pub fn extcodesize(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.EXTCODESIZE, cursor);
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 1, "EXTCODESIZE requires 1 stack item");
            }
            const address_u256 = self.stack.peek_unsafe();
            const addr = address_utils.fromWord(WordType, address_u256);

            // Access the address for warm/cold accounting (EIP-2929)
            const evm = self.getEvm();
            const access_cost = evm.access_address(addr) catch |err| switch (err) {
                else => {
                    self.afterComplete(.EXTCODESIZE);
                    return Error.AllocationError;
                },
            };

            if (!self.chargeDynamicGas(accessSurcharge(.EXTCODESIZE, access_cost))) {
                self.afterComplete(.EXTCODESIZE);
                return Error.OutOfGas;
            }

            const code_size: usize = if (comptime @hasDecl(FrameType.config.DatabaseType, "evmc_get_code_size")) blk: {
                if (self.getDatabase().evmc_get_code_size(addr.bytes)) |sz| break :blk sz;
                const code = evm.get_code(addr) catch {
                    self.afterComplete(.EXTCODESIZE);
                    return Error.AllocationError;
                };
                break :blk code.len;
            } else blk: {
                const code = evm.get_code(addr) catch {
                    self.afterComplete(.EXTCODESIZE);
                    return Error.AllocationError;
                };
                break :blk code.len;
            };
            const code_len = @as(WordType, @truncate(@as(u256, @intCast(code_size))));
            self.stack.set_top_unsafe(code_len);
            return dispatch_next.nextInstruction(FrameType, self, cursor, .EXTCODESIZE);
        }

        /// EXTCODECOPY opcode (0x3C) - Copy an account's code to memory.
        /// Stack: [address, destOffset, offset, length] → []
        pub fn extcodecopy(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.EXTCODECOPY, cursor);
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 4, "EXTCODECOPY requires 4 stack items");
            }
            // Yellow Paper: μs[0] = address (top), μs[1] = destOffset, μs[2] = offset, μs[3] = size.
            const address_u256 = self.stack.pop_unsafe(); // Top of stack
            const dest_offset = self.stack.pop_unsafe(); // Second from top
            const offset = self.stack.pop_unsafe(); // Third from top
            const length = self.stack.pop_unsafe(); // Fourth from top

            const addr = address_utils.fromWord(WordType, address_u256);

            // Access the address for warm/cold accounting (EIP-2929)
            const evm = self.getEvm();
            const access_cost = evm.access_address(addr) catch |err| switch (err) {
                else => {
                    self.afterComplete(.EXTCODECOPY);
                    return Error.AllocationError;
                },
            };

            if (!self.chargeDynamicGas(accessSurcharge(.EXTCODECOPY, access_cost))) {
                self.afterComplete(.EXTCODECOPY);
                return Error.OutOfGas;
            }
            // A zero-length copy still pays the account access cost above but touches no
            // memory, whatever the offsets are.
            if (length == 0) {
                return dispatch_next.nextInstruction(FrameType, self, cursor, .EXTCODECOPY);
            }

            // Memory cannot reach beyond usize: such a copy could never pay for expansion.
            if (dest_offset > std.math.maxInt(usize) or length > std.math.maxInt(usize)) {
                self.afterComplete(.EXTCODECOPY);
                return Error.OutOfBounds;
            }
            const dest_offset_usize = @as(usize, @intCast(dest_offset));
            const length_usize = @as(usize, @intCast(length));
            // Any source offset is legal; bytes past the end of the code read as zero.
            const offset_usize: usize = std.math.cast(usize, offset) orelse std.math.maxInt(usize);

            // Calculate gas cost for memory expansion and copy operation
            const new_size = std.math.add(usize, dest_offset_usize, length_usize) catch {
                self.afterComplete(.EXTCODECOPY);
                return Error.OutOfBounds;
            };
            if (new_size > FrameType.Memory.MEMORY_LIMIT) {
                self.afterComplete(.EXTCODECOPY);
                return Error.OutOfBounds;
            }
            const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(new_size)));

            // Dynamic gas cost: 3 gas per word (32 bytes) copied
            const copy_cost: u64 = (@as(u64, length_usize) + 31) / 32 * 3;
            // The expansion cost saturates at maxInt(u64) for a size no gas can pay.
            const total_gas = verified_ops.saturatingGasSum(memory_expansion_cost, copy_cost);

            if (!self.chargeDynamicGas(total_gas)) {
                self.afterComplete(.EXTCODECOPY);
                return Error.OutOfGas;
            }

            const arena = self.getEvm().getCallArenaAllocator();
            if (comptime @hasDecl(FrameType.config.DatabaseType, "evmc_copy_code")) {
                const db = self.getDatabase();
                if (db.hasHost()) {
                    self.memory.ensure_capacity(arena, @intCast(new_size)) catch |err| {
                        self.afterComplete(.EXTCODECOPY);
                        return FrameType.memoryHalt(err);
                    };
                    if (comptime FrameType.Memory.is_flat) {
                        const dest = self.memory.flat.data[dest_offset_usize..][0..length_usize];
                        const copied = db.evmc_copy_code(addr.bytes, offset_usize, dest).?;
                        if (copied < length_usize) @memset(dest[copied..], 0);
                    } else {
                        const tmp = arena.alloc(u8, length_usize) catch {
                            self.afterComplete(.EXTCODECOPY);
                            return Error.AllocationError;
                        };
                        const copied = db.evmc_copy_code(addr.bytes, offset_usize, tmp).?;
                        if (copied < length_usize) @memset(tmp[copied..], 0);
                        self.memory.set_data(arena, dest_offset_usize, tmp) catch |err| {
                            self.afterComplete(.EXTCODECOPY);
                            return FrameType.memoryHalt(err);
                        };
                    }
                    return dispatch_next.nextInstruction(FrameType, self, cursor, .EXTCODECOPY);
                }
            }

            const code = self.getEvm().get_code(addr) catch |err| switch (err) {
                else => {
                    self.afterComplete(.EXTCODECOPY);
                    return Error.AllocationError;
                },
            };

            // Grow and write in one step: the payload range is written once, never zero-filled first.
            self.memory.copyPaddedGrowing(arena, dest_offset_usize, code, offset_usize, length_usize) catch |err| {
                self.afterComplete(.EXTCODECOPY);
                return FrameType.memoryHalt(err);
            };

            return dispatch_next.nextInstruction(FrameType, self, cursor, .EXTCODECOPY);
        }

        /// EXTCODEHASH opcode (0x3F) - Get hash of account's code.
        /// Stack: [address] → [hash]
        pub fn extcodehash(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.EXTCODEHASH, cursor);
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 1, "EXTCODEHASH requires 1 stack item");
            }
            const address_u256 = self.stack.peek_unsafe();
            const addr = address_utils.fromWord(WordType, address_u256);

            // Access the address for warm/cold accounting (EIP-2929)
            const evm = self.getEvm();
            const access_cost = evm.access_address(addr) catch |err| switch (err) {
                else => {
                    self.afterComplete(.EXTCODEHASH);
                    return Error.AllocationError;
                },
            };

            if (!self.chargeDynamicGas(accessSurcharge(.EXTCODEHASH, access_cost))) {
                self.afterComplete(.EXTCODEHASH);
                return Error.OutOfGas;
            }

            if (comptime @hasDecl(FrameType.config.DatabaseType, "evmc_get_code_hash")) {
                if (self.getDatabase().evmc_get_code_hash(addr.bytes)) |host_hash| {
                    const hash_word = @as(WordType, @truncate(std.mem.readInt(u256, &host_hash, .big)));
                    self.stack.set_top_unsafe(hash_word);
                    return dispatch_next.nextInstruction(FrameType, self, cursor, .EXTCODEHASH);
                }
            }

            const account = self.getDatabase().get_account(addr.bytes) catch |err| switch (err) {
                else => {
                    self.afterComplete(.EXTCODEHASH);
                    return Error.AllocationError;
                },
            };
            // The account record already stores keccak256(code): `Database.set_code`
            // derives the hash when the code is written. Reading it is O(1). Rehashing
            // the code here would cost up to 24 KB of keccak for a 100-gas warm access.
            const hash_u256: u256 = blk: {
                // EIP-1052: the hash is 0 for an account that does not exist.
                const existing = account orelse break :blk 0;

                // EIP-7702: a delegated EOA's code is the 23-byte designator
                // `0xef0100 || delegate`. It is not stored as code, so hash it here.
                if (existing.get_effective_code_address()) |delegate| {
                    var designator: [eips.DELEGATION_DESIGNATOR_LENGTH]u8 = undefined;
                    @memcpy(designator[0..3], &eips.DELEGATION_PREFIX);
                    @memcpy(designator[3..], &delegate.bytes);
                    var hash: [32]u8 = undefined;
                    keccak_asm.keccak256(&designator, &hash) catch {
                        self.afterComplete(.EXTCODEHASH);
                        return Error.OutOfBounds;
                    };
                    break :blk std.mem.readInt(u256, &hash, .big);
                }

                // An unset (all-zero) code hash means the account has no code.
                const has_code = !std.mem.eql(u8, &existing.code_hash, &@as([32]u8, @splat(0))) and
                    !std.mem.eql(u8, &existing.code_hash, &primitives.EMPTY_CODE_HASH);
                if (!has_code) {
                    // Empty in the EIP-161 sense (no nonce, no balance, no code): 0.
                    // Otherwise the account exists with empty code: keccak256("").
                    if (existing.nonce == 0 and existing.balance == 0) break :blk 0;
                    break :blk std.mem.readInt(u256, &primitives.EMPTY_CODE_HASH, .big);
                }
                break :blk std.mem.readInt(u256, &existing.code_hash, .big);
            };
            const hash_word = @as(WordType, @truncate(hash_u256));
            self.stack.set_top_unsafe(hash_word);

            return dispatch_next.nextInstruction(FrameType, self, cursor, .EXTCODEHASH);
        }

        /// RETURNDATASIZE opcode (0x3D) - Get size of output data from the previous call.
        /// Stack: [] → [size]
        pub fn returndatasize(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .RETURNDATASIZE, cursor, s, gas_left);
            // Return data from the last call is stored in the EVM's return_data field
            const return_data = self.getEvm().get_return_data() orelse &[_]u8{};
            return pushWord(
                self,
                .RETURNDATASIZE,
                cursor,
                s,
                gas_left,
                @truncate(@as(u256, return_data.len)),
                "RETURNDATASIZE requires stack space",
            );
        }

        /// RETURNDATACOPY opcode (0x3E) - Copy output data from the previous call to memory.
        /// Stack: [destOffset, offset, length] → []
        pub fn returndatacopy(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime !N.traced) {
                const base: [*]WordType = self.stack.buf_ptr + FrameType.Stack.stack_capacity;
                if (@intFromPtr(sp) + 2 * @sizeOf(WordType) < @intFromPtr(base) and sp[2] == 0) {
                    const ret_len: usize = if (self.getEvm().get_return_data()) |d| d.len else 0;
                    if (sp[1] <= ret_len) {
                        const next_sp = sp + 3;
                        const tos = handler_abi.toLimbs(WordType, next_sp[0]);
                        const next = cursor + 1;
                        return @call(
                            handler_abi.tail_mod,
                            next[0].opcode_handler,
                            .{ self, next, next_sp, gas_left, tos[0], tos[1], tos[2], tos[3] },
                        );
                    }
                }
            }
            return @call(
                handler_abi.tail_mod,
                returndatacopy_general_handler,
                .{ self, cursor, sp, gas_left, t0, t1, t2, t3 },
            );
        }

        pub fn returndatacopy_general(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
        ) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.RETURNDATACOPY, cursor);
            // EVM stack order: [destOffset, offset, length] with dest on top
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 3, "RETURNDATACOPY requires 3 stack items");
            }
            const dest_offset = self.stack.pop_unsafe();
            const offset = self.stack.pop_unsafe();
            const length = self.stack.pop_unsafe();

            // Before any call in this frame the return data buffer is empty, not absent.
            const return_data = self.getEvm().get_return_data() orelse &[_]u8{};

            // EIP-211: reading past the end of return data is an exceptional halt, even for
            // a zero-length copy (offset + size > len). Reject overflowing operands too.
            const read_end = std.math.add(u256, offset, length) catch {
                self.afterComplete(.RETURNDATACOPY);
                return Error.OutOfBounds;
            };
            if (@as(u256, offset) > return_data.len or read_end > return_data.len) {
                self.afterComplete(.RETURNDATACOPY);
                return Error.OutOfBounds;
            }

            // A zero-length copy touches no memory, whatever the destination offset.
            if (length == 0) {
                return dispatch_next.nextInstruction(FrameType, self, cursor, .RETURNDATACOPY);
            }

            if (dest_offset > std.math.maxInt(usize)) {
                self.afterComplete(.RETURNDATACOPY);
                return Error.OutOfBounds;
            }
            const dest_offset_usize = @as(usize, @intCast(dest_offset));
            // Both fit in return_data.len now.
            const offset_usize = @as(usize, @intCast(offset));
            const length_usize = @as(usize, @intCast(length));

            // Calculate gas cost for memory expansion and copy operation
            const new_size = std.math.add(usize, dest_offset_usize, length_usize) catch {
                self.afterComplete(.RETURNDATACOPY);
                return Error.OutOfBounds;
            };
            if (new_size > FrameType.Memory.MEMORY_LIMIT) {
                self.afterComplete(.RETURNDATACOPY);
                return Error.OutOfBounds;
            }
            const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(new_size)));

            // Dynamic gas cost: 3 gas per word (32 bytes) copied
            const copy_cost: u64 = (@as(u64, length_usize) + 31) / 32 * 3;
            // The expansion cost saturates at maxInt(u64) for a size no gas can pay.
            const total_gas = verified_ops.saturatingGasSum(memory_expansion_cost, copy_cost);

            if (!self.chargeDynamicGas(total_gas)) {
                self.afterComplete(.RETURNDATACOPY);
                return Error.OutOfGas;
            }

            // Grow and write in one step. The source range was bounds-checked above, so
            // no byte is padding.
            const arena = self.getEvm().getCallArenaAllocator();
            const memory = &self.memory;
            memory.copyPaddedGrowing(arena, dest_offset_usize, return_data, offset_usize, length_usize) catch |err| {
                self.afterComplete(.RETURNDATACOPY);
                return FrameType.memoryHalt(err);
            };

            return dispatch_next.nextInstruction(FrameType, self, cursor, .RETURNDATACOPY);
        }

        /// BLOCKHASH opcode (0x40) - Get the hash of one of the 256 most recent complete blocks.
        /// Stack: [block_number] → [hash]
        pub fn blockhash(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.BLOCKHASH, cursor);
            // BLOCKHASH's 20 gas is static and charged with the basic block.
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 1, "BLOCKHASH requires 1 stack item");
            }
            const block_number = self.stack.peek_unsafe();
            // Block numbers are u64, so a larger operand can never name a recent block.
            // Truncating it instead would alias 2^64 + n onto block n.
            const block_hash_opt = if (std.math.cast(u64, block_number)) |requested|
                self.getEvm().get_block_hash(requested)
            else
                null;

            // Push hash or zero if not available
            if (block_hash_opt) |hash| {
                // Convert [32]u8 to u256
                var hash_value: u256 = 0;
                for (hash) |byte| {
                    hash_value = (hash_value << 8) | @as(u256, byte);
                }
                const hash_word = @as(WordType, @truncate(hash_value));
                self.stack.set_top_unsafe(hash_word);
            } else {
                self.stack.set_top_unsafe(0);
            }

            return dispatch_next.nextInstruction(FrameType, self, cursor, .BLOCKHASH);
        }

        /// COINBASE opcode (0x41) - Get the current block's beneficiary address.
        /// Stack: [] → [coinbase]
        pub fn coinbase(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .COINBASE, cursor, s, gas_left);
            // COINBASE's 2 gas is static and charged with the basic block.
            const block_info = self.getEvm().get_block_info();
            return pushWord(
                self,
                .COINBASE,
                cursor,
                s,
                gas_left,
                address_utils.toWord(WordType, block_info.coinbase),
                "COINBASE requires stack space",
            );
        }

        /// TIMESTAMP opcode (0x42) - Get the current block's timestamp.
        /// Stack: [] → [timestamp]
        pub fn timestamp(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .TIMESTAMP, cursor, s, gas_left);
            const block_info = self.getEvm().get_block_info();
            return pushWord(
                self,
                .TIMESTAMP,
                cursor,
                s,
                gas_left,
                @truncate(@as(u256, block_info.timestamp)),
                "TIMESTAMP requires stack space",
            );
        }

        /// NUMBER opcode (0x43) - Get the current block's number.
        /// Stack: [] → [number]
        pub fn number(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .NUMBER, cursor, s, gas_left);
            const block_info = self.getEvm().get_block_info();
            return pushWord(
                self,
                .NUMBER,
                cursor,
                s,
                gas_left,
                @truncate(@as(u256, block_info.number)),
                "NUMBER requires stack space",
            );
        }

        /// DIFFICULTY/PREVRANDAO opcode (0x44) - Get difficulty before Merge, randomness after.
        /// Stack: [] → [difficulty]
        pub fn difficulty(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .PREVRANDAO, cursor, s, gas_left);
            const block_info = self.getEvm().get_block_info();
            const value = if (comptime FrameType.config.hardfork.isAtLeast(.MERGE))
                std.mem.readInt(u256, &block_info.prev_randao, .big)
            else
                block_info.difficulty;
            return pushWord(
                self,
                .PREVRANDAO,
                cursor,
                s,
                gas_left,
                @truncate(value),
                "DIFFICULTY requires stack space",
            );
        }

        /// PREVRANDAO opcode - Alias for DIFFICULTY post-merge.
        /// Stack: [] → [prevrandao]
        pub const prevrandao = difficulty;

        /// GASLIMIT opcode (0x45) - Get the current block's gas limit.
        /// Stack: [] → [gas_limit]
        pub fn gaslimit(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .GASLIMIT, cursor, s, gas_left);
            const block_info = self.getEvm().get_block_info();
            return pushWord(
                self,
                .GASLIMIT,
                cursor,
                s,
                gas_left,
                @truncate(@as(u256, block_info.gas_limit)),
                "GASLIMIT requires stack space",
            );
        }

        /// CHAINID opcode (0x46) - Get the chain ID.
        /// Stack: [] → [chain_id]
        pub fn chainid(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .CHAINID, cursor, s, gas_left);
            return pushWord(
                self,
                .CHAINID,
                cursor,
                s,
                gas_left,
                @truncate(@as(u256, self.getEvm().get_chain_id())),
                "CHAINID requires stack space",
            );
        }

        /// SELFBALANCE opcode (0x47) - Get balance of currently executing account.
        /// Stack: [] → [balance]
        pub fn selfbalance(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.SELFBALANCE, cursor);
            const bal = self.getEvm().get_balance(self.contract_address);
            const balance_word = @as(WordType, @truncate(bal));
            {
                (&self.getEvm().tracer).assert(
                    self.stack.size() < @TypeOf(self.stack).stack_capacity,
                    "SELFBALANCE requires stack space",
                );
            }
            self.stack.push_unsafe(balance_word);
            return dispatch_next.nextInstruction(FrameType, self, cursor, .SELFBALANCE);
        }

        /// BASEFEE opcode (0x48) - Get the current block's base fee.
        /// Stack: [] → [base_fee]
        pub fn basefee(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .BASEFEE, cursor, s, gas_left);
            const block_info = self.getEvm().get_block_info();
            return pushWord(
                self,
                .BASEFEE,
                cursor,
                s,
                gas_left,
                @truncate(block_info.base_fee),
                "BASEFEE requires stack space",
            );
        }

        /// BLOBHASH opcode (0x49) - Get versioned hashes of blob transactions.
        /// Stack: [index] → [hash]
        ///
        /// Written against the register ABI: the hash comes from the transaction
        /// context the EVM already holds, so there is no host work to hand over to.
        /// An index at or past the number of hashes, however large, gives zero.
        ///
        /// It continues through `N.next`, so the tracer's post-instruction hook runs:
        /// the reference interpreter is given the transaction's versioned hashes and
        /// confirms the value pushed here.
        pub fn blobhash(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .BLOBHASH, cursor, s, gas_left);
            if (comptime N.traced) (&self.getEvm().tracer).assert(s.size(self) >= 1, "BLOBHASH requires 1 stack item");
            const index = s.peek_unsafe();
            // Versioned hashes are transaction-level context, not block data.
            const hash_word: WordType = if (self.getEvm().get_blob_hash(index)) |hash|
                @truncate(memory_mod.loadWordBigEndian(&hash))
            else
                0;
            s.set_top_unsafe(hash_word);
            return N.next(self, .BLOBHASH, cursor, s, gas_left);
        }

        /// BLOBBASEFEE opcode (0x4a) - Get the current block's blob base fee.
        /// Stack: [] → [blob_base_fee]
        pub fn blobbasefee(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .BLOBBASEFEE, cursor, s, gas_left);
            const block_info = self.getEvm().get_block_info();
            return pushWord(
                self,
                .BLOBBASEFEE,
                cursor,
                s,
                gas_left,
                @truncate(block_info.blob_base_fee),
                "BLOBBASEFEE requires stack space",
            );
        }

        /// SLOTNUM opcode (0x4b) - Get the current block's consensus slot number (EIP-7843, Amsterdam+).
        /// Stack: [] → [slot_number]
        pub fn slotnum(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .SLOTNUM, cursor, s, gas_left);
            const block_info = self.getEvm().get_block_info();
            return pushWord(
                self,
                .SLOTNUM,
                cursor,
                s,
                gas_left,
                @truncate(block_info.slot_number),
                "SLOTNUM requires stack space",
            );
        }

        /// GAS opcode (0x5A) - Get the amount of available gas.
        /// Stack: [] → [gas]
        pub fn gas(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .GAS, cursor, s, gas_left);
            // Dispatch charges this instruction's gas with its basic block before the handler
            // runs, so the live gas register (`gas_left`) is the value to push. `frame.gas_remaining` is
            // stale here. GasType is signed for cheap out-of-gas detection: a negative counter
            // never reaches GAS, and reads as zero if it somehow does.
            const gas_u64: u64 = if (gas_left < 0) 0 else @intCast(gas_left);
            return pushWord(self, .GAS, cursor, s, gas_left, @as(WordType, gas_u64), "GAS requires stack space");
        }

        /// PC opcode (0x58) - Get the value of the program counter prior to the increment.
        /// Stack: [] → [pc]
        ///
        /// Modern Solidity (v0.8.20+) deprecated PC opcode usage as it breaks
        /// composability with EVM Object Format (EOF) and zkEVM compatibility. The opcode
        /// reveals low-level EVM implementation details that make bytecode position-dependent,
        /// preventing code reuse and optimization. Solidity now uses relative jumps and
        /// PC-free patterns for better portability across EVM implementations.
        pub fn pc(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas_left: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            @branchHint(.cold);
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .PC, cursor, s, gas_left);
            // The PC value is schedule metadata. Stack bounds are validated per basic block.
            const op_data = dispatch_opcode_data.getOpData(.PC, Dispatch, Dispatch.Item, cursor);
            return pushWord(self, .PC, cursor, s, gas_left, op_data.metadata.value, "PC requires stack space");
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const test_address_utils = @import("address_utils.zig");
const BlockInfo = @import("../block/block_info.zig").BlockInfo(.{});
const TestEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });

/// Test-only address from its numeric value.
fn testAddress(value: u160) Address {
    var bytes: [20]u8 = undefined;
    std.mem.writeInt(u160, &bytes, value, .big);
    return .{ .bytes = bytes };
}

const origin_value: u160 = 0xA11CE;
const contract_value: u160 = 0xC0DE;
const helper_value: u160 = 0xCA11;
const one_ether: u256 = 1_000_000_000_000_000_000;

/// Test-only bytecode builder.
const TestProgram = struct {
    code: [24576]u8 = undefined,
    len: usize = 0,

    fn byte(self: *TestProgram, value: u8) !void {
        if (self.len == self.code.len) return error.ProgramTooLong;
        self.code[self.len] = value;
        self.len += 1;
    }

    fn op(self: *TestProgram, opcode: Opcode) !void {
        try self.byte(@backingInt(opcode));
    }

    /// Pushes `value` with the shortest PUSH (PUSH0 for zero).
    fn push(self: *TestProgram, value: u256) !void {
        const width: usize = (256 - @as(usize, @clz(value)) + 7) / 8;
        try self.byte(@intCast(0x5f + width));
        var word: [32]u8 = undefined;
        std.mem.writeInt(u256, &word, value, .big);
        for (word[32 - width ..]) |b| try self.byte(b);
    }

    /// Writes `data` to memory at `offset` with one MSTORE8 per byte.
    fn store(self: *TestProgram, offset: u32, data: []const u8) !void {
        for (data, 0..) |b, index| {
            try self.push(b);
            try self.push(offset + index);
            try self.op(.MSTORE8);
        }
    }

    /// Pops the top `count` items into memory words 0, 1, ...: the top item first.
    fn storeTop(self: *TestProgram, count: usize) !void {
        for (0..count) |index| {
            try self.push(index * 32);
            try self.op(.MSTORE);
        }
    }

    /// RETURN of memory `[offset, offset + length)`.
    fn returnMemory(self: *TestProgram, offset: u256, length: u256) !void {
        try self.push(length);
        try self.push(offset);
        try self.op(.RETURN);
    }

    /// Returns the top `count` stack items, the top item first.
    fn returnTop(self: *TestProgram, count: usize) !void {
        try self.storeTop(count);
        try self.returnMemory(0, count * 32);
    }

    /// STATICCALL of `address` with no input and all gas; leaves the success flag.
    fn staticCall(self: *TestProgram, address: u160) !void {
        for (0..4) |_| try self.push(0);
        try self.push(address);
        try self.op(.GAS);
        try self.op(.STATICCALL);
    }

    fn slice(self: *const TestProgram) []const u8 {
        return self.code[0..self.len];
    }
};

const Account = struct {
    address: Address,
    balance: u256 = 0,
    nonce: u64 = 0,
    code: []const u8 = &.{},
};

const default_block = BlockInfo{
    .number = 1,
    .timestamp = 1000,
    .difficulty = 0,
    .gas_limit = 30_000_000,
    .coinbase = primitives.ZERO_ADDRESS,
    .base_fee = 0,
    .prev_randao = @as([32]u8, @splat(0)),
};

const Setup = struct {
    /// Code of the contract at `contract_value`.
    code: []const u8,
    /// Called account; the contract when null.
    to: ?Address = null,
    input: []const u8 = &.{},
    value: u256 = 0,
    gas: u64 = 1_000_000,
    gas_price: u256 = 0,
    contract_balance: u256 = 0,
    accounts: []const Account = &.{},
    block: BlockInfo = default_block,
    /// Versioned hashes; non-empty makes the transaction an EIP-4844 blob transaction.
    blob_hashes: []const [32]u8 = &.{},
};

/// Runs one transaction from the origin (balance 10^24) to `setup.to`. The caller owns the result.
fn run(setup: Setup) !TestEvm.CallResult {
    const allocator = testing.allocator;
    var db = TestEvm.Db.init(allocator);
    defer db.deinit();

    const origin = testAddress(origin_value);
    const contract = Account{
        .address = testAddress(contract_value),
        .balance = setup.contract_balance,
        .code = setup.code,
    };
    const sender = Account{ .address = origin, .balance = 1_000_000_000_000_000_000_000_000 };
    for ([_]Account{ sender, contract }) |account| try install(&db, account);
    for (setup.accounts) |account| try install(&db, account);

    const block = setup.block;
    var evm = try TestEvm.init(allocator, &db, block, .{
        .gas_limit = setup.gas,
        .coinbase = block.coinbase,
        .chain_id = block.chain_id,
        .blob_versioned_hashes = setup.blob_hashes,
        .is_blob_transaction = setup.blob_hashes.len != 0,
        .max_fee_per_blob_gas = block.blob_base_fee,
        .allow_gas_price_below_base_fee = true,
    }, setup.gas_price, origin);
    defer evm.deinit();

    return evm.call(.{ .call = .{
        .caller = origin,
        .to = setup.to orelse contract.address,
        .value = setup.value,
        .input = setup.input,
        .gas = setup.gas,
    } });
}

fn install(db: *TestEvm.Db, account: Account) !void {
    const code_hash = if (account.code.len == 0) primitives.EMPTY_CODE_HASH else try db.set_code(account.code);
    try db.set_account(account.address.bytes, .{
        .balance = account.balance,
        .nonce = account.nonce,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
}

/// Runs `setup` and returns its single returned word; the run must succeed.
fn runWord(setup: Setup) !u256 {
    var result = try run(setup);
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 32), result.output.len);
    return std.mem.readInt(u256, result.output[0..32], .big);
}

/// Runs `setup` and asserts an exceptional halt: no success, no REVERT, all gas spent.
fn expectHalt(setup: Setup) !void {
    var result = try run(setup);
    defer result.deinit(testing.allocator);
    try testing.expect(!result.success);
    try testing.expect(!result.reverted);
    try testing.expectEqual(@as(u64, 0), result.gas_left);
}

/// Runs `setup` and asserts it returns exactly `expected`.
fn expectOutput(setup: Setup, expected: []const u8) !void {
    var result = try run(setup);
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqualSlices(u8, expected, result.output);
}

/// Code that pushes the result of `opcode` and returns it.
fn opcodeProgram(opcode: Opcode) !TestProgram {
    var program = TestProgram{};
    try program.op(opcode);
    try program.returnTop(1);
    return program;
}

/// Code that returns `data`.
fn returner(data: []const u8) !TestProgram {
    var program = TestProgram{};
    try program.store(0, data);
    try program.returnMemory(0, data.len);
    return program;
}

/// Code that STATICCALLs the helper account, then RETURNDATACOPYs `length` bytes from
/// `offset` to memory `dest` and returns memory `[dest, dest + length)`.
fn returnDataCopier(dest: u256, offset: u256, length: u256) !TestProgram {
    var program = TestProgram{};
    try program.staticCall(helper_value);
    try program.op(.POP);
    try program.push(length);
    try program.push(offset);
    try program.push(dest);
    try program.op(.RETURNDATACOPY);
    try program.returnMemory(dest, length);
    return program;
}

/// A 32-byte value with every byte `fill`.
fn filled(fill: u8) [32]u8 {
    return @splat(fill);
}

/// An EIP-4844 versioned hash: version byte 0x01, then `fill`.
fn versionedHash(fill: u8) [32]u8 {
    var hash: [32]u8 = @splat(fill);
    hash[0] = 0x01;
    return hash;
}

test "ADDRESS opcode" {
    const program = try opcodeProgram(.ADDRESS);
    try testing.expectEqual(@as(u256, contract_value), try runWord(.{ .code = program.slice() }));
}

test "BALANCE opcode" {
    var program = TestProgram{};
    try program.push(0x1234);
    try program.op(.BALANCE);
    try program.returnTop(1);
    const accounts = [_]Account{.{ .address = testAddress(0x1234), .balance = one_ether }};
    try testing.expectEqual(one_ether, try runWord(.{ .code = program.slice(), .accounts = &accounts }));
}

/// Code that CALLs the contract and returns what the contract returned.
fn relay() !TestProgram {
    var program = TestProgram{};
    for (0..5) |_| try program.push(0);
    try program.push(contract_value);
    try program.op(.GAS);
    try program.op(.CALL);
    try program.op(.POP);
    try program.op(.RETURNDATASIZE);
    try program.push(0);
    try program.push(0);
    try program.op(.RETURNDATACOPY);
    try program.op(.RETURNDATASIZE);
    try program.push(0);
    try program.op(.RETURN);
    return program;
}

test "ORIGIN opcode" {
    const program = try opcodeProgram(.ORIGIN);
    try testing.expectEqual(@as(u256, origin_value), try runWord(.{ .code = program.slice() }));
    // In a nested call ORIGIN is still the transaction sender.
    const entry = try relay();
    const accounts = [_]Account{.{ .address = testAddress(helper_value), .code = entry.slice() }};
    const setup = Setup{ .code = program.slice(), .to = testAddress(helper_value), .accounts = &accounts };
    try testing.expectEqual(@as(u256, origin_value), try runWord(setup));
}

test "CALLER opcode" {
    const program = try opcodeProgram(.CALLER);
    try testing.expectEqual(@as(u256, origin_value), try runWord(.{ .code = program.slice() }));
    // In a nested call CALLER is the calling contract.
    const entry = try relay();
    const accounts = [_]Account{.{ .address = testAddress(helper_value), .code = entry.slice() }};
    const setup = Setup{ .code = program.slice(), .to = testAddress(helper_value), .accounts = &accounts };
    try testing.expectEqual(@as(u256, helper_value), try runWord(setup));
}

test "CALLVALUE opcode" {
    const program = try opcodeProgram(.CALLVALUE);
    try testing.expectEqual(@as(u256, 123456789), try runWord(.{ .code = program.slice(), .value = 123456789 }));
}

test "CALLDATALOAD opcode" {
    const calldata = [_]u8{ 0xFF, 0xEE, 0xDD, 0xCC } ++ @as([28]u8, @splat(0));
    var program = TestProgram{};
    try program.push(0);
    try program.op(.CALLDATALOAD);
    try program.returnTop(1);
    const expected = @as(u256, 0xFFEEDDCC) << (28 * 8);
    try testing.expectEqual(expected, try runWord(.{ .code = program.slice(), .input = &calldata }));
}

test "CALLDATASIZE opcode" {
    const program = try opcodeProgram(.CALLDATASIZE);
    const calldata = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    try testing.expectEqual(@as(u256, 8), try runWord(.{ .code = program.slice(), .input = &calldata }));
}

/// Code that CALLDATACOPYs `length` bytes from `offset` to memory 0 and returns them.
fn calldataCopier(offset: u256, length: u256) !TestProgram {
    var program = TestProgram{};
    try program.push(length);
    try program.push(offset);
    try program.push(0);
    try program.op(.CALLDATACOPY);
    try program.returnMemory(0, length);
    return program;
}

test "CALLDATACOPY opcode" {
    const calldata = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF };
    const program = try calldataCopier(1, 4);
    try expectOutput(.{ .code = program.slice(), .input = &calldata }, &.{ 0xBB, 0xCC, 0xDD, 0xEE });
}

test "CODESIZE opcode" {
    const program = try opcodeProgram(.CODESIZE);
    try testing.expectEqual(@as(u256, program.len), try runWord(.{ .code = program.slice() }));
}

test "CODECOPY opcode" {
    var program = TestProgram{};
    try program.push(4);
    try program.push(0);
    try program.push(0);
    try program.op(.CODECOPY);
    try program.returnMemory(0, 4);
    try expectOutput(.{ .code = program.slice() }, program.code[0..4]);
}

test "GASPRICE opcode" {
    const program = try opcodeProgram(.GASPRICE);
    const gas_price: u256 = 25_000_000_000;
    try testing.expectEqual(gas_price, try runWord(.{ .code = program.slice(), .gas_price = gas_price }));
}

test "EXTCODESIZE opcode" {
    var program = TestProgram{};
    try program.push(0x99);
    try program.op(.EXTCODESIZE);
    try program.returnTop(1);
    const accounts = [_]Account{.{ .address = testAddress(0x99), .code = &.{ 0x60, 0x00, 0x60, 0x00, 0x50 } }};
    try testing.expectEqual(@as(u256, 5), try runWord(.{ .code = program.slice(), .accounts = &accounts }));
}

/// Code that EXTCODECOPYs `length` bytes of `address`'s code from `offset` to memory 0
/// over 32 bytes of 0xFF, and returns memory `[0, 32)`.
fn extcodeCopier(address: u160, offset: u256, length: u256) !TestProgram {
    var program = TestProgram{};
    try program.push(std.math.maxInt(u256));
    try program.push(0);
    try program.op(.MSTORE);
    try program.push(length);
    try program.push(offset);
    try program.push(0);
    try program.push(address);
    try program.op(.EXTCODECOPY);
    try program.returnMemory(0, 32);
    return program;
}

test "EXTCODECOPY opcode" {
    const program = try extcodeCopier(0x88, 1, 4);
    const accounts = [_]Account{.{ .address = testAddress(0x88), .code = &.{ 0xDE, 0xAD, 0xBE, 0xEF, 0xCA, 0xFE } }};
    const expected = [_]u8{ 0xAD, 0xBE, 0xEF, 0xCA } ++ @as([28]u8, @splat(0xFF));
    try expectOutput(.{ .code = program.slice(), .accounts = &accounts }, &expected);
}

/// Code that returns EXTCODEHASH of `address`.
fn extcodehashProgram(address: u256) !TestProgram {
    var program = TestProgram{};
    try program.push(address);
    try program.op(.EXTCODEHASH);
    try program.returnTop(1);
    return program;
}

test "EXTCODEHASH opcode - existing account with code" {
    const code = [_]u8{ 0x60, 0x00 };
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&code, &hash, .{});
    const program = try extcodehashProgram(0x77);
    const accounts = [_]Account{.{ .address = testAddress(0x77), .code = &code }};
    const word = try runWord(.{ .code = program.slice(), .accounts = &accounts });
    try testing.expectEqual(std.mem.readInt(u256, &hash, .big), word);
}

test "EXTCODEHASH opcode - existing account without code" {
    const program = try extcodehashProgram(0x66);
    const accounts = [_]Account{.{ .address = testAddress(0x66), .balance = 1 }};
    const expected: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;
    try testing.expectEqual(expected, try runWord(.{ .code = program.slice(), .accounts = &accounts }));
}

test "EXTCODEHASH opcode - non-existent account" {
    const program = try extcodehashProgram(std.math.maxInt(u256));
    try testing.expectEqual(@as(u256, 0), try runWord(.{ .code = program.slice() }));
}

/// Code that STATICCALLs the helper account and returns RETURNDATASIZE.
fn returnDataSizer() !TestProgram {
    var program = TestProgram{};
    try program.staticCall(helper_value);
    try program.op(.POP);
    try program.op(.RETURNDATASIZE);
    try program.returnTop(1);
    return program;
}

test "RETURNDATASIZE opcode" {
    const callee = try returner(&.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 });
    const accounts = [_]Account{.{ .address = testAddress(helper_value), .code = callee.slice() }};
    const program = try returnDataSizer();
    try testing.expectEqual(@as(u256, 10), try runWord(.{ .code = program.slice(), .accounts = &accounts }));
}

test "RETURNDATACOPY opcode" {
    const callee = try returner(&.{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 });
    const accounts = [_]Account{.{ .address = testAddress(helper_value), .code = callee.slice() }};
    const program = try returnDataCopier(0, 2, 3);
    try expectOutput(.{ .code = program.slice(), .accounts = &accounts }, &.{ 0x33, 0x44, 0x55 });
}

const current_block: u64 = 12345678;

/// The 256 most recent block hashes before `current_block`, newest first; the hash
/// of block n has every byte equal to n & 0xFF.
fn recentHashes() [256][32]u8 {
    var hashes: [256][32]u8 = undefined;
    for (&hashes, 0..) |*hash, index| hash.* = filled(@truncate(current_block - 1 - index));
    return hashes;
}

/// BLOCKHASH of `requested` in block `current_block`.
fn blockhashOf(requested: u256) !u256 {
    const hashes = recentHashes();
    var block = default_block;
    block.number = current_block;
    block.block_hashes = &hashes;
    var program = TestProgram{};
    try program.push(requested);
    try program.op(.BLOCKHASH);
    try program.returnTop(1);
    return runWord(.{ .code = program.slice(), .block = block });
}

test "BLOCKHASH opcode" {
    const expected = filled(@truncate(current_block - 1));
    try testing.expectEqual(std.mem.readInt(u256, &expected, .big), try blockhashOf(current_block - 1));
}

test "COINBASE opcode" {
    const coinbase: u160 = 0xF0 << 152;
    var block = default_block;
    block.coinbase = testAddress(coinbase);
    const program = try opcodeProgram(.COINBASE);
    try testing.expectEqual(@as(u256, coinbase), try runWord(.{ .code = program.slice(), .block = block }));
}

test "TIMESTAMP opcode" {
    var block = default_block;
    block.timestamp = 1234567890;
    const program = try opcodeProgram(.TIMESTAMP);
    try testing.expectEqual(@as(u256, 1234567890), try runWord(.{ .code = program.slice(), .block = block }));
}

test "NUMBER opcode" {
    var block = default_block;
    block.number = current_block;
    const program = try opcodeProgram(.NUMBER);
    try testing.expectEqual(@as(u256, current_block), try runWord(.{ .code = program.slice(), .block = block }));
}

test "DIFFICULTY opcode" {
    // From the Merge, 0x44 is PREVRANDAO: it reads prev_randao, not difficulty.
    var block = default_block;
    block.difficulty = 1000000;
    std.mem.writeInt(u256, &block.prev_randao, 999999999, .big);
    const program = try opcodeProgram(.DIFFICULTY);
    try testing.expectEqual(@as(u256, 999999999), try runWord(.{ .code = program.slice(), .block = block }));
}

test "GASLIMIT opcode" {
    const program = try opcodeProgram(.GASLIMIT);
    try testing.expectEqual(@as(u256, 30_000_000), try runWord(.{ .code = program.slice() }));
}

test "CHAINID opcode" {
    var block = default_block;
    block.chain_id = 56;
    const program = try opcodeProgram(.CHAINID);
    try testing.expectEqual(@as(u256, 56), try runWord(.{ .code = program.slice(), .block = block }));
}

test "SELFBALANCE opcode" {
    const program = try opcodeProgram(.SELFBALANCE);
    try testing.expectEqual(one_ether, try runWord(.{ .code = program.slice(), .contract_balance = one_ether }));
}

test "BASEFEE opcode" {
    var block = default_block;
    block.base_fee = 15_000_000_000;
    const program = try opcodeProgram(.BASEFEE);
    try testing.expectEqual(@as(u256, 15_000_000_000), try runWord(.{ .code = program.slice(), .block = block }));
}

/// BLOBHASH of `index` in a blob transaction with three versioned hashes.
fn blobhashOf(index: u256) !u256 {
    const hashes = [_][32]u8{ versionedHash(0xAA), versionedHash(0xAB), versionedHash(0xAC) };
    var block = default_block;
    block.blob_base_fee = 1;
    var program = TestProgram{};
    try program.push(index);
    try program.op(.BLOBHASH);
    try program.returnTop(1);
    return runWord(.{ .code = program.slice(), .block = block, .blob_hashes = &hashes });
}

test "BLOBHASH opcode" {
    const expected = versionedHash(0xAB);
    try testing.expectEqual(std.mem.readInt(u256, &expected, .big), try blobhashOf(1));
}

test "BLOBBASEFEE opcode" {
    var block = default_block;
    block.blob_base_fee = 7;
    const program = try opcodeProgram(.BLOBBASEFEE);
    try testing.expectEqual(@as(u256, 7), try runWord(.{ .code = program.slice(), .block = block }));
}

test "GAS opcode" {
    // 1,000,000 minus the 21,000 intrinsic gas minus GAS's own 2.
    const program = try opcodeProgram(.GAS);
    try testing.expectEqual(@as(u256, 978_998), try runWord(.{ .code = program.slice() }));
}

/// Code that runs `padding` JUMPDESTs, then returns PC.
fn pcAfter(padding: usize) !u256 {
    var program = TestProgram{};
    for (0..padding) |_| try program.op(.JUMPDEST);
    try program.op(.PC);
    try program.returnTop(1);
    return runWord(.{ .code = program.slice() });
}

test "PC opcode" {
    try testing.expectEqual(@as(u256, 42), try pcAfter(42));
}

test "Address conversion helpers - boundary values" {
    const addresses = [_]Address{
        testAddress(0),
        testAddress(std.math.maxInt(u160)),
        testAddress(0x1234 << 144),
        testAddress(0xFF),
        testAddress(0x80 << 152),
    };
    for (addresses) |address| {
        const word = test_address_utils.toWord(u256, address);
        try testing.expectEqual(@as(u256, std.mem.readInt(u160, &address.bytes, .big)), word);
        try testing.expectEqualSlices(u8, &address.bytes, &test_address_utils.fromWord(u256, word).bytes);
    }
}

test "ADDRESS opcode - various contract addresses" {
    // Address 1 is the ECRECOVER precompile, so 0xFF stands for a small address.
    const addresses = [_]u160{ 0, std.math.maxInt(u160), 0xFF, 0xDEADBEEF << 128 };
    const program = try opcodeProgram(.ADDRESS);
    for (addresses) |address| {
        const accounts = [_]Account{.{ .address = testAddress(address), .code = program.slice() }};
        const setup = Setup{ .code = &.{}, .to = testAddress(address), .accounts = &accounts };
        try testing.expectEqual(@as(u256, address), try runWord(setup));
    }
}

test "BALANCE opcode - address overflow handling" {
    // Only the low 160 bits of the operand name the account.
    var program = TestProgram{};
    try program.push(std.math.maxInt(u256));
    try program.op(.BALANCE);
    try program.returnTop(1);
    const accounts = [_]Account{.{ .address = testAddress(std.math.maxInt(u160)), .balance = one_ether }};
    try testing.expectEqual(one_ether, try runWord(.{ .code = program.slice(), .accounts = &accounts }));
}

test "CALLDATALOAD opcode - edge cases" {
    const calldata = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05 };
    const cases = [_]struct { offset: u256, expected: u256 }{
        .{ .offset = 0, .expected = @as(u256, 0x0102030405) << 216 },
        .{ .offset = 5, .expected = 0 },
        .{ .offset = 100, .expected = 0 },
        .{ .offset = std.math.maxInt(u256), .expected = 0 },
        .{ .offset = 3, .expected = @as(u256, 0x0405) << 240 },
    };
    for (cases) |case| {
        var program = TestProgram{};
        try program.push(case.offset);
        try program.op(.CALLDATALOAD);
        try program.returnTop(1);
        try testing.expectEqual(case.expected, try runWord(.{ .code = program.slice(), .input = &calldata }));
    }
}

test "CALLDATACOPY opcode - boundary conditions" {
    const calldata = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE };

    // A zero-length copy touches no memory, even at an unreachable destination.
    var empty = TestProgram{};
    try empty.push(0);
    try empty.push(0);
    try empty.push(std.math.maxInt(u256));
    try empty.op(.CALLDATACOPY);
    try empty.op(.MSIZE);
    try empty.returnTop(1);
    try testing.expectEqual(@as(u256, 0), try runWord(.{ .code = empty.slice(), .input = &calldata }));

    // Bytes past the end of calldata read as zero.
    const padded = try calldataCopier(3, 5);
    try expectOutput(.{ .code = padded.slice(), .input = &calldata }, &.{ 0xDD, 0xEE, 0x00, 0x00, 0x00 });

    // A destination past addressable memory is an exceptional halt.
    var overflow = TestProgram{};
    try overflow.push(1);
    try overflow.push(0);
    try overflow.push(std.math.maxInt(u256));
    try overflow.op(.CALLDATACOPY);
    try expectHalt(.{ .code = overflow.slice(), .input = &calldata });
}

test "CODECOPY opcode - edge cases" {
    // Copy 5 bytes from CODESIZE - 2: the last two code bytes, then zeros.
    var tail = TestProgram{};
    try tail.push(5);
    try tail.push(2);
    try tail.op(.CODESIZE);
    try tail.op(.SUB);
    try tail.push(0);
    try tail.op(.CODECOPY);
    try tail.returnMemory(0, 5);
    var expected_tail: [5]u8 = @splat(0);
    @memcpy(expected_tail[0..2], tail.code[tail.len - 2 .. tail.len]);
    try expectOutput(.{ .code = tail.slice() }, &expected_tail);

    // An offset past the end of the code copies zeros over the existing memory.
    var past = TestProgram{};
    try past.push(std.math.maxInt(u256));
    try past.push(0);
    try past.op(.MSTORE);
    try past.push(32);
    try past.push(1000);
    try past.push(0);
    try past.op(.CODECOPY);
    try past.returnMemory(0, 32);
    try expectOutput(.{ .code = past.slice() }, &(@as([32]u8, @splat(0))));
}

test "EXTCODECOPY opcode - boundary conditions" {
    const accounts = [_]Account{.{ .address = testAddress(0x99), .code = &.{ 0x11, 0x22, 0x33 } }};
    const padded = try extcodeCopier(0x99, 1, 5);
    const expected_padded = [_]u8{ 0x22, 0x33, 0x00, 0x00, 0x00 } ++ @as([27]u8, @splat(0xFF));
    try expectOutput(.{ .code = padded.slice(), .accounts = &accounts }, &expected_padded);

    // An account without code copies zeros.
    const absent = try extcodeCopier(0x77, 0, 4);
    const expected_absent = @as([4]u8, @splat(0)) ++ @as([28]u8, @splat(0xFF));
    try expectOutput(.{ .code = absent.slice(), .accounts = &accounts }, &expected_absent);
}

test "RETURNDATACOPY opcode - strict bounds checking" {
    const return_data = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    const callee = try returner(&return_data);
    const accounts = [_]Account{.{ .address = testAddress(helper_value), .code = callee.slice() }};

    const exact = try returnDataCopier(0, 0, 4);
    try expectOutput(.{ .code = exact.slice(), .accounts = &accounts }, &return_data);

    // Unlike CALLDATACOPY, reading past the end of the return data halts (EIP-211).
    const past_end = try returnDataCopier(0, 2, 3);
    try expectHalt(.{ .code = past_end.slice(), .accounts = &accounts });
    const offset_past_end = try returnDataCopier(0, 5, 1);
    try expectHalt(.{ .code = offset_past_end.slice(), .accounts = &accounts });
}

test "RETURNDATASIZE - comprehensive tests" {
    const sizes = [_]usize{ 0, 1, 32, 64, 128, 256, 1024, 4096 };
    const program = try returnDataSizer();
    for (sizes) |size| {
        var callee = TestProgram{};
        try callee.returnMemory(0, size);
        const accounts = [_]Account{.{ .address = testAddress(helper_value), .code = callee.slice() }};
        try testing.expectEqual(@as(u256, size), try runWord(.{ .code = program.slice(), .accounts = &accounts }));
    }
}

test "RETURNDATACOPY - comprehensive tests" {
    const whole_data = [_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 };
    const whole_callee = try returner(&whole_data);
    const whole_accounts = [_]Account{.{ .address = testAddress(helper_value), .code = whole_callee.slice() }};
    const whole = try returnDataCopier(0, 0, 8);
    try expectOutput(.{ .code = whole.slice(), .accounts = &whole_accounts }, &whole_data);

    const part_callee = try returner(&.{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF });
    const part_accounts = [_]Account{.{ .address = testAddress(helper_value), .code = part_callee.slice() }};
    const part = try returnDataCopier(10, 2, 3);
    try expectOutput(.{ .code = part.slice(), .accounts = &part_accounts }, &.{ 0xCC, 0xDD, 0xEE });

    const one_callee = try returner(&.{0x42});
    const one_accounts = [_]Account{.{ .address = testAddress(helper_value), .code = one_callee.slice() }};
    const zero_length = try returnDataCopier(0, 0, 0);
    try expectOutput(.{ .code = zero_length.slice(), .accounts = &one_accounts }, &.{});
}

test "RETURNDATACOPY opcode - zero length past the end halts" {
    // EIP-211: offset + length beyond the return data halts even when length is zero.
    const callee = try returner(&.{0x42});
    const accounts = [_]Account{.{ .address = testAddress(helper_value), .code = callee.slice() }};
    const program = try returnDataCopier(0, 2, 0);
    try expectHalt(.{ .code = program.slice(), .accounts = &accounts });
}

test "BLOCKHASH opcode - edge cases" {
    try testing.expectEqual(@as(u256, 0), try blockhashOf(current_block - 257));
    try testing.expectEqual(@as(u256, 0), try blockhashOf(current_block + 1));
    try testing.expectEqual(@as(u256, 0), try blockhashOf(current_block));
    const oldest = filled(@truncate(current_block - 256));
    try testing.expectEqual(std.mem.readInt(u256, &oldest, .big), try blockhashOf(current_block - 256));
}

test "BLOCKHASH opcode - operand above 64 bits never aliases a recent block" {
    try testing.expectEqual(@as(u256, 0), try blockhashOf((@as(u256, 1) << 64) + current_block - 1));
}

test "Block info opcodes - various values" {
    var block = default_block;
    block.coinbase = testAddress(std.math.maxInt(u160));
    block.timestamp = std.math.maxInt(u64);
    block.number = std.math.maxInt(u64);
    block.prev_randao = filled(0xFF);
    var program = TestProgram{};
    try program.op(.COINBASE);
    try program.op(.TIMESTAMP);
    try program.op(.NUMBER);
    try program.op(.DIFFICULTY);
    try program.returnTop(4);
    var result = try run(.{ .code = program.slice(), .block = block });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 128), result.output.len);
    const expected = [_]u256{
        std.math.maxInt(u256), // PREVRANDAO
        std.math.maxInt(u64), // NUMBER
        std.math.maxInt(u64), // TIMESTAMP
        std.math.maxInt(u160), // COINBASE
    };
    for (expected, 0..) |value, index| {
        try testing.expectEqual(value, std.mem.readInt(u256, result.output[index * 32 ..][0..32], .big));
    }
}

test "BLOBHASH opcode - index boundaries" {
    for ([_]u8{ 0, 1, 2 }) |index| {
        const expected = versionedHash(0xAA + index);
        try testing.expectEqual(std.mem.readInt(u256, &expected, .big), try blobhashOf(index));
    }
    try testing.expectEqual(@as(u256, 0), try blobhashOf(3));
    try testing.expectEqual(@as(u256, 0), try blobhashOf(std.math.maxInt(u256)));
}

test "BLOBHASH opcode - zero outside a blob transaction" {
    var program = TestProgram{};
    try program.push(0);
    try program.op(.BLOBHASH);
    try program.returnTop(1);
    try testing.expectEqual(@as(u256, 0), try runWord(.{ .code = program.slice() }));
}

test "GAS opcode - reports the gas left for several limits" {
    const program = try opcodeProgram(.GAS);
    for ([_]u64{ 21_000 + 100, 100_000, 1_000_000 }) |gas| {
        try testing.expectEqual(@as(u256, gas - 21_000 - 2), try runWord(.{ .code = program.slice(), .gas = gas }));
    }

    // Between two GAS readings: PUSH1 (3), POP (2) and the second GAS (2).
    var pair = TestProgram{};
    try pair.op(.GAS);
    try pair.push(1);
    try pair.op(.POP);
    try pair.op(.GAS);
    try pair.op(.SWAP1);
    try pair.op(.SUB);
    try pair.returnTop(1);
    try testing.expectEqual(@as(u256, 7), try runWord(.{ .code = pair.slice() }));
}

test "PC opcode - various program counter values" {
    for ([_]usize{ 0, 1, 255, 256, 24000 }) |pc| {
        try testing.expectEqual(@as(u256, pc), try pcAfter(pc));
    }
}

test "Context opcodes - stack underflow" {
    const cases = [_]struct { items: usize, opcode: Opcode }{
        .{ .items = 0, .opcode = .BALANCE },
        .{ .items = 0, .opcode = .CALLDATALOAD },
        .{ .items = 0, .opcode = .CALLDATACOPY },
        .{ .items = 1, .opcode = .CALLDATACOPY },
        .{ .items = 2, .opcode = .CALLDATACOPY },
    };
    for (cases) |case| {
        var program = TestProgram{};
        for (0..case.items) |_| try program.push(0);
        try program.op(case.opcode);
        try expectHalt(.{ .code = program.slice() });
    }
}

test "Context opcodes - stack overflow" {
    // ADDRESS on a full 1024-item stack halts; with one free slot it succeeds.
    var full = TestProgram{};
    for (0..1024) |_| try full.op(.PUSH0);
    try full.op(.ADDRESS);
    try expectHalt(.{ .code = full.slice() });

    var almost = TestProgram{};
    for (0..1023) |_| try almost.op(.PUSH0);
    try almost.op(.ADDRESS);
    var result = try run(.{ .code = almost.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
}

test "Memory copy operations - large offsets" {
    // The copy would end past the 0xFFFFFF-byte memory limit.
    var program = TestProgram{};
    try program.push(32);
    try program.push(0);
    try program.push(0xFFFFFF - 10);
    try program.op(.CALLDATACOPY);
    try expectHalt(.{ .code = program.slice(), .input = &.{ 0x11, 0x22, 0x33, 0x44 } });
}

test "EXTCODEHASH opcode - empty code hash constant" {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&.{}, &hash, .{});
    try testing.expectEqualSlices(u8, &hash, &primitives.EMPTY_CODE_HASH);
    const expected: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;
    try testing.expectEqual(expected, std.mem.readInt(u256, &hash, .big));
}

test "Chain ID values" {
    const program = try opcodeProgram(.CHAINID);
    for ([_]u64{ 1, 56, 137, 42161, std.math.maxInt(u64) }) |chain_id| {
        var block = default_block;
        block.chain_id = chain_id;
        try testing.expectEqual(@as(u256, chain_id), try runWord(.{ .code = program.slice(), .block = block }));
    }
}

test "RETURNDATASIZE and RETURNDATACOPY basic functionality" {
    const return_data = [_]u8{ 0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0 };
    const callee = try returner(&return_data);
    const accounts = [_]Account{.{ .address = testAddress(helper_value), .code = callee.slice() }};
    // Returns [size before the call, size after it] and then the copied data.
    var program = TestProgram{};
    try program.op(.RETURNDATASIZE);
    try program.staticCall(helper_value);
    try program.op(.POP);
    try program.op(.RETURNDATASIZE);
    try program.push(8);
    try program.push(0);
    try program.push(64);
    try program.op(.RETURNDATACOPY);
    try program.storeTop(2);
    try program.returnMemory(0, 72);
    var expected: [72]u8 = @splat(0);
    expected[31] = 8;
    @memcpy(expected[64..], &return_data);
    try expectOutput(.{ .code = program.slice(), .accounts = &accounts }, &expected);
}

test "RETURNDATACOPY out of bounds" {
    const callee = try returner(&.{ 0xAA, 0xBB });
    const accounts = [_]Account{.{ .address = testAddress(helper_value), .code = callee.slice() }};
    const program = try returnDataCopier(0, 0, 4);
    try expectHalt(.{ .code = program.slice(), .accounts = &accounts });
}
