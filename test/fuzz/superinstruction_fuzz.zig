//! Differential fuzzer for the superinstructions and wide inline operands.
//!
//! The generator builds programs out of gadgets that each hit one fused handler:
//!
//!   AND_MASK160, PUSH_SHL_INLINE, PUSH_SHR_INLINE, EQ_JUMPI, LT_JUMPI, GT_JUMPI,
//!   the PUSH0 forms of every PUSH + op fusion, PUSH_*_LIMBS2..4 for every fused
//!   arithmetic and bitwise op and for ADD DUP1, and PUSH_MEMORY_OUT_OF_BOUNDS.
//!
//! Every program runs on three EVMs of the same fork and must give the same
//! success flag, gas left and output on all of them:
//!
//!   1. fusion on,
//!   2. fusion off (the plain handlers, one per instruction),
//!   3. fusion on with the tracer validating every step against MinimalEvm, which
//!      must record no failed check.
//!
//! Forks before Shanghai (no PUSH0) and before Constantinople (no SHL/SHR) run the
//! same programs with fusion on and off: there the gadgets must halt as invalid
//! opcodes on both builds.

const std = @import("std");
const evm = @import("evm");
const fuzz_alloc = @import("fuzz_alloc.zig");
const primitives = @import("voltaire");

const Address = primitives.Address.Address;
const Database = evm.Database;
const validating: evm.TracerConfig = .{ .enabled = true, .enable_validation = true };

const CancunFused = evm.Evm(.{ .enable_fusion = true, .eips = .{ .hardfork = .CANCUN } });
const CancunPlain = evm.Evm(.{ .enable_fusion = false, .eips = .{ .hardfork = .CANCUN } });
const CancunTraced = evm.Evm(.{ .enable_fusion = true, .eips = .{ .hardfork = .CANCUN }, .tracer_config = validating });
const LondonFused = evm.Evm(.{ .enable_fusion = true, .eips = .{ .hardfork = .LONDON } });
const LondonPlain = evm.Evm(.{ .enable_fusion = false, .eips = .{ .hardfork = .LONDON } });
const ByzantiumFused = evm.Evm(.{ .enable_fusion = true, .eips = .{ .hardfork = .BYZANTIUM } });
const ByzantiumPlain = evm.Evm(.{ .enable_fusion = false, .eips = .{ .hardfork = .BYZANTIUM } });

const CALLER = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xaa} };
const CONTRACT = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc7} };

/// Number of gadget kinds `appendGadget` knows.
const gadget_count = 16;

/// Emit `PUSH2 target`.
fn appendPush2(out: *std.ArrayList(u8), allocator: std.mem.Allocator, target: usize) !void {
    try out.appendSlice(allocator, &.{ 0x61, @intCast((target >> 8) & 0xff), @intCast(target & 0xff) });
}

/// Emit `PUSHn` with `size` immediate bytes derived from `pattern`. The first byte is
/// non-zero unless `pattern` is a multiple of 5, so both full-width operands and
/// operands with leading zero bytes (fewer limbs) are produced.
fn appendWidePush(out: *std.ArrayList(u8), allocator: std.mem.Allocator, size: u8, pattern: u8) !void {
    try out.append(allocator, 0x5f + size);
    var index: u8 = 0;
    while (index < size) : (index += 1) {
        const leading_zero = pattern % 5 == 0 and index < size / 2;
        try out.append(allocator, if (leading_zero) 0 else (pattern ^ (index *% 29)) | 1);
    }
}

/// Append one gadget. Each expects the accumulator on top of the stack and leaves
/// exactly the accumulator there, whichever way its branch goes.
fn appendGadget(out: *std.ArrayList(u8), allocator: std.mem.Allocator, sel: u8, imm: u8) !void {
    const arith_ops = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x16, 0x17, 0x18 };
    const compares = [_]u8{ 0x10, 0x11, 0x14 };
    const start = out.items.len;
    switch (sel % gadget_count) {
        0 => { // AND_MASK160 through PUSH20, or through PUSH32 with leading zeros
            if ((imm & 1) == 0) {
                try out.append(allocator, 0x73);
            } else {
                try out.append(allocator, 0x7f);
                try out.appendNTimes(allocator, 0x00, 12);
            }
            try out.appendNTimes(allocator, 0xff, 20);
            try out.append(allocator, 0x16);
        },
        1 => try out.appendSlice(allocator, &.{ 0x60, imm, 0x1b }), // PUSH1 SHL
        2 => try out.appendSlice(allocator, &.{ 0x60, imm, 0x1c }), // PUSH1 SHR
        3 => try out.appendSlice(allocator, &.{ 0x5f, if ((imm & 1) == 0) @as(u8, 0x1b) else @as(u8, 0x1c) }), // PUSH0 shift
        4, 5 => { // wide PUSH9..PUSH32 + arithmetic or bitwise op
            try appendWidePush(out, allocator, 9 + (imm % 24), imm);
            try out.append(allocator, arith_ops[(imm / 24) % arith_ops.len]);
        },
        6 => { // wide PUSH + ADD + DUP1, the copy stored to memory
            try appendWidePush(out, allocator, 9 + (imm % 24), imm);
            try out.appendSlice(allocator, &.{ 0x01, 0x80, 0x60, 0x20, 0x52 });
        },
        7 => { // DUP1; PUSH1 c; compare; PUSH2 dest; JUMPI over a headless block
            try out.appendSlice(allocator, &.{ 0x80, 0x60, imm, compares[imm % 3] });
            try appendPush2(out, allocator, start + 11);
            try out.appendSlice(allocator, &.{ 0x57, 0x60, imm, 0x01, 0x5b });
        },
        8 => { // DUP1; DUP1; compare; branch that falls straight into its JUMPDEST,
            // or (one time in four) targets its own PUSH, which is no JUMPDEST
            try out.appendSlice(allocator, &.{ 0x80, 0x80, compares[imm % 3] });
            try appendPush2(out, allocator, if ((imm & 12) == 12) start + 3 else start + 7);
            try out.appendSlice(allocator, &.{ 0x57, 0x5b });
        },
        9 => try out.appendSlice(allocator, &.{ 0x80, 0x5f, 0x52 }), // DUP1; PUSH0 MSTORE
        10 => try out.appendSlice(allocator, &.{ 0x5f, 0x51, 0x18 }), // PUSH0 MLOAD; XOR
        11 => try out.appendSlice(allocator, &.{ 0x80, 0x5f, 0x53, 0x5f, 0x01 }), // DUP1; PUSH0 MSTORE8; PUSH0 ADD
        12 => try out.appendSlice(allocator, &.{ 0x5f, 0x01, 0x80, 0x50 }), // PUSH0 ADD DUP1; POP
        13 => { // countdown loop closed by LT_JUMPI: 0 < counter keeps looping
            try out.appendSlice(allocator, &.{ 0x60, (imm % 4) + 1, 0x5b, 0x60, 0x01, 0x90, 0x03, 0x80, 0x5f, 0x10 });
            try appendPush2(out, allocator, start + 2);
            try out.appendSlice(allocator, &.{ 0x57, 0x50 });
        },
        14 => { // selector dispatch: DUP1; PUSH4 sel; EQ; PUSH2 dest; JUMPI; JUMPDEST
            try out.appendSlice(allocator, &.{ 0x80, 0x63, 0x00, 0x00, 0x00, imm & 3, 0x14 });
            try appendPush2(out, allocator, start + 11);
            try out.appendSlice(allocator, &.{ 0x57, 0x5b });
        },
        else => { // fused memory access with a wide immediate
            // imm 0xff: an offset of 2^64 or more, which halts. Otherwise a wide PUSH
            // of a small offset, which stays an ordinary bounds-checked access.
            const opcode: u8 = switch (imm % 3) {
                0 => 0x51,
                1 => 0x52,
                else => 0x53,
            };
            if (opcode != 0x51) try out.append(allocator, 0x80);
            try out.append(allocator, 0x68);
            try out.append(allocator, if (imm == 0xff) 0x01 else 0x00);
            try out.appendNTimes(allocator, 0x00, 7);
            try out.append(allocator, imm & 0x7f);
            try out.append(allocator, opcode);
            if (opcode == 0x51) try out.append(allocator, 0x18);
        },
    }
}

/// `PUSH1 0; CALLDATALOAD` (the accumulator), the gadgets `bytes` selects, then
/// `MSTORE(0x40, accumulator); RETURN(0, 0x60)`.
fn buildProgram(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &.{ 0x60, 0x00, 0x35 });
    var index: usize = 0;
    while (index + 1 < bytes.len and out.items.len < 900) : (index += 2) {
        try appendGadget(&out, allocator, bytes[index], bytes[index + 1]);
    }
    try out.appendSlice(allocator, &.{ 0x60, 0x40, 0x52, 0x60, 0x60, 0x5f, 0xf3 });
    return out.toOwnedSlice(allocator);
}

/// What one EVM made of a program.
const Outcome = struct {
    success: bool,
    gas_left: u64,
    output_len: usize,
    output: [96]u8,
    failed_checks: u64,
};

fn runOn(comptime VmType: type, allocator: std.mem.Allocator, code: []const u8, calldata: []const u8, gas: u64) !Outcome {
    var db = Database.init(allocator);
    defer db.deinit();
    try db.set_account(CALLER.bytes, .{
        .balance = 1_000_000_000,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });
    try db.set_account(CONTRACT.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(code),
        .storage_root = @as([32]u8, @splat(0)),
    });
    const tx: evm.TransactionContext = .{ .gas_limit = 30_000_000, .coinbase = CALLER, .chain_id = 1 };
    var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, CALLER);
    defer vm.deinit();
    var result = vm.call(.{ .call = .{ .caller = CALLER, .to = CONTRACT, .value = 0, .input = calldata, .gas = gas } });
    defer result.deinit(allocator);

    var outcome = Outcome{
        .success = result.success,
        .gas_left = result.gas_left,
        .output_len = result.output.len,
        .output = @splat(0),
        .failed_checks = vm.tracer.failed_checks,
    };
    const kept = @min(result.output.len, outcome.output.len);
    @memcpy(outcome.output[0..kept], result.output[0..kept]);
    return outcome;
}

fn expectSameOutcome(reference: Outcome, other: Outcome) !void {
    try std.testing.expectEqual(reference.success, other.success);
    try std.testing.expectEqual(reference.gas_left, other.gas_left);
    try std.testing.expectEqual(reference.output_len, other.output_len);
    try std.testing.expectEqualSlices(u8, &reference.output, &other.output);
}

/// Input layout: [0] gas bucket, [1] fork, [2..34) calldata word (short inputs are
/// zero-padded), the rest (selector, immediate) gadget pairs.
pub fn fuzzSuperinstructions(_: void, input: []const u8) !void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    // The call pays 21000 intrinsic gas plus 4 or 16 per calldata byte before the
    // program starts, so the tight buckets sit just above that.
    const gas: u64 = switch (input[0] % 6) {
        0 => 21_550, // out of gas inside the first blocks
        1 => 21_650,
        2 => 21_800,
        3 => 22_400,
        4 => 30_000,
        else => 3_000_000,
    };
    var calldata: [32]u8 = @splat(0);
    const word = input[2..@min(input.len, 34)];
    @memcpy(calldata[0..word.len], word);

    const code = try buildProgram(allocator, input[@min(input.len, 34)..]);
    defer allocator.free(code);

    switch (input[1] % 4) {
        0, 1 => {
            const plain = try runOn(CancunPlain, allocator, code, &calldata, gas);
            try expectSameOutcome(plain, try runOn(CancunFused, allocator, code, &calldata, gas));
            const traced = try runOn(CancunTraced, allocator, code, &calldata, gas);
            try expectSameOutcome(plain, traced);
            try std.testing.expectEqual(@as(u64, 0), traced.failed_checks);
        },
        2 => {
            const plain = try runOn(LondonPlain, allocator, code, &calldata, gas);
            try expectSameOutcome(plain, try runOn(LondonFused, allocator, code, &calldata, gas));
        },
        else => {
            const plain = try runOn(ByzantiumPlain, allocator, code, &calldata, gas);
            try expectSameOutcome(plain, try runOn(ByzantiumFused, allocator, code, &calldata, gas));
        },
    }
}

/// A seed: gas bucket, fork, a calldata word of `word_byte` repeated, then `gadgets`.
fn seed(comptime gas_bucket: u8, comptime fork: u8, comptime word_byte: u8, comptime gadgets: []const u8) []const u8 {
    const head = [_]u8{ gas_bucket, fork } ++ @as([32]u8, @splat(word_byte));
    return &(head ++ gadgets[0..gadgets.len].*);
}

const superinstruction_corpus: []const []const u8 = &.{
    seed(5, 0, 0xff, &.{ 0, 0, 0, 1 }), // AND_MASK160 on all ones, PUSH20 and PUSH32 forms
    seed(5, 0, 0x00, &.{ 0, 0, 0, 1 }), // AND_MASK160 on zero
    seed(5, 0, 0x80, &.{ 1, 0, 1, 1, 1, 0xe0, 1, 0xff, 1, 0x40, 1, 0x3f }), // PUSH1 SHL: 0, 1, 0xe0, 0xff, limb edges
    seed(5, 0, 0xa5, &.{ 2, 0, 2, 1, 2, 0xe0, 2, 0xff, 2, 0x40, 2, 0x3f }), // PUSH1 SHR
    seed(5, 0, 0x5a, &.{ 3, 0, 3, 1 }), // PUSH0 SHL and PUSH0 SHR
    seed(5, 0, 0x33, &.{ 4, 0, 4, 7, 4, 15, 4, 23, 4, 24, 4, 55, 4, 79, 4, 103, 4, 127, 4, 151 }), // LIMBS2..4, all ops
    seed(5, 0, 0x01, &.{ 5, 5, 5, 10, 5, 25, 5, 50, 5, 100, 5, 125, 5, 150 }), // wide immediates with leading zeros
    seed(5, 0, 0x77, &.{ 6, 0, 6, 9, 6, 17, 6, 23, 6, 5 }), // PUSH_ADD_DUP1_LIMBS2..4 and an inline one
    seed(5, 0, 0x00, &.{ 7, 0, 7, 1, 7, 2, 7, 0xff, 7, 0xfe, 7, 0xfd }), // LT/GT/EQ_JUMPI taken and not taken
    seed(5, 0, 0x00, &.{ 8, 0, 8, 1, 8, 2 }), // branch falling into its JUMPDEST
    seed(5, 0, 0x00, &.{ 8, 14 }), // EQ_JUMPI to an invalid target, taken: halts
    seed(5, 0, 0x00, &.{ 8, 12 }), // LT_JUMPI to an invalid target, not taken: continues
    seed(5, 0, 0x42, &.{ 9, 0, 10, 0, 11, 0, 12, 0 }), // PUSH0 MSTORE, MLOAD, MSTORE8, ADD, ADD DUP1
    seed(5, 0, 0x00, &.{ 13, 0, 13, 3, 13, 2 }), // LT_JUMPI loops
    seed(5, 0, 0x00, &.{ 14, 0, 14, 1, 14, 2, 14, 3 }), // selector dispatch through EQ_JUMPI
    seed(5, 0, 0x09, &.{ 15, 0, 15, 1, 15, 2, 15, 0x40 }), // wide PUSH of an in-range memory offset
    seed(5, 0, 0x09, &.{ 15, 0xff }), // PUSH_MEMORY_OUT_OF_BOUNDS: halts
    seed(0, 0, 0xff, &.{ 0, 0, 1, 4, 7, 1, 4, 30 }), // out of gas in the first block
    seed(1, 1, 0xff, &.{ 13, 3, 7, 0, 4, 100, 9, 0, 6, 12 }), // out of gas mid-program
    seed(2, 1, 0x10, &.{ 7, 5, 8, 1, 13, 1, 14, 0, 0, 1, 2, 0xe0 }), // tight gas across several blocks
    seed(5, 2, 0x10, &.{ 1, 4, 7, 1, 4, 60, 3, 0 }), // London: SHL fuses, PUSH0 halts
    seed(5, 2, 0x10, &.{ 9, 0 }), // London: PUSH0 MSTORE halts
    seed(5, 3, 0x10, &.{ 0, 0, 7, 2, 4, 90, 1, 4 }), // Byzantium: SHL halts
    seed(5, 3, 0x10, &.{ 2, 0xe0 }), // Byzantium: SHR halts
};

test "fuzz superinstructions and wide inline operands: fusion ON vs OFF vs MinimalEvm" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzSuperinstructions), .{ .corpus = superinstruction_corpus });
}

test "superinstruction_fuzz: every gadget pair agrees on every fork and gas bucket" {
    // Two gadgets per program: every ordered pair of selectors, with immediates that
    // take and skip the branches, on each fork and with tight and ample gas.
    var input: [38]u8 = undefined;
    for ([_]u8{ 0, 2, 3 }) |fork| {
        for ([_]u8{ 2, 5 }) |gas_bucket| {
            for ([_]u8{ 0x00, 0x21 }) |imm| {
                var first: u8 = 0;
                while (first < gadget_count) : (first += 1) {
                    var second: u8 = 0;
                    while (second < gadget_count) : (second += 1) {
                        input[0] = gas_bucket;
                        input[1] = fork;
                        @memset(input[2..34], imm ^ 0x21);
                        input[34..38].* = .{ first, imm, second, imm +% 0x5c };
                        try fuzzSuperinstructions({}, &input);
                    }
                }
            }
        }
    }
}

test "superinstruction_fuzz: every wide width and every shift amount agrees" {
    var input: [38]u8 = undefined;
    @memset(input[2..34], 0xb7);
    input[0] = 5;
    input[1] = 0;
    // Gadgets 4 and 6 derive the PUSH width and the operator from the immediate.
    var imm: u16 = 0;
    while (imm < 256) : (imm += 1) {
        input[34..38].* = .{ 4, @intCast(imm), 6, @intCast(imm) };
        try fuzzSuperinstructions({}, &input);
        input[34..38].* = .{ 1, @intCast(imm), 2, @intCast(imm) };
        try fuzzSuperinstructions({}, &input);
    }
}
