//! Linear memory opcode handlers (MLOAD, MSTORE, MSTORE8, MSIZE, MCOPY).
const std = @import("std");
const verified_ops = @import("../core/verified_ops.zig");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const memory_mod = @import("../memory/memory.zig");
const GasConstants = @import("voltaire").GasConstants;
const Opcode = @import("../opcodes/opcode_data.zig").Opcode;

/// Largest MCOPY length the `mcopy` handler copies inline.
pub const small_copy_max = 64;

/// Copy `count` bytes from the start of `src` and from its end, both `width` bytes
/// wide. Both loads happen before either store, so the ranges may overlap. The two
/// windows cover every byte when `width <= count <= 2 * width`.
inline fn copyEnds(comptime width: comptime_int, dest: [*]u8, src: [*]const u8, count: usize) void {
    const Chunk = @Vector(width, u8);
    const tail = count - width;
    const head_value: Chunk = src[0..width].*;
    const tail_value: Chunk = src[tail..][0..width].*;
    dest[0..width].* = head_value;
    dest[tail..][0..width].* = tail_value;
}

/// `memmove` for `count <= small_copy_max` bytes with no function call and no loop.
/// Overlapping ranges copy exactly: each size class loads all its bytes into
/// registers before it stores any. Copies nothing when `count > small_copy_max`;
/// callers check that bound first.
pub inline fn copySmall(dest: [*]u8, src: [*]const u8, count: usize) void {
    if (count > small_copy_max) return;
    if (count >= 32) return copyEnds(32, dest, src, count);
    if (count >= 16) return copyEnds(16, dest, src, count);
    if (count >= 8) return copyEnds(8, dest, src, count);
    if (count >= 4) return copyEnds(4, dest, src, count);
    if (count >= 2) return copyEnds(2, dest, src, count);
    if (count == 1) dest[0] = src[0];
}

/// Memory operation handlers for the EVM stack frame.
/// These are generic structs that return static handlers for a given FrameType.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const dispatch_next = @import("dispatch_next.zig");
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);

        // The native handlers below take the common case inline: the accessed range lies
        // inside the current memory, so there is no expansion and no dynamic gas. Every
        // other case tail-calls the general handler, which charges expansion gas, grows
        // memory, and reports errors.
        /// Bytes in an EVM word.
        const word_size = 32;

        const mload_general_handler = handler_abi.wrap(FrameType, mload_general);
        const mstore_general_handler = handler_abi.wrap(FrameType, mstore_general);
        const mstore8_general_handler = handler_abi.wrap(FrameType, mstore8_general);
        const mcopy_general_handler = handler_abi.wrap(FrameType, mcopy_general);

        /// MLOAD opcode (0x51) - Load word from memory.
        pub fn mload(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            if (self.memory.word_in_bounds(s.peek_unsafe())) {
                @branchHint(.likely);
                const word = self.memory.word_ptr_unchecked(s.peek_unsafe());
                N.before(self, .MLOAD, cursor, s, gas);
                s.set_top_unsafe(@truncate(memory_mod.loadWordBigEndian(word)));
                return N.next(self, .MLOAD, cursor, s, gas);
            }
            return @call(handler_abi.tail_mod, N.outlined(&mload_grow), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// MLOAD of a word past the end of memory: charge the expansion, grow, zero-fill, load.
        /// Mirrors `mstore_grow` so cold/growing reads within the 4 KiB inline buffer or call
        /// arena stay in `preserve_none` registers without wrapping into `mload_general`.
        fn mload_grow(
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
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                const offset = s.peek_unsafe();
                if (!verified_ops.checkMemoryBoundsFast(offset, word_size, MEMORY_LIMIT)) break :grown;
                const end: usize = @as(usize, @truncate(offset)) + word_size;
                const cost = self.memory.get_expansion_cost(end);
                const gas_after = if (comptime FrameType.gas_checks_disabled)
                    gas
                else
                    verified_ops.chargeGasChecked(FrameType.GasType, gas, cost) orelse break :grown;
                if (!self.memory.growWithinCapacityZeroed(end)) {
                    self.memory.ensure_capacity(self.getEvm().getCallArenaAllocator(), end) catch break :grown;
                    if (!self.memory.word_in_bounds(offset)) break :grown;
                }
                s.set_top_unsafe(@truncate(memory_mod.loadWordBigEndian(self.memory.word_ptr_unchecked(offset))));
                return N.next(self, .MLOAD, cursor, s, gas_after);
            }
            return @call(handler_abi.tail_mod, mload_general_handler, .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// MSTORE opcode (0x52) - Store word to memory.
        pub fn mstore(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            if (self.memory.word_in_bounds(s.peek_unsafe())) {
                @branchHint(.likely);
                const word = self.memory.word_ptr_unchecked(s.peek_unsafe());
                N.before(self, .MSTORE, cursor, s, gas);
                _ = s.pop_unsafe();
                memory_mod.storeWordBigEndian(word, s.pop_unsafe());
                return N.next(self, .MSTORE, cursor, s, gas);
            }
            return @call(handler_abi.tail_mod, N.outlined(&mstore_grow), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// MSTORE to a word past the end of memory: charge the expansion, grow, store.
        /// Entered by tail call from `mstore`.
        ///
        /// Code that bumps a free-memory pointer grows memory on every allocation, so
        /// this runs in loops. It works on the handler registers like the in-bounds
        /// path: no write-back of the stack and gas to the frame, and the word is
        /// stored straight into the grown memory.
        ///
        /// It completes only the case in which nothing can go wrong: an offset
        /// inside the memory limit, an expansion the frame can pay, and a growth the
        /// host can provide. In every other case it has changed nothing, and it
        /// tail-calls the general handler, which repeats the work and reports the
        /// halt. Builds with instruction hooks use the general handler throughout.
        fn mstore_grow(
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
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                const offset = s.peek_unsafe();
                if (!verified_ops.checkMemoryBoundsFast(offset, word_size, MEMORY_LIMIT)) break :grown;
                const end: usize = @as(usize, @truncate(offset)) + word_size;
                const cost = self.memory.get_expansion_cost(end);
                const gas_after = if (comptime FrameType.gas_checks_disabled)
                    gas
                else
                    verified_ops.chargeGasChecked(FrameType.GasType, gas, cost) orelse break :grown;
                // Fast path: grows inside already-available capacity (4 KiB inline backing
                // or committed reservation) without calling the arena allocator or zeroing
                // bytes that the 32-byte store is about to overwrite.
                const offset_usize: usize = @truncate(offset);
                if (!self.memory.growWithinCapacityForWordWrite(offset_usize)) {
                    // A failed growth leaves memory as it was; the general handler then
                    // fails the same way and reports it.
                    self.memory.ensure_capacity(self.getEvm().getCallArenaAllocator(), end) catch break :grown;
                    if (!self.memory.word_in_bounds(offset)) break :grown;
                }
                _ = s.pop_unsafe();
                memory_mod.storeWordBigEndian(self.memory.word_ptr_unchecked(offset), s.pop_unsafe());
                return N.next(self, .MSTORE, cursor, s, gas_after);
            }
            return @call(handler_abi.tail_mod, mstore_general_handler, .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// MSTORE8 opcode (0x53) - Store byte to memory.
        pub fn mstore8(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            if (self.memory.byte_in_bounds(s.peek_unsafe())) {
                @branchHint(.likely);
                const byte = self.memory.byte_ptr_unchecked(s.peek_unsafe());
                N.before(self, .MSTORE8, cursor, s, gas);
                _ = s.pop_unsafe();
                byte.* = @truncate(s.pop_unsafe());
                return N.next(self, .MSTORE8, cursor, s, gas);
            }
            return @call(handler_abi.tail_mod, N.outlined(mstore8_general_handler), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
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

        /// Check if an offset plus size would exceed memory limit
        inline fn checkMemoryBounds(offset: usize, size: usize) bool {
            // Overflow-safe: a near-usize-max offset+size must not panic; overflow means it
            // exceeds the memory limit.
            const end = @addWithOverflow(offset, size);
            if (end[1] != 0) return false;
            return end[0] <= MEMORY_LIMIT;
        }

        /// Check if a value fits within memory limit
        inline fn checkMemoryLimit(value: anytype) bool {
            return value <= MEMORY_LIMIT;
        }

        /// MLOAD opcode (0x51) - Load word from memory.
        /// Pops memory offset from stack and pushes the 32-byte word at that offset.
        pub fn mload_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.MLOAD, cursor);
            self.validateOpcodeHandler(.MLOAD, cursor);
            // MLOAD loads a 32-byte word from memory
            const offset = self.stack.peek_unsafe();

            // Check if offset fits in usize
            if (offset > std.math.maxInt(usize)) {
                self.afterComplete(.MLOAD);
                return Error.OutOfBounds;
            }
            const offset_usize = @as(usize, @intCast(offset));

            // Calculate gas cost for memory expansion
            // Check if offset + 32 would overflow u32
            if (!checkMemoryBounds(offset_usize, 32)) {
                self.afterComplete(.MLOAD);
                return Error.OutOfBounds;
            }
            const end_offset = offset_usize + 32;
            const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(end_offset)));
            // Only check and consume dynamic gas (memory expansion), static gas is handled by JUMPDEST
            if (!chargeGas(self, memory_expansion_cost)) {
                @branchHint(.unlikely);
                self.afterComplete(.MLOAD);
                return Error.OutOfGas;
            }

            // Read 32 bytes from memory (EVM-compliant with automatic expansion)
            const call_alloc = self.getEvm().getCallArenaAllocator();
            const offset_u32: u32 = @intCast(offset_usize);
            const value_u256 = self.memory.get_u256_evm(call_alloc, offset_u32) catch |err| switch (err) {
                memory_mod.MemoryError.OutOfBounds => {
                    self.afterComplete(.MLOAD);
                    return Error.OutOfBounds;
                },
                memory_mod.MemoryError.MemoryOverflow => {
                    self.afterComplete(.MLOAD);
                    return Error.OutOfBounds;
                },
                else => {
                    self.afterComplete(.MLOAD);
                    return Error.AllocationError;
                },
            };

            // Convert to WordType (truncate if necessary for smaller word types)
            const value = @as(WordType, @truncate(value_u256));
            self.stack.set_top_unsafe(value);

            return dispatch_next.nextInstruction(FrameType, self, cursor, .MLOAD);
        }

        /// MSTORE opcode (0x52) - Store word to memory.
        /// Pops memory offset and value from stack, stores 32 bytes at that offset.
        pub fn mstore_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.MSTORE, cursor);
            // MSTORE stores a 32-byte word to memory
            self.validateOpcodeHandler(.MSTORE, cursor);
            const offset = self.stack.pop_unsafe();
            const value = self.stack.pop_unsafe();

            // Check if offset fits in usize
            if (offset > std.math.maxInt(usize)) {
                self.afterComplete(.MSTORE);
                return Error.OutOfBounds;
            }
            const offset_usize = @as(usize, @intCast(offset));

            // Calculate gas cost for memory expansion
            // Check if offset + 32 would overflow u32
            if (!checkMemoryBounds(offset_usize, 32)) {
                self.afterComplete(.MSTORE);
                return Error.OutOfBounds;
            }
            const end_offset = offset_usize + 32;
            const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(end_offset)));
            // Only check and consume dynamic gas (memory expansion), static gas is handled by JUMPDEST
            if (!chargeGas(self, memory_expansion_cost)) {
                @branchHint(.unlikely);
                self.afterComplete(.MSTORE);
                return Error.OutOfGas;
            }

            // Convert to u256 if necessary and store
            const value_u256 = @as(u256, value);
            const call_alloc = self.getEvm().getCallArenaAllocator();
            const offset_u32: u32 = @intCast(offset_usize);
            self.memory.set_u256_evm(call_alloc, offset_u32, value_u256) catch |err| switch (err) {
                memory_mod.MemoryError.OutOfBounds => {
                    self.afterComplete(.MSTORE);
                    return Error.OutOfBounds;
                },
                memory_mod.MemoryError.MemoryOverflow => {
                    self.afterComplete(.MSTORE);
                    return Error.OutOfBounds;
                },
                else => {
                    self.afterComplete(.MSTORE);
                    return Error.AllocationError;
                },
            };

            return dispatch_next.nextInstruction(FrameType, self, cursor, .MSTORE);
        }

        /// MSTORE8 opcode (0x53) - Store byte to memory.
        /// Pops memory offset and value from stack, stores the least significant byte at that offset.
        pub fn mstore8_general(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
        ) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.MSTORE8, cursor);
            self.validateOpcodeHandler(.MSTORE8, cursor);
            const offset = self.stack.pop_unsafe();
            const value = self.stack.pop_unsafe();

            // Check if offset fits in usize
            if (offset > std.math.maxInt(usize)) {
                self.afterComplete(.MSTORE8);
                return Error.OutOfBounds;
            }
            const offset_usize = @as(usize, @intCast(offset));

            // Calculate gas cost for memory expansion
            // Check if offset + 1 would overflow u32
            if (!checkMemoryBounds(offset_usize, 1)) {
                self.afterComplete(.MSTORE8);
                return Error.OutOfBounds;
            }
            const end_offset = offset_usize + 1;
            const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(end_offset)));
            // Only check and consume dynamic gas (memory expansion), static gas is handled by JUMPDEST
            if (!chargeGas(self, memory_expansion_cost)) {
                @branchHint(.unlikely);
                self.afterComplete(.MSTORE8);
                return Error.OutOfGas;
            }

            // Store the least significant byte
            const byte_value = @as(u8, @truncate(value));
            const call_alloc = self.getEvm().getCallArenaAllocator();
            const offset_u32: u32 = @intCast(offset_usize);
            self.memory.set_byte_evm(call_alloc, offset_u32, byte_value) catch |err| switch (err) {
                memory_mod.MemoryError.OutOfBounds => {
                    self.afterComplete(.MSTORE8);
                    return Error.OutOfBounds;
                },
                memory_mod.MemoryError.MemoryOverflow => {
                    self.afterComplete(.MSTORE8);
                    return Error.OutOfBounds;
                },
                else => {
                    self.afterComplete(.MSTORE8);
                    return Error.AllocationError;
                },
            };

            return dispatch_next.nextInstruction(FrameType, self, cursor, .MSTORE8);
        }

        /// MSIZE opcode (0x59) - Get size of active memory.
        /// Pushes the size of active memory in bytes onto the stack.
        pub fn msize(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .MSIZE, cursor, s, gas);
            s.push_unsafe(@as(WordType, @intCast(self.memory.size())));
            return N.next(self, .MSIZE, cursor, s, gas);
        }

        /// MCOPY opcode (0x5e) - Memory copy operation (EIP-5656).
        /// Handles zero-length copies and in-bounds copies of at most `small_copy_max`
        /// bytes inline, with no function call: a C-ABI `memmove` call here would make
        /// LLVM spill and reload every `preserve_none` argument register on each MCOPY.
        /// Every other case tail-calls `mcopy_large`.
        pub fn mcopy(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const dest_word = s.peek_unsafe();
            const src_word = s.sp[1];
            const size_word = s.sp[2];
            if (size_word == 0) {
                N.before(self, .MCOPY, cursor, s, gas);
                _ = s.pop_unsafe();
                _ = s.pop_unsafe();
                _ = s.pop_unsafe();
                return N.next(self, .MCOPY, cursor, s, gas);
            }
            if (comptime FrameType.Memory.is_flat) small: {
                const mem_len = self.memory.flat.len;
                if (size_word > small_copy_max or size_word > mem_len) break :small;
                const count: usize = @intCast(size_word);
                const max_off = mem_len - count;
                if (dest_word > max_off or src_word > max_off) break :small;
                const copy_gas: u64 = ((@as(u64, count) + 31) >> 5) * GasConstants.CopyGas;
                const gas_after = if (comptime FrameType.gas_checks_disabled)
                    gas
                else
                    verified_ops.chargeGasChecked(FrameType.GasType, gas, copy_gas) orelse break :small;
                N.before(self, .MCOPY, cursor, s, gas);
                _ = s.pop_unsafe();
                _ = s.pop_unsafe();
                _ = s.pop_unsafe();
                const bytes = self.memory.flat.data;
                copySmall(bytes + @as(usize, @intCast(dest_word)), bytes + @as(usize, @intCast(src_word)), count);
                return N.next(self, .MCOPY, cursor, s, gas_after);
            }
            return @call(handler_abi.tail_mod, N.outlined(&mcopy_large), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// In-bounds MCOPY of more than `small_copy_max` bytes on flat memory, by
        /// `@memmove`. Entered by tail call from `mcopy`, so the `memmove` call and its
        /// register spills stay out of the hot handler. It rechecks every condition and
        /// tail-calls `mcopy_general_handler` when memory must expand or on errors.
        fn mcopy_large(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime FrameType.Memory.is_flat) large: {
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                const dest_word = s.peek_unsafe();
                const src_word = s.sp[1];
                const size_word = s.sp[2];
                const mem_len = self.memory.flat.len;
                if (size_word == 0 or size_word > mem_len) break :large;
                const count: usize = @intCast(size_word);
                const max_off = mem_len - count;
                if (dest_word > max_off or src_word > max_off) break :large;
                const dest: usize = @intCast(dest_word);
                const src: usize = @intCast(src_word);
                const copy_gas: u64 = ((@as(u64, count) + 31) >> 5) * GasConstants.CopyGas;
                const gas_after = if (comptime FrameType.gas_checks_disabled)
                    gas
                else
                    verified_ops.chargeGasChecked(FrameType.GasType, gas, copy_gas) orelse break :large;
                N.before(self, .MCOPY, cursor, s, gas);
                _ = s.pop_unsafe();
                _ = s.pop_unsafe();
                _ = s.pop_unsafe();
                const bytes = self.memory.flat.data;
                @memmove(bytes[dest..][0..count], bytes[src..][0..count]);
                return N.next(self, .MCOPY, cursor, s, gas_after);
            }
            return @call(handler_abi.tail_mod, mcopy_general_handler, .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// General MCOPY path: handles memory expansion, non-flat memory, and error reporting.
        fn mcopy_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.MCOPY, cursor);
            self.validateOpcodeHandler(.MCOPY, cursor);
            const dest_offset = self.stack.pop_unsafe(); // Top of stack (dest)
            const src_offset = self.stack.pop_unsafe(); // Second from top (src)
            const size = self.stack.pop_unsafe(); // Third from top (length)

            // EIP-5656: a zero-size copy touches no memory, whatever the offsets.
            if (size == 0) {
                return dispatch_next.nextInstruction(FrameType, self, cursor, .MCOPY);
            }

            // Both ranges must lie inside addressable memory. Bounding each operand
            // first keeps the sums below from wrapping.
            if (!checkMemoryLimit(dest_offset) or !checkMemoryLimit(src_offset) or !checkMemoryLimit(size)) {
                self.afterComplete(.MCOPY);
                return Error.OutOfBounds;
            }

            const dest: u64 = @intCast(dest_offset);
            const src: u64 = @intCast(src_offset);
            const len: u64 = @intCast(size);
            const src_end = src + len;
            const dest_end = dest + len;
            if (!checkMemoryLimit(src_end) or !checkMemoryLimit(dest_end)) {
                self.afterComplete(.MCOPY);
                return Error.OutOfBounds;
            }

            // Dynamic gas (static gas is charged at block entry): 3 per word copied,
            // plus expansion to cover the further of the two ranges.
            const words = (len + 31) >> 5;
            const copy_gas_cost = words *| GasConstants.CopyGas;
            const memory_end: u32 = @intCast(@max(src_end, dest_end));
            const memory_expansion_cost = self.memory.get_expansion_cost(memory_end);
            if (!chargeGas(self, verified_ops.saturatingGasSum(copy_gas_cost, memory_expansion_cost))) {
                self.afterComplete(.MCOPY);
                return Error.OutOfGas;
            }

            // Memory expands over both ranges before the copy; source bytes beyond the old
            // size read as zero.
            self.memory.ensure_capacity(self.getEvm().getCallArenaAllocator(), memory_end) catch |err| {
                self.afterComplete(.MCOPY);
                return FrameType.memoryHalt(err);
            };

            // Copy in place. The ranges may overlap, which @memmove handles; no
            // temporary buffer is needed.
            const base: usize = self.memory.checkpoint;
            const bytes = self.memory.get_buffer_ref().items;
            const src_start = base + @as(usize, @intCast(src));
            const dest_start = base + @as(usize, @intCast(dest));
            const count: usize = @intCast(len);
            if (src_start + count > bytes.len or dest_start + count > bytes.len) {
                self.afterComplete(.MCOPY);
                return Error.OutOfBounds;
            }
            @memmove(bytes[dest_start..][0..count], bytes[src_start..][0..count]);

            return dispatch_next.nextInstruction(FrameType, self, cursor, .MCOPY);
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const primitives = @import("voltaire");
const OpcodeEnum = @import("../opcodes/opcode.zig").Opcode;
const TestEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });

/// Test-only bytecode builder and runner. A test appends pushes and memory opcodes, then
/// returns stack words or a memory range from one call to the program.
const TestProgram = struct {
    code: [24576]u8 = undefined,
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

    fn op(self: *TestProgram, opcode: OpcodeEnum) !void {
        try self.byte(@backingInt(opcode));
    }

    /// PUSH`width` `value`; `value` must fit in `width` bytes.
    fn pushN(self: *TestProgram, width: u8, value: u256) !void {
        if (width == 0 or width > 32) return error.InvalidPushWidth;
        if (width < 32 and (value >> @intCast(@as(u16, width) * 8)) != 0) return error.ValueTooWide;
        try self.byte(@backingInt(OpcodeEnum.PUSH1) + width - 1);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes[32 - width ..]) |b| try self.byte(b);
    }

    /// PUSH32 `value`.
    fn push(self: *TestProgram, value: u256) !void {
        try self.pushN(32, value);
    }

    /// MSTORE `value` at `offset`.
    fn mstore(self: *TestProgram, offset: u256, value: u256) !void {
        try self.push(value);
        try self.push(offset);
        try self.op(.MSTORE);
    }

    /// MSTORE8 the low byte of `value` at `offset`.
    fn mstore8(self: *TestProgram, offset: u16, value: u8) !void {
        try self.pushN(1, value);
        try self.pushN(2, offset);
        try self.op(.MSTORE8);
    }

    /// MCOPY with the EIP-5656 operands: `dest` on top, then `src`, then `len`.
    fn mcopy(self: *TestProgram, dest: u256, src: u256, len: u256) !void {
        try self.push(len);
        try self.push(src);
        try self.push(dest);
        try self.op(.MCOPY);
    }

    /// Stores `data` in memory at `offset`, 32 bytes at a time (the last word zero-padded).
    fn storeBytes(self: *TestProgram, offset: u256, data: []const u8) !void {
        var start: usize = 0;
        while (start < data.len) : (start += 32) {
            var chunk: [32]u8 = @splat(0);
            const end = @min(start + 32, data.len);
            @memcpy(chunk[0 .. end - start], data[start..end]);
            try self.mstore(offset + start, std.mem.readInt(u256, &chunk, .big));
        }
    }

    /// Appends code that returns the top `count` stack items, the top item first.
    /// The words are written over memory [0, 32 * count).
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
    fn returnMemory(self: *TestProgram, offset: u256, len: u256) !void {
        try self.push(len);
        try self.push(offset);
        try self.op(.RETURN);
    }

    fn run(self: *const TestProgram) !Outcome {
        return self.runWithGas(default_gas);
    }

    fn runWithGas(self: *const TestProgram, gas: u64) !Outcome {
        const allocator = testing.allocator;
        var db = TestEvm.Db.init(allocator);
        defer db.deinit();

        const caller: primitives.Address = .{ .bytes = [_]u8{0x10} ++ @as([19]u8, @splat(0)) };
        const contract: primitives.Address = .{ .bytes = [_]u8{0x20} ++ @as([19]u8, @splat(0)) };
        const code_hash = try db.set_code(self.code[0..self.len]);
        try db.set_account(contract.bytes, .{
            .balance = 0,
            .nonce = 0,
            .code_hash = code_hash,
            .storage_root = @as([32]u8, @splat(0)),
        });

        var evm = try TestEvm.init(allocator, &db, .{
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

    /// Runs with `gas` and expects an exceptional halt: no success, no revert, all gas used.
    fn expectHaltWithGas(self: *const TestProgram, gas: u64) !void {
        var outcome = try self.runWithGas(gas);
        defer outcome.deinit();
        try testing.expect(!outcome.success);
        try testing.expect(!outcome.reverted);
        try testing.expectEqual(gas, outcome.gas_used);
    }

    fn expectHalt(self: *const TestProgram) !void {
        try self.expectHaltWithGas(default_gas);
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
    fn expectMemory(self: *const TestProgram, offset: u256, expected: []const u8) !void {
        var program = self.*;
        try program.returnMemory(offset, expected.len);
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

test "MLOAD opcode - basic load" {
    var program = TestProgram{};
    try program.mstore(0, 0x1234567890ABCDEF);
    try program.push(0);
    try program.op(.MLOAD);
    try program.expectTop(&.{0x1234567890ABCDEF});
}

test "MLOAD opcode - load from uninitialized memory" {
    var program = TestProgram{};
    try program.push(64);
    try program.op(.MLOAD);
    try program.expectTop(&.{0});
}

test "MSTORE opcode - basic store" {
    var program = TestProgram{};
    try program.mstore(32, 0xDEADBEEF);
    var expected: [64]u8 = @splat(0);
    expected[32..64].* = wordBytes(0xDEADBEEF);
    try program.expectMemory(0, &expected);
}

test "MSTORE8 opcode - store single byte" {
    var program = TestProgram{};
    try program.push(0x11FF);
    try program.push(0);
    try program.op(.MSTORE8);
    var expected: [32]u8 = @splat(0);
    expected[0] = 0xFF;
    try program.expectMemory(0, &expected);
}

test "MSIZE opcode - memory size tracking" {
    var program = TestProgram{};
    try program.op(.MSIZE);
    try program.mstore8(31, 0xFF);
    try program.op(.MSIZE);
    try program.mstore8(63, 0xFF);
    try program.op(.MSIZE);
    try program.expectTop(&.{ 64, 32, 0 });
}

test "MCOPY opcode - basic copy" {
    var program = TestProgram{};
    try program.mstore(0, 0x1234567890ABCDEF);
    try program.mcopy(32, 0, 32);
    try program.expectMemory(32, &wordBytes(0x1234567890ABCDEF));
}

test "MCOPY opcode - overlapping copy" {
    var program = TestProgram{};
    try program.mstore(0, 0x1111111111111111);
    try program.mstore(32, 0x2222222222222222);
    try program.mcopy(16, 0, 48);

    // MCOPY copies as if through an intermediate buffer (EIP-5656).
    var expected: [64]u8 = @splat(0);
    expected[0..32].* = wordBytes(0x1111111111111111);
    expected[32..64].* = wordBytes(0x2222222222222222);
    @memmove(expected[16..64], expected[0..48]);
    try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, expected[0..32], .big));
    try testing.expectEqual(@as(u256, 0x1111111111111111), std.mem.readInt(u256, expected[16..48], .big));
    try program.expectMemory(0, &expected);
}

test "MCOPY opcode - zero size" {
    // A zero-length copy expands no memory, whatever the offsets, and costs only its 3 static gas.
    var program = TestProgram{};
    try program.mcopy(100, 200, 0);
    try program.op(.MSIZE);
    try program.expectTop(&.{0});

    var base = TestProgram{};
    try base.push(0);
    try base.push(200);
    try base.push(100);
    try base.op(.POP);
    try base.op(.POP);
    try base.op(.POP);
    var copy = TestProgram{};
    try copy.mcopy(100, 200, 0);
    try testing.expectEqual(try base.gasUsed() - 3 * 2 + 3, try copy.gasUsed());
}

test "MCOPY opcode - source past the end of memory reads zeros" {
    var program = TestProgram{};
    try program.mstore(0, std.math.maxInt(u256));
    try program.mcopy(0, 64, 32);
    try program.op(.MSIZE);
    try program.expectTop(&.{96});

    var copied = TestProgram{};
    try copied.mstore(0, std.math.maxInt(u256));
    try copied.mcopy(0, 64, 32);
    try copied.expectMemory(0, &(@as([96]u8, @splat(0))));
}

test "memory operations - gas consumption" {
    var base = TestProgram{};
    try base.push(0);
    try base.op(.POP);
    var first = TestProgram{};
    try first.push(0);
    try first.op(.MLOAD);
    try first.op(.POP);
    // MLOAD costs 3 static gas plus the expansion to one word; POP replaces nothing.
    try testing.expectEqual(try base.gasUsed() + 3 + memoryCost(32), try first.gasUsed());

    var second = first;
    try second.push(10000);
    try second.op(.MLOAD);
    try second.op(.POP);
    var second_base = first;
    try second_base.push(10000);
    try second_base.op(.POP);
    // The second MLOAD pays only the growth from 32 bytes to 10032 bytes.
    const expansion = memoryCost(10032) - memoryCost(32);
    try testing.expectEqual(@as(u64, 1131), expansion);
    try testing.expectEqual(try second_base.gasUsed() + 3 + expansion, try second.gasUsed());
}

test "MSTORE opcode - out of gas" {
    // 21000 intrinsic + 6 (two PUSH32) + 3 (MSTORE) static gas, then expansion to 1032 bytes.
    var program = TestProgram{};
    try program.mstore(1000, 42);
    const needed: u64 = 21000 + 9 + memoryCost(1032);
    try testing.expectEqual(@as(u64, 101), memoryCost(1032));
    try program.expectHaltWithGas(needed - 1);

    var outcome = try program.runWithGas(needed);
    defer outcome.deinit();
    try testing.expect(outcome.success);
    try testing.expectEqual(needed, outcome.gas_used);
}

// ====== COMPREHENSIVE TESTS ======

test "MLOAD opcode - boundary values" {
    const cases = [_]struct { offset: u256, value: u256 }{
        .{ .offset = 0, .value = 0x1111111111111111 },
        .{ .offset = 31, .value = 0x2222222222222222 }, // Boundary crossing
        .{ .offset = 32, .value = 0x3333333333333333 },
        .{ .offset = 64, .value = 0x4444444444444444 },
        .{ .offset = 1024, .value = 0x5555555555555555 }, // Large offset
    };
    var program = TestProgram{};
    for (cases) |case| {
        try program.mstore(case.offset, case.value);
        try program.push(case.offset);
        try program.op(.MLOAD);
    }
    var expected: [cases.len]u256 = undefined;
    for (cases, 0..) |case, index| expected[cases.len - 1 - index] = case.value;
    try program.expectTop(&expected);
}

test "MLOAD opcode - cross-boundary reads" {
    var pattern: [64]u8 = undefined;
    for (&pattern, 0..) |*b, index| b.* = @intCast(index);
    var program = TestProgram{};
    try program.storeBytes(0, &pattern);
    try program.push(5);
    try program.op(.MLOAD);
    // Bytes 5..36 read as one big-endian word.
    try program.expectTop(&.{std.mem.readInt(u256, pattern[5..37], .big)});
}

test "MLOAD opcode - max offset" {
    var program = TestProgram{};
    try program.push(std.math.maxInt(u256));
    try program.op(.MLOAD);
    try program.expectHalt();
}

test "MLOAD opcode - memory expansion tracking" {
    var program = TestProgram{};
    try program.op(.MSIZE);
    try program.push(100);
    try program.op(.MLOAD);
    try program.op(.POP);
    try program.op(.MSIZE);
    // Bytes [100, 132) are touched: memory grows to the next word boundary, 160.
    try program.expectTop(&.{ 160, 0 });
}

test "MSTORE opcode - patterns" {
    const patterns = [_]u256{
        0,
        std.math.maxInt(u256),
        0xDEADBEEFDEADBEEFDEADBEEFDEADBEEFDEADBEEFDEADBEEFDEADBEEFDEADBEEF,
        0x0000000000000000FFFFFFFFFFFFFFFFFFFFFFFF0000000000000000FFFFFFFF,
        1,
    };
    var program = TestProgram{};
    var expected: [patterns.len * 32]u8 = undefined;
    for (patterns, 0..) |pattern, index| {
        try program.mstore(index * 32, pattern);
        expected[index * 32 ..][0..32].* = wordBytes(pattern);
    }
    try program.expectMemory(0, &expected);
}

test "MSTORE opcode - overwrite existing data" {
    var program = TestProgram{};
    try program.mstore(64, 0x1111111111111111);
    try program.mstore(64, 0x2222222222222222);
    try program.expectMemory(64, &wordBytes(0x2222222222222222));
}

test "MSTORE opcode - unaligned writes" {
    const value: u256 = 0xAABBCCDDEEFF00112233445566778899AABBCCDDEEFF00112233445566778899;
    var program = TestProgram{};
    try program.mstore(13, value);
    try program.op(.MSIZE);
    try program.expectTop(&.{64});

    var stored = TestProgram{};
    try stored.mstore(13, value);
    var expected: [64]u8 = @splat(0);
    expected[13..45].* = wordBytes(value);
    try stored.expectMemory(0, &expected);
}

test "MSTORE8 opcode - all byte values" {
    var program = TestProgram{};
    var expected: [256]u8 = undefined;
    for (0..256) |index| {
        try program.mstore8(@intCast(index), @intCast(index));
        expected[index] = @intCast(index);
    }
    try program.expectMemory(0, &expected);
}

test "MSTORE8 opcode - truncation" {
    const values = [_]u256{
        0x1234567890ABCDEF, // Stores 0xEF
        0xFFFFFFFFFFFFFF00, // Stores 0x00
        0x0000000000000011, // Stores 0x11
        std.math.maxInt(u256), // Stores 0xFF
    };
    var program = TestProgram{};
    var expected: [16]u8 = @splat(0);
    for (values, 0..) |value, index| {
        try program.push(value);
        try program.push(index * 4);
        try program.op(.MSTORE8);
        expected[index * 4] = @truncate(value);
    }
    try program.expectMemory(0, &expected);
}

test "MSTORE8 opcode - memory expansion" {
    var program = TestProgram{};
    try program.mstore8(1000, 0xFF);
    try program.op(.MSIZE);
    // Byte 1000 lies in word 31, so memory grows to 32 words.
    try program.expectTop(&.{1024});

    var stored = TestProgram{};
    try stored.mstore8(1000, 0xFF);
    try stored.expectMemory(999, &.{ 0x00, 0xFF, 0x00 });
}

test "MSTORE8 opcode - consecutive writes" {
    const hello = "Hello";
    var program = TestProgram{};
    for (hello, 0..) |char, index| try program.mstore8(@intCast(index), char);
    try program.expectMemory(0, hello);
}

test "MSIZE opcode - growth tracking" {
    var program = TestProgram{};
    try program.push(0);
    try program.op(.MLOAD);
    try program.op(.POP);
    try program.op(.MSIZE); // [0, 32)
    try program.mstore(32, 0xABCD);
    try program.op(.MSIZE); // [32, 64)
    try program.mstore8(65, 0xFF);
    try program.op(.MSIZE); // byte 65 lies in word 2
    try program.push(100);
    try program.op(.MLOAD);
    try program.op(.POP);
    try program.op(.MSIZE); // [100, 132) ends in word 4
    try program.mstore(1000, 0xABCD);
    try program.op(.MSIZE); // [1000, 1032) ends in word 32
    try program.expectTop(&.{ 1056, 160, 96, 64, 32 });
}

test "MSIZE opcode - no spurious growth" {
    var program = TestProgram{};
    try program.mstore8(31, 0xFF);
    for (0..5) |_| try program.op(.MSIZE);
    try program.expectTop(&.{ 32, 32, 32, 32, 32 });
}

test "MCOPY opcode - various sizes" {
    var pattern: [1024 + 32]u8 = undefined;
    for (&pattern, 0..) |*b, index| b.* = @truncate(index);
    for ([_]usize{ 1, 31, 32, 33, 64, 100, 1024 }) |size| {
        var program = TestProgram{};
        try program.storeBytes(0, pattern[0..size]);
        try program.mcopy(2000, 0, size);
        // The copy ends exactly at 2000 + size: the next 32 bytes stay zero.
        var expected: [1024 + 32]u8 = @splat(0);
        @memcpy(expected[0..size], pattern[0..size]);
        try program.expectMemory(2000, expected[0 .. size + 32]);
    }
}

test "MCOPY opcode - self-overlapping forward" {
    var program = TestProgram{};
    try program.mstore(0, 0xAAAAAAAA);
    try program.mstore(32, 0xBBBBBBBB);
    try program.mstore(64, 0xCCCCCCCC);
    try program.mcopy(16, 0, 64);

    var expected: [96]u8 = undefined;
    expected[0..32].* = wordBytes(0xAAAAAAAA);
    expected[32..64].* = wordBytes(0xBBBBBBBB);
    expected[64..96].* = wordBytes(0xCCCCCCCC);
    @memmove(expected[16..80], expected[0..64]);
    try testing.expectEqual(@as(u256, 0xAAAAAAAA), std.mem.readInt(u256, expected[16..48], .big));
    try testing.expectEqual(@as(u256, 0xBBBBBBBB), std.mem.readInt(u256, expected[48..80], .big));
    try program.expectMemory(0, &expected);
}

test "MCOPY opcode - self-overlapping backward" {
    var program = TestProgram{};
    try program.mstore(32, 0x11111111);
    try program.mstore(64, 0x22222222);
    try program.mcopy(16, 32, 64);

    var expected: [96]u8 = @splat(0);
    expected[32..64].* = wordBytes(0x11111111);
    expected[64..96].* = wordBytes(0x22222222);
    @memmove(expected[16..80], expected[32..96]);
    try testing.expectEqual(@as(u256, 0x11111111), std.mem.readInt(u256, expected[16..48], .big));
    try testing.expectEqual(@as(u256, 0x22222222), std.mem.readInt(u256, expected[48..80], .big));
    try program.expectMemory(0, &expected);
}

test "MCOPY opcode - exact overlap" {
    var program = TestProgram{};
    try program.mstore(100, 0xDEADBEEF);
    try program.mcopy(100, 100, 32);
    try program.expectMemory(100, &wordBytes(0xDEADBEEF));
}

test "MCOPY opcode - large copy" {
    const size = 10240;
    var pattern: [size]u8 = undefined;
    for (&pattern, 0..) |*b, index| b.* = @truncate((index * 7 + 3) % 256);
    var program = TestProgram{};
    try program.storeBytes(0, &pattern);
    try program.mcopy(50000, 0, size);
    try program.expectMemory(50000, &pattern);
}

/// Gas MCOPY(dest, src, len) adds over pushing the same operands and popping them again.
fn mcopyExtraGas(dest: u256, src: u256, len: u256) !u64 {
    var base = TestProgram{};
    try base.push(len);
    try base.push(src);
    try base.push(dest);
    for (0..3) |_| try base.op(.POP);
    var copy = TestProgram{};
    try copy.mcopy(dest, src, len);
    return (try copy.gasUsed() + 3 * 2) - try base.gasUsed();
}

test "memory operations - gas edge cases" {
    const cases = [_]struct { offset: u64, size: u64 }{
        .{ .offset = 0, .size = 32 },
        .{ .offset = 32, .size = 32 },
        .{ .offset = 1024, .size = 32 },
        .{ .offset = 10000, .size = 1000 },
    };
    for (cases) |case| {
        const dest = case.offset + case.size * 2;
        // 3 static + 3 per copied word + expansion to cover the destination range.
        const expected = 3 + 3 * ((case.size + 31) / 32) + memoryCost(dest + case.size);
        try testing.expectEqual(expected, try mcopyExtraGas(dest, 0, case.size));
    }
}

test "memory operations - out of bounds protection" {
    const max = std.math.maxInt(u256);
    var mload = TestProgram{};
    try mload.push(max);
    try mload.op(.MLOAD);
    try mload.expectHalt();

    var mstore = TestProgram{};
    try mstore.mstore(max, 42);
    try mstore.expectHalt();

    var mstore8 = TestProgram{};
    try mstore8.push(0xFF);
    try mstore8.push(max);
    try mstore8.op(.MSTORE8);
    try mstore8.expectHalt();

    var mcopy = TestProgram{};
    try mcopy.mcopy(0, 0, max);
    try mcopy.expectHalt();

    var mcopy_dest = TestProgram{};
    try mcopy_dest.mcopy(max, 0, 1);
    try mcopy_dest.expectHalt();

    var mcopy_src = TestProgram{};
    try mcopy_src.mcopy(0, max, 1);
    try mcopy_src.expectHalt();
}

test "memory operations - stack underflow" {
    const cases = [_]struct { opcode: OpcodeEnum, operands: usize }{
        .{ .opcode = .MLOAD, .operands = 0 },
        .{ .opcode = .MSTORE, .operands = 0 },
        .{ .opcode = .MSTORE, .operands = 1 },
        .{ .opcode = .MSTORE8, .operands = 0 },
        .{ .opcode = .MSTORE8, .operands = 1 },
        .{ .opcode = .MCOPY, .operands = 0 },
        .{ .opcode = .MCOPY, .operands = 2 },
    };
    for (cases) |case| {
        var program = TestProgram{};
        for (0..case.operands) |_| try program.op(.PUSH0);
        try program.op(case.opcode);
        try program.expectHalt();
    }
}

test "MCOPY opcode - gas calculation" {
    for ([_]u64{ 32, 64, 128, 256, 512, 1024 }) |size| {
        const words = (size + 31) / 32;
        const expected = 3 + words * 3 + memoryCost(1000 + size);
        try testing.expectEqual(expected, try mcopyExtraGas(1000, 0, size));
    }
}

test "MLOAD opcode - memory expansion at exact boundaries" {
    for ([_]u64{ 0, 32, 64, 96, 128, 4064, 4096 }) |boundary| {
        var program = TestProgram{};
        try program.mstore(boundary, 0x123456789ABCDEF0);
        try program.push(boundary);
        try program.op(.MLOAD);
        try program.op(.MSIZE);
        try program.expectTop(&.{ boundary + 32, 0x123456789ABCDEF0 });
    }
}

test "MSTORE opcode - partial word overwrites" {
    var program = TestProgram{};
    try program.mstore(0, std.math.maxInt(u256));
    try program.mstore(16, 0);
    var expected: [64]u8 = @splat(0);
    @memset(expected[0..16], 0xFF);
    try program.expectMemory(0, &expected);
}

test "memory operations - extreme gas scenarios" {
    // 21000 intrinsic + 3 (PUSH1) + 3 (PUSH2) + 3 (MSTORE8) + 3 (one word of memory).
    var program = TestProgram{};
    try program.mstore8(0, 0xFF);
    const needed: u64 = 21000 + 9 + memoryCost(1);
    var outcome = try program.runWithGas(needed);
    defer outcome.deinit();
    try testing.expect(outcome.success);
    try testing.expectEqual(needed, outcome.gas_used);
    try program.expectHaltWithGas(needed - 1);
    try program.expectMemory(0, &.{ 0xFF, 0x00 });
}

test "MCOPY opcode - single byte copies" {
    const bytes = [_]u8{ 0x00, 0xFF, 0xAA, 0x55, 0x0F, 0xF0 };
    var program = TestProgram{};
    for (bytes, 0..) |value, index| {
        try program.mstore8(@intCast(index), value);
        try program.mcopy(100 + index, index, 1);
    }
    try program.expectMemory(100, &(bytes ++ [_]u8{0}));
}

test "copySmall matches memmove for every length and overlap" {
    var seed: [256]u8 = undefined;
    for (&seed, 0..) |*b, index| b.* = @truncate(index * 131 + 17);
    for (0..small_copy_max + 1) |count| {
        for ([_]usize{ 0, 1, 7, 31, 32, 33, 63, 64, 96 }) |src| {
            for ([_]usize{ 0, 1, 7, 31, 32, 33, 63, 64, 96 }) |dest| {
                var expected = seed;
                @memmove(expected[dest..][0..count], expected[src..][0..count]);
                var actual = seed;
                copySmall(actual[dest..].ptr, actual[src..].ptr, count);
                try testing.expectEqualSlices(u8, &expected, &actual);
            }
        }
    }
    var untouched = seed;
    copySmall(untouched[0..].ptr, untouched[100..].ptr, small_copy_max + 1);
    try testing.expectEqualSlices(u8, &seed, &untouched);
}

test "MCOPY opcode - in-bounds overlapping copies at every size class" {
    var pattern: [320]u8 = undefined;
    for (&pattern, 0..) |*b, index| b.* = @truncate(index * 29 + 5);
    const shifts = [_]usize{ 1, 5, 16, 32, 100 };
    for ([_]usize{ 0, 1, 7, 16, 31, 32, 33, 63, 64, 65, 128 }) |size| {
        for (shifts) |shift| {
            // Forward: dest above src. Backward: dest below src. Both lie inside memory.
            const cases = [_][2]usize{ .{ 40 + shift, 40 }, .{ 40, 40 + shift }, .{ 40, 40 } };
            for (cases) |case| {
                var program = TestProgram{};
                try program.storeBytes(0, &pattern);
                try program.mcopy(case[0], case[1], size);
                var expected = pattern;
                @memmove(expected[case[0]..][0..size], expected[case[1]..][0..size]);
                try program.expectMemory(0, &expected);
            }
        }
    }
}
