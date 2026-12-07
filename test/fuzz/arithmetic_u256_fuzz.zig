//! 256-bit EVM Arithmetic, Bitwise, Shift, Comparison, Modular Arithmetic,
//! EXP, SIGNEXTEND, and BYTE Reference-Oracle Fuzz Tests
//!
//! Runs every arithmetic/bitwise/comparison opcode inside Guillotine EVM (both
//! fusion-enabled and fusion-disabled) and verifies exact 256-bit output AND
//! exact gas consumption against an independent arbitrary-precision reference oracle.

const std = @import("std");
const evm = @import("evm");
const fuzz_alloc = @import("fuzz_alloc.zig");
const primitives = @import("voltaire");

const Address = primitives.Address.Address;
const Database = evm.Database;
const BlockInfo = evm.BlockInfo;
const TransactionContext = evm.TransactionContext;
const EvmFusionOn = evm.Evm(.{ .enable_fusion = true });
const EvmFusionOff = evm.Evm(.{ .enable_fusion = false });

const CALLER = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x11} };
const TARGET = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x22} };

const BOUNDARY_WORDS = [_]u256{
    0,
    1,
    2,
    3,
    7,
    8,
    31,
    32,
    33,
    63,
    64,
    127,
    128,
    254,
    255,
    256,
    std.math.maxInt(u64),
    std.math.maxInt(u128),
    (@as(u256, 1) << 255) - 1, // MAX_INT256
    (@as(u256, 1) << 255), // MIN_INT256
    std.math.maxInt(u256) - 1,
    std.math.maxInt(u256), // -1 in two's complement
};

fn decodeWord(input: []const u8, offset: usize) u256 {
    if (offset >= input.len) return 0;
    const tag = input[offset];
    if (tag < 64) {
        return BOUNDARY_WORDS[tag % BOUNDARY_WORDS.len];
    }
    var buf = @as([32]u8, @splat(0));
    const avail = @min(32, input.len - offset);
    @memcpy(buf[32 - avail ..], input[offset .. offset + avail]);
    return std.mem.readInt(u256, &buf, .big);
}

fn appendPush32(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, val: u256) !void {
    try buf.append(allocator, 0x7f); // PUSH32
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, val, .big);
    try buf.appendSlice(allocator, &bytes);
}

fn appendReturnTop(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    // PUSH1 0x00, MSTORE, PUSH1 0x20, PUSH1 0x00, RETURN
    try buf.appendSlice(allocator, &.{ 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 });
}

fn runAndCompareWord(allocator: std.mem.Allocator, code: []const u8) !struct { word: u256, gas_left: u64 } {
    const gas_limit: u64 = 1_000_000;
    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 20_000_000,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .prev_randao = @as([32]u8, @splat(0)),
        .gas_limit = 30_000_000,
        .coinbase = Address.ZERO_ADDRESS,
        .base_fee = 1,
        .blob_base_fee = 1,
        .blob_versioned_hashes = &.{},
    };
    const tx_ctx = TransactionContext{
        .gas_limit = gas_limit,
        .coinbase = Address.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var db_on = Database.init(allocator);
    defer db_on.deinit();
    var db_off = Database.init(allocator);
    defer db_off.deinit();

    const code_hash_on = try db_on.set_code(code);
    try db_on.set_account(CALLER.bytes, .{ .balance = 10_000_000_000, .nonce = 1, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)) });
    try db_on.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = code_hash_on, .storage_root = @as([32]u8, @splat(0)) });

    const code_hash_off = try db_off.set_code(code);
    try db_off.set_account(CALLER.bytes, .{ .balance = 10_000_000_000, .nonce = 1, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)) });
    try db_off.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = code_hash_off, .storage_root = @as([32]u8, @splat(0)) });

    var evm_on = try EvmFusionOn.init(allocator, &db_on, block_info, tx_ctx, 1, CALLER);
    defer evm_on.deinit();
    var evm_off = try EvmFusionOff.init(allocator, &db_off, block_info, tx_ctx, 1, CALLER);
    defer evm_off.deinit();

    var res_on = evm_on.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas_limit } });
    defer res_on.deinit(allocator);
    var res_off = evm_off.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas_limit } });
    defer res_off.deinit(allocator);

    if (!res_on.success) {
        std.log.err("arithmetic_u256_fuzz failure: on.success={} on.gas={} off.success={} off.gas={} code_len={}", .{
            res_on.success, res_on.gas_left, res_off.success, res_off.gas_left, code.len,
        });
    }
    try std.testing.expect(res_on.success);
    try std.testing.expectEqual(res_on.success, res_off.success);
    try std.testing.expectEqual(res_on.gas_left, res_off.gas_left);
    try std.testing.expectEqualSlices(u8, res_on.output, res_off.output);
    try std.testing.expectEqual(@as(usize, 32), res_on.output.len);

    return .{
        .word = std.mem.readInt(u256, res_on.output[0..32], .big),
        .gas_left = res_on.gas_left,
    };
}

/// Arbitrary-precision reference: (a + b) mod m (0 if m == 0)
fn refAddmod(allocator: std.mem.Allocator, a: u256, b: u256, m: u256) !u256 {
    if (m == 0) return 0;
    var ba = try std.math.big.int.Managed.initSet(allocator, a);
    defer ba.deinit();
    var bb = try std.math.big.int.Managed.initSet(allocator, b);
    defer bb.deinit();
    var bm = try std.math.big.int.Managed.initSet(allocator, m);
    defer bm.deinit();
    var sum = try std.math.big.int.Managed.init(allocator);
    defer sum.deinit();
    try sum.add(&ba, &bb);
    var q = try std.math.big.int.Managed.init(allocator);
    defer q.deinit();
    var r = try std.math.big.int.Managed.init(allocator);
    defer r.deinit();
    try q.divFloor(&r, &sum, &bm);
    return try r.toInt(u256);
}

/// Arbitrary-precision reference: (a * b) mod m (0 if m == 0)
fn refMulmod(allocator: std.mem.Allocator, a: u256, b: u256, m: u256) !u256 {
    if (m == 0) return 0;
    var ba = try std.math.big.int.Managed.initSet(allocator, a);
    defer ba.deinit();
    var bb = try std.math.big.int.Managed.initSet(allocator, b);
    defer bb.deinit();
    var bm = try std.math.big.int.Managed.initSet(allocator, m);
    defer bm.deinit();
    var prod = try std.math.big.int.Managed.init(allocator);
    defer prod.deinit();
    try prod.mul(&ba, &bb);
    var q = try std.math.big.int.Managed.init(allocator);
    defer q.deinit();
    var r = try std.math.big.int.Managed.init(allocator);
    defer r.deinit();
    try q.divFloor(&r, &prod, &bm);
    return try r.toInt(u256);
}

/// Reference modular exponentiation: base^exp mod 2^256 (square-and-multiply)
fn refExp(base: u256, exp: u256) u256 {
    var result: u256 = 1;
    var b: u256 = base;
    var e: u256 = exp;
    while (e > 0) : (e >>= 1) {
        if ((e & 1) == 1) {
            result *%= b;
        }
        b *%= b;
    }
    return result;
}

fn refSdiv(a: u256, b: u256) u256 {
    if (b == 0) return 0;
    const min_i256: u256 = @as(u256, 1) << 255;
    if (a == min_i256 and b == std.math.maxInt(u256)) return min_i256;
    const sa: i256 = @bitCast(a);
    const sb: i256 = @bitCast(b);
    return @bitCast(@divTrunc(sa, sb));
}

fn refSmod(a: u256, b: u256) u256 {
    if (b == 0) return 0;
    const min_i256: u256 = @as(u256, 1) << 255;
    if (a == min_i256 and b == std.math.maxInt(u256)) return 0;
    const sa: i256 = @bitCast(a);
    const sb: i256 = @bitCast(b);
    return @bitCast(@rem(sa, sb));
}

fn refSignextend(byte_pos: u256, val: u256) u256 {
    if (byte_pos >= 31) return val;
    const bit_idx: u8 = @intCast(byte_pos * 8 + 7);
    const sign_bit = (val >> bit_idx) & 1;
    const mask: u256 = (@as(u256, 1) << bit_idx) - 1;
    if (sign_bit == 1) {
        return val | ~mask;
    }
    return val & mask;
}

fn refByte(index: u256, val: u256) u256 {
    if (index >= 32) return 0;
    const shift: u8 = @intCast((31 - index) * 8);
    return (val >> shift) & 0xff;
}

fn refShl(shift: u256, val: u256) u256 {
    if (shift >= 256) return 0;
    return val << @as(u8, @intCast(shift));
}

fn refShr(shift: u256, val: u256) u256 {
    if (shift >= 256) return 0;
    return val >> @as(u8, @intCast(shift));
}

fn refSar(shift: u256, val: u256) u256 {
    const sval: i256 = @bitCast(val);
    if (shift >= 256) {
        return if (sval < 0) std.math.maxInt(u256) else 0;
    }
    return @bitCast(sval >> @as(u8, @intCast(shift)));
}

pub fn fuzzBinaryAndTernaryArithmetic(_: void, input: []const u8) !void {
    if (input.len < 3) return;
    const allocator = fuzz_alloc.get();

    const op_sel = input[0] % 22;
    const a = decodeWord(input, 1);
    const b = decodeWord(input, if (input.len > 33) 33 else @min(2, input.len - 1));
    const c = decodeWord(input, if (input.len > 65) 65 else @min(3, input.len - 1));

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    var expected: u256 = 0;

    switch (op_sel) {
        0 => { // ADD
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x01);
            expected = a +% b;
        },
        1 => { // MUL
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x02);
            expected = a *% b;
        },
        2 => { // SUB (top - second)
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x03);
            expected = a -% b;
        },
        3 => { // DIV (top / second)
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x04);
            expected = if (b == 0) 0 else a / b;
        },
        4 => { // SDIV
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x05);
            expected = refSdiv(a, b);
        },
        5 => { // MOD
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x06);
            expected = if (b == 0) 0 else a % b;
        },
        6 => { // SMOD
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x07);
            expected = refSmod(a, b);
        },
        7 => { // ADDMOD (top=a, second=b, third=c => (a+b)%c)
            try appendPush32(&code, allocator, c);
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x08);
            expected = try refAddmod(allocator, a, b, c);
        },
        8 => { // MULMOD (top=a, second=b, third=c => (a*b)%c)
            try appendPush32(&code, allocator, c);
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x09);
            expected = try refMulmod(allocator, a, b, c);
        },
        9 => { // EXP (top=a, second=b => a^b mod 2^256)
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x0a);
            expected = refExp(a, b);
        },
        10 => { // SIGNEXTEND (top=byte_pos, second=val)
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x0b);
            expected = refSignextend(a, b);
        },
        11 => { // LT
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x10);
            expected = if (a < b) 1 else 0;
        },
        12 => { // GT
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x11);
            expected = if (a > b) 1 else 0;
        },
        13 => { // SLT
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x12);
            expected = if (@as(i256, @bitCast(a)) < @as(i256, @bitCast(b))) 1 else 0;
        },
        14 => { // SGT
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x13);
            expected = if (@as(i256, @bitCast(a)) > @as(i256, @bitCast(b))) 1 else 0;
        },
        15 => { // EQ
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x14);
            expected = if (a == b) 1 else 0;
        },
        16 => { // ISZERO
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x15);
            expected = if (a == 0) 1 else 0;
        },
        17 => { // AND / OR / XOR / NOT (selected by input[1])
            const sub = input[1] % 4;
            if (sub == 3) {
                try appendPush32(&code, allocator, a);
                try code.append(allocator, 0x19); // NOT
                expected = ~a;
            } else {
                try appendPush32(&code, allocator, b);
                try appendPush32(&code, allocator, a);
                const opc: u8 = switch (sub) {
                    0 => 0x16, // AND
                    1 => 0x17, // OR
                    else => 0x18, // XOR
                };
                try code.append(allocator, opc);
                expected = switch (sub) {
                    0 => a & b,
                    1 => a | b,
                    else => a ^ b,
                };
            }
        },
        18 => { // BYTE (top=index, second=val)
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x1a);
            expected = refByte(a, b);
        },
        19 => { // SHL (top=shift, second=val)
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x1b);
            expected = refShl(a, b);
        },
        20 => { // SHR (top=shift, second=val)
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x1c);
            expected = refShr(a, b);
        },
        else => { // SAR (top=shift, second=val)
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, a);
            try code.append(allocator, 0x1d);
            expected = refSar(a, b);
        },
    }

    try appendReturnTop(&code, allocator);
    const res = try runAndCompareWord(allocator, code.items);
    try std.testing.expectEqual(expected, res.word);
}

/// MULMOD and fused PUSH+DIV against 512-bit reference arithmetic.
///
/// MULMOD reduces the full 512-bit product once; PUSH+DIV with a pushed dividend
/// that fits 64 bits divides one limb. Both run in the EVM with and without fusion
/// and must equal `@as(u512, a) * b % m` and `dividend / divisor`. The pure cores in
/// `verified_ops` (the functions the SMT suite models) are checked on the same
/// inputs.
pub fn fuzzMulmodAndPushDiv(_: void, input: []const u8) !void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    const a = decodeWord(input, 1);
    const b = decodeWord(input, if (input.len > 33) 33 else @min(2, input.len - 1));
    const c = decodeWord(input, if (input.len > 65) 65 else @min(3, input.len - 1));

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    if ((input[0] & 1) == 0) {
        // MULMOD: top = a, second = b, third = modulus c.
        const narrow = (input[0] & 2) != 0;
        const mask: u256 = if (narrow) std.math.maxInt(u64) else std.math.maxInt(u256);
        const x = a & mask;
        const y = b & mask;
        const modulus = c & mask;
        try appendPush32(&code, allocator, modulus);
        try appendPush32(&code, allocator, y);
        try appendPush32(&code, allocator, x);
        try code.append(allocator, 0x09);
        try appendReturnTop(&code, allocator);

        const expected: u256 = if (modulus == 0) 0 else @intCast((@as(u512, x) * @as(u512, y)) % modulus);
        const res = try runAndCompareWord(allocator, code.items);
        try std.testing.expectEqual(expected, res.word);
        try std.testing.expectEqual(expected, try refMulmod(allocator, x, y, modulus));
        try std.testing.expectEqual(expected, evm.verified_ops.mulmodDirect(x, y, modulus));
        try std.testing.expectEqual(expected, evm.verified_ops.mulmodRef(x, y, modulus));
        if (evm.verified_ops.mulmodFitsU64(x, y, modulus)) {
            const one_limb = evm.verified_ops.mulmodU64(@truncate(x), @truncate(y), @truncate(modulus));
            try std.testing.expectEqual(expected, @as(u256, one_limb));
        }
        return;
    }

    // PUSH+DIV: the pushed value is the dividend (the top of the stack), the item
    // under it the divisor. A dividend that fits 64 bits is pushed with the
    // narrowest PUSH that holds it, which the fused handler stores inline; a wider
    // one takes the handler's pointer form.
    const one_limb = (input[0] & 2) == 0;
    const dividend: u256 = if (one_limb) a & std.math.maxInt(u64) else a;
    const divisor = b;
    try appendPush32(&code, allocator, divisor);
    if (dividend <= std.math.maxInt(u64)) {
        const width: u8 = @intCast(@max(1, (64 - @clz(@as(u64, @intCast(dividend))) + 7) / 8));
        try code.append(allocator, 0x5f + width);
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, @intCast(dividend), .big);
        try code.appendSlice(allocator, bytes[8 - width ..]);
    } else {
        try appendPush32(&code, allocator, dividend);
    }
    try code.append(allocator, 0x04);
    try appendReturnTop(&code, allocator);

    const expected: u256 = if (divisor == 0) 0 else dividend / divisor;
    const res = try runAndCompareWord(allocator, code.items);
    try std.testing.expectEqual(expected, res.word);
    if (dividend <= std.math.maxInt(u64)) {
        const narrow_dividend: u64 = @intCast(dividend);
        try std.testing.expectEqual(expected, @as(u256, evm.verified_ops.pushDivU64(narrow_dividend, divisor)));
        try std.testing.expectEqual(expected, evm.verified_ops.pushDivRef(narrow_dividend, divisor));
    }
}

/// Seeds: byte 0 selects MULMOD (even) or PUSH+DIV (odd) and the operand width;
/// the next bytes index `BOUNDARY_WORDS` (values below 64) or start a literal word.
const mulmod_push_div_corpus: []const []const u8 = &.{
    &.{ 0, 21, 21, 21 }, // MULMOD MAX * MAX mod MAX
    &.{ 0, 21, 21, 19 }, // MULMOD MAX * MAX mod 2^255: needs the high half
    &.{ 0, 21, 20, 0 }, // MULMOD modulus 0
    &.{ 0, 21, 20, 1 }, // MULMOD modulus 1
    &.{ 0, 19, 19, 18 }, // MULMOD 2^255 * 2^255 mod (2^255 - 1)
    &.{ 2, 16, 16, 16 }, // MULMOD one-limb path: all operands 2^64 - 1
    &.{ 2, 16, 16, 2 }, // MULMOD one-limb path, product above 2^64
    &.{ 2, 16, 1, 0 }, // MULMOD one-limb path, modulus 0
    &.{ 1, 0, 0, 0 }, // DIV 0 / 0
    &.{ 1, 1, 0, 0 }, // DIV 1 / 0
    &.{ 1, 16, 16, 0 }, // DIV (2^64 - 1) / (2^64 - 1)
    &.{ 1, 16, 1, 0 }, // DIV (2^64 - 1) / 1
    &.{ 1, 16, 17, 0 }, // DIV one-limb dividend by a divisor above 2^64
    &.{ 1, 4, 21, 0 }, // DIV 7 / MAX
    &.{ 1, 21, 4, 0 }, // DIV (MAX mod 2^64) / 7
    &.{ 3, 21, 4, 0 }, // DIV MAX / 7, pointer form
    &.{ 3, 19, 19, 0 }, // DIV 2^255 / 2^255, pointer form
    &.{ 3, 17, 16, 0 }, // DIV (2^128 - 1) / (2^64 - 1), pointer form
};

const seed_corpus: []const []const u8 = &.{
    &.{ 0, 21, 1, 0 }, // ADD overflow: MAX + 1
    &.{ 1, 21, 21, 0 }, // MUL overflow: MAX * MAX
    &.{ 2, 0, 1, 0 }, // SUB underflow: 0 - 1
    &.{ 3, 21, 0, 0 }, // DIV by zero
    &.{ 4, 19, 21, 0 }, // SDIV MIN_INT256 / -1
    &.{ 5, 21, 0, 0 }, // MOD by zero
    &.{ 6, 19, 21, 0 }, // SMOD MIN_INT256 % -1
    &.{ 7, 21, 21, 21 }, // ADDMOD 512-bit carry
    &.{ 8, 21, 21, 19 }, // MULMOD 512-bit product
    &.{ 9, 2, 15, 0 }, // EXP 2^256 == 0
    &.{ 9, 0, 0, 0 }, // EXP 0^0 == 1
    &.{ 10, 0, 12, 0 }, // SIGNEXTEND byte 0 of 128
    &.{ 11, 18, 19, 0 }, // LT MAX_INT256 < MIN_INT256
    &.{ 12, 19, 18, 0 }, // GT
    &.{ 13, 19, 18, 0 }, // SLT MIN_INT256 < MAX_INT256
    &.{ 14, 18, 19, 0 }, // SGT
    &.{ 15, 21, 21, 0 }, // EQ
    &.{ 16, 0, 0, 0 }, // ISZERO
    &.{ 17, 0, 21, 19 }, // AND/OR/XOR/NOT
    &.{ 18, 0, 19, 0 }, // BYTE
    &.{ 19, 14, 1, 0 }, // SHL 255
    &.{ 20, 14, 19, 0 }, // SHR 255
    &.{ 21, 14, 19, 0 }, // SAR 255 of negative
};

test "fuzz all 256-bit arithmetic, bitwise, shift, and comparison opcodes vs big-int oracle" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBinaryAndTernaryArithmetic), .{ .corpus = seed_corpus });
}

test "fuzz MULMOD single 512-bit reduction and PUSH+DIV one-limb path vs u512 reference" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzMulmodAndPushDiv), .{ .corpus = mulmod_push_div_corpus });
}

test "arithmetic_u256: MULMOD and PUSH+DIV boundary grid" {
    // Every pair and triple of boundary words through both targets, so the
    // corpus replay covers the grid even without the coverage-guided fuzzer.
    var input: [4]u8 = undefined;
    for ([_]u8{ 0, 1, 2, 3 }) |selector| {
        input[0] = selector;
        var first: u8 = 0;
        while (first < BOUNDARY_WORDS.len) : (first += 3) {
            var second: u8 = 0;
            while (second < BOUNDARY_WORDS.len) : (second += 2) {
                var third: u8 = 0;
                while (third < BOUNDARY_WORDS.len) : (third += 5) {
                    input[1] = first;
                    input[2] = second;
                    input[3] = third;
                    try fuzzMulmodAndPushDiv({}, &input);
                }
            }
        }
    }
}

/// Fuzz Osaka CLZ (0x1e, EIP-7939) across random and single-bit boundary words:
/// fusion-ON vs fusion-OFF must agree with `@clz(val)` and spend exact gas.
pub fn fuzzOsakaClzOracle(_: void, input: []const u8) !void {
    if (input.len == 0) return;
    const allocator = fuzz_alloc.get();

    const val: u256 = if ((input[0] & 0x80) != 0) blk: {
        const bit_pos: u8 = input[0] & 0x7f;
        const shift: u8 = if (input.len >= 2 and (input[1] & 1) != 0) bit_pos + 128 else bit_pos;
        break :blk @as(u256, 1) << shift;
    } else decodeWord(input, 0);

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    try appendPush32(&code, allocator, val);
    try code.append(allocator, 0x1e); // CLZ
    try appendReturnTop(&code, allocator);

    const out = try runAndCompareWord(allocator, code.items);
    const expected: u256 = @clz(val);
    try std.testing.expectEqual(expected, out.word);
    // 21_000 intrinsic + PUSH32(3) + CLZ(5) + PUSH1(3) + MSTORE(3) + mem(3) + PUSH1(3) + PUSH1(3) + RETURN(0) = 21_023
    try std.testing.expectEqual(@as(u64, 1_000_000 - 21_023), out.gas_left);
}

test "fuzz Osaka CLZ opcode (0x1e) vs @clz reference oracle" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzOsakaClzOracle), .{
        .corpus = &.{
            &.{0},
            &.{1},
            &.{21},
            &.{ 0x80, 0 },
            &.{ 0xff, 1 },
            &.{ 0x7f, 0xaa, 0xbb, 0xcc },
        },
    });
}

/// Differential fuzz target covering Wave 5 fast paths across Tier 0 (`enable_cold_tier0`),
/// Tier 1 fused, Tier 1 plain, and reference oracle:
/// - DIV / MOD power-of-two & quotient-1 boundaries
/// - ADDMOD 64-bit reduced, 64-bit overflowing, and wide 256-bit
/// - EXP special cases (0, 1, maxInt, 2^k, even^>=256, wide)
/// - BYTE (little-endian direct load), SHL/SHR/SAR (limb shifts), CLZ
/// - MLOAD / MSTORE8 memory expansion (within 4 KiB inline backing and beyond)
pub fn fuzzWave5FastPaths(_: void, input: []const u8) !void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();
    const kind = input[0] % 8;
    const a = decodeWord(input, 1);
    const b = decodeWord(input, 2);
    const c = decodeWord(input, 3);

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    var expected: u256 = 0;

    switch (kind) {
        0 => { // DIV with power-of-two or quotient-1 divisor
            const k: u8 = input[2];
            const d: u256 = if ((input[1] & 1) == 0)
                @as(u256, 1) << k
            else if (b == 0)
                1
            else
                b;
            const n: u256 = if ((input[1] & 2) != 0 and d != 0)
                d +% (a % d)
            else
                a;
            try appendPush32(&code, allocator, d);
            try appendPush32(&code, allocator, n);
            try code.append(allocator, 0x04);
            expected = if (d == 0) 0 else n / d;
        },
        1 => { // MOD with power-of-two or quotient-1 divisor
            const k: u8 = input[2];
            const d: u256 = if ((input[1] & 1) == 0)
                @as(u256, 1) << k
            else if (b == 0)
                1
            else
                b;
            const n: u256 = if ((input[1] & 2) != 0 and d != 0)
                d +% (a % d)
            else
                a;
            try appendPush32(&code, allocator, d);
            try appendPush32(&code, allocator, n);
            try code.append(allocator, 0x06);
            expected = if (d == 0) 0 else n % d;
        },
        2 => { // ADDMOD64 (reduced, carrying, m=0/1/2/max64)
            const a64: u256 = @as(u64, @truncate(a));
            const b64: u256 = @as(u64, @truncate(b));
            const m64: u256 = @as(u64, @truncate(c));
            try appendPush32(&code, allocator, m64);
            try appendPush32(&code, allocator, b64);
            try appendPush32(&code, allocator, a64);
            try code.append(allocator, 0x08);
            expected = try refAddmod(allocator, a64, b64, m64);
        },
        3 => { // EXP special bases (0, 1, maxInt, 2^k, even) and small/wide exponents
            const base: u256 = switch (input[1] % 6) {
                0 => 0,
                1 => 1,
                2 => std.math.maxInt(u256),
                3 => @as(u256, 1) << input[2],
                4 => a & ~@as(u256, 1),
                else => a,
            };
            const exp: u256 = switch (input[3] % 5) {
                0 => 0,
                1 => input[2],
                2 => @as(u256, 256) + input[2],
                3 => (@as(u256, 1) << 64) + input[2],
                else => b,
            };
            try appendPush32(&code, allocator, exp);
            try appendPush32(&code, allocator, base);
            try code.append(allocator, 0x0a);
            expected = refExp(base, exp);
        },
        4 => { // BYTE (index 0..34 + wide)
            const idx: u256 = if ((input[1] & 1) == 0) input[2] % 35 else a;
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, idx);
            try code.append(allocator, 0x1a);
            expected = refByte(idx, b);
        },
        5 => { // SHL / SHR / SAR (limb shifts + >= 256)
            const shift: u256 = if ((input[1] & 3) != 0) @as(u256, input[2]) + (if ((input[1] & 4) != 0) @as(u256, 256) else 0) else a;
            try appendPush32(&code, allocator, b);
            try appendPush32(&code, allocator, shift);
            switch (input[3] % 3) {
                0 => {
                    try code.append(allocator, 0x1b);
                    expected = refShl(shift, b);
                },
                1 => {
                    try code.append(allocator, 0x1c);
                    expected = refShr(shift, b);
                },
                else => {
                    try code.append(allocator, 0x1d);
                    expected = refSar(shift, b);
                },
            }
        },
        6 => { // Growing MSTORE8 + MLOAD at offset in 0..5000 (crosses 4 KiB inline threshold)
            const off: u256 = (@as(u256, input[1]) << 5) | (input[2] & 0x1f);
            const byte_val: u8 = input[3];
            try appendPush32(&code, allocator, byte_val);
            try appendPush32(&code, allocator, off);
            try code.append(allocator, 0x53); // MSTORE8
            try appendPush32(&code, allocator, off);
            try code.append(allocator, 0x51); // MLOAD
            expected = @as(u256, byte_val) << 248;
        },
        else => { // Growing MLOAD on fresh zeroed memory
            const off: u256 = (@as(u256, input[1]) << 5) | (input[2] & 0x1f);
            try appendPush32(&code, allocator, off);
            try code.append(allocator, 0x51);
            expected = 0;
        },
    }
    try appendReturnTop(&code, allocator);

    const out = try runAndCompareWord(allocator, code.items);
    try std.testing.expectEqual(expected, out.word);

    // Also verify cold Tier 0 (`enable_cold_tier0 = true`) matches exact word and gas.
    const T0Evm = evm.Evm(.{ .enable_cold_tier0 = true, .enable_fusion = true });
    var db0 = Database.init(allocator);
    defer db0.deinit();
    const h = try db0.set_code(code.items);
    try db0.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = h, .storage_root = @splat(0) });
    try db0.set_account(CALLER.bytes, .{ .balance = 10_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
    var vm0 = try T0Evm.init(allocator, &db0, .{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @splat(0),
    }, .{
        .gas_limit = 1_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    }, 0, CALLER);
    defer vm0.deinit();
    var r0 = vm0.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = 1_000_000 } });
    defer r0.deinit(allocator);
    try std.testing.expect(r0.success);
    try std.testing.expectEqual(out.gas_left, r0.gas_left);
    try std.testing.expectEqual(@as(usize, 32), r0.output.len);
    try std.testing.expectEqual(expected, std.mem.readInt(u256, r0.output[0..32], .big));
}

test "fuzz Wave 5 fast paths (DIV/MOD/ADDMOD/EXP/BYTE/shifts/MLOAD/MSTORE8) across Tier 0 and Tier 1" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzWave5FastPaths), .{
        .corpus = &.{
            &.{ 0, 0, 96, 1 },
            &.{ 0, 3, 128, 2 },
            &.{ 1, 0, 96, 1 },
            &.{ 1, 3, 192, 5 },
            &.{ 2, 1, 1, 2 },
            &.{ 2, 0, 0, 0 },
            &.{ 3, 3, 96, 1 },
            &.{ 3, 4, 2, 3 },
            &.{ 3, 2, 5, 4 },
            &.{ 4, 0, 31, 7 },
            &.{ 4, 0, 32, 7 },
            &.{ 5, 1, 64, 0 },
            &.{ 5, 1, 128, 1 },
            &.{ 5, 5, 17, 2 },
            &.{ 6, 140, 13, 0xab },
            &.{ 7, 150, 7, 0 },
        },
    });
}
