//! CALLDATALOAD, ADDMOD and EXP three-way differential fuzz targets.
//!
//! Each input builds one small program around the operand boundaries of the
//! limb-wise implementations: calldata offsets next to the end of the calldata and
//! of the 64-bit and 256-bit ranges, ADDMOD addends next to the modulus and sums
//! next to 2^256, EXP exponents next to the 64-bit limb boundaries.
//!
//! The program runs on the performance EVM with fusion, on the same EVM without
//! fusion, and on the sequential reference interpreter (MinimalEvm). All three must
//! agree on success, remaining gas and output, and a successful run must return the
//! words an oracle computes here with a byte loop or 512-bit arithmetic.

const std = @import("std");
const evm = @import("evm");
const fuzz_alloc = @import("fuzz_alloc.zig");
const primitives = @import("voltaire");

const Address = primitives.Address.Address;
const EvmFusionOn = evm.Evm(.{ .enable_fusion = true, .eips = .{ .hardfork = .CANCUN } });
const EvmFusionOff = evm.Evm(.{ .enable_fusion = false, .eips = .{ .hardfork = .CANCUN } });

const CALLER = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x11} };
const TARGET = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc3} };
const MAX_WORD: u256 = std.math.maxInt(u256);

/// Most words one program returns.
const max_words = 4;

const Outcome = struct {
    success: bool,
    gas_left: u64,
    output_len: usize,
    output: [32 * max_words]u8,
};

fn outcomeOf(success: bool, gas_left: u64, output: []const u8) !Outcome {
    var outcome = Outcome{ .success = success, .gas_left = gas_left, .output_len = output.len, .output = @splat(0) };
    if (output.len > outcome.output.len) return error.OutputTooLong;
    @memcpy(outcome.output[0..output.len], output);
    return outcome;
}

fn runPerformance(comptime Vm: type, allocator: std.mem.Allocator, code: []const u8, input: []const u8, gas: u64) !Outcome {
    var db = evm.Database.init(allocator);
    defer db.deinit();
    const code_hash = try db.set_code(code);
    try db.set_account(TARGET.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 20_000_000,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .prev_randao = @as([32]u8, @splat(0)),
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .blob_base_fee = 1,
        .blob_versioned_hashes = &.{},
    };
    const context = evm.TransactionContext{
        .gas_limit = gas,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };
    var vm = try Vm.init(allocator, &db, block_info, context, 0, CALLER);
    defer vm.deinit();
    var result = vm.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = input, .gas = gas } });
    defer result.deinit(allocator);
    return outcomeOf(result.success, result.gas_left, result.output);
}

/// MinimalEvm charges the 21000 base of the intrinsic gas but not the calldata part
/// (EIP-2028: 4 per zero byte, 16 per non-zero byte), which `Evm.call` does charge.
/// The reference therefore starts with that much less gas.
fn runReference(allocator: std.mem.Allocator, code: []const u8, input: []const u8, gas_limit: u64) !Outcome {
    var calldata_gas: u64 = 0;
    for (input) |byte| calldata_gas += if (byte == 0) 4 else 16;
    const gas = gas_limit -| calldata_gas;
    const minimal = try evm.MinimalEvm.initPtr(allocator);
    defer minimal.deinitPtr(allocator);
    minimal.setHardfork(.CANCUN);
    try minimal.setCode(TARGET, code);
    const result = try minimal.execute(code, @intCast(gas), CALLER, TARGET, 0, input);
    return outcomeOf(result.success, result.gas_left, result.output);
}

/// Run `code` on the three engines and require identical results. A successful run
/// must return exactly `expected`, one 32-byte word each. Returns whether it succeeded.
fn expectThreeWayParity(code: []const u8, input: []const u8, gas: u64, expected: []const u256) !bool {
    const allocator = fuzz_alloc.get();
    const fused = try runPerformance(EvmFusionOn, allocator, code, input, gas);
    const plain = try runPerformance(EvmFusionOff, allocator, code, input, gas);
    const reference = try runReference(allocator, code, input, gas);
    for ([_]Outcome{ plain, reference }) |other| {
        try std.testing.expectEqual(fused.success, other.success);
        try std.testing.expectEqual(fused.gas_left, other.gas_left);
        try std.testing.expectEqualSlices(u8, fused.output[0..fused.output_len], other.output[0..other.output_len]);
    }
    try std.testing.expect(fused.gas_left <= gas);
    if (!fused.success) {
        // These programs never REVERT: a failure is an exceptional halt.
        try std.testing.expectEqual(@as(u64, 0), fused.gas_left);
        try std.testing.expectEqual(@as(usize, 0), fused.output_len);
        return false;
    }
    try std.testing.expectEqual(32 * expected.len, fused.output_len);
    for (expected, 0..) |want, index| {
        try std.testing.expectEqual(want, std.mem.readInt(u256, fused.output[32 * index ..][0..32], .big));
    }
    return true;
}

/// Append the shortest PUSH of `value` (PUSH1 0 for zero). Short pushes fuse with
/// the opcode that follows; `wide` forces PUSH32, which does not take those paths.
fn appendPush(code: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u256, wide: bool) !void {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .big);
    var first: usize = 0;
    if (!wide) {
        while (first < 31 and bytes[first] == 0) first += 1;
    }
    try code.append(allocator, @intCast(0x60 + 31 - first));
    try code.appendSlice(allocator, bytes[first..]);
}

/// Append `MSTORE(32 * index, top)`.
fn appendStoreWord(code: *std.ArrayList(u8), allocator: std.mem.Allocator, index: usize) !void {
    try code.appendSlice(allocator, &.{ 0x60, @intCast(32 * index), 0x52 });
}

/// Append `RETURN(0, 32 * words)`.
fn appendReturnWords(code: *std.ArrayList(u8), allocator: std.mem.Allocator, words: usize) !void {
    try code.appendSlice(allocator, &.{ 0x60, @intCast(32 * words), 0x60, 0x00, 0xf3 });
}

/// A 256-bit word from up to 32 input bytes at `offset`, right-aligned; zero past the end.
fn rawWord(input: []const u8, offset: usize) u256 {
    if (offset >= input.len) return 0;
    var bytes: [32]u8 = @splat(0);
    const available = @min(32, input.len - offset);
    @memcpy(bytes[32 - available ..], input[offset..][0..available]);
    return std.mem.readInt(u256, &bytes, .big);
}

/// Gas budgets from just above the intrinsic 21000 to plenty; the low ones end the
/// run inside the program, before, at or after the opcode under test.
fn gasBudget(selector: u8, fine: u8) u64 {
    return switch (selector % 6) {
        0 => 21_000 + @as(u64, fine),
        1 => 21_000 + @as(u64, fine) * 8,
        2 => 21_000 + @as(u64, fine) * 64,
        3 => 60_000,
        else => 1_000_000,
    };
}

/// The word CALLDATALOAD defines: 32 bytes of `input` from `offset`, zero past its end.
fn calldataWord(input: []const u8, offset: u256) u256 {
    var word: u256 = 0;
    for (0..32) |index| {
        const position = @as(u512, offset) + index;
        const byte: u8 = if (position < input.len) input[@intCast(position)] else 0;
        word = (word << 8) | byte;
    }
    return word;
}

/// An offset next to a boundary of the calldata or of an integer width.
fn calldataOffset(selector: u8, delta: u8, len: usize, raw: u256) u256 {
    const length: u256 = len;
    const near: u256 = delta % 34;
    return switch (selector % 12) {
        0 => near,
        1 => length -% 32 +% near -% 1,
        2 => length -% near,
        3 => length +% near,
        4 => @as(u256, std.math.maxInt(u32)) -% 33 +% near,
        5 => @as(u256, std.math.maxInt(u64)) -% 33 +% near,
        6 => (@as(u256, 1) << 64) +% near,
        7 => (@as(u256, 1) << 64) +% length -% near,
        8 => MAX_WORD -% near,
        9 => (@as(u256, 1) << (@as(u8, delta) | 1)) +% length -% 32,
        10 => raw % (length + 40),
        else => raw,
    };
}

/// input: [len selector, gas selector, gas fine, load count, push width bits,
/// (offset selector, delta) per load, calldata bytes and raw offset material ...].
pub fn fuzzCalldataLoadBoundaries(_: void, input: []const u8) !void {
    _ = try calldataLoadCase(input);
}

/// Whether the program built from `input` succeeded; false for an input too short to use.
fn calldataLoadCase(input: []const u8) !bool {
    if (input.len < 7) return false;
    const allocator = fuzz_alloc.get();
    const lengths = [_]usize{ 0, 1, 31, 32, 33, 64, 4, 36, 68, 100 };
    const payload = input[5..];
    var calldata: [100]u8 = undefined;
    for (&calldata, 0..) |*byte, index| byte.* = payload[index % payload.len] ^ @as(u8, @truncate(index *% 29 +% 1));
    const len = lengths[input[0] % lengths.len];
    const loads = 1 + input[3] % max_words;

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    var expected: [max_words]u256 = undefined;
    for (0..loads) |index| {
        const selector = payload[(2 * index) % payload.len];
        const delta = payload[(2 * index + 1) % payload.len];
        const offset = calldataOffset(selector, delta, len, rawWord(payload, 2 * index));
        expected[index] = calldataWord(calldata[0..len], offset);
        try appendPush(&code, allocator, offset, (input[4] >> @intCast(index)) & 1 == 1);
        try code.append(allocator, 0x35);
        try appendStoreWord(&code, allocator, index);
    }
    try appendReturnWords(&code, allocator, loads);
    return expectThreeWayParity(code.items, calldata[0..len], gasBudget(input[1], input[2]), expected[0..loads]);
}

/// A modulus with its top bit set, cleared or absent, or zero, one, or the maximum.
fn addmodModulus(selector: u8, raw: u256) u256 {
    return switch (selector % 10) {
        0 => 0,
        1 => 1,
        2 => 2,
        3 => MAX_WORD,
        4 => MAX_WORD - (raw & 0xff),
        5 => (@as(u256, 1) << 255) +% (raw & 0xff) -% 2,
        6 => raw | (@as(u256, 1) << 255),
        7 => raw >> @intCast(selector),
        8 => (@as(u256, 1) << @intCast(64 * (1 + @as(u16, selector >> 4) % 3))) +% (raw & 3) -% 1,
        else => raw,
    };
}

/// An addend below, at or above `modulus`, or next to the top of the range.
fn addmodAddend(selector: u8, raw: u256, modulus: u256) u256 {
    return switch (selector % 10) {
        0 => 0,
        1 => modulus -% 1,
        2 => modulus,
        3 => modulus +% 1,
        4 => modulus -% (raw & 0xff),
        5 => if (modulus == 0) raw else raw % modulus,
        6 => MAX_WORD - (raw & 0xff),
        7 => modulus >> 1,
        8 => (modulus >> 1) +% 1,
        else => raw,
    };
}

/// input: [modulus selector, a selector, b selector, gas selector, gas fine,
/// push width bits, raw modulus/a/b material ...].
pub fn fuzzAddmodModulusEdges(_: void, input: []const u8) !void {
    _ = try addmodCase(input);
}

/// Whether the program built from `input` succeeded; false for an input too short to use.
fn addmodCase(input: []const u8) !bool {
    if (input.len < 6) return false;
    const allocator = fuzz_alloc.get();
    const payload = input[6..];
    const modulus = addmodModulus(input[0], rawWord(payload, 0));
    const a = addmodAddend(input[1], rawWord(payload, 32), modulus);
    const b = addmodAddend(input[2], rawWord(payload, 64), modulus);

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    // Word 0: ADDMOD(a, b, m). Word 1: ADDMOD(b, a, m). Word 2: ADDMOD(result, a, m),
    // whose first addend is reduced by construction whenever m > 0.
    try appendPush(&code, allocator, modulus, input[5] & 1 == 1);
    try appendPush(&code, allocator, b, input[5] & 2 == 2);
    try appendPush(&code, allocator, a, input[5] & 4 == 4);
    try code.append(allocator, 0x08);
    try appendStoreWord(&code, allocator, 0);
    try appendPush(&code, allocator, modulus, input[5] & 8 == 8);
    try appendPush(&code, allocator, a, input[5] & 16 == 16);
    try appendPush(&code, allocator, b, input[5] & 32 == 32);
    try code.append(allocator, 0x08);
    try code.append(allocator, 0x80);
    try appendStoreWord(&code, allocator, 1);
    try appendPush(&code, allocator, modulus, input[5] & 64 == 64);
    try code.append(allocator, 0x90);
    try appendPush(&code, allocator, a, input[5] & 128 == 128);
    try code.append(allocator, 0x08);
    try appendStoreWord(&code, allocator, 2);
    try appendReturnWords(&code, allocator, 3);

    const first: u256 = if (modulus == 0) 0 else @intCast((@as(u512, a) + @as(u512, b)) % modulus);
    const third: u256 = if (modulus == 0) 0 else @intCast((@as(u512, first) + @as(u512, a)) % modulus);
    return expectThreeWayParity(code.items, &.{}, gasBudget(input[3], input[4]), &.{ first, first, third });
}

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

/// An exponent whose highest set bit, or whose zero limbs, sit next to a limb boundary.
fn expExponent(selector: u8, raw: u256) u256 {
    const limb: u9 = 64 * (1 + @as(u9, selector >> 4) % 3);
    return switch (selector % 12) {
        0 => 0,
        1 => 1,
        2 => (@as(u256, 1) << @intCast(limb - 1)),
        3 => (@as(u256, 1) << @intCast(limb)) - 1,
        4 => @as(u256, 1) << @intCast(limb),
        5 => (@as(u256, 1) << @intCast(limb)) + 1,
        6 => @as(u256, 1) << 255,
        7 => MAX_WORD,
        // Only the limb above the boundary is non-zero.
        8 => (raw >> @intCast(limb)) << @intCast(limb),
        // A raw exponent cut to a bit length the selector picks.
        9 => raw >> @intCast(selector),
        10 => raw & 0xffff,
        else => raw,
    };
}

fn expBase(selector: u8, raw: u256) u256 {
    return switch (selector % 8) {
        0 => 0,
        1 => 1,
        2 => 2,
        3 => MAX_WORD,
        4 => raw | 1,
        5 => raw & ~@as(u256, 1),
        6 => raw & 0xff,
        else => raw,
    };
}

/// input: [exponent selector, base selector, gas selector, gas fine, push width bits,
/// raw exponent/base material ...].
pub fn fuzzExpLimbBoundaries(_: void, input: []const u8) !void {
    _ = try expCase(input);
}

/// Whether the program built from `input` succeeded; false for an input too short to use.
fn expCase(input: []const u8) !bool {
    if (input.len < 5) return false;
    const allocator = fuzz_alloc.get();
    // The first half of the payload feeds the exponent, the second half the base.
    const payload = input[5..];
    const half = payload.len / 2;
    const exponent = expExponent(input[0], rawWord(payload[0..half], 0));
    const base = expBase(input[1], rawWord(payload[half..], 0));

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    // Word 0: base ^ exponent. Word 1: (base ^ exponent) ^ 3, an EXP fed by an EXP.
    try appendPush(&code, allocator, exponent, input[4] & 1 == 1);
    try appendPush(&code, allocator, base, input[4] & 2 == 2);
    try code.append(allocator, 0x0a);
    try code.append(allocator, 0x80);
    try appendStoreWord(&code, allocator, 0);
    try appendPush(&code, allocator, 3, input[4] & 4 == 4);
    try code.append(allocator, 0x90);
    try code.append(allocator, 0x0a);
    try appendStoreWord(&code, allocator, 1);
    try appendReturnWords(&code, allocator, 2);

    const first = powerWord(base, exponent);
    return expectThreeWayParity(code.items, &.{}, gasBudget(input[2], input[3]), &.{ first, powerWord(first, 3) });
}

const calldataload_corpus: []const []const u8 = &.{
    // len 0: offsets 0, len, len + 1, maxInt(u256).
    &.{ 0, 4, 0, 3, 0, 0, 0, 2, 0, 3, 1, 8, 0 },
    // len 1: offset 0, len - 1, len, 2^64.
    &.{ 1, 4, 0, 3, 0, 0, 0, 2, 1, 2, 0, 6, 0 },
    // len 31: len - 32 wraps, len - 31, len - 1, len.
    &.{ 2, 4, 0, 3, 0, 1, 1, 1, 2, 2, 1, 2, 0 },
    // len 32: offset 0 == len - 32 (last whole word), len - 31, len, len + 1.
    &.{ 3, 4, 0, 3, 0, 1, 1, 1, 2, 3, 0, 3, 1 },
    // len 33: len - 32, len - 31, 2^64 - 1, maxInt(u256); every push is PUSH32.
    &.{ 4, 4, 0, 3, 15, 1, 1, 1, 2, 5, 33, 8, 0 },
    // len 64: len - 32, len - 31, len, maxInt(u256).
    &.{ 5, 4, 0, 3, 0, 1, 1, 1, 2, 3, 0, 8, 0 },
    // len 64: offsets around 2^32 and 2^64, where a narrowed offset would alias.
    &.{ 5, 4, 0, 3, 0, 4, 33, 5, 33, 6, 0, 7, 32 },
    // len 68: selector-style load at 4, then a tail load at len - 4; 20 gas above intrinsic.
    &.{ 8, 0, 20, 1, 0, 0, 4, 2, 4, 0, 0, 0, 0 },
    // len 100: raw offsets.
    &.{ 9, 4, 0, 3, 5, 10, 200, 11, 7, 10, 99, 11, 255, 1, 2, 3, 4, 5, 6, 7, 8, 9 },
};

const addmod_corpus: []const []const u8 = &.{
    &.{ 0, 6, 6, 4, 0, 0 }, // modulus 0, addends at the top of the range
    &.{ 1, 6, 6, 4, 0, 0 }, // modulus 1
    &.{ 1, 0, 0, 4, 0, 0 }, // modulus 1, 0 + 0: the only reduced pair
    &.{ 3, 1, 1, 4, 0, 0 }, // modulus maxInt, (m - 1) + (m - 1): reduced, sum >= 2^256
    &.{ 3, 2, 2, 4, 0, 0 }, // modulus maxInt, m + m: not reduced, sum >= 2^256
    &.{ 3, 1, 3, 4, 0, 255 }, // modulus maxInt, (m - 1) + (m + 1 wraps to 0), PUSH32 operands
    &.{ 5, 1, 1, 4, 0, 0 }, // modulus 2^255 - 2: reduced, sum just below 2^256
    &.{ 5, 1, 1, 4, 0, 0, 3 }, // modulus 2^255 + 1: reduced, sum == 2^256
    &.{ 6, 7, 8, 4, 0, 0, 0xff, 0xff }, // a + b == modulus with the top bit set
    &.{ 6, 1, 4, 4, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26 },
    &.{ 8, 1, 1, 4, 0, 0 }, // modulus 2^64 - 1: one limb, sum needs two
    &.{ 18, 1, 3, 4, 0, 0 }, // modulus 2^128 - 1, (m - 1) + (m + 1)
    &.{ 38, 5, 5, 4, 0, 0, 9, 9, 9 }, // modulus 2^192, addends reduced from raw (zero) words
    &.{ 3, 1, 1, 0, 9, 0 }, // 9 gas above intrinsic: fails at block entry
    &.{ 3, 1, 1, 0, 86, 0 }, // one gas short: fails at the last memory expansion
    &.{ 3, 1, 1, 0, 87, 0 }, // exactly enough gas
};

const exp_corpus: []const []const u8 = &.{
    &.{ 0, 4, 4, 0, 0, 3 }, // 3 ^ 0
    &.{ 1, 4, 4, 0, 0, 3 }, // 3 ^ 1
    &.{ 2, 4, 4, 0, 0, 3 }, // 3 ^ 2^63
    &.{ 3, 4, 4, 0, 0, 3 }, // 3 ^ (2^64 - 1)
    &.{ 4, 4, 4, 0, 0, 3 }, // 3 ^ 2^64
    &.{ 5, 4, 4, 0, 0, 3 }, // 3 ^ (2^64 + 1)
    &.{ 27, 4, 4, 0, 0, 3 }, // 3 ^ (2^128 - 1)
    &.{ 28, 4, 4, 0, 0, 3 }, // 3 ^ 2^128
    &.{ 40, 4, 4, 0, 0, 3 }, // 3 ^ 2^192
    &.{ 6, 4, 4, 0, 0, 3 }, // 3 ^ 2^255
    &.{ 7, 4, 4, 0, 0, 3 }, // 3 ^ maxInt
    &.{ 7, 3, 4, 0, 0 }, // maxInt ^ maxInt
    &.{ 7, 0, 4, 0, 0 }, // 0 ^ maxInt
    &.{ 0, 0, 4, 0, 0 }, // 0 ^ 0
    &.{ 4, 2, 4, 0, 0 }, // 2 ^ 2^64: an even base whose power reaches zero
    // Exponent with only bits 128..159 set (two zero limbs below), even 160-bit base.
    &([_]u8{ 20, 5, 4, 0, 7 } ++ @as([40]u8, @splat(0xff))),
    &.{ 4, 4, 1, 16, 0, 3 }, // 3 ^ 2^64 with 128 gas: fails in the first EXP's per-byte charge
    &.{ 4, 4, 1, 64, 0, 3 }, // 3 ^ 2^64 with 512 gas: pays the first EXP, fails in the second
    &.{ 7, 4, 2, 26, 0, 3 }, // 3 ^ maxInt with 1664 gas: pays the first EXP, fails in the second
    &.{ 1, 4, 0, 158, 0, 3 }, // 3 ^ 1, one gas short of the 159 the program needs
    &.{ 1, 4, 0, 159, 0, 3 }, // 3 ^ 1 with exactly enough gas
};

test "fuzz CALLDATALOAD boundary offsets: fusion ON vs fusion OFF vs MinimalEvm vs byte-loop oracle" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzCalldataLoadBoundaries), .{ .corpus = calldataload_corpus });
}

test "fuzz ADDMOD modulus and overflow edges: fusion ON vs fusion OFF vs MinimalEvm vs 512-bit oracle" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzAddmodModulusEdges), .{ .corpus = addmod_corpus });
}

test "fuzz EXP exponent limb boundaries: fusion ON vs fusion OFF vs MinimalEvm vs shift-loop oracle" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzExpLimbBoundaries), .{ .corpus = exp_corpus });
}

test "limb fast paths: every corpus seed replays, and selector sweeps agree" {
    // Seeds succeed unless their gas budget is one of the starved ones.
    for (calldataload_corpus, 0..) |seed, index| try std.testing.expectEqual(index != 7, try calldataLoadCase(seed));
    for (addmod_corpus, 0..) |seed, index| {
        try std.testing.expectEqual(index != addmod_corpus.len - 3 and index != addmod_corpus.len - 2, try addmodCase(seed));
    }
    for (exp_corpus, 0..) |seed, index| {
        const starved = index >= exp_corpus.len - 5 and index != exp_corpus.len - 1;
        try std.testing.expectEqual(!starved, try expCase(seed));
    }

    var prng = std.Random.DefaultPrng.init(0x5eed_11b0_fa57_0001);
    const random = prng.random();
    var input: [80]u8 = undefined;
    // Every offset selector at every calldata length.
    for (0..10) |len_selector| {
        for (0..12) |offset_selector| {
            random.bytes(&input);
            input[0] = @intCast(len_selector);
            input[1] = 4;
            input[5] = @intCast(offset_selector);
            try fuzzCalldataLoadBoundaries({}, &input);
        }
    }
    // Every modulus selector against every addend selector, on both sides.
    for (0..10) |modulus_selector| {
        for (0..10) |a_selector| {
            for (0..10) |b_selector| {
                random.bytes(&input);
                input[0] = @intCast(modulus_selector | (b_selector << 4));
                input[1] = @intCast(a_selector);
                input[2] = @intCast(b_selector);
                input[3] = 4;
                try fuzzAddmodModulusEdges({}, &input);
            }
        }
    }
    // Every exponent selector at every limb boundary against every base selector.
    for (0..12) |exponent_selector| {
        for (0..3) |limb| {
            for (0..8) |base_selector| {
                random.bytes(&input);
                input[0] = @intCast(exponent_selector | (limb << 4));
                input[1] = @intCast(base_selector);
                input[2] = if (base_selector == 0) 2 else 4;
                try fuzzExpLimbBoundaries({}, &input);
            }
        }
    }
}
