//! KECCAK256 (SHA3) opcode handler with single-word caching.
const std = @import("std");
const verified_ops = @import("../core/verified_ops.zig");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const memory_mod = @import("../memory/memory.zig");
const keccak_asm = @import("crypto").keccak_asm;
const keccak_fast = @import("crypto").keccak_fast;
const keccak_cache = @import("keccak_cache.zig");
const Opcode = @import("../opcodes/opcode_data.zig").Opcode;
const GasConstants = @import("voltaire").GasConstants;
const handler_abi = @import("../preprocessor/handler_abi.zig");

/// Keccak hash opcode handler for the EVM stack frame.
/// This is a generic struct that returns a static handler for a given FrameType.
/// The Keccak variant used depends on WordType size:
/// - u256: Keccak-256 (standard EVM)
/// - u128: Keccak-256 (truncated)
/// - u64:  Keccak-512 (64 bytes fit in single word)
/// - u32:  Keccak-224 (28 bytes fit in single word)
/// - Other sizes: Keccak-256 (truncated)
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const dispatch_next = @import("dispatch_next.zig");
        const N = handler_abi.Native(FrameType);
        const keccak_general_handler = handler_abi.wrap(FrameType, keccak_general);

        /// Native `preserve_none` KECCAK256 (0x20): handles empty and in-bounds flat
        /// memory directly via `keccak_fast.keccak256Word` with zero FFI or wrap overhead.
        pub fn keccak(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime @bitSizeOf(WordType) == 256 and FrameType.Memory.is_flat) {
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                const size = sp[1];
                if (size == 0) {
                    @branchHint(.unlikely);
                    N.before(self, .KECCAK256, cursor, s, gas);
                    s.sp += 1;
                    s.tos = keccak_fast.EMPTY_HASH_WORD;
                    return N.next(self, .KECCAK256, cursor, s, gas);
                }
                const mem_len = self.memory.flat.len;
                const size_limbs = handler_abi.toLimbs(WordType, size);
                if ((t1 | t2 | t3 | (t0 >> 32) | size_limbs[1] | size_limbs[2] | size_limbs[3] | (size_limbs[0] >> 32)) == 0) {
                    if (t0 + size_limbs[0] <= @as(u64, mem_len)) {
                        @branchHint(.likely);
                        const off: usize = @intCast(t0);
                        const len: usize = @intCast(size_limbs[0]);
                        const words: u64 = (@as(u64, len) + 31) >> 5;
                        const word_gas: u64 = words * GasConstants.Keccak256WordGas;
                        const gas_after = if (comptime FrameType.gas_checks_disabled)
                            gas
                        else
                            verified_ops.chargeGasChecked(FrameType.GasType, gas, word_gas) orelse {
                                @branchHint(.cold);
                                N.before(self, .KECCAK256, cursor, s, gas);
                                _ = s.pop_unsafe();
                                _ = s.pop_unsafe();
                                return N.exit(self, .KECCAK256, s, gas, .out_of_gas);
                            };
                        N.before(self, .KECCAK256, cursor, s, gas);
                        const slice = self.memory.flat.data[off .. off + len];
                        const hash = if (comptime FrameType.config.enable_keccak_cache)
                            keccak_cache.keccak256Word(slice)
                        else
                            keccak_fast.keccak256Word(slice);
                        s.sp += 1;
                        s.tos = hash;
                        return N.next(self, .KECCAK256, cursor, s, gas_after);
                    }
                }
            }
            return @call(handler_abi.tail_mod, N.outlined(keccak_general_handler), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// KECCAK256 opcode (0x20) - Compute keccak hash
        inline fn emptyKeccakWord() WordType {
            const empty_hash: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;
            return switch (@bitSizeOf(WordType)) {
                256 => @as(WordType, @truncate(empty_hash)),
                64 => @as(WordType, @as(u64, 0x0eab42de4c3ceb92)),
                // First four bytes of Keccak-224(""), big-endian, as `hashKeccakWord` reads them.
                32 => @as(WordType, @as(u32, 0xf7183750)),
                else => @as(WordType, @truncate(empty_hash)),
            };
        }

        inline fn mapKeccakError(self: *FrameType, err: anytype) Error {
            @branchHint(.cold);
            self.afterComplete(.KECCAK256);
            return switch (err) {
                keccak_asm.KeccakError.InvalidInput => Error.OutOfBounds,
                else => Error.AllocationError,
            };
        }

        inline fn hashKeccakWord(self: *FrameType, data: []const u8) Error!WordType {
            return switch (@bitSizeOf(WordType)) {
                256 => blk: {
                    if (comptime FrameType.config.enable_keccak_cache) {
                        break :blk @as(WordType, keccak_cache.keccak256Word(data));
                    }
                    var hash_bytes: [32]u8 = undefined;
                    keccak_asm.keccak256(data, &hash_bytes) catch |err| return mapKeccakError(self, err);
                    break :blk @as(WordType, memory_mod.loadWordBigEndian(&hash_bytes));
                },
                64 => blk: {
                    var hash_bytes: [64]u8 = undefined;
                    keccak_asm.keccak512(data, &hash_bytes) catch |err| return mapKeccakError(self, err);
                    break :blk @as(WordType, std.mem.readInt(u64, hash_bytes[0..8], .big));
                },
                32 => blk: {
                    var hash_bytes: [28]u8 = undefined;
                    keccak_asm.keccak224(data, &hash_bytes) catch |err| return mapKeccakError(self, err);
                    break :blk @as(WordType, std.mem.readInt(u32, hash_bytes[0..4], .big));
                },
                else => blk: {
                    var hash_bytes: [32]u8 = undefined;
                    keccak_asm.keccak256(data, &hash_bytes) catch |err| return mapKeccakError(self, err);
                    break :blk @as(WordType, @truncate(memory_mod.loadWordBigEndian(&hash_bytes)));
                },
            };
        }

        /// Pops offset and size from stack, reads data from memory, and pushes hash.
        /// Stack: [offset, size] → [hash]
        pub fn keccak_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.KECCAK256, cursor);
            self.validateOpcodeHandler(.KECCAK256, cursor);
            const offset = self.stack.pop_unsafe();
            const size = self.stack.pop_unsafe();

            if (size == 0) {
                @branchHint(.unlikely);
                self.stack.push_unsafe(emptyKeccakWord());
                return dispatch_next.nextInstruction(FrameType, self, cursor, .KECCAK256);
            }

            if (offset > std.math.maxInt(usize) or size > std.math.maxInt(usize)) {
                @branchHint(.cold);
                self.afterComplete(.KECCAK256);
                return Error.OutOfBounds;
            }
            const offset_usize: usize = @intCast(offset);
            const size_usize: usize = @intCast(size);
            const end = std.math.add(usize, offset_usize, size_usize) catch {
                @branchHint(.cold);
                self.afterComplete(.KECCAK256);
                return Error.OutOfBounds;
            };
            if (end > std.math.maxInt(u32)) {
                @branchHint(.cold);
                self.afterComplete(.KECCAK256);
                return Error.OutOfBounds;
            }

            const words: u64 = (@as(u64, size_usize) + 31) / 32;
            const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(end)));
            // memory_expansion_cost saturates to maxInt(u64) for absurd sizes, so add saturating.
            const gas_cost = verified_ops.saturatingGasSum(
                words *| GasConstants.Keccak256WordGas,
                memory_expansion_cost,
            );
            if (!self.chargeDynamicGas(gas_cost)) {
                @branchHint(.cold);
                self.afterComplete(.KECCAK256);
                return Error.OutOfGas;
            }

            // Ensure memory is available
            self.memory.ensure_capacity(self.getEvm().getCallArenaAllocator(), @as(u32, @intCast(end))) catch |err| {
                @branchHint(.cold);
                self.afterComplete(.KECCAK256);
                return FrameType.memoryHalt(err);
            };
            const data = self.memory.get_slice(@intCast(offset_usize), @intCast(size_usize)) catch {
                @branchHint(.cold);
                self.afterComplete(.KECCAK256);
                return Error.OutOfBounds;
            };

            self.stack.push_unsafe(try hashKeccakWord(self, data));
            return dispatch_next.nextInstruction(FrameType, self, cursor, .KECCAK256);
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const primitives = @import("voltaire");
const OpcodeEnum = @import("../opcodes/opcode.zig").Opcode;
const TestEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });

/// Test-only bytecode builder and runner. A test stores data in memory, hashes ranges of it
/// with KECCAK256 and returns the resulting stack words from one call to the program.
const TestProgram = struct {
    code: [8192]u8 = undefined,
    len: usize = 0,

    const gas_limit: u64 = 1_000_000;

    const Outcome = struct {
        success: bool,
        reverted: bool,
        /// Gas charged to the transaction, including the 21000 intrinsic gas.
        gas_used: u64,
        output: []u8,

        fn deinit(self: *Outcome) void {
            testing.allocator.free(self.output);
        }

        /// The `index`-th returned word; word 0 is the item that was on top of the stack.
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

    /// PUSH32 `value`.
    fn push(self: *TestProgram, value: u256) !void {
        try self.op(.PUSH32);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes) |b| try self.byte(b);
    }

    /// Stores `data` in memory at `offset`, 32 bytes at a time (the last word zero-padded).
    fn storeBytes(self: *TestProgram, offset: u256, data: []const u8) !void {
        var start: usize = 0;
        while (start < data.len) : (start += 32) {
            var chunk: [32]u8 = @splat(0);
            const end = @min(start + 32, data.len);
            @memcpy(chunk[0 .. end - start], data[start..end]);
            try self.push(std.mem.readInt(u256, &chunk, .big));
            try self.push(offset + start);
            try self.op(.MSTORE);
        }
    }

    /// KECCAK256 over memory [offset, offset + size); the hash is left on the stack.
    fn keccak(self: *TestProgram, offset: u256, size: u256) !void {
        try self.push(size);
        try self.push(offset);
        try self.op(.KECCAK256);
    }

    /// Appends code that returns the top `count` stack items, the top item first.
    /// The words are written over memory [0, 32 * count).
    fn returnTop(self: *TestProgram, count: usize) !void {
        for (0..count) |index| {
            try self.push(index * 32);
            try self.op(.MSTORE);
        }
        try self.push(count * 32);
        try self.op(.PUSH0);
        try self.op(.RETURN);
    }

    fn run(self: *const TestProgram) !Outcome {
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
            .gas_limit = gas_limit,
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
            .gas = gas_limit,
        } });
        defer result.deinit(allocator);
        return .{
            .success = result.success,
            .reverted = result.reverted,
            .gas_used = gas_limit - result.gas_left,
            .output = try allocator.dupe(u8, result.output),
        };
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

    /// Runs the program and expects an exceptional halt: no success, no revert, all gas used.
    fn expectHalt(self: *const TestProgram) !void {
        var outcome = try self.run();
        defer outcome.deinit();
        try testing.expect(!outcome.success);
        try testing.expect(!outcome.reverted);
        try testing.expectEqual(gas_limit, outcome.gas_used);
    }

    /// Gas the successful program charges, intrinsic gas included.
    fn gasUsed(self: *const TestProgram) !u64 {
        var outcome = try self.run();
        defer outcome.deinit();
        try testing.expect(outcome.success);
        return outcome.gas_used;
    }
};

/// keccak256 of the empty string.
const keccak_empty: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;

test "KECCAK256 opcode - empty data" {
    var program = TestProgram{};
    try program.keccak(0, 0);
    try program.expectTop(&.{keccak_empty});
}

test "KECCAK256 opcode - empty data at a huge offset expands no memory" {
    // A zero-size range touches no memory, so any offset is valid (Yellow Paper C_mem).
    var program = TestProgram{};
    try program.keccak(std.math.maxInt(u256), 0);
    try program.op(.MSIZE);
    try program.expectTop(&.{ 0, keccak_empty });
}

test "KECCAK256 opcode - single byte" {
    var program = TestProgram{};
    try program.storeBytes(0, "a");
    try program.keccak(0, 1);
    try program.expectTop(&.{0x3ac225168df54212a25c1c01fd35bebfea408fdac2e31ddd6f80a4bbf9a5f1cb});
}

test "KECCAK256 opcode - hello world" {
    const data = "Hello, World!";
    var program = TestProgram{};
    try program.storeBytes(0, data);
    try program.keccak(0, data.len);
    try program.expectTop(&.{0xacaf3289d7b601cbd114fb36c4d29c85bbfd5e133f14cb355c3fd8d99367964f});
}

test "KECCAK256 opcode - 32 bytes" {
    const word: u256 = 0x0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF;
    var program = TestProgram{};
    try program.push(word);
    try program.push(0);
    try program.op(.MSTORE);
    try program.keccak(0, 32);
    try program.expectTop(&.{0xf5e0be5ec5f0820f83decedf083468519a4e3c1c7568ab0a5f4ed56a2d5037a4});
}

test "KECCAK256 opcode - large data" {
    var data: [1024]u8 = undefined;
    for (&data, 0..) |*b, index| b.* = @truncate(index);
    var program = TestProgram{};
    try program.storeBytes(0, &data);
    try program.keccak(0, data.len);
    try program.expectTop(&.{0x5902e53903be0d0f9656bdbd5b9f0d8c2d815f865645d629eef77f5185f6cd7f});
}

test "KECCAK256 opcode - offset data" {
    const data = "test data";
    var program = TestProgram{};
    try program.storeBytes(100, data);
    try program.keccak(100, data.len);
    try program.expectTop(&.{0x7d92c840d5f0ac4f83543201db6005d78414059c778169efa3760f67a451e7ef});
}

test "KECCAK256 opcode - out of bounds offset" {
    var program = TestProgram{};
    try program.keccak(std.math.maxInt(u256), 32);
    try program.expectHalt();
}

test "KECCAK256 opcode - overflow on size" {
    var program = TestProgram{};
    try program.keccak(0, std.math.maxInt(u256));
    try program.expectHalt();
}

test "KECCAK256 opcode - patterns" {
    var program = TestProgram{};
    try program.keccak(0, 64); // 64 zero bytes of fresh memory
    try program.storeBytes(0, &(@as([64]u8, @splat(0xFF))));
    try program.keccak(0, 64);
    try program.expectTop(&.{
        0xbd8b151773dbbefd7b0df67f2dcc482901728b6df477f4fb2f192733a005d396,
        0xad3228b676f7d3cd4284a5443f17f1962b36e491b30a40b2405849e597ba5fb5,
    });
}

test "KECCAK256 opcode - incremental data" {
    var data: [32]u8 = undefined;
    for (&data, 0..) |*b, index| b.* = @intCast(index);
    var program = TestProgram{};
    try program.storeBytes(0, &data);
    for (1..33) |size| try program.keccak(0, size);
    try program.returnTop(32);
    var outcome = try program.run();
    defer outcome.deinit();
    try testing.expect(outcome.success);

    // Word 0 hashes all 32 bytes, word 31 hashes byte 0 only; every prefix hashes differently.
    try testing.expectEqual(
        @as(u256, 0x8ae1aa597fa146ebd3aa2ceddf360668dea5e526567e92b0321816a4e895bd2d),
        try outcome.word(0),
    );
    try testing.expectEqual(
        @as(u256, 0xbc36789e7a1e281436464229828f817d6612f7b477d66591ff96a9e064bcc98a),
        try outcome.word(31),
    );
    for (0..32) |left| {
        for (left + 1..32) |right| try testing.expect(try outcome.word(left) != try outcome.word(right));
    }
}

test "KECCAK256 opcode - memory expansion" {
    const data = "expand memory";
    var program = TestProgram{};
    try program.storeBytes(10000, data);
    try program.keccak(10000, data.len);
    try program.op(.MSIZE);
    // The 32-byte store at 10000 reaches byte 10031, inside word 313: memory is 314 words.
    try program.expectTop(&.{ 10048, 0xc9eda7157e9f5e9df972d9991d39c160eb5223998aad22818cfe4af6417625ea });
}

test "KECCAK256 opcode - hashing untouched memory expands it" {
    // [20000, 20013) ends in word 625, so memory grows to 20032 bytes of zeros.
    var program = TestProgram{};
    try program.keccak(20000, 13);
    try program.op(.MSIZE);
    try program.expectTop(&.{ 20032, 0x3184fc86524b0495db56f434fba34e478911db355cbb44815e987625ab42e557 });
}

test "KECCAK256 opcode - gas is 30 plus 6 per word plus expansion" {
    const cases = [_]struct { size: u64, expected: u64 }{
        // 30 + 6 * words + memory cost of the range (3 per word + words^2 / 512) on fresh memory.
        .{ .size = 1, .expected = 30 + 6 + 3 },
        .{ .size = 32, .expected = 30 + 6 + 3 },
        .{ .size = 33, .expected = 30 + 12 + 6 },
        .{ .size = 1024, .expected = 30 + 192 + 96 + 2 },
    };
    for (cases) |case| {
        var base = TestProgram{};
        try base.push(case.size);
        try base.push(0);
        try base.op(.POP);
        try base.op(.POP);
        var hash = TestProgram{};
        try hash.keccak(0, case.size);
        try hash.op(.POP);
        // The hashing program swaps one POP (2 gas) for KECCAK256.
        try testing.expectEqual(case.expected, try hash.gasUsed() + 2 - try base.gasUsed());
    }
}

test "KECCAK256 opcode - known test vectors" {
    const abc = "abc";
    const fox = "The quick brown fox jumps over the lazy dog";
    var program = TestProgram{};
    try program.storeBytes(0, abc);
    try program.keccak(0, abc.len);
    try program.storeBytes(0, fox);
    try program.keccak(0, fox.len);
    try program.expectTop(&.{
        0x4d741b6f1eb29cb2a9b9911c82f56fa8d73b04959d3d9d222895df6c0b28aa15,
        0x4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45,
    });
}

test "KECCAK256 opcode - alignment and boundaries" {
    const data = "alignment test";
    const offsets = [_]u256{ 0, 1, 7, 8, 15, 16, 31, 32, 63, 64 };
    var program = TestProgram{};
    for (offsets) |offset| {
        // Clear [0, 128) so only this copy of the data is in the hashed range.
        try program.storeBytes(0, &(@as([128]u8, @splat(0))));
        try program.storeBytes(offset, data);
        try program.keccak(offset, data.len);
    }
    const expected: u256 = 0x2c33e57876d0e18e9d594cf40f5974ff9ae523ec0ee848e486998bd525bab0c9;
    try program.expectTop(&(@as([offsets.len]u256, @splat(expected))));
}

test "KECCAK256 opcode - consecutive hashes" {
    var program = TestProgram{};
    try program.storeBytes(0, "first");
    try program.storeBytes(100, "second");
    try program.storeBytes(200, "third");
    try program.keccak(0, 5);
    try program.keccak(100, 6);
    try program.keccak(200, 5);
    try program.expectTop(&.{
        0xb4bcbe03ecedd13c604440a26cbdbc28cb7eea7fb31af3efe0e73d501c738c34,
        0x45318970bfff215a328f56895f3a97d4f276a44c24c135c12c37867a1f667b8a,
        0x692e3fbb06193c3a65b6ccb60c9ec6fb32af21c16d3f6ac10039258c2a5d4d2d,
    });
}

test "KECCAK256 opcode - same input hashes to the 256-bit Keccak digest" {
    const data = "same input";
    var program = TestProgram{};
    try program.storeBytes(0, data);
    try program.keccak(0, data.len);
    try program.expectTop(&.{0x08bf0ece0e87cb17c90c50896854ce3cfa83b99901340b8b891847656a2c8e31});
}

test "KECCAK256 opcode - stack underflow" {
    var program = TestProgram{};
    try program.op(.PUSH0);
    try program.op(.KECCAK256);
    try program.expectHalt();
}
