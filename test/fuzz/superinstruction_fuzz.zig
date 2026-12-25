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

const CancunFused = evm.Evm(.{ .enable_fusion = true, .fusion_profile = .all, .eips = .{ .hardfork = .CANCUN } });
const CancunPlain = evm.Evm(.{ .enable_fusion = false, .eips = .{ .hardfork = .CANCUN } });
const CancunTraced = evm.Evm(.{ .enable_fusion = true, .fusion_profile = .all, .eips = .{ .hardfork = .CANCUN }, .tracer_config = validating });
const LondonFused = evm.Evm(.{ .enable_fusion = true, .fusion_profile = .all, .eips = .{ .hardfork = .LONDON } });
const LondonPlain = evm.Evm(.{ .enable_fusion = false, .eips = .{ .hardfork = .LONDON } });
const ByzantiumFused = evm.Evm(.{ .enable_fusion = true, .fusion_profile = .all, .eips = .{ .hardfork = .BYZANTIUM } });
const ByzantiumPlain = evm.Evm(.{ .enable_fusion = false, .eips = .{ .hardfork = .BYZANTIUM } });

const CALLER = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xaa} };
const CONTRACT = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc7} };

/// Number of gadget kinds `appendGadget` knows.
const gadget_count = 44;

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
        15 => { // fused memory access with a wide immediate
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
        16 => try out.appendSlice(allocator, &.{ 0x60, imm, 0x1d }), // PUSH1 SAR
        17 => { // COUNTDOWN_JUMPI loop (1..4 iterations) leaving accumulator untouched
            try out.appendSlice(allocator, &.{ 0x60, (imm % 4) + 1, 0x5b, 0x60, 0x01, 0x90, 0x03, 0x80 });
            try appendPush2(out, allocator, start + 2);
            try out.appendSlice(allocator, &.{ 0x57, 0x50 });
        },
        18 => { // DUP1_ISZERO_JUMPI (with valid or invalid target)
            try out.appendSlice(allocator, &.{ 0x80, 0x15 });
            try appendPush2(out, allocator, if ((imm & 15) == 15) start + 1 else start + 9);
            try out.appendSlice(allocator, &.{ 0x57, 0x60, imm, 0x18, 0x5b });
        },
        19 => { // DUPN_ISZERO_JUMPI (DUP2..DUP4)
            try out.appendSlice(allocator, &.{ 0x60, imm & 1, 0x80, 0x81 + (imm % 2), 0x15 });
            try appendPush2(out, allocator, start + 12);
            try out.appendSlice(allocator, &.{ 0x57, 0x60, 0x01, 0x18, 0x5b, 0x50, 0x50 });
        },
        20 => { // NOT_EQ_JUMPI / LT_ISZERO_JUMPI / GT_ISZERO_JUMPI
            try out.appendSlice(allocator, &.{ 0x80, 0x60, imm, compares[imm % 3], 0x15 });
            try appendPush2(out, allocator, start + 12);
            try out.appendSlice(allocator, &.{ 0x57, 0x60, imm, 0x01, 0x5b });
        },
        21 => try out.appendSlice(allocator, &.{ 0x60, imm, 0x90, 0x03 }), // PUSH_SWAP1_SUB_INLINE
        22 => { // PUSH_SWAP1_DIV_INLINE (0, 1, pow2, non-pow2)
            const div_imm: u8 = switch (imm % 4) {
                0 => 0,
                1 => 1,
                2 => @as(u8, 1) << @intCast(imm % 7),
                else => imm | 3,
            };
            try out.appendSlice(allocator, &.{ 0x60, div_imm, 0x90, 0x04 });
        },
        23 => { // PUSH_SWAP1_MOD_INLINE (0, 1, pow2, non-pow2)
            const mod_imm: u8 = switch (imm % 4) {
                0 => 0,
                1 => 1,
                2 => @as(u8, 1) << @intCast(imm % 7),
                else => imm | 3,
            };
            try out.appendSlice(allocator, &.{ 0x60, mod_imm, 0x90, 0x06 });
        },
        24 => try out.appendSlice(allocator, &.{ 0x80, 0x60, imm, 0x90, 0x50, 0x18 }), // DUP1; PUSH imm; SWAP1_POP; XOR -> [acc ^ imm]
        25 => try out.appendSlice(allocator, &.{ 0x80, 0x60, imm, 0x91, 0x50, 0x18 }), // SWAP2_POP: [acc] -> [imm, acc, acc] -> SWAP2_POP [acc, imm] -> XOR
        26 => try out.appendSlice(allocator, &.{ 0x60, imm, 0x60, imm ^ 0x55, 0x50, 0x50, 0x60, 0x01, 0x60, 0x02, 0x60, 0x03, 0x50, 0x50, 0x50 }), // PUSH_PUSH_INLINE + POP2 + POP3
        27 => { // CONST_FOLD3_INLINE & CONST_FOLD3_WIDE (SHL / SHR)
            const op: u8 = if ((imm & 1) == 0) 0x1b else 0x1c;
            const sh: u8 = if ((imm & 2) == 0) imm & 0x3f else 0xa0;
            try out.appendSlice(allocator, &.{ 0x60, (imm | 1), 0x60, sh, op, 0x18 });
        },
        28 => try out.appendSlice(allocator, &.{ 0x80, 0x80 + (imm % 2), 0x01, 0x18, 0x15, 0x15 }), // DUP_ADD + ISZERO_ISZERO
        29 => { // DUP2_MSTORE and ADD_MSTORE (in-bounds, expanding, and OOB when imm == 0xff)
            if (imm == 0xff) {
                try out.appendSlice(allocator, &.{ 0x80, 0x68, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0x60, 0x01, 0x01, 0x52 });
            } else {
                const off: u8 = imm & 0x60;
                try out.appendSlice(allocator, &.{ 0x60, off, 0x81, 0x81, 0x52, 0x50 }); // DUP2_MSTORE
                try out.appendSlice(allocator, &.{ 0x80, 0x60, off, 0x60, 0x20, 0x01, 0x52 }); // ADD_MSTORE
            }
        },
        30 => { // DUP1_PUSH_EQ_JUMPI (taken when imm & 1 == 0, fallthrough otherwise)
            try out.appendSlice(allocator, &.{ 0x60, imm });
            const target_pc = out.items.len + 1 + 2 + 1 + 3 + 1 + 3;
            try out.appendSlice(allocator, &.{ 0x80, 0x60, if ((imm & 1) == 0) imm else imm ^ 1, 0x14 });
            try appendPush2(out, allocator, target_pc);
            try out.appendSlice(allocator, &.{ 0x57, 0x60, 0x33, 0x18, 0x5b, 0x18 });
        },
        31 => try out.appendSlice(allocator, &.{ 0x60, imm, 0x81, 0x18, 0x01 }), // PUSH_DUP2_INLINE -> [acc, imm, acc] -> XOR -> ADD
        32 => try out.appendSlice(allocator, &.{ 0x60, imm, 0x80, 0x01, 0x18 }), // PUSH_DUP1_INLINE -> [imm, imm, acc] -> ADD -> XOR
        33 => { // CONST_FOLD5_WIDE: PUSH 1; PUSH 1; PUSH sh; SHL/SHR; SUB; XOR
            const op: u8 = if ((imm & 1) == 0) 0x1b else 0x1c;
            const sh: u8 = if ((imm & 2) == 0) (imm & 0x7f) else 0x80;
            try out.appendSlice(allocator, &.{ 0x60, 0x01, 0x60, 0x01, 0x60, sh, op, 0x03, 0x18 });
        },
        34 => try out.appendSlice(allocator, &.{ 0x60, 0x01, 0x60, 0x01, 0x60, 0xa0, 0x1b, 0x03, 0x16 }), // CONST_FOLD5_AND_MASK160
        35 => try out.appendSlice(allocator, &.{ 0x60, imm | 1, 0x80 + (imm % 2), 0x16, 0x18 }), // DUP_AND
        36 => try out.appendSlice(allocator, &.{ 0x60, imm, 0x60, imm ^ 0x5a, 0x91, 0x90, 0x18, 0x01 }), // SWAP2_SWAP1
        37, 38, 39, 40, 41, 42 => { // DUP_{ADD,MUL,SUB,AND,OR,XOR}_REPEAT (depths 1..3, counts 2..19)
            const rep_ops = [_]u8{ 0x01, 0x02, 0x03, 0x16, 0x17, 0x18 };
            const rep_op = rep_ops[(sel % gadget_count) - 37];
            const dup_op: u8 = 0x80 + (imm % 3);
            const count: usize = 2 + ((imm >> 2) % 18);
            try out.appendSlice(allocator, &.{ 0x60, imm, 0x60, imm ^ 0xa5, 0x91 }); // [acc, imm, b2]
            for (0..count) |_| try out.appendSlice(allocator, &.{ dup_op, rep_op });
            try out.appendSlice(allocator, &.{ 0x90, 0x50, 0x90, 0x50 }); // [acc']
        },
        else => { // DUP_SWAP1_SUB_REPEAT (depths 1..3, counts 2..11)
            const dup_op: u8 = 0x80 + (imm % 3);
            const count: usize = 2 + ((imm >> 2) % 10);
            try out.appendSlice(allocator, &.{ 0x60, imm, 0x60, imm ^ 0xa5, 0x91 }); // [acc, imm, b2]
            for (0..count) |_| try out.appendSlice(allocator, &.{ dup_op, 0x90, 0x03 });
            try out.appendSlice(allocator, &.{ 0x90, 0x50, 0x90, 0x50 }); // [acc']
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
    seed(5, 0, 0x37, &.{ 37, 0x11, 38, 0x22, 39, 0x33, 40, 0x44, 41, 0x55, 42, 0x66, 43, 0x25 }), // all 7 DUP_*_REPEAT
    seed(5, 0, 0xfe, &.{ 37, 0x3c, 38, 0x3f, 43, 0x24 }), // DUP1/DUP2/DUP3 repeat crossing 16-byte SIMD chunk
    seed(1, 0, 0x55, &.{ 37, 0x45, 38, 0x46, 43, 0x29 }), // tight OOG inside DUP_*_REPEAT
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

// ============================================================================
// Extended synthetic fusion, control-flow, memory-inline, and constantFold fuzzing
// ============================================================================

/// Emit `PUSH0..PUSH8` encoding the lowest `width` bytes of `value` (big-endian).
fn appendInlinePush(out: *std.ArrayList(u8), allocator: std.mem.Allocator, width: u8, value: u64) !void {
    const w: u8 = width % 9; // 0..8
    if (w == 0) {
        try out.append(allocator, 0x5f); // PUSH0
        return;
    }
    try out.append(allocator, 0x5f + w);
    var shift_bytes: u8 = w;
    while (shift_bytes > 0) {
        shift_bytes -= 1;
        const shift_bits: u6 = @intCast(shift_bytes * 8);
        try out.append(allocator, @truncate(value >> shift_bits));
    }
}

/// Select an inline memory offset spanning word boundaries, `u32::MAX - 32..u32::MAX`, and `u64::MAX`.
fn selectMemoryOffset(sel: u8, imm: u8) struct { width: u8, offset: u64 } {
    return switch (sel % 16) {
        0 => .{ .width = 0, .offset = 0 },
        1 => .{ .width = 1, .offset = 1 },
        2 => .{ .width = 1, .offset = 31 },
        3 => .{ .width = 1, .offset = 32 },
        4 => .{ .width = 1, .offset = 33 },
        5 => .{ .width = 1, .offset = 63 },
        6 => .{ .width = 1, .offset = 64 },
        7 => .{ .width = 2, .offset = 96 + @as(u64, imm & 0x3f) },
        8 => .{ .width = 4, .offset = std.math.maxInt(u32) - 32 },
        9 => .{ .width = 4, .offset = std.math.maxInt(u32) - 31 },
        10 => .{ .width = 4, .offset = std.math.maxInt(u32) - 1 },
        11 => .{ .width = 4, .offset = std.math.maxInt(u32) },
        12 => .{ .width = 5, .offset = @as(u64, std.math.maxInt(u32)) + 1 },
        13 => .{ .width = 8, .offset = std.math.maxInt(u64) - 32 },
        14 => .{ .width = 8, .offset = std.math.maxInt(u64) },
        else => .{ .width = 1 + (imm % 8), .offset = @as(u64, imm) & 0x7f },
    };
}

/// Push one of `{0, 1, maxInt(u256), DUP1}` onto the stack as a branch condition.
fn appendCondition(out: *std.ArrayList(u8), allocator: std.mem.Allocator, kind: u8) !void {
    switch (kind % 4) {
        0 => try out.append(allocator, 0x5f), // 0
        1 => try out.appendSlice(allocator, &.{ 0x60, 0x01 }), // 1
        2 => { // maxInt(u256)
            try out.append(allocator, 0x7f);
            try out.appendNTimes(allocator, 0xff, 32);
        },
        else => try out.append(allocator, 0x80), // DUP1 (accumulator)
    }
}

/// Append one extended control-flow, memory-inline, single-limb arithmetic/bitwise,
/// PUSH_ADD_DUP1_INLINE, or SHL+SUB constant-fold gadget.
/// Leaves the accumulator on top of the stack (unless it halts).
fn appendExtendedGadget(out: *std.ArrayList(u8), allocator: std.mem.Allocator, sel: u8, imm: u8, extra: u8) !void {
    const arith_ops = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x16, 0x17, 0x18 };
    const start = out.items.len;
    switch (sel % 10) {
        0 => { // PUSH_MLOAD_INLINE (0xE8) across PUSH0..PUSH8 and boundary offsets
            const mo = selectMemoryOffset(imm, extra);
            try appendInlinePush(out, allocator, mo.width, mo.offset);
            try out.appendSlice(allocator, &.{ 0x51, 0x18 }); // MLOAD; XOR into acc
        },
        1 => { // PUSH_MSTORE_INLINE (0xE9) across PUSH0..PUSH8 and boundary offsets
            const mo = selectMemoryOffset(imm, extra);
            try out.append(allocator, 0x80); // DUP1
            try appendInlinePush(out, allocator, mo.width, mo.offset);
            try out.append(allocator, 0x52); // MSTORE
        },
        2 => { // PUSH_MSTORE8_INLINE (0xBB) across PUSH0..PUSH8 and boundary offsets
            const mo = selectMemoryOffset(imm, extra);
            try out.append(allocator, 0x80); // DUP1
            try appendInlinePush(out, allocator, mo.width, mo.offset);
            try out.append(allocator, 0x53); // MSTORE8
        },
        3 => { // ISZERO_JUMPI (0xC3) with cond in {0, 1, maxInt(u256), acc} and valid/invalid/push-data targets
            try appendCondition(out, allocator, imm);
            const cond_end = out.items.len;
            // Emit: ISZERO; PUSH2 target; JUMPI; PUSH2 0x5b5b; POP; JUMPDEST
            // Fallthrough starts at cond_end + 5 (BLOCK_BEGIN), PUSH2 immediate bytes at cond_end + 6..7 (0x5b),
            // valid JUMPDEST at cond_end + 9.
            const target: usize = switch (extra % 4) {
                0, 1 => cond_end + 9, // valid JUMPDEST
                2 => cond_end + 5, // invalid: lands on PUSH2 opcode
                else => cond_end + 6, // invalid: lands on 0x5b byte inside PUSH2 immediate
            };
            try out.append(allocator, 0x15); // ISZERO
            try appendPush2(out, allocator, target);
            try out.appendSlice(allocator, &.{ 0x57, 0x61, 0x5b, 0x5b, 0x50, 0x5b });
        },
        4 => { // Single-limb PUSH0..PUSH8 + ADD/SUB/MUL/DIV/AND/OR/XOR (including push_mul_inline fast & slow paths)
            const op = arith_ops[imm % arith_ops.len];
            // Half the time mask accumulator to u64 so (t1|t2|t3)==0 fast path triggers in push_mul_inline.
            if ((extra & 1) == 0) {
                try appendInlinePush(out, allocator, 8, std.math.maxInt(u64));
                try out.append(allocator, 0x16); // AND
            }
            const width: u8 = (imm / 7) % 9;
            const val: u64 = switch (extra & 0x0e) {
                0x00 => 0,
                0x02 => 1,
                0x04 => std.math.maxInt(u64),
                0x06 => 0x8000_0000_0000_0000,
                else => (@as(u64, imm) << 56) | (@as(u64, extra) << 24) | @as(u64, imm ^ extra),
            };
            try appendInlinePush(out, allocator, width, val);
            try out.append(allocator, op);
        },
        5 => { // PUSH_ADD_DUP1_INLINE (0xCB): wraparound +% and stack-height boundary
            const width: u8 = imm % 9;
            const val: u64 = if ((extra & 1) == 0) std.math.maxInt(u64) else (@as(u64, extra) *% 0x0101_0101_0101_0101);
            // Force accumulator near maxInt(u256) half the time to trigger +% overflow wrap.
            if ((extra & 2) != 0) {
                try out.append(allocator, 0x19); // NOT
            }
            try appendInlinePush(out, allocator, width, val);
            try out.appendSlice(allocator, &.{ 0x01, 0x80, 0x18 }); // ADD; DUP1; XOR (keeps net stack 0)
            // Occasionally stress stack-height boundary via a small burst of PUSH_ADD_DUP1_INLINE.
            if ((extra & 0x1c) == 0x1c) {
                const reps: usize = 8 + (imm % 16);
                for (0..reps) |_| {
                    try out.appendSlice(allocator, &.{ 0x60, 0x01, 0x01, 0x80 });
                }
                for (0..reps) |_| {
                    try out.append(allocator, 0x50); // POP
                }
            }
        },
        6 => { // JUMP_TO_STATIC_LOCATION (0xBD) + INVALID_JUMP_TARGET (0xCF)
            // PUSH2 target; JUMP; PUSH1 0x5b; POP; JUMPDEST
            // valid JUMPDEST is at start + 7; invalid PUSH1 data byte 0x5b is at start + 5.
            const target: usize = switch (imm % 4) {
                0, 1, 2 => start + 7, // valid static jump
                else => start + 5, // INVALID_JUMP_TARGET into PUSH1 immediate 0x5b
            };
            try appendPush2(out, allocator, target);
            try out.appendSlice(allocator, &.{ 0x56, 0x60, 0x5b, 0x50, 0x5b });
        },
        7 => { // JUMPI_TO_STATIC_LOCATION (0xBE) + BLOCK_BEGIN (0xCE) + INVALID_JUMP_TARGET (0xCF)
            try appendCondition(out, allocator, imm);
            const cond_end = out.items.len;
            // PUSH2 target; JUMPI; <BLOCK_BEGIN: PUSH1 imm; ADD; PUSH1 0x5b; POP>; JUMPDEST
            // Fallthrough block begins at cond_end + 4; PUSH1 0x5b immediate at cond_end + 8; JUMPDEST at cond_end + 10.
            const target: usize = switch (extra % 4) {
                0, 1 => cond_end + 10, // valid JUMPDEST
                2 => cond_end + 4, // invalid: lands on fallthrough PUSH1
                else => cond_end + 8, // invalid: lands on 0x5b immediate
            };
            try appendPush2(out, allocator, target);
            try out.appendSlice(allocator, &.{ 0x57, 0x60, imm, 0x01, 0x60, 0x5b, 0x50, 0x5b });
        },
        8 => { // 8-byte constantFold (PUSH1 a; PUSH1 b; PUSH1 s; SHL; SUB) + jump into folded span
            const a: u8 = if ((extra & 1) != 0) 0x5b else imm;
            const b: u8 = if ((extra & 2) != 0) 0x5b else extra;
            const s: u8 = if ((extra & 4) != 0) 0x5b else (imm ^ extra);
            const fold_start = out.items.len;
            try out.appendSlice(allocator, &.{ 0x60, a, 0x60, b, 0x60, s, 0x1b, 0x03, 0x18 }); // XOR result into acc
            if ((extra & 0x18) == 0x18) {
                // Conditional jump targeting inside the 8-byte folded span (offset 1..7)
                const inner_offset: usize = 1 + (imm % 7);
                try appendCondition(out, allocator, extra >> 5);
                try appendPush2(out, allocator, fold_start + inner_offset);
                try out.append(allocator, 0x57); // JUMPI
            }
        },
        else => { // Stack-overflow boundary check for PUSH_ADD_DUP1_INLINE when stack is deep
            const push_count: usize = if (imm == 0xff) 1024 else 4;
            for (0..push_count) |_| {
                try out.appendSlice(allocator, &.{ 0x60, 0x01, 0x01, 0x80 });
            }
            for (0..push_count) |_| {
                try out.append(allocator, 0x50);
            }
        },
    }
}

const ConstantFoldBlock = struct { start: u16, end: u16 };
const ConstantFoldInfo = struct {
    fusion_type: enum { constant_fold, iszero_jumpi },
    original_length: u16,
    folded_value: u256 = 0,
};

/// Verify `bytecode_analyze.bytecodeAnalyze` invariants on `code`:
/// every 8-byte `SHL+SUB` constant fold matches `(@as(u256, b) << s) -% a`,
/// and no JUMPDEST is ever recorded inside PUSH immediate bytes.
fn verifyBytecodeAnalyzeInvariants(allocator: std.mem.Allocator, code: []const u8) !void {
    if (code.len > std.math.maxInt(u16)) return;
    var analysis = try evm.bytecode_analyze.bytecodeAnalyze(u16, ConstantFoldBlock, ConstantFoldInfo, allocator, code);
    defer analysis.deinit(allocator);

    // Build ground-truth JUMPDEST map by walking instructions linearly.
    const is_jd = try allocator.alloc(bool, code.len);
    defer allocator.free(is_jd);
    @memset(is_jd, false);
    var pc: usize = 0;
    while (pc < code.len) {
        const op = code[pc];
        if (op == 0x5b) {
            is_jd[pc] = true;
            pc += 1;
        } else if (op >= 0x60 and op <= 0x7f) {
            pc = @min(pc + 2 + @as(usize, op - 0x60), code.len);
        } else {
            pc += 1;
        }
    }

    // Every reported JUMPDEST must be a true JUMPDEST (never inside PUSH data or folded PUSH immediates).
    for (analysis.jumpdests) |jd| {
        try std.testing.expect(jd < code.len);
        try std.testing.expect(is_jd[jd]);
    }

    // Every reported constant_fold must match EVM semantics.
    var it = analysis.advanced_fusions.iterator();
    while (it.next()) |entry| {
        const start: usize = entry.key_ptr.*;
        const info = entry.value_ptr.*;
        if (info.fusion_type == .constant_fold) {
            try std.testing.expect(start + info.original_length <= code.len);
            const a: u256 = code[start + 1];
            const b: u256 = code[start + 3];
            if (info.original_length == 8) {
                try std.testing.expectEqual(@as(u8, 0x60), code[start + 4]);
                try std.testing.expectEqual(@as(u8, 0x1b), code[start + 6]);
                try std.testing.expectEqual(@as(u8, 0x03), code[start + 7]);
                const shift: u8 = code[start + 5];
                const expected: u256 = (b << shift) -% a;
                try std.testing.expectEqual(expected, info.folded_value);
            } else {
                try std.testing.expectEqual(@as(u16, 5), info.original_length);
                const expected: u256 = switch (code[start + 4]) {
                    0x01 => a +% b,
                    0x03 => b -% a,
                    0x02 => a *% b,
                    else => unreachable,
                };
                try std.testing.expectEqual(expected, info.folded_value);
            }
        }
    }
}

/// Focused differential fuzzer for memory-inline fusions (`PUSH_MLOAD_INLINE`,
/// `PUSH_MSTORE_INLINE`, `PUSH_MSTORE8_INLINE`), control-flow fusions (`ISZERO_JUMPI`,
/// `JUMP_TO_STATIC_LOCATION`, `JUMPI_TO_STATIC_LOCATION`, `BLOCK_BEGIN`, `INVALID_JUMP_TARGET`),
/// single-limb `PUSH_*_INLINE` arithmetic/bitwise fusions, `PUSH_ADD_DUP1_INLINE`,
/// and `bytecode_analyze.constantFold` 8-byte `SHL+SUB` folds.
pub fn fuzzControlFlowAndMemoryFusions(_: void, input: []const u8) anyerror!void {
    if (input.len < 5) return;
    const allocator = fuzz_alloc.get();

    const gas: u64 = switch (input[0] % 6) {
        0 => 21_550,
        1 => 21_700,
        2 => 22_000,
        3 => 25_000,
        4 => 100_000,
        else => 3_000_000,
    };
    var calldata: [32]u8 = @splat(0);
    const word = input[2..@min(input.len, 34)];
    @memcpy(calldata[0..word.len], word);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, &.{ 0x60, 0x00, 0x35 }); // PUSH1 0; CALLDATALOAD

    const body = input[@min(input.len, 34)..];
    var idx: usize = 0;
    while (idx + 2 < body.len and out.items.len < 1200) : (idx += 3) {
        try appendExtendedGadget(&out, allocator, body[idx], body[idx + 1], body[idx + 2]);
    }
    try out.appendSlice(allocator, &.{ 0x60, 0x40, 0x52, 0x60, 0x60, 0x5f, 0xf3 });

    try verifyBytecodeAnalyzeInvariants(allocator, out.items);

    switch (input[1] % 4) {
        0, 1 => {
            const plain = try runOn(CancunPlain, allocator, out.items, &calldata, gas);
            try expectSameOutcome(plain, try runOn(CancunFused, allocator, out.items, &calldata, gas));
            const traced = try runOn(CancunTraced, allocator, out.items, &calldata, gas);
            try expectSameOutcome(plain, traced);
            try std.testing.expectEqual(@as(u64, 0), traced.failed_checks);
        },
        2 => {
            const plain = try runOn(LondonPlain, allocator, out.items, &calldata, gas);
            try expectSameOutcome(plain, try runOn(LondonFused, allocator, out.items, &calldata, gas));
        },
        else => {
            const plain = try runOn(ByzantiumPlain, allocator, out.items, &calldata, gas);
            try expectSameOutcome(plain, try runOn(ByzantiumFused, allocator, out.items, &calldata, gas));
        },
    }
}

/// Combined entry point that dispatches to both the original superinstruction generator
/// and the extended control-flow / memory / constant-fold fusion generator.
pub fn fuzzAllSyntheticFusions(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    if ((input[0] & 1) == 0) {
        try fuzzSuperinstructions({}, input[1..]);
    } else {
        try fuzzControlFlowAndMemoryFusions({}, input[1..]);
    }
}

const extended_fusion_corpus: []const []const u8 = &.{
    // PUSH_MLOAD_INLINE / PUSH_MSTORE_INLINE / PUSH_MSTORE8_INLINE across word boundaries, u32::MAX, u64::MAX
    seed(5, 0, 0xaa, &.{ 0, 0, 0, 1, 2, 0, 2, 3, 0, 0, 4, 0, 1, 5, 0, 2, 6, 0 }),
    seed(5, 0, 0xbb, &.{ 0, 8, 0 }), // u32::MAX - 32 MLOAD
    seed(5, 0, 0xbb, &.{ 1, 9, 0 }), // u32::MAX - 31 MSTORE
    seed(5, 0, 0xbb, &.{ 2, 11, 0 }), // u32::MAX MSTORE8
    seed(5, 0, 0xbb, &.{ 0, 14, 0 }), // u64::MAX MLOAD
    seed(5, 0, 0xbb, &.{ 1, 14, 0 }), // u64::MAX MSTORE
    // ISZERO_JUMPI with cond in {0, 1, maxInt(u256)} and valid/invalid/push-data targets
    seed(5, 0, 0x00, &.{ 3, 0, 0, 3, 1, 0, 3, 2, 0, 3, 3, 0 }),
    seed(5, 0, 0xff, &.{ 3, 0, 2 }), // taken jump to invalid PUSH2
    seed(5, 0, 0xff, &.{ 3, 0, 3 }), // taken jump to 0x5b inside PUSH2 immediate
    seed(5, 0, 0xff, &.{ 3, 1, 3, 3, 2, 3 }), // not-taken jump to invalid target -> continues
    // Single-limb PUSH_*_INLINE arithmetic & bitwise including push_mul_inline fast & slow paths
    seed(5, 0, 0x55, &.{ 4, 0, 0, 4, 1, 0, 4, 1, 1, 4, 2, 4, 4, 3, 2, 4, 4, 6, 4, 5, 8, 4, 6, 10 }),
    seed(5, 0, 0xff, &.{ 4, 8, 0, 4, 8, 1, 4, 15, 4, 4, 22, 6 }), // PUSH_MUL_INLINE fast (u64) & slow (u256)
    // PUSH_ADD_DUP1_INLINE wraparound and stack-height boundary
    seed(5, 0, 0xff, &.{ 5, 1, 2, 5, 8, 3, 5, 4, 0x1c }),
    seed(5, 0, 0x01, &.{ 9, 0xff, 0 }), // stack overflow via PUSH_ADD_DUP1_INLINE
    // JUMP_TO_STATIC_LOCATION, JUMPI_TO_STATIC_LOCATION, BLOCK_BEGIN, INVALID_JUMP_TARGET
    seed(5, 0, 0x12, &.{ 6, 0, 0, 7, 0, 0, 7, 1, 0, 7, 2, 0 }),
    seed(5, 0, 0x12, &.{ 6, 3, 0 }), // static jump to invalid 0x5b immediate
    seed(5, 0, 0x12, &.{ 7, 1, 3 }), // taken static jumpi to invalid 0x5b immediate
    seed(5, 0, 0x12, &.{ 7, 0, 3 }), // not-taken static jumpi -> BLOCK_BEGIN
    // 8-byte SHL+SUB constantFold + jumps into folded span
    seed(5, 0, 0x33, &.{ 8, 0x01, 0x02, 8, 0xff, 0x07, 8, 0x5b, 0x1f }),
    seed(5, 0, 0x33, &.{ 8, 0x02, 0x3b }), // jump into folded span taken
    seed(2, 0, 0x77, &.{ 0, 3, 0, 3, 0, 0, 4, 1, 0, 5, 2, 2, 7, 1, 0, 8, 0x10, 0x05 }),
    seed(5, 2, 0x44, &.{ 0, 0, 0, 4, 0, 0, 8, 0x05, 0x03 }), // London fork
    seed(5, 3, 0x44, &.{ 3, 1, 0, 6, 0, 0, 8, 0x05, 0x03 }), // Byzantium fork
};

test "fuzz control-flow, memory-inline, single-limb, and constant-fold fusions" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzControlFlowAndMemoryFusions), .{ .corpus = extended_fusion_corpus });
}

fn prefixedSeed(comptime prefix: u8, comptime gas_bucket: u8, comptime fork: u8, comptime word_byte: u8, comptime gadgets: []const u8) []const u8 {
    const head = [_]u8{ prefix, gas_bucket, fork } ++ @as([32]u8, @splat(word_byte));
    return &(head ++ gadgets[0..gadgets.len].*);
}

test "fuzz all synthetic fusions combined" {
    const combined_corpus: []const []const u8 = &.{
        prefixedSeed(0, 5, 0, 0xff, &.{ 0, 0, 1, 4, 7, 1, 37, 0x21, 38, 0x22, 43, 0x15 }),
        prefixedSeed(1, 5, 0, 0xaa, &.{ 0, 3, 0, 3, 0, 0, 4, 1, 0, 5, 1, 2, 7, 0, 0, 8, 0x04, 0x05 }),
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzAllSyntheticFusions), .{ .corpus = combined_corpus });
}

test "superinstruction_fuzz: deterministic seeded differential fuzz of all 7 DUP_*_REPEAT ops across depths 1..16" {
    const allocator = std.testing.allocator;
    const seed_value: u64 = 0xD0B2_ADD5_1215_2026;
    var prng = std.Random.DefaultPrng.init(seed_value);
    const rng = prng.random();
    const ops = [_]u8{ 0x01, 0x02, 0x03, 0x16, 0x17, 0x18, 0x90 };

    for (0..250) |_| {
        var code = std.ArrayList(u8).empty;
        defer code.deinit(allocator);
        // Push 16 distinct 256-bit stack items derived from calldata + pseudo-random constants.
        var calldata: [64]u8 = undefined;
        rng.bytes(&calldata);
        try code.appendSlice(allocator, &.{ 0x60, 0x20, 0x35 }); // item 16 = calldata[32..64]
        for (0..14) |_| {
            try code.append(allocator, 0x67); // PUSH8 random
            var imm8: [8]u8 = undefined;
            rng.bytes(&imm8);
            try code.appendSlice(allocator, &imm8);
        }
        try code.appendSlice(allocator, &.{ 0x5F, 0x35 }); // item 1 (tos) = calldata[0..32]

        const segments = rng.intRangeAtMost(usize, 1, 4);
        for (0..segments) |seg| {
            if (seg > 0 and rng.boolean()) try code.append(allocator, 0x5B); // real JUMPDEST boundary
            const op = ops[rng.uintLessThan(usize, ops.len)];
            const dup_n = rng.intRangeAtMost(u8, 1, 16);
            const dup_op: u8 = 0x7F + dup_n;
            const count: usize = switch (rng.uintLessThan(u8, 5)) {
                0 => 1,
                1 => rng.intRangeAtMost(usize, 2, 10),
                2 => rng.intRangeAtMost(usize, 15, 25),
                3 => rng.intRangeAtMost(usize, 60, 140),
                else => rng.intRangeAtMost(usize, 250, 270),
            };
            for (0..count) |_| {
                if (op == 0x90) {
                    try code.appendSlice(allocator, &.{ dup_op, 0x90, 0x03 });
                } else {
                    try code.appendSlice(allocator, &.{ dup_op, op });
                }
            }
        }
        try code.appendSlice(allocator, &.{ 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 });

        const gas: u64 = switch (rng.uintLessThan(u8, 4)) {
            0 => 22_000 + rng.uintLessThan(u64, 4_000), // tight OOG
            else => 1_000_000,
        };
        const plain = try runOn(CancunPlain, allocator, code.items, &calldata, gas);
        const Scheduled = evm.Evm(.{ .enable_cold_tier0 = false, .fusion_profile = .all, .eips = .{ .hardfork = .CANCUN } });
        const fused = try runOn(Scheduled, allocator, code.items, &calldata, gas);
        const traced = try runOn(CancunTraced, allocator, code.items, &calldata, gas);
        try expectSameOutcome(plain, fused);
        try expectSameOutcome(plain, traced);
        try std.testing.expectEqual(@as(u64, 0), traced.failed_checks);
    }
}
