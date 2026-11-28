//! CALLDATALOAD, ADDMOD, EXP, KECCAK256 and PUSH immediates at the operand
//! boundaries of their limb-wise implementations.
//!
//! Every program runs three times: with fusion, without fusion, and in the
//! sequential reference interpreter (MinimalEvm). The three must agree on success,
//! remaining gas and output, and the output must equal a value computed here by a
//! plain byte or bit loop over wider integers.
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const contract = primitives.Address{ .bytes = [_]u8{0x42} ++ @as([19]u8, @splat(0)) };
const caller = primitives.Address{ .bytes = [_]u8{0x10} ++ @as([19]u8, @splat(0)) };
const default_gas: u64 = 1_000_000;
const max_word: u256 = std.math.maxInt(u256);

const block_info = evm.BlockInfo{
    .chain_id = 1,
    .number = 1,
    .timestamp = 1000,
    .difficulty = 100,
    .gas_limit = 30_000_000,
    .coinbase = primitives.ZERO_ADDRESS,
    .base_fee = 0,
    .prev_randao = @as([32]u8, @splat(0)),
};

/// What one execution produced. `output` holds the first `output_len` returned bytes.
const Outcome = struct {
    success: bool,
    gas_left: u64,
    output_len: usize,
    output: [512]u8,

    fn word(self: Outcome, index: usize) u256 {
        return std.mem.readInt(u256, self.output[32 * index ..][0..32], .big);
    }
};

fn outcomeOf(success: bool, gas_left: u64, output: []const u8) !Outcome {
    var outcome = Outcome{ .success = success, .gas_left = gas_left, .output_len = output.len, .output = @splat(0) };
    if (output.len > outcome.output.len) return error.OutputTooLong;
    @memcpy(outcome.output[0..output.len], output);
    return outcome;
}

fn guillotineRun(comptime hardfork: evm.Hardfork, comptime fusion: bool, code: []const u8, input: []const u8, gas: u64) !Outcome {
    const allocator = std.testing.allocator;
    var db = evm.Database.init(allocator);
    defer db.deinit();
    const code_hash = try db.set_code(code);
    try db.set_account(contract.bytes, evm.Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    const context = evm.TransactionContext{
        .gas_limit = gas,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };
    const Vm = evm.Evm(.{ .enable_fusion = fusion, .eips = evm.Eips{ .hardfork = hardfork } });
    var vm = try Vm.init(allocator, &db, block_info, context, 0, caller);
    defer vm.deinit();
    var result = vm.call(.{ .call = .{ .caller = caller, .to = contract, .value = 0, .input = input, .gas = gas } });
    defer result.deinit(allocator);
    return outcomeOf(result.success, result.gas_left, result.output);
}

/// MinimalEvm charges the 21000 base of the intrinsic gas but not the calldata part
/// (EIP-2028: 4 per zero byte, 16 per non-zero byte), which `Evm.call` does charge.
/// The reference therefore starts with that much less gas.
fn minimalRun(hardfork: evm.Hardfork, code: []const u8, input: []const u8, gas_limit: u64) !Outcome {
    var calldata_gas: u64 = 0;
    for (input) |byte| calldata_gas += if (byte == 0) 4 else 16;
    const gas = gas_limit -| calldata_gas;
    const allocator = std.testing.allocator;
    const minimal = try evm.MinimalEvm.initPtr(allocator);
    defer minimal.deinitPtr(allocator);
    minimal.setHardfork(hardfork);
    try minimal.setCode(contract, code);
    const result = try minimal.execute(code, @intCast(gas), caller, contract, 0, input);
    return outcomeOf(result.success, result.gas_left, result.output);
}

/// Run `code` with fusion, without fusion and in MinimalEvm; fail unless all agree.
fn agreed(comptime hardfork: evm.Hardfork, code: []const u8, input: []const u8, gas: u64) !Outcome {
    const fused = try guillotineRun(hardfork, true, code, input, gas);
    const plain = try guillotineRun(hardfork, false, code, input, gas);
    const reference = try minimalRun(hardfork, code, input, gas);
    for ([_]Outcome{ plain, reference }) |other| {
        try std.testing.expectEqual(fused.success, other.success);
        try std.testing.expectEqual(fused.gas_left, other.gas_left);
        try std.testing.expectEqualSlices(u8, fused.output[0..fused.output_len], other.output[0..other.output_len]);
    }
    return fused;
}

/// Append the shortest PUSH of `value`; PUSH1 0 for zero, so the code runs on every fork.
fn appendPush(code: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u256) !void {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .big);
    var first: usize = 0;
    while (first < 31 and bytes[first] == 0) first += 1;
    try code.append(allocator, @intCast(0x60 + 31 - first));
    try code.appendSlice(allocator, bytes[first..]);
}

/// Append `MSTORE(32 * index, top)`.
fn appendStoreWord(code: *std.ArrayList(u8), allocator: std.mem.Allocator, index: usize) !void {
    try appendPush(code, allocator, 32 * index);
    try code.append(allocator, 0x52);
}

/// Append `RETURN(0, 32 * words)`.
fn appendReturnWords(code: *std.ArrayList(u8), allocator: std.mem.Allocator, words: usize) !void {
    try appendPush(code, allocator, 32 * words);
    try appendPush(code, allocator, 0);
    try code.append(allocator, 0xf3);
}

/// The word CALLDATALOAD defines: bytes `offset .. offset + 32` of `input`, zero past its end.
fn calldataWord(input: []const u8, offset: u256) u256 {
    var word: u256 = 0;
    for (0..32) |index| {
        const position = @as(u512, offset) + index;
        const byte: u8 = if (position < input.len) input[@intCast(position)] else 0;
        word = (word << 8) | byte;
    }
    return word;
}

test "CALLDATALOAD: boundary offsets for calldata lengths 0, 1, 31, 32, 33 and 64" {
    const allocator = std.testing.allocator;
    var bytes: [64]u8 = undefined;
    for (&bytes, 0..) |*byte, index| byte.* = @intCast(0xa1 + index);

    for ([_]usize{ 0, 1, 31, 32, 33, 64 }) |len| {
        const input = bytes[0..len];
        const length: u256 = len;
        // Offsets below zero wrap to the top of the 256-bit range, where the load is zero.
        const offsets = [_]u256{
            0,                          1,
            length -% 33,               length -% 32,
            length -% 31,               length -% 1,
            length,                     length + 1,
            length + 31,                length + 32,
            std.math.maxInt(u32) - 31,  std.math.maxInt(u32),
            @as(u256, 1) << 32,         std.math.maxInt(u64) - 31,
            std.math.maxInt(u64),       @as(u256, 1) << 64,
            (@as(u256, 1) << 64) + len, @as(u256, 1) << 128,
            @as(u256, 1) << 255,        max_word - 31,
            max_word - 1,               max_word,
        };
        var code = std.ArrayList(u8).empty;
        defer code.deinit(allocator);
        // Twelve loads per program keep the output inside `Outcome.output`.
        var batch: usize = 0;
        while (batch < offsets.len) : (batch += 11) {
            const chunk = offsets[batch..@min(batch + 11, offsets.len)];
            code.clearRetainingCapacity();
            for (chunk, 0..) |offset, index| {
                try appendPush(&code, allocator, offset);
                try code.append(allocator, 0x35);
                try appendStoreWord(&code, allocator, index);
            }
            try appendReturnWords(&code, allocator, chunk.len);
            const got = try agreed(.CANCUN, code.items, input, default_gas);
            try std.testing.expect(got.success);
            try std.testing.expectEqual(32 * chunk.len, got.output_len);
            for (chunk, 0..) |offset, index| {
                try std.testing.expectEqual(calldataWord(input, offset), got.word(index));
            }
        }
    }
}

test "CALLDATALOAD: every offset of a 70-byte calldata, and its neighbours past the end" {
    const allocator = std.testing.allocator;
    var input: [70]u8 = undefined;
    for (&input, 0..) |*byte, index| byte.* = @intCast(255 - index);

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    var offset: usize = 0;
    while (offset < 80) : (offset += 10) {
        code.clearRetainingCapacity();
        for (0..10) |index| {
            try appendPush(&code, allocator, offset + index);
            try code.append(allocator, 0x35);
            try appendStoreWord(&code, allocator, index);
        }
        try appendReturnWords(&code, allocator, 10);
        const got = try agreed(.CANCUN, code.items, &input, default_gas);
        try std.testing.expect(got.success);
        for (0..10) |index| try std.testing.expectEqual(calldataWord(&input, offset + index), got.word(index));
    }
}

test "CALLDATALOAD: the offset on the stack under the result is left alone" {
    const allocator = std.testing.allocator;
    const input = [_]u8{ 0x11, 0x22, 0x33 };
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    // PUSH marker; PUSH 1; CALLDATALOAD; store result at 0, marker at 32.
    try appendPush(&code, allocator, 0xfeed_beef);
    try appendPush(&code, allocator, 1);
    try code.append(allocator, 0x35);
    try appendStoreWord(&code, allocator, 0);
    try appendStoreWord(&code, allocator, 1);
    try appendReturnWords(&code, allocator, 2);
    const got = try agreed(.CANCUN, code.items, &input, default_gas);
    try std.testing.expect(got.success);
    try std.testing.expectEqual(@as(u256, 0x2233) << 240, got.word(0));
    try std.testing.expectEqual(@as(u256, 0xfeed_beef), got.word(1));
}

/// Operands on both sides of every limb boundary and of the 256-bit range.
const addmod_values = [_]u256{
    0,
    1,
    2,
    std.math.maxInt(u64),
    @as(u256, 1) << 64,
    (@as(u256, 1) << 128) - 1,
    (@as(u256, 1) << 192) + 1,
    (@as(u256, 1) << 255) - 1,
    @as(u256, 1) << 255,
    (@as(u256, 1) << 255) + 1,
    // The secp256k1 field prime and its neighbours.
    0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2E,
    0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F,
    max_word - 1,
    max_word,
};

test "ADDMOD: (a + b) mod m over limb and overflow boundaries, zero and unit moduli" {
    const allocator = std.testing.allocator;
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    var reduced_with_carry: usize = 0;
    for (addmod_values) |modulus| {
        for (addmod_values) |a| {
            code.clearRetainingCapacity();
            for (addmod_values, 0..) |b, index| {
                try appendPush(&code, allocator, modulus);
                try appendPush(&code, allocator, b);
                try appendPush(&code, allocator, a);
                try code.append(allocator, 0x08);
                try appendStoreWord(&code, allocator, index);
            }
            try appendReturnWords(&code, allocator, addmod_values.len);
            const got = try agreed(.CANCUN, code.items, &.{}, default_gas);
            try std.testing.expect(got.success);
            for (addmod_values, 0..) |b, index| {
                const sum = @as(u512, a) + @as(u512, b);
                const want: u256 = if (modulus == 0) 0 else @intCast(sum % modulus);
                try std.testing.expectEqual(want, got.word(index));
                if (a < modulus and b < modulus and sum > max_word) reduced_with_carry += 1;
            }
        }
    }
    // The table reaches reduced addends whose sum needs bit 256.
    try std.testing.expect(reduced_with_carry > 20);
}

test "ADDMOD: named edges" {
    const allocator = std.testing.allocator;
    const half: u256 = @as(u256, 1) << 255;
    const cases = [_]struct { a: u256, b: u256, modulus: u256, want: u256 }{
        .{ .a = max_word, .b = max_word, .modulus = 0, .want = 0 },
        .{ .a = 0, .b = 0, .modulus = 0, .want = 0 },
        .{ .a = max_word, .b = max_word, .modulus = 1, .want = 0 },
        .{ .a = 0, .b = 0, .modulus = 1, .want = 0 },
        .{ .a = max_word, .b = max_word, .modulus = max_word, .want = 0 },
        .{ .a = max_word - 1, .b = max_word - 1, .modulus = max_word, .want = max_word - 2 },
        .{ .a = max_word - 1, .b = 1, .modulus = max_word, .want = 0 },
        .{ .a = max_word, .b = 2, .modulus = max_word, .want = 2 },
        .{ .a = half, .b = half, .modulus = max_word, .want = 1 },
        .{ .a = half, .b = half + 1, .modulus = half + 2, .want = half - 1 },
        .{ .a = half, .b = half, .modulus = half + 1, .want = half - 1 },
        .{ .a = 3, .b = 4, .modulus = 7, .want = 0 },
        .{ .a = 10, .b = 6, .modulus = 5, .want = 1 },
        .{ .a = max_word, .b = 1, .modulus = 2, .want = 0 },
    };
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    for (cases, 0..) |case, index| {
        try appendPush(&code, allocator, case.modulus);
        try appendPush(&code, allocator, case.b);
        try appendPush(&code, allocator, case.a);
        try code.append(allocator, 0x08);
        try appendStoreWord(&code, allocator, index);
    }
    try appendReturnWords(&code, allocator, cases.len);
    const got = try agreed(.CANCUN, code.items, &.{}, default_gas);
    try std.testing.expect(got.success);
    for (cases, 0..) |case, index| try std.testing.expectEqual(case.want, got.word(index));
}

const exp_bases = [_]u256{
    0,
    1,
    2,
    3,
    10,
    (@as(u256, 1) << 64) + 1,
    0x123456789ABCDEF0FEDCBA98765432100F1E2D3C4B5A69788796A5B4C3D2E1F1,
    0x123456789ABCDEF0FEDCBA98765432100F1E2D3C4B5A69788796A5B4C3D2E1F0,
    max_word - 1,
    max_word,
};

const exp_exponents = [_]u256{
    0,
    1,
    2,
    (@as(u256, 1) << 63) - 1,
    @as(u256, 1) << 63,
    std.math.maxInt(u64),
    @as(u256, 1) << 64,
    (@as(u256, 1) << 64) + 1,
    (@as(u256, 1) << 128) - 1,
    @as(u256, 1) << 128,
    (@as(u256, 1) << 192) - 1,
    @as(u256, 1) << 192,
    (@as(u256, 1) << 255) - 1,
    @as(u256, 1) << 255,
    max_word,
};

/// `base ^ exponent` modulo 2^256 by the textbook loop over a 256-bit shift.
fn powerWord(base: u256, exponent: u256) u256 {
    var result: u256 = 1;
    var power = base;
    var remaining = exponent;
    while (remaining != 0) : (remaining >>= 1) {
        if (remaining & 1 == 1) result *%= power;
        power *%= power;
    }
    return result;
}

/// Number of bytes needed to write `exponent`: what EXP charges per-byte gas for.
fn byteLength(exponent: u256) u64 {
    var length: u64 = 0;
    var remaining = exponent;
    while (remaining != 0) : (remaining >>= 8) length += 1;
    return length;
}

test "EXP: exponents at limb boundaries for zero, unit, even, odd and maximal bases" {
    const allocator = std.testing.allocator;
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    for (exp_bases) |base| {
        code.clearRetainingCapacity();
        for (exp_exponents, 0..) |exponent, index| {
            try appendPush(&code, allocator, exponent);
            try appendPush(&code, allocator, base);
            try code.append(allocator, 0x0a);
            try appendStoreWord(&code, allocator, index);
        }
        try appendReturnWords(&code, allocator, exp_exponents.len);
        const got = try agreed(.CANCUN, code.items, &.{}, default_gas);
        try std.testing.expect(got.success);
        for (exp_exponents, 0..) |exponent, index| {
            try std.testing.expectEqual(powerWord(base, exponent), got.word(index));
        }
    }
}

test "EXP: known powers" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { base: u256, exponent: u256, want: u256 }{
        .{ .base = 0, .exponent = 0, .want = 1 },
        .{ .base = 0, .exponent = max_word, .want = 0 },
        .{ .base = 1, .exponent = max_word, .want = 1 },
        .{ .base = 2, .exponent = 255, .want = @as(u256, 1) << 255 },
        .{ .base = 2, .exponent = 256, .want = 0 },
        .{ .base = 2, .exponent = @as(u256, 1) << 64, .want = 0 },
        .{ .base = 10, .exponent = 18, .want = 1_000_000_000_000_000_000 },
        .{ .base = max_word, .exponent = @as(u256, 1) << 64, .want = 1 },
        .{ .base = max_word, .exponent = (@as(u256, 1) << 64) + 1, .want = max_word },
        .{ .base = max_word, .exponent = max_word, .want = max_word },
        // An odd base is a unit modulo 2^256 whose order divides 2^254.
        .{ .base = 3, .exponent = @as(u256, 1) << 254, .want = 1 },
        .{ .base = 3, .exponent = (@as(u256, 1) << 254) + 5, .want = 243 },
    };
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    for (cases, 0..) |case, index| {
        try appendPush(&code, allocator, case.exponent);
        try appendPush(&code, allocator, case.base);
        try code.append(allocator, 0x0a);
        try appendStoreWord(&code, allocator, index);
    }
    try appendReturnWords(&code, allocator, cases.len);
    const got = try agreed(.CANCUN, code.items, &.{}, default_gas);
    try std.testing.expect(got.success);
    for (cases, 0..) |case, index| try std.testing.expectEqual(case.want, got.word(index));
}

/// `PUSH exponent; PUSH base; EXP; MSTORE(0); RETURN(0, 32)` and the gas it must
/// use on a fork that charges `byte_gas` per exponent byte.
fn expectExpGas(comptime hardfork: evm.Hardfork, byte_gas: u64, base: u256, exponent: u256) !void {
    const allocator = std.testing.allocator;
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    try appendPush(&code, allocator, exponent);
    try appendPush(&code, allocator, base);
    try code.append(allocator, 0x0a);
    try appendStoreWord(&code, allocator, 0);
    try appendReturnWords(&code, allocator, 1);

    // Intrinsic 21000; two pushes; EXP; PUSH+MSTORE with one memory word; two pushes.
    const exp_gas = 10 + byte_gas * byteLength(exponent);
    const used = 21_000 + 3 + 3 + exp_gas + 3 + 3 + 3 + 3 + 3;
    const roomy = try agreed(hardfork, code.items, &.{}, default_gas);
    try std.testing.expect(roomy.success);
    try std.testing.expectEqual(default_gas - used, roomy.gas_left);
    try std.testing.expectEqual(powerWord(base, exponent), roomy.word(0));

    // Exactly enough gas succeeds with none left.
    const exact = try agreed(hardfork, code.items, &.{}, used);
    try std.testing.expect(exact.success);
    try std.testing.expectEqual(@as(u64, 0), exact.gas_left);
    try std.testing.expectEqual(powerWord(base, exponent), exact.word(0));

    // One unit short fails somewhere after EXP; short by the tail fails inside EXP's
    // dynamic charge when it has one; short of the static charge fails at block entry.
    const tail: u64 = 3 + 3 + 3 + 3 + 3;
    for ([_]u64{ used - 1, used - tail - 1, used - tail - exp_gas + 9, 21_000 + 6 }) |gas| {
        const starved = try agreed(hardfork, code.items, &.{}, gas);
        try std.testing.expect(!starved.success);
        try std.testing.expectEqual(@as(u64, 0), starved.gas_left);
        try std.testing.expectEqual(@as(usize, 0), starved.output_len);
    }
}

test "EXP: gas is 10 + 50 per exponent byte from Spurious Dragon on, exact at the out-of-gas edge" {
    for (exp_exponents) |exponent| {
        try expectExpGas(.CANCUN, 50, 3, exponent);
        try expectExpGas(.SPURIOUS_DRAGON, 50, max_word, exponent);
    }
    try expectExpGas(.CANCUN, 50, 0, 0);
    try expectExpGas(.CANCUN, 50, 2, 0xff);
    try expectExpGas(.CANCUN, 50, 2, 0x100);
}

test "EXP: gas is 10 + 10 per exponent byte before Spurious Dragon" {
    for (exp_exponents) |exponent| {
        try expectExpGas(.FRONTIER, 10, 3, exponent);
        try expectExpGas(.TANGERINE_WHISTLE, 10, 2, exponent);
    }
}

test "EXP: the item under the operands survives, and EXP chains" {
    const allocator = std.testing.allocator;
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    // marker; (3 ^ 5) ^ (2 ^ 64 + 1): the inner result is the base of the outer EXP.
    const outer_exponent = (@as(u256, 1) << 64) + 1;
    try appendPush(&code, allocator, 0xfeed_beef);
    try appendPush(&code, allocator, outer_exponent);
    try appendPush(&code, allocator, 5);
    try appendPush(&code, allocator, 3);
    try code.append(allocator, 0x0a);
    try code.append(allocator, 0x0a);
    try appendStoreWord(&code, allocator, 0);
    try appendStoreWord(&code, allocator, 1);
    try appendReturnWords(&code, allocator, 2);
    const got = try agreed(.CANCUN, code.items, &.{}, default_gas);
    try std.testing.expect(got.success);
    try std.testing.expectEqual(powerWord(243, outer_exponent), got.word(0));
    try std.testing.expectEqual(@as(u256, 0xfeed_beef), got.word(1));
}

test "KECCAK256: the 32 hash bytes become one big-endian word, for every input size class" {
    const allocator = std.testing.allocator;
    var memory: [192]u8 = undefined;
    for (&memory, 0..) |*byte, index| byte.* = @intCast((index * 37 + 11) % 251);
    const sizes = [_]usize{ 0, 1, 31, 32, 33, 64, 135, 136, 137, 192 };
    const offsets = [_]usize{ 0, 1, 31 };

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    // Fill memory words 0..5, hash a range, return the hash.
    for (offsets) |offset| {
        for (sizes) |size| {
            code.clearRetainingCapacity();
            for (0..6) |index| {
                try appendPush(&code, allocator, std.mem.readInt(u256, memory[32 * index ..][0..32], .big));
                try appendStoreWord(&code, allocator, index);
            }
            try appendPush(&code, allocator, size);
            try appendPush(&code, allocator, offset);
            try code.append(allocator, 0x20);
            try appendStoreWord(&code, allocator, 0);
            try appendReturnWords(&code, allocator, 1);
            const got = try agreed(.CANCUN, code.items, &.{}, default_gas);
            try std.testing.expect(got.success);

            // The range may run past the six written words into zeroed memory.
            var data: [256]u8 = @splat(0);
            @memcpy(data[0..memory.len], &memory);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(data[offset..][0..size], &digest, .{});
            try std.testing.expectEqualSlices(u8, &digest, got.output[0..32]);
            try std.testing.expectEqual(std.mem.readInt(u256, &digest, .big), got.word(0));
        }
    }
}

test "KECCAK256: the empty hash and a hash used as an operand" {
    const allocator = std.testing.allocator;
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    // word 0 = keccak(""); word 1 = keccak("") + 1; word 2 = byte 0 of keccak(mem[0..32]).
    try appendPush(&code, allocator, 0);
    try appendPush(&code, allocator, 0);
    try code.append(allocator, 0x20);
    try code.append(allocator, 0x80);
    try appendStoreWord(&code, allocator, 0);
    try appendPush(&code, allocator, 1);
    try code.append(allocator, 0x01);
    try appendStoreWord(&code, allocator, 1);
    try appendPush(&code, allocator, 32);
    try appendPush(&code, allocator, 0);
    try code.append(allocator, 0x20);
    try appendPush(&code, allocator, 0);
    try code.append(allocator, 0x1a);
    try appendStoreWord(&code, allocator, 2);
    try appendReturnWords(&code, allocator, 3);
    const got = try agreed(.CANCUN, code.items, &.{}, default_gas);
    try std.testing.expect(got.success);

    const empty: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;
    try std.testing.expectEqual(empty, got.word(0));
    try std.testing.expectEqual(empty + 1, got.word(1));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(got.output[0..32], &digest, .{});
    try std.testing.expectEqual(@as(u256, digest[0]), got.word(2));
}

test "PUSH1..PUSH32: every immediate size, with the code ending right after and with code to spare" {
    const allocator = std.testing.allocator;
    var immediate: [32]u8 = undefined;
    for (&immediate, 0..) |*byte, index| byte.* = @intCast(0x81 + index);

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    for (1..33) |size| {
        // Fewer than 32 code bytes follow a short immediate unless padding is added.
        for ([_]usize{ 0, 40 }) |padding| {
            code.clearRetainingCapacity();
            try code.append(allocator, @intCast(0x5f + size));
            try code.appendSlice(allocator, immediate[0..size]);
            try appendStoreWord(&code, allocator, 0);
            try appendReturnWords(&code, allocator, 1);
            try code.appendNTimes(allocator, 0x5b, padding);
            const got = try agreed(.CANCUN, code.items, &.{}, default_gas);
            try std.testing.expect(got.success);
            var want: u256 = 0;
            for (immediate[0..size]) |byte| want = (want << 8) | byte;
            try std.testing.expectEqual(want, got.word(0));
        }
    }
}

test "pushValuePadded: equals the byte loop for every size, position and truncation" {
    const allocator = std.testing.allocator;
    var bytes: [80]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0x5eed_9a5b_0000_0001);
    prng.random().bytes(&bytes);
    // No byte may read as a PUSH opcode during analysis: the scan must stay aligned.
    for (&bytes) |*byte| byte.* |= 0x80;

    const Code = evm.Bytecode(.{});
    for ([_]usize{ 1, 2, 31, 32, 33, 34, 64, 65, 80 }) |len| {
        var code = try Code.init(allocator, bytes[0..len]);
        defer code.deinit();
        for (0..len + 2) |push_pc| {
            for (0..40) |size| {
                var want: u256 = 0;
                for (0..size) |index| {
                    const position = push_pc + 1 + index;
                    const byte: u8 = if (position < len) bytes[position] else 0;
                    want = (want << 8) | byte;
                }
                try std.testing.expectEqual(want, code.pushValuePadded(push_pc, size));
            }
        }
        try std.testing.expectEqual(@as(u256, 0), code.pushValuePadded(0, 0));
    }
}
