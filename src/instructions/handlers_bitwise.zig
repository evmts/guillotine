//! Bitwise and shift opcode handlers (AND, OR, XOR, NOT, BYTE, SHL, SHR, SAR, CLZ).
const std = @import("std");
const builtin = @import("builtin");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const verified_ops = @import("../core/verified_ops.zig");
const fused_limb_ops = @import("fused_limb_ops.zig");

/// Bitwise opcode handlers for the EVM stack frame.
/// These are generic structs that return static handlers for a given FrameType.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const dispatch_next = @import("dispatch_next.zig");
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);

        /// CLZ (0x1e), EIP-7939: replace one word with its leading-zero count.
        /// Available from Osaka; zero produces 256. Dispatch validates stack depth
        /// (`OPCODE_INFO[0x1e].stack_inputs = 1`) and charges five gas at block entry.
        pub fn clz(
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
            if (comptime FrameType.config.hardfork.isBefore(.OSAKA)) {
                N.flush(self, s, 0);
                return .invalid_opcode;
            }
            N.before(self, .CLZ, cursor, s, gas);
            // `verified_ops.clzFast` is the form the proofs cover (`clz_fast_equiv`): 256 for zero.
            s.set_top_unsafe(verified_ops.clzFast(s.peek_unsafe()));
            return N.next(self, .CLZ, cursor, s, gas);
        }

        /// AND opcode (0x16) - Bitwise AND operation.
        pub fn @"and"(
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
            N.before(self, .AND, cursor, s, gas);

            s.binary_op_unsafe(struct {
                fn op(top: WordType, second: WordType) WordType {
                    return top & second;
                }
            }.op);

            return N.next(self, .AND, cursor, s, gas);
        }

        /// OR opcode (0x17) - Bitwise OR operation.
        pub fn @"or"(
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
            N.before(self, .OR, cursor, s, gas);
            s.binary_op_unsafe(struct {
                fn op(top: WordType, second: WordType) WordType {
                    return top | second;
                }
            }.op);
            return N.next(self, .OR, cursor, s, gas);
        }

        /// XOR opcode (0x18) - Bitwise XOR operation.
        pub fn xor(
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
            N.before(self, .XOR, cursor, s, gas);
            s.binary_op_unsafe(struct {
                fn op(top: WordType, second: WordType) WordType {
                    return top ^ second;
                }
            }.op);
            return N.next(self, .XOR, cursor, s, gas);
        }

        /// NOT opcode (0x19) - Bitwise NOT operation.
        pub fn not(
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
            N.before(self, .NOT, cursor, s, gas);
            const value = s.peek_unsafe();
            s.set_top_unsafe(~value);
            return N.next(self, .NOT, cursor, s, gas);
        }

        /// BYTE opcode (0x1a) - Extract byte from word.
        /// Takes byte index from stack top, value from second position.
        /// Returns the byte at that index or 0 if index >= 32.
        pub fn byte(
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
            N.before(self, .BYTE, cursor, s, gas);
            if (comptime WordType == u256 and builtin.cpu.arch.endian() == .little) {
                const res: u64 = if ((t1 | t2 | t3) == 0 and t0 < 32)
                    @as(*const [32]u8, @ptrCast(&sp[1]))[31 - @as(usize, @intCast(t0))]
                else
                    0;
                s.sp = sp + 1;
                s.tos = res;
                return N.next(self, .BYTE, cursor, s, gas);
            }
            const byte_index = s.pop_unsafe(); // Top of stack - byte index
            const value = s.peek_unsafe(); // Second from top - value to extract from
            // `verified_ops.byteFast` is the form the proofs cover (`byte_fast_equiv`).
            s.set_top_unsafe(verified_ops.byteFast(byte_index, value));
            return N.next(self, .BYTE, cursor, s, gas);
        }

        /// SHL opcode (0x1b) - Shift left operation.
        pub fn shl(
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
            N.before(self, .SHL, cursor, s, gas);
            if (comptime WordType == u256) {
                const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
                    fused_limb_ops.shlLimbs(handler_abi.toLimbs(u256, sp[1]), @truncate(t0))
                else
                    .{ 0, 0, 0, 0 };
                s.sp = sp + 1;
                s.tos = handler_abi.fromLimbs(u256, out[0], out[1], out[2], out[3]);
                return N.next(self, .SHL, cursor, s, gas);
            }
            const shift = s.pop_unsafe(); // Top of stack - shift amount
            const value = s.peek_unsafe(); // Second from top - value to shift
            const result = if (shift >= 256) 0 else value << @intCast(shift);
            s.set_top_unsafe(result);
            return N.next(self, .SHL, cursor, s, gas);
        }

        /// SHR opcode (0x1c) - Logical shift right operation.
        pub fn shr(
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
            N.before(self, .SHR, cursor, s, gas);
            if (comptime WordType == u256) {
                const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
                    fused_limb_ops.shrLimbs(handler_abi.toLimbs(u256, sp[1]), @truncate(t0))
                else
                    .{ 0, 0, 0, 0 };
                s.sp = sp + 1;
                s.tos = handler_abi.fromLimbs(u256, out[0], out[1], out[2], out[3]);
                return N.next(self, .SHR, cursor, s, gas);
            }
            const shift = s.pop_unsafe(); // Top of stack - shift amount
            const value = s.peek_unsafe(); // Second from top - value to shift
            const result = if (shift >= 256) 0 else value >> @intCast(shift);
            s.set_top_unsafe(result);
            return N.next(self, .SHR, cursor, s, gas);
        }

        /// SAR opcode (0x1d) - Arithmetic shift right operation.
        /// Preserves the sign bit during shift.
        pub fn sar(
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
            N.before(self, .SAR, cursor, s, gas);
            if (comptime WordType == u256) {
                const val = handler_abi.toLimbs(u256, sp[1]);
                const out: fused_limb_ops.Limbs = if ((t1 | t2 | t3) == 0 and t0 < 256)
                    fused_limb_ops.sarLimbs(val, @truncate(t0))
                else blk: {
                    const sign: u64 = @bitCast(@as(i64, @bitCast(val[3])) >> 63);
                    break :blk .{ sign, sign, sign, sign };
                };
                s.sp = sp + 1;
                s.tos = handler_abi.fromLimbs(u256, out[0], out[1], out[2], out[3]);
                return N.next(self, .SAR, cursor, s, gas);
            }
            const shift = s.pop_unsafe(); // Top of stack - shift amount
            const value = s.peek_unsafe(); // Second from top - value to shift
            // `verified_ops.sarFast` is the branchless form the proofs cover (`sar_branchless_equiv`):
            // clamping the shift to 255 yields all sign bits for any shift >= 256.
            s.set_top_unsafe(verified_ops.sarFast(shift, value));
            return N.next(self, .SAR, cursor, s, gas);
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const primitives = @import("voltaire");
const Opcode = @import("../opcodes/opcode.zig").Opcode;
const TestEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });

/// Test-only bytecode builder and runner. A test appends pushes and opcodes, asks for the
/// top stack items to be returned, and runs the program as the callee of one call.
const TestProgram = struct {
    code: [4096]u8 = undefined,
    len: usize = 0,

    const max_words = 32;
    const Outcome = struct {
        success: bool,
        /// Gas charged to the transaction, including the 21000 intrinsic gas.
        gas_used: u64,
        data: [max_words * 32]u8,
        data_len: usize,

        /// The `index`-th returned word; word 0 is the item that was on top of the stack.
        fn word(self: *const Outcome, index: usize) !u256 {
            if ((index + 1) * 32 > self.data_len) return error.WordNotReturned;
            return std.mem.readInt(u256, self.data[index * 32 ..][0..32], .big);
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

    /// PUSH32 `value`.
    fn push(self: *TestProgram, value: u256) !void {
        try self.op(.PUSH32);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes) |b| try self.byte(b);
    }

    /// Appends code that returns the top `count` stack items, the top item first.
    fn returnTop(self: *TestProgram, count: u8) !void {
        if (count > max_words) return error.TooManyWords;
        for (0..count) |index| {
            try self.op(.PUSH2);
            try self.byte(@intCast((index * 32) >> 8));
            try self.byte(@intCast((index * 32) & 0xff));
            try self.op(.MSTORE);
        }
        try self.op(.PUSH2);
        try self.byte(@intCast((@as(usize, count) * 32) >> 8));
        try self.byte(@intCast((@as(usize, count) * 32) & 0xff));
        try self.op(.PUSH1);
        try self.byte(0);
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

        const gas: u64 = 1_000_000;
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
        var outcome = Outcome{
            .success = result.success,
            .gas_used = gas - result.gas_left,
            .data = undefined,
            .data_len = @min(result.output.len, max_words * 32),
        };
        @memcpy(outcome.data[0..outcome.data_len], result.output[0..outcome.data_len]);
        return outcome;
    }

    /// Runs `opcode` on `operands` and returns the single word it leaves on the stack.
    /// `operands[0]` is the top of the stack, as in the opcode's specification.
    fn eval(opcode: Opcode, operands: []const u256) !u256 {
        var program = TestProgram{};
        var index = operands.len;
        while (index > 0) : (index -= 1) try program.push(operands[index - 1]);
        try program.op(opcode);
        try program.returnTop(1);
        const outcome = try program.run();
        try testing.expect(outcome.success);
        try testing.expectEqual(@as(usize, 32), outcome.data_len);
        return outcome.word(0);
    }
};

test "AND opcode - basic bitwise AND" {
    // Test: 0xFF & 0xF0 = 0xF0
    try testing.expectEqual(@as(u256, 0xF0), try TestProgram.eval(.AND, &.{ 0xFF, 0xF0 }));
}

test "AND opcode - consumes both operands" {
    var program = TestProgram{};
    try program.push(0xAA);
    try program.push(0xF0);
    try program.push(0xFF);
    try program.op(.AND);
    try program.returnTop(2);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 0xF0), try outcome.word(0));
    try testing.expectEqual(@as(u256, 0xAA), try outcome.word(1));
}

test "OR opcode - basic bitwise OR" {
    // Test: 0xF0 | 0x0F = 0xFF
    try testing.expectEqual(@as(u256, 0xFF), try TestProgram.eval(.OR, &.{ 0xF0, 0x0F }));
}

test "XOR opcode - basic bitwise XOR" {
    // Test: 0xFF ^ 0xAA = 0x55
    try testing.expectEqual(@as(u256, 0x55), try TestProgram.eval(.XOR, &.{ 0xFF, 0xAA }));
}

test "NOT opcode - bitwise NOT" {
    // Test: ~0 = MAX_U256
    try testing.expectEqual(std.math.maxInt(u256), try TestProgram.eval(.NOT, &.{0}));
}

test "NOT opcode - bitwise NOT of 1" {
    // Test: ~1 = MAX_U256 - 1
    try testing.expectEqual(std.math.maxInt(u256) - 1, try TestProgram.eval(.NOT, &.{1}));
}

test "BYTE opcode - extract first byte" {
    // Test: byte 0 of 0xFF00000000...0 = 0xFF. BYTE takes the index on top of the stack.
    try testing.expectEqual(@as(u256, 0xFF), try TestProgram.eval(.BYTE, &.{ 0, @as(u256, 0xFF) << 248 }));
}

test "BYTE opcode - extract last byte" {
    // Test: byte 31 of 0x...00FF = 0xFF
    try testing.expectEqual(@as(u256, 0xFF), try TestProgram.eval(.BYTE, &.{ 31, 0xFF }));
}

test "BYTE opcode - out of bounds" {
    // Test: byte 32 of any value = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.BYTE, &.{ 32, 0xFFFFFFFF }));
}

test "SHL opcode - basic shift left" {
    // Test: 1 << 4 = 16. SHL takes the shift on top of the stack and the value second.
    try testing.expectEqual(@as(u256, 16), try TestProgram.eval(.SHL, &.{ 4, 1 }));
}

test "SHL opcode - shift overflow" {
    // Test: 1 << 256 = 0 (shift >= bit size)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SHL, &.{ 256, 1 }));
}

test "SHR opcode - basic shift right" {
    // Test: 16 >> 4 = 1
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.SHR, &.{ 4, 16 }));
}

test "SHR opcode - shift overflow" {
    // Test: MAX >> 256 = 0 (shift >= bit size)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SHR, &.{ 256, std.math.maxInt(u256) }));
}

test "SAR opcode - positive number" {
    // Test: 16 >> 2 = 4 (arithmetic shift preserves sign)
    try testing.expectEqual(@as(u256, 4), try TestProgram.eval(.SAR, &.{ 2, 16 }));
}

test "SAR opcode - negative number" {
    // Test: -16 >> 2 = -4 (preserves sign bit)
    const neg_16 = std.math.maxInt(u256) - 15;
    const neg_4 = std.math.maxInt(u256) - 3;
    try testing.expectEqual(neg_4, try TestProgram.eval(.SAR, &.{ 2, neg_16 }));
}

test "SAR opcode - shift overflow negative" {
    // Test: negative >> 256 = MAX (all 1s)
    const neg_1 = std.math.maxInt(u256);
    try testing.expectEqual(neg_1, try TestProgram.eval(.SAR, &.{ 256, neg_1 }));
}

test "SAR opcode - shift overflow negative with clear low bits" {
    // Test: MIN_SIGNED >> 256 = -1: only the sign bit decides the result
    const min_signed = @as(u256, 1) << 255;
    try testing.expectEqual(std.math.maxInt(u256), try TestProgram.eval(.SAR, &.{ 256, min_signed }));
}

test "SAR opcode - shift overflow positive" {
    // Test: positive >> 256 = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SAR, &.{ 256, 42 }));
}

test "AND opcode - with zeros" {
    // Test: x & 0 = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.AND, &.{ 0xDEADBEEF, 0 }));
}

test "AND opcode - with max value" {
    // Test: x & MAX = x
    const value = 0x123456789ABCDEF0;
    try testing.expectEqual(@as(u256, value), try TestProgram.eval(.AND, &.{ value, std.math.maxInt(u256) }));
}

test "OR opcode - with zeros" {
    // Test: x | 0 = x
    const value = 0xCAFEBABE;
    try testing.expectEqual(@as(u256, value), try TestProgram.eval(.OR, &.{ value, 0 }));
}

test "OR opcode - with max value" {
    // Test: x | MAX = MAX
    try testing.expectEqual(std.math.maxInt(u256), try TestProgram.eval(.OR, &.{ 42, std.math.maxInt(u256) }));
}

test "XOR opcode - same values" {
    // Test: x ^ x = 0
    const value = 0x123456789ABCDEF0;
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.XOR, &.{ value, value }));
}

test "XOR opcode - with zero" {
    // Test: x ^ 0 = x
    const value = 0xDEADBEEF;
    try testing.expectEqual(@as(u256, value), try TestProgram.eval(.XOR, &.{ value, 0 }));
}

test "XOR opcode - with max value" {
    // Test: x ^ MAX = ~x
    const value: u256 = 0x123456789ABCDEF0;
    try testing.expectEqual(~value, try TestProgram.eval(.XOR, &.{ value, std.math.maxInt(u256) }));
}

test "NOT opcode - max value" {
    // Test: ~MAX = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.NOT, &.{std.math.maxInt(u256)}));
}

test "NOT opcode - double negation" {
    // Test: ~~x = x
    const value: u256 = 0x123456789ABCDEF0;
    var program = TestProgram{};
    try program.push(value);
    try program.op(.NOT);
    try program.op(.NOT);
    try program.returnTop(1);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(value, try outcome.word(0));
}

test "BYTE opcode - extract middle byte" {
    // Test: extract byte 15 (middle of 32 bytes)
    const value = @as(u256, 0xAB) << ((31 - 15) * 8);
    try testing.expectEqual(@as(u256, 0xAB), try TestProgram.eval(.BYTE, &.{ 15, value }));
}

test "BYTE opcode - large index" {
    // Test: byte 100 of any value = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.BYTE, &.{ 100, std.math.maxInt(u256) }));
}

test "BYTE opcode - extract from complex value" {
    // Test: extract bytes 31, 30 and 24 of 0x0123456789ABCDEF in one program
    const value = @as(u256, 0x0123456789ABCDEF);
    var program = TestProgram{};
    for ([_]u256{ 31, 30, 24 }) |index| {
        try program.push(value);
        try program.push(index);
        try program.op(.BYTE);
    }
    try program.returnTop(3);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    // The last extraction (byte 24) is on top of the stack.
    try testing.expectEqual(@as(u256, 0x01), try outcome.word(0));
    try testing.expectEqual(@as(u256, 0xCD), try outcome.word(1));
    try testing.expectEqual(@as(u256, 0xEF), try outcome.word(2));
}

test "SHL opcode - shift by 0" {
    // Test: x << 0 = x
    const value = 0x123456789ABCDEF0;
    try testing.expectEqual(@as(u256, value), try TestProgram.eval(.SHL, &.{ 0, value }));
}

test "SHL opcode - large shifts" {
    // Test: 1 << 255 = 0x8000...000
    try testing.expectEqual(@as(u256, 1) << 255, try TestProgram.eval(.SHL, &.{ 255, 1 }));
}

test "SHL opcode - partial overflow" {
    // Test: 0xFF << 252 keeps only the low nibble 0xF in the top four bits
    try testing.expectEqual(@as(u256, 0xF) << 252, try TestProgram.eval(.SHL, &.{ 252, 0xFF }));
}

test "SHR opcode - shift by 0" {
    // Test: x >> 0 = x
    const value = 0x123456789ABCDEF0;
    try testing.expectEqual(@as(u256, value), try TestProgram.eval(.SHR, &.{ 0, value }));
}

test "SHR opcode - exact division by power of 2" {
    // Test: 256 >> 8 = 1
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.SHR, &.{ 8, 256 }));
}

test "SAR opcode - shift by 0" {
    // Test: x >> 0 = x (arithmetic)
    const neg_value = std.math.maxInt(u256) - 41; // -42
    try testing.expectEqual(neg_value, try TestProgram.eval(.SAR, &.{ 0, neg_value }));
}

test "SAR opcode - sign bit preservation" {
    // Test: -256 >> 4 = -16 (preserving sign)
    const neg_256 = std.math.maxInt(u256) - 255;
    const neg_16 = std.math.maxInt(u256) - 15;
    try testing.expectEqual(neg_16, try TestProgram.eval(.SAR, &.{ 4, neg_256 }));
}

test "SAR opcode - positive large shift" {
    // Test: large positive >> 255 = 0
    const value = (@as(u256, 1) << 254) - 1; // 0x3FFF...FFF
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SAR, &.{ 255, value }));
}

test "SAR opcode - negative shift by 255" {
    // Test: MIN_SIGNED >> 255 = -1
    const min_signed = @as(u256, 1) << 255;
    try testing.expectEqual(std.math.maxInt(u256), try TestProgram.eval(.SAR, &.{ 255, min_signed }));
}

test "bitwise operations - De Morgan's laws" {
    // Test: ~(value1 & value2) = (~value1 | ~value2)
    const value1: u256 = 0x123456789ABCDEF0;
    const value2: u256 = 0xFEDCBA9876543210;
    var program = TestProgram{};
    try program.push(value2);
    try program.push(value1);
    try program.op(.AND);
    try program.op(.NOT);
    try program.push(value2);
    try program.op(.NOT);
    try program.push(value1);
    try program.op(.NOT);
    try program.op(.OR);
    try program.returnTop(2);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    const right_side = try outcome.word(0);
    const left_side = try outcome.word(1);
    try testing.expectEqual(left_side, right_side);
    try testing.expectEqual(~(value1 & value2), left_side);
}

test "shift operations - round trip" {
    // Test: (x << n) >> n = x when the shift drops none of x's set bits
    const value: u256 = 0x123456789ABCDEF0;
    const shift: u256 = 16;
    var program = TestProgram{};
    try program.push(value);
    try program.push(shift);
    try program.op(.SHL);
    try program.push(shift);
    try program.op(.SHR);
    try program.returnTop(1);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(value, try outcome.word(0));
}

test "shift operations - round trip drops overflowed bits" {
    // Test: (MAX << 16) >> 16 keeps only the low 240 bits
    const shift: u256 = 16;
    var program = TestProgram{};
    try program.push(std.math.maxInt(u256));
    try program.push(shift);
    try program.op(.SHL);
    try program.push(shift);
    try program.op(.SHR);
    try program.returnTop(1);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual((@as(u256, 1) << 240) - 1, try outcome.word(0));
}

test "BYTE opcode - all bytes of a pattern" {
    // Byte i of the pattern is i; one program extracts all 32 bytes.
    var value: u256 = 0;
    for (0..32) |index| value |= @as(u256, index) << @intCast((31 - index) * 8);

    var program = TestProgram{};
    for (0..32) |index| {
        try program.push(value);
        try program.push(index);
        try program.op(.BYTE);
    }
    try program.returnTop(32);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    // Word 0 is the last extraction, byte 31.
    for (0..32) |word_index| {
        try testing.expectEqual(@as(u256, 31 - word_index), try outcome.word(word_index));
    }
}

test "SHL opcode - edge cases with maximum value" {
    // Test: MAX_U256 << 1 = MAX_U256 - 1
    const max = std.math.maxInt(u256);
    try testing.expectEqual(max - 1, try TestProgram.eval(.SHL, &.{ 1, max }));
}

test "SHR opcode - single bit patterns" {
    // Test: 0x8000...000 >> 1 = 0x4000...000 (logical shift, no sign extension)
    const high_bit = @as(u256, 1) << 255;
    try testing.expectEqual(@as(u256, 1) << 254, try TestProgram.eval(.SHR, &.{ 1, high_bit }));
}

test "SAR opcode - boundary value (-1)" {
    // Test: -1 >> any_amount = -1 (all bits set)
    const neg_1 = std.math.maxInt(u256);
    try testing.expectEqual(neg_1, try TestProgram.eval(.SAR, &.{ 128, neg_1 }));
}

test "bitwise operations - pattern testing" {
    // Alternating bit patterns: 0xAA.. and 0x55.. are complements.
    const pattern1: u256 = (@as(u256, 0xAAAAAAAAAAAAAAAA) << 192) | (@as(u256, 0xAAAAAAAAAAAAAAAA) << 128) |
        (@as(u256, 0xAAAAAAAAAAAAAAAA) << 64) | @as(u256, 0xAAAAAAAAAAAAAAAA);
    const pattern2: u256 = (@as(u256, 0x5555555555555555) << 192) | (@as(u256, 0x5555555555555555) << 128) |
        (@as(u256, 0x5555555555555555) << 64) | @as(u256, 0x5555555555555555);

    try testing.expectEqual(std.math.maxInt(u256), try TestProgram.eval(.XOR, &.{ pattern1, pattern2 }));
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.AND, &.{ pattern1, pattern2 }));
    try testing.expectEqual(std.math.maxInt(u256), try TestProgram.eval(.OR, &.{ pattern1, pattern2 }));
}

test "shift operations - extreme shifts" {
    const max = std.math.maxInt(u256);
    // Test: MAX << 257 = 0 (way past bit size)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SHL, &.{ 257, max }));
    // Test: MAX >> 257 = 0 (way past bit size)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SHR, &.{ 257, max }));
    // Test: -1 >> 300 = -1 (SAR with extreme shift)
    try testing.expectEqual(max, try TestProgram.eval(.SAR, &.{ 300, max }));
}

test "shift operations - shift amount wider than 64 bits" {
    // A shift of 2^64 + 1 must not be truncated to 1.
    const max = std.math.maxInt(u256);
    const shift = (@as(u256, 1) << 64) + 1;
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SHL, &.{ shift, max }));
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SHR, &.{ shift, max }));
    try testing.expectEqual(max, try TestProgram.eval(.SAR, &.{ shift, max }));
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SAR, &.{ shift, max >> 1 }));
}

test "BYTE opcode - maximum index values" {
    // Test with maximum u256 as index
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.BYTE, &.{ std.math.maxInt(u256), 0x123456789ABCDEF0 }));
}

test "BYTE opcode - index wider than 64 bits" {
    // An index of 2^64 + 31 must not be truncated to 31.
    const index = (@as(u256, 1) << 64) + 31;
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.BYTE, &.{ index, 0xFF }));
}

test "handlers_bitwise Wave 9: seeded fuzz BYTE/SHL/SHR/SAR across limb boundaries and >256 shifts" {
    var prng = std.Random.DefaultPrng.init(0x5761_7665_395F_4257);
    const rng = prng.random();
    const edge_shifts = [_]u256{ 0, 1, 7, 31, 32, 63, 64, 65, 127, 128, 129, 191, 192, 224, 248, 255, 256, 257, (@as(u256, 1) << 64) + 1, std.math.maxInt(u256) };
    for (edge_shifts) |sh| {
        const val = rng.int(u256);
        const ref_shl: u256 = if (sh >= 256) 0 else val << @as(u8, @intCast(sh));
        const ref_shr: u256 = if (sh >= 256) 0 else val >> @as(u8, @intCast(sh));
        const ref_sar: u256 = verified_ops.sarRef(sh, val);
        const ref_byte: u256 = verified_ops.byteRef(sh, val);
        try testing.expectEqual(ref_shl, try TestProgram.eval(.SHL, &.{ sh, val }));
        try testing.expectEqual(ref_shr, try TestProgram.eval(.SHR, &.{ sh, val }));
        try testing.expectEqual(ref_sar, try TestProgram.eval(.SAR, &.{ sh, val }));
        try testing.expectEqual(ref_byte, try TestProgram.eval(.BYTE, &.{ sh, val }));
    }
    for (0..64) |_| {
        const val = rng.int(u256);
        const sh: u256 = rng.uintLessThan(u16, 280);
        const idx: u256 = rng.uintLessThan(u8, 40);
        try testing.expectEqual(if (sh >= 256) @as(u256, 0) else val << @as(u8, @intCast(sh)), try TestProgram.eval(.SHL, &.{ sh, val }));
        try testing.expectEqual(if (sh >= 256) @as(u256, 0) else val >> @as(u8, @intCast(sh)), try TestProgram.eval(.SHR, &.{ sh, val }));
        try testing.expectEqual(verified_ops.sarRef(sh, val), try TestProgram.eval(.SAR, &.{ sh, val }));
        try testing.expectEqual(verified_ops.byteRef(idx, val), try TestProgram.eval(.BYTE, &.{ idx, val }));
    }
}
