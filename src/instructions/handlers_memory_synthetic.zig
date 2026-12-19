//! Synthetic fused memory opcode handlers (PUSH+MLOAD, PUSH+MSTORE, PUSH+MSTORE8).
const std = @import("std");
const verified_ops = @import("../core/verified_ops.zig");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const memory_mod = @import("../memory/memory.zig");
const GasConstants = @import("voltaire").GasConstants;
const OpcodeSynthetic = @import("../opcodes/opcode_synthetic.zig").OpcodeSynthetic;

/// Synthetic memory opcode handlers for the EVM stack frame.
/// These handle fused PUSH+memory operations for optimization.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);

        // As in handlers_memory.zig: the native handlers take the in-bounds case inline
        // and tail-call the general handler for expansion, gas, and errors.
        const push_mload_inline_general_handler = handler_abi.wrap(FrameType, push_mload_inline_general);
        const push_mstore_inline_general_handler = handler_abi.wrap(FrameType, push_mstore_inline_general);
        const push_mstore8_inline_general_handler = handler_abi.wrap(FrameType, push_mstore8_inline_general);
        const dup2_mstore_general_handler = handler_abi.wrap(FrameType, dup2_mstore_general);
        const add_mstore_general_handler = handler_abi.wrap(FrameType, add_mstore_general);

        /// PUSH_MLOAD_INLINE - Fused PUSH+MLOAD with inline offset (fits in 8 bytes).
        pub fn push_mload_inline(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (self.memory.word_in_bounds(cursor[1].push_inline.value)) {
                @branchHint(.likely);
                const word = self.memory.word_ptr_unchecked(cursor[1].push_inline.value);
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                N.before(self, .PUSH_MLOAD_INLINE, cursor, s, gas);
                s.push_unsafe(@truncate(memory_mod.loadWordBigEndian(word)));
                return N.next(self, .PUSH_MLOAD_INLINE, cursor, s, gas);
            }
            return @call(handler_abi.tail_mod, N.outlined(&push_mload_inline_grow), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// Outlined fast path for `PUSH_MLOAD_INLINE` past the current memory end.
        fn push_mload_inline_grow(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime !N.traced) grown: {
                const offset: u64 = cursor[1].push_inline.value;
                if (offset > MEMORY_LIMIT - 32) break :grown;
                const offset_usize: usize = @intCast(offset);
                const end = offset_usize + 32;
                const cost = self.memory.get_expansion_cost(end);
                const gas_after = if (comptime FrameType.gas_checks_disabled)
                    gas
                else
                    verified_ops.chargeGasChecked(FrameType.GasType, gas, cost) orelse break :grown;
                if (!self.memory.growWithinCapacityZeroed(end)) {
                    self.memory.ensure_capacity(self.getEvm().getCallArenaAllocator(), end) catch break :grown;
                    if (!self.memory.word_in_bounds(offset)) break :grown;
                }
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                s.push_unsafe(@truncate(memory_mod.loadWordBigEndian(self.memory.word_ptr_unchecked(offset))));
                return N.next(self, .PUSH_MLOAD_INLINE, cursor, s, gas_after);
            }
            return @call(handler_abi.tail_mod, push_mload_inline_general_handler, .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// PUSH_MSTORE_INLINE - Fused PUSH+MSTORE with inline offset (fits in 8 bytes).
        pub fn push_mstore_inline(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (self.memory.word_in_bounds(cursor[1].push_inline.value)) {
                @branchHint(.likely);
                const word = self.memory.word_ptr_unchecked(cursor[1].push_inline.value);
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                N.before(self, .PUSH_MSTORE_INLINE, cursor, s, gas);
                memory_mod.storeWordBigEndian(word, s.pop_unsafe());
                return N.next(self, .PUSH_MSTORE_INLINE, cursor, s, gas);
            }
            return @call(handler_abi.tail_mod, N.outlined(&push_mstore_inline_grow), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// Outlined fast path for `PUSH_MSTORE_INLINE` past the current memory end
        /// (notably `PUSH0; MSTORE` and Solidity's `PUSH1 0x40; MSTORE` prologue).
        fn push_mstore_inline_grow(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime !N.traced) grown: {
                const offset: u64 = cursor[1].push_inline.value;
                if (offset > MEMORY_LIMIT - 32) break :grown;
                const offset_usize: usize = @intCast(offset);
                const end = offset_usize + 32;
                const cost = self.memory.get_expansion_cost(end);
                const gas_after = if (comptime FrameType.gas_checks_disabled)
                    gas
                else
                    verified_ops.chargeGasChecked(FrameType.GasType, gas, cost) orelse break :grown;
                if (!self.memory.growWithinCapacityForWordWrite(offset_usize)) {
                    self.memory.ensure_capacity(self.getEvm().getCallArenaAllocator(), end) catch break :grown;
                    if (!self.memory.word_in_bounds(offset)) break :grown;
                }
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                memory_mod.storeWordBigEndian(self.memory.word_ptr_unchecked(offset), s.pop_unsafe());
                return N.next(self, .PUSH_MSTORE_INLINE, cursor, s, gas_after);
            }
            return @call(handler_abi.tail_mod, push_mstore_inline_general_handler, .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// PUSH_MSTORE8_INLINE - Fused PUSH+MSTORE8 with inline offset (fits in 8 bytes).
        pub fn push_mstore8_inline(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (self.memory.byte_in_bounds(cursor[1].push_inline.value)) {
                @branchHint(.likely);
                const byte = self.memory.byte_ptr_unchecked(cursor[1].push_inline.value);
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                N.before(self, .PUSH_MSTORE8_INLINE, cursor, s, gas);
                byte.* = @truncate(s.pop_unsafe());
                return N.next(self, .PUSH_MSTORE8_INLINE, cursor, s, gas);
            }
            return @call(handler_abi.tail_mod, N.outlined(push_mstore8_inline_general_handler), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// PUSH_MEMORY_OUT_OF_BOUNDS - Fused `PUSH offset; MLOAD`, `PUSH offset; MSTORE` or
        /// `PUSH offset; MSTORE8` whose offset is wider than 64 bits.
        ///
        /// No memory can be that large, and the unfused MLOAD, MSTORE and MSTORE8 all
        /// halt with OutOfBounds on such an offset before they charge any dynamic gas.
        /// This handler halts the same way. It reads no metadata and no stack item.
        pub fn push_memory_out_of_bounds(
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
            N.before(self, .PUSH_MEMORY_OUT_OF_BOUNDS, cursor, s, gas);
            return N.exit(self, .PUSH_MEMORY_OUT_OF_BOUNDS, s, gas, .out_of_bounds);
        }

        /// DUP2_MSTORE - Fused `DUP2; MSTORE`: stores `top` at `mem[sp[1]]`, leaving `sp[1]` on top.
        pub fn dup2_mstore(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const off = sp[1];
            if (self.memory.word_in_bounds(off)) {
                @branchHint(.likely);
                const word = self.memory.word_ptr_unchecked(off);
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                N.before(self, .DUP2_MSTORE, cursor, s, gas);
                memory_mod.storeWordBigEndian(word, s.tos);
                s.sp += 1;
                s.tos = off;
                return N.next(self, .DUP2_MSTORE, cursor, s, gas);
            }
            return @call(handler_abi.tail_mod, N.outlined(&dup2_mstore_grow), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        fn dup2_mstore_grow(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime !N.traced) grown: {
                const off = sp[1];
                if (!verified_ops.checkMemoryBoundsFast(off, 32, MEMORY_LIMIT)) break :grown;
                const offset_usize: usize = @truncate(off);
                const end = offset_usize + 32;
                const cost = self.memory.get_expansion_cost(end);
                const gas_after = if (comptime FrameType.gas_checks_disabled)
                    gas
                else
                    verified_ops.chargeGasChecked(FrameType.GasType, gas, cost) orelse break :grown;
                if (!self.memory.growWithinCapacityForWordWrite(offset_usize)) {
                    self.memory.ensure_capacity(self.getEvm().getCallArenaAllocator(), end) catch break :grown;
                    if (!self.memory.word_in_bounds(off)) break :grown;
                }
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                memory_mod.storeWordBigEndian(self.memory.word_ptr_unchecked(off), s.tos);
                s.sp += 1;
                s.tos = off;
                return N.next(self, .DUP2_MSTORE, cursor, s, gas_after);
            }
            return @call(handler_abi.tail_mod, dup2_mstore_general_handler, .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// ADD_MSTORE - Fused `ADD; MSTORE`: stores `sp[2]` at `mem[top +% sp[1]]`, dropping 3 items.
        pub fn add_mstore(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const off = handler_abi.fromLimbs(WordType, t0, t1, t2, t3) +% sp[1];
            if (self.memory.word_in_bounds(off)) {
                @branchHint(.likely);
                const word = self.memory.word_ptr_unchecked(off);
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                N.before(self, .ADD_MSTORE, cursor, s, gas);
                memory_mod.storeWordBigEndian(word, s.sp[2]);
                s.drop_unsafe(3);
                return N.next(self, .ADD_MSTORE, cursor, s, gas);
            }
            return @call(handler_abi.tail_mod, N.outlined(&add_mstore_grow), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        fn add_mstore_grow(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime !N.traced) grown: {
                const off = handler_abi.fromLimbs(WordType, t0, t1, t2, t3) +% sp[1];
                if (!verified_ops.checkMemoryBoundsFast(off, 32, MEMORY_LIMIT)) break :grown;
                const offset_usize: usize = @truncate(off);
                const end = offset_usize + 32;
                const cost = self.memory.get_expansion_cost(end);
                const gas_after = if (comptime FrameType.gas_checks_disabled)
                    gas
                else
                    verified_ops.chargeGasChecked(FrameType.GasType, gas, cost) orelse break :grown;
                if (!self.memory.growWithinCapacityForWordWrite(offset_usize)) {
                    self.memory.ensure_capacity(self.getEvm().getCallArenaAllocator(), end) catch break :grown;
                    if (!self.memory.word_in_bounds(off)) break :grown;
                }
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                memory_mod.storeWordBigEndian(self.memory.word_ptr_unchecked(off), s.sp[2]);
                s.drop_unsafe(3);
                return N.next(self, .ADD_MSTORE, cursor, s, gas_after);
            }
            return @call(handler_abi.tail_mod, add_mstore_general_handler, .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        fn dup2_mstore_general(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
        ) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.DUP2_MSTORE, cursor);
            const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");
            const op_data = dispatch_opcode_data.getOpData(.DUP2_MSTORE, Dispatch, Dispatch.Item, cursor);
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 2, "DUP2_MSTORE requires 2 stack items");
            }
            const value = self.stack.pop_unsafe();
            const offset = self.stack.peek_unsafe();
            if (offset > std.math.maxInt(usize)) {
                @branchHint(.unlikely);
                self.afterComplete(.DUP2_MSTORE);
                return Error.OutOfBounds;
            }
            const offset_usize: usize = @intCast(offset);
            try charge_memory_expansion(self, .DUP2_MSTORE, offset_usize, 32);
            const offset_u32 = std.math.cast(u32, offset_usize) orelse {
                self.afterComplete(.DUP2_MSTORE);
                return Error.OutOfBounds;
            };
            self.memory.set_u256_evm(
                self.getEvm().getCallArenaAllocator(),
                offset_u32,
                @as(u256, value),
            ) catch |err| switch (err) {
                memory_mod.MemoryError.OutOfBounds, memory_mod.MemoryError.MemoryOverflow => {
                    self.afterComplete(.DUP2_MSTORE);
                    return Error.OutOfBounds;
                },
                else => {
                    self.afterComplete(.DUP2_MSTORE);
                    return Error.AllocationError;
                },
            };
            self.afterInstruction(.DUP2_MSTORE, op_data.next_handler, op_data.next_cursor.cursor);
            return op_data.next_cursor.cursor;
        }

        fn add_mstore_general(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
        ) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.ADD_MSTORE, cursor);
            const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");
            const op_data = dispatch_opcode_data.getOpData(.ADD_MSTORE, Dispatch, Dispatch.Item, cursor);
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 3, "ADD_MSTORE requires 3 stack items");
            }
            const a = self.stack.pop_unsafe();
            const b = self.stack.pop_unsafe();
            const value = self.stack.pop_unsafe();
            const offset = a +% b;
            if (offset > std.math.maxInt(usize)) {
                @branchHint(.unlikely);
                self.afterComplete(.ADD_MSTORE);
                return Error.OutOfBounds;
            }
            const offset_usize: usize = @intCast(offset);
            try charge_memory_expansion(self, .ADD_MSTORE, offset_usize, 32);
            const offset_u32 = std.math.cast(u32, offset_usize) orelse {
                self.afterComplete(.ADD_MSTORE);
                return Error.OutOfBounds;
            };
            self.memory.set_u256_evm(
                self.getEvm().getCallArenaAllocator(),
                offset_u32,
                @as(u256, value),
            ) catch |err| switch (err) {
                memory_mod.MemoryError.OutOfBounds, memory_mod.MemoryError.MemoryOverflow => {
                    self.afterComplete(.ADD_MSTORE);
                    return Error.OutOfBounds;
                },
                else => {
                    self.afterComplete(.ADD_MSTORE);
                    return Error.AllocationError;
                },
            };
            self.afterInstruction(.ADD_MSTORE, op_data.next_handler, op_data.next_cursor.cursor);
            return op_data.next_cursor.cursor;
        }

        /// Memory never grows past this many bytes: the frame's configured memory limit,
        /// capped at what the 32-bit offsets of the memory API can address.
        const MEMORY_LIMIT: u64 = @min(FrameType.Memory.MEMORY_LIMIT, std.math.maxInt(u32));

        /// Charge `cost` of dynamic gas. Returns false, and charges nothing, when the
        /// frame cannot pay. The comparison is made in u64 before the subtraction, so a
        /// cost wider than GasType can neither wrap nor trap.
        inline fn chargeGas(self: *FrameType, cost: u64) bool {
            return self.chargeDynamicGas(cost);
        }

        // Dispatch charges the original opcodes' static gas. Expansion depends
        // on memory reached at runtime and must be charged before any access.
        fn charge_memory_expansion(
            self: *FrameType,
            comptime opcode: Dispatch.UnifiedOpcode,
            offset: usize,
            size: u8,
        ) Error!void {
            if (offset > MEMORY_LIMIT - size) {
                self.afterComplete(opcode);
                return Error.OutOfBounds;
            }
            if (comptime FrameType.gas_checks_disabled) return;
            const cost = self.memory.get_expansion_cost(@intCast(offset + size));
            if (!chargeGas(self, cost)) {
                self.afterComplete(opcode);
                return Error.OutOfGas;
            }
        }

        /// PUSH_MLOAD_INLINE - Fused PUSH+MLOAD with inline offset (≤8 bytes).
        /// Pushes an offset and immediately loads from that memory location.
        /// Dispatch charges static gas; the handler charges memory expansion.
        pub fn push_mload_inline_general(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
        ) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.PUSH_MLOAD_INLINE, cursor);
            const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");
            const op_data = dispatch_opcode_data.getOpData(.PUSH_MLOAD_INLINE, Dispatch, Dispatch.Item, cursor);

            // Cursor now points to metadata
            const offset = op_data.metadata.value;

            // Check if offset fits in usize
            if (offset > std.math.maxInt(usize)) {
                @branchHint(.unlikely);
                self.afterComplete(.PUSH_MLOAD_INLINE);
                return Error.OutOfBounds;
            }
            const offset_usize = @as(usize, @intCast(offset));

            try charge_memory_expansion(self, .PUSH_MLOAD_INLINE, offset_usize, 32);

            // Read 32 bytes from memory
            // The expansion charge above bounds the offset by MEMORY_LIMIT, which fits u32.
            const offset_u32 = std.math.cast(u32, offset_usize) orelse {
                self.afterComplete(.PUSH_MLOAD_INLINE);
                return Error.OutOfBounds;
            };
            const value_u256 = self.memory.get_u256_evm(
                self.getEvm().getCallArenaAllocator(),
                offset_u32,
            ) catch |err| switch (err) {
                memory_mod.MemoryError.OutOfBounds => {
                    self.afterComplete(.PUSH_MLOAD_INLINE);
                    return Error.OutOfBounds;
                },
                memory_mod.MemoryError.MemoryOverflow => {
                    self.afterComplete(.PUSH_MLOAD_INLINE);
                    return Error.OutOfBounds;
                },
                else => {
                    self.afterComplete(.PUSH_MLOAD_INLINE);
                    return Error.AllocationError;
                },
            };

            const value = @as(WordType, @truncate(value_u256));
            {
                (&self.getEvm().tracer).assert(
                    self.stack.size() < @TypeOf(self.stack).stack_capacity,
                    "PUSH_MLOAD requires stack space",
                );
            }
            self.stack.push_unsafe(value);

            self.afterInstruction(.PUSH_MLOAD_INLINE, op_data.next_handler, op_data.next_cursor.cursor);
            return op_data.next_cursor.cursor;
        }

        /// PUSH_MSTORE_INLINE - Fused PUSH+MSTORE with inline offset (≤8 bytes).
        /// Pushes an offset, then pops a value and stores it at that offset.
        /// Dispatch charges static gas; the handler charges memory expansion.
        pub fn push_mstore_inline_general(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
        ) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.PUSH_MSTORE_INLINE, cursor);
            const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");
            const op_data = dispatch_opcode_data.getOpData(.PUSH_MSTORE_INLINE, Dispatch, Dispatch.Item, cursor);

            // Cursor now points to metadata
            const offset = op_data.metadata.value;

            // Pop the value to store
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 1, "PUSH_MSTORE requires 1 stack item");
            }
            const value = self.stack.pop_unsafe();

            // Check if offset fits in usize
            if (offset > std.math.maxInt(usize)) {
                @branchHint(.unlikely);
                self.afterComplete(.PUSH_MSTORE_INLINE);
                return Error.OutOfBounds;
            }
            const offset_usize = @as(usize, @intCast(offset));

            try charge_memory_expansion(self, .PUSH_MSTORE_INLINE, offset_usize, 32);

            // Store 32 bytes to memory
            const value_u256 = @as(u256, value);
            // The expansion charge above bounds the offset by MEMORY_LIMIT, which fits u32.
            const offset_u32 = std.math.cast(u32, offset_usize) orelse {
                self.afterComplete(.PUSH_MSTORE_INLINE);
                return Error.OutOfBounds;
            };
            self.memory.set_u256_evm(
                self.getEvm().getCallArenaAllocator(),
                offset_u32,
                value_u256,
            ) catch |err| switch (err) {
                memory_mod.MemoryError.OutOfBounds => {
                    self.afterComplete(.PUSH_MSTORE_INLINE);
                    return Error.OutOfBounds;
                },
                memory_mod.MemoryError.MemoryOverflow => {
                    self.afterComplete(.PUSH_MSTORE_INLINE);
                    return Error.OutOfBounds;
                },
                else => {
                    self.afterComplete(.PUSH_MSTORE_INLINE);
                    return Error.AllocationError;
                },
            };

            self.afterInstruction(.PUSH_MSTORE_INLINE, op_data.next_handler, op_data.next_cursor.cursor);
            return op_data.next_cursor.cursor;
        }

        /// PUSH_MSTORE8_INLINE - Fused PUSH+MSTORE8 with inline offset (≤8 bytes).
        /// Pushes an offset, then pops a value and stores the least significant byte.
        /// Dispatch charges static gas; the handler charges memory expansion.
        pub fn push_mstore8_inline_general(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
        ) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.PUSH_MSTORE8_INLINE, cursor);
            const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");
            const op_data = dispatch_opcode_data.getOpData(.PUSH_MSTORE8_INLINE, Dispatch, Dispatch.Item, cursor);

            // Cursor now points to metadata
            const offset = op_data.metadata.value;

            // Pop the value to store
            {
                (&self.getEvm().tracer).assert(self.stack.size() >= 1, "PUSH_MSTORE8 requires 1 stack item");
            }
            const value = self.stack.pop_unsafe();

            // Check if offset fits in usize
            if (offset > std.math.maxInt(usize)) {
                @branchHint(.unlikely);
                self.afterComplete(.PUSH_MSTORE8_INLINE);
                return Error.OutOfBounds;
            }
            const offset_usize = @as(usize, @intCast(offset));

            // Check that the offset lies inside addressable memory
            if (offset_usize > MEMORY_LIMIT) {
                self.afterComplete(.PUSH_MSTORE8_INLINE);
                return Error.OutOfBounds;
            }

            try charge_memory_expansion(self, .PUSH_MSTORE8_INLINE, offset_usize, 1);

            // Store the least significant byte
            const byte_value = @as(u8, @truncate(value));
            self.memory.set_byte_evm(
                self.getEvm().getCallArenaAllocator(),
                @as(u32, @intCast(offset_usize)),
                byte_value,
            ) catch |err| switch (err) {
                memory_mod.MemoryError.OutOfBounds => {
                    self.afterComplete(.PUSH_MSTORE8_INLINE);
                    return Error.OutOfBounds;
                },
                memory_mod.MemoryError.MemoryOverflow => {
                    self.afterComplete(.PUSH_MSTORE8_INLINE);
                    return Error.OutOfBounds;
                },
                else => {
                    self.afterComplete(.PUSH_MSTORE8_INLINE);
                    return Error.AllocationError;
                },
            };

            self.afterInstruction(.PUSH_MSTORE8_INLINE, op_data.next_handler, op_data.next_cursor.cursor);
            return op_data.next_cursor.cursor;
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const primitives = @import("voltaire");
const Opcode = @import("../opcodes/opcode.zig").Opcode;
/// Fusion on: `PUSHn x; MLOAD/MSTORE/MSTORE8` runs the fused handlers in this file.
const FusedEvm = @import("../evm.zig").Evm(.{});
/// Fusion off: the same bytecode runs the plain PUSH and memory handlers.
const PlainEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });

/// Test-only bytecode builder and runner. Every run executes the program on a fused and on
/// an unfused EVM and requires both to agree on success, gas and output.
const TestProgram = struct {
    code: [2048]u8 = undefined,
    len: usize = 0,

    const default_gas: u64 = 1_000_000;

    const Outcome = struct {
        success: bool,
        reverted: bool,
        /// Gas charged to the transaction, including the 21000 intrinsic gas.
        gas_used: u64,
        output: []u8,

        fn deinit(self: *Outcome) void {
            testing.allocator.free(self.output);
        }

        /// The `index`-th 32-byte word of the output.
        fn word(self: *const Outcome, index: usize) !u256 {
            if ((index + 1) * 32 > self.output.len) return error.WordNotReturned;
            return std.mem.readInt(u256, self.output[index * 32 ..][0..32], .big);
        }
    };

    fn byte(self: *TestProgram, value: u8) !void {
        if (self.len == self.code.len) return error.ProgramTooLong;
        self.code[self.len] = value;
        self.len += 1;
    }

    fn op(self: *TestProgram, opcode: Opcode) !void {
        try self.byte(@backingInt(opcode));
    }

    /// PUSH`width` `value`; `value` must fit in `width` bytes.
    fn pushN(self: *TestProgram, width: u8, value: u256) !void {
        if (width == 0 or width > 32) return error.InvalidPushWidth;
        if (width < 32 and (value >> @intCast(@as(u16, width) * 8)) != 0) return error.ValueTooWide;
        try self.byte(@backingInt(Opcode.PUSH1) + width - 1);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes[32 - width ..]) |b| try self.byte(b);
    }

    /// Appends code that returns the top `count` stack items, the top item first.
    fn returnTop(self: *TestProgram, count: usize) !void {
        for (0..count) |index| {
            try self.pushN(2, index * 32);
            try self.op(.MSTORE);
        }
        try self.pushN(2, count * 32);
        try self.op(.PUSH0);
        try self.op(.RETURN);
    }

    /// Appends code that returns memory [offset, offset + len).
    fn returnMemory(self: *TestProgram, offset: u16, len: u16) !void {
        try self.pushN(2, len);
        try self.pushN(2, offset);
        try self.op(.RETURN);
    }

    fn runOn(comptime Evm: type, code: []const u8, gas: u64) !Outcome {
        const allocator = testing.allocator;
        var db = Evm.Db.init(allocator);
        defer db.deinit();

        const caller: primitives.Address = .{ .bytes = [_]u8{0x10} ++ @as([19]u8, @splat(0)) };
        const contract: primitives.Address = .{ .bytes = [_]u8{0x20} ++ @as([19]u8, @splat(0)) };
        const code_hash = try db.set_code(code);
        try db.set_account(contract.bytes, .{
            .balance = 0,
            .nonce = 0,
            .code_hash = code_hash,
            .storage_root = @as([32]u8, @splat(0)),
        });

        var evm = try Evm.init(allocator, &db, .{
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
        }, 0, caller);
        defer evm.deinit();

        var result = evm.call(.{ .call = .{
            .caller = caller,
            .to = contract,
            .value = 0,
            .input = &.{},
            .gas = gas,
        } });
        defer result.deinit(allocator);
        return .{
            .success = result.success,
            .reverted = result.reverted,
            .gas_used = gas - result.gas_left,
            .output = try allocator.dupe(u8, result.output),
        };
    }

    /// Runs on both EVMs, checks they agree, and returns the fused outcome.
    fn runWithGas(self: *const TestProgram, gas: u64) !Outcome {
        var fused = try runOn(FusedEvm, self.code[0..self.len], gas);
        errdefer fused.deinit();
        var plain = try runOn(PlainEvm, self.code[0..self.len], gas);
        defer plain.deinit();
        try testing.expectEqual(plain.success, fused.success);
        try testing.expectEqual(plain.reverted, fused.reverted);
        try testing.expectEqual(plain.gas_used, fused.gas_used);
        try testing.expectEqualSlices(u8, plain.output, fused.output);
        return fused;
    }

    fn run(self: *const TestProgram) !Outcome {
        return self.runWithGas(default_gas);
    }

    /// Runs with `gas` and expects an exceptional halt: no success, no revert, all gas used.
    fn expectHaltWithGas(self: *const TestProgram, gas: u64) !void {
        var outcome = try self.runWithGas(gas);
        defer outcome.deinit();
        try testing.expect(!outcome.success);
        try testing.expect(!outcome.reverted);
        try testing.expectEqual(gas, outcome.gas_used);
    }

    /// Runs the program and expects its top stack items to be `expected`, top first.
    fn expectTop(self: *const TestProgram, expected: []const u256) !void {
        var program = self.*;
        try program.returnTop(expected.len);
        var outcome = try program.run();
        defer outcome.deinit();
        try testing.expect(outcome.success);
        try testing.expectEqual(expected.len * 32, outcome.output.len);
        for (expected, 0..) |value, index| try testing.expectEqual(value, try outcome.word(index));
    }

    /// Runs the program and expects memory [offset, offset + expected.len) to hold `expected`.
    fn expectMemory(self: *const TestProgram, offset: u16, expected: []const u8) !void {
        var program = self.*;
        try program.returnMemory(offset, @intCast(expected.len));
        var outcome = try program.run();
        defer outcome.deinit();
        try testing.expect(outcome.success);
        try testing.expectEqualSlices(u8, expected, outcome.output);
    }

    /// Gas the successful program charges, intrinsic gas included.
    fn gasUsed(self: *const TestProgram) !u64 {
        var outcome = try self.run();
        defer outcome.deinit();
        try testing.expect(outcome.success);
        return outcome.gas_used;
    }
};

/// Memory cost of `bytes` of active memory (Yellow Paper C_mem): 3 per word plus words^2 / 512.
fn memoryCost(bytes: u64) u64 {
    const words = (bytes + 31) / 32;
    return 3 * words + words * words / 512;
}

/// Big-endian bytes of `value`.
fn wordBytes(value: u256) [32]u8 {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .big);
    return bytes;
}

test "PUSH_MLOAD_INLINE - load from memory" {
    var program = TestProgram{};
    try program.pushN(4, 0xDEADBEEF);
    try program.pushN(1, 32);
    try program.op(.MSTORE);
    // Memory already covers [32, 64): the load takes the in-bounds path.
    try program.pushN(1, 32);
    try program.op(.MLOAD);
    try program.expectTop(&.{0xDEADBEEF});
}

test "PUSH_MLOAD_INLINE - load from uninitialized memory" {
    var program = TestProgram{};
    try program.pushN(1, 100);
    try program.op(.MLOAD);
    try program.op(.MSIZE);
    // The load expands memory over [100, 132) to 160 bytes and reads zeros.
    try program.expectTop(&.{ 160, 0 });
}

test "PUSH_MSTORE_INLINE - store to memory" {
    var program = TestProgram{};
    try program.pushN(8, 0x1234567890ABCDEF);
    try program.pushN(1, 64);
    try program.op(.MSTORE);
    var expected: [96]u8 = @splat(0);
    expected[64..96].* = wordBytes(0x1234567890ABCDEF);
    try program.expectMemory(0, &expected);
}

test "PUSH_MSTORE_INLINE - store inside existing memory" {
    var program = TestProgram{};
    try program.pushN(1, 0xAA);
    try program.pushN(1, 64);
    try program.op(.MSTORE);
    // Memory already covers [8, 40): the second store takes the in-bounds path.
    try program.pushN(2, 0xBEEF);
    try program.pushN(1, 8);
    try program.op(.MSTORE);
    var expected: [96]u8 = @splat(0);
    expected[8..40].* = wordBytes(0xBEEF);
    expected[95] = 0xAA;
    try program.expectMemory(0, &expected);
}

test "PUSH_MSTORE8_INLINE - store single byte" {
    var program = TestProgram{};
    try program.pushN(2, 0x11FF);
    try program.pushN(1, 10);
    try program.op(.MSTORE8);
    // Only the least significant byte is stored; the store expands memory to one word.
    var expected: [32]u8 = @splat(0);
    expected[10] = 0xFF;
    try program.expectMemory(0, &expected);

    var inside = program;
    try inside.pushN(2, 0x22AB);
    try inside.pushN(1, 11);
    try inside.op(.MSTORE8);
    expected[11] = 0xAB;
    try inside.expectMemory(0, &expected);
}

test "synthetic memory - wide push encodings of small offsets" {
    // Offsets written as 9-byte immediates still fit in 64 bits, so they run the inline
    // handlers; the result must match the unfused EVM exactly.
    var program = TestProgram{};
    try program.pushN(4, 0xCAFEBABE);
    try program.pushN(9, 1000);
    try program.op(.MSTORE);
    try program.pushN(9, 1000);
    try program.op(.MLOAD);
    try program.pushN(4, 0xDEADBEEF);
    try program.pushN(9, 2000);
    try program.op(.MSTORE);
    try program.pushN(2, 0x12AB);
    try program.pushN(9, 3000);
    try program.op(.MSTORE8);
    try program.op(.MSIZE);
    try program.pushN(9, 2000);
    try program.op(.MLOAD);
    try program.pushN(9, 2999);
    try program.op(.MLOAD);
    // MLOAD 2999 reads bytes [2999, 3031): byte 1 is the stored 0xAB.
    try program.expectTop(&.{ @as(u256, 0xAB) << (30 * 8), 0xDEADBEEF, 3008, 0xCAFEBABE });
}

test "synthetic memory - offsets past 64 bits halt" {
    // A PUSH value above 2^64 - 1 selects the shared out-of-bounds handler; such an offset
    // is far beyond any memory that gas can pay for, so each one halts.
    const offset: u256 = @as(u256, 1) << 64;
    var mload = TestProgram{};
    try mload.pushN(9, offset);
    try mload.op(.MLOAD);
    try mload.expectHaltWithGas(TestProgram.default_gas);

    var mstore = TestProgram{};
    try mstore.pushN(1, 42);
    try mstore.pushN(9, offset);
    try mstore.op(.MSTORE);
    try mstore.expectHaltWithGas(TestProgram.default_gas);

    var mstore8 = TestProgram{};
    try mstore8.pushN(1, 42);
    try mstore8.pushN(9, offset);
    try mstore8.op(.MSTORE8);
    try mstore8.expectHaltWithGas(TestProgram.default_gas);
}

test "synthetic memory - gas consumption" {
    var base = TestProgram{};
    try base.pushN(1, 42);
    try base.pushN(2, 10000);
    try base.op(.POP);
    try base.op(.POP);
    var store = TestProgram{};
    try store.pushN(1, 42);
    try store.pushN(2, 10000);
    try store.op(.MSTORE);
    // MSTORE (3 static + expansion to 10032 bytes) replaces two POPs (4 gas).
    const expansion = memoryCost(10032);
    try testing.expectEqual(@as(u64, 1134), expansion);
    try testing.expectEqual(try base.gasUsed() - 4 + 3 + expansion, try store.gasUsed());
}

test "synthetic memory - out of gas on expansion" {
    // 21000 intrinsic + 3 + 3 (PUSH1, PUSH2) + 3 (MSTORE) static, then expansion to 1032 bytes.
    var program = TestProgram{};
    try program.pushN(1, 42);
    try program.pushN(2, 1000);
    try program.op(.MSTORE);
    const needed: u64 = 21000 + 9 + memoryCost(1032);
    try program.expectHaltWithGas(needed - 1);
    var outcome = try program.runWithGas(needed);
    defer outcome.deinit();
    try testing.expect(outcome.success);
    try testing.expectEqual(needed, outcome.gas_used);
}

test "synthetic memory - out of bounds" {
    var program = TestProgram{};
    try program.pushN(32, std.math.maxInt(u256));
    try program.op(.MLOAD);
    try program.expectHaltWithGas(TestProgram.default_gas);
}
