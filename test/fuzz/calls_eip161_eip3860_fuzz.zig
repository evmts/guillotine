//! Multi-Contract CALL/DELEGATECALL/STATICCALL Cold-Warm OOG, EIP-161 Empty-Account Pruning,
//! RIPEMD-160 Revert Exemption, and EIP-3860 Initcode Cap Differential Fuzzer.
//!
//! Verifies bit-for-bit parity across:
//! - Tier 0 cold interpreter (`enable_cold_tier0 = true, enable_fusion = true`)
//! - Tier 1 fused dispatch (`enable_cold_tier0 = false, enable_fusion = true`)
//! - Tier 1 unfused dispatch (`enable_cold_tier0 = false, enable_fusion = false`)
//! - Reference interpreter (`MinimalEvm`)
//! including `success`, `gas_left`, `output`, and post-execution `Database.get_state_root()` across Guillotine tiers.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const fuzz_alloc = @import("fuzz_alloc.zig");

const Address = primitives.Address.Address;
const Database = evm.Database;
const Account = evm.Account;
const BlockInfo = evm.BlockInfo;
const TransactionContext = evm.TransactionContext;

const CALLER = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x11} };
const CONTRACT_A = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x22} };
const CONTRACT_B = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x33} };
const EMPTY_TARGET = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x44} };
const RIPEMD_ADDR = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x03} };

const Tier0Vm = evm.Evm(.{ .enable_cold_tier0 = true, .enable_fusion = true, .eips = .{ .hardfork = .OSAKA } });
const Tier1FusedVm = evm.Evm(.{ .enable_cold_tier0 = false, .enable_fusion = true, .eips = .{ .hardfork = .OSAKA } });
const Tier1UnfusedVm = evm.Evm(.{ .enable_cold_tier0 = false, .enable_fusion = false, .eips = .{ .hardfork = .OSAKA } });

const Outcome = struct {
    success: bool,
    gas_left: u64,
    output: []u8,
    state_root: [32]u8,

    fn deinit(self: *Outcome, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }
};

fn runTier(
    comptime Vm: type,
    allocator: std.mem.Allocator,
    code_a: []const u8,
    code_b: []const u8,
    gas_limit: u64,
    pre_create_empty: bool,
) !Outcome {
    var db = Database.init(allocator);
    defer db.deinit();

    try db.set_account(CALLER.bytes, .{ .balance = 10_000_000_000, .nonce = 1, .code_hash = @splat(0), .storage_root = @splat(0) });
    const hash_a = try db.set_code(code_a);
    try db.set_account(CONTRACT_A.bytes, .{ .balance = 10_000, .nonce = 1, .code_hash = hash_a, .storage_root = @splat(0) });
    const hash_b = try db.set_code(code_b);
    try db.set_account(CONTRACT_B.bytes, .{ .balance = 5_000, .nonce = 1, .code_hash = hash_b, .storage_root = @splat(0) });
    if (pre_create_empty) {
        try db.set_account(EMPTY_TARGET.bytes, Account.zero());
    }

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 24_000_000,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = Address.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @splat(0),
        .blob_base_fee = 1,
    };
    const tx_ctx = TransactionContext{
        .gas_limit = gas_limit,
        .coinbase = Address.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var vm = try Vm.init(allocator, &db, block_info, tx_ctx, 0, CALLER);
    defer vm.deinit();

    var res = vm.call(.{ .call = .{
        .caller = CALLER,
        .to = CONTRACT_A,
        .value = 0,
        .input = &.{},
        .gas = gas_limit,
    } });
    defer res.deinit(allocator);

    return .{
        .success = res.success,
        .gas_left = res.gas_left,
        .output = try allocator.dupe(u8, res.output),
        .state_root = try db.get_state_root(),
    };
}

pub fn fuzzCallsEip161AndEip3860(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    const allocator = fuzz_alloc.get();

    const mode = input[0] % 4;
    const sub_gas: u16 = 500 + (@as(u16, input[1]) * 128);
    const gas_limit: u64 = 24_000 + (@as(u64, input[2]) * 2_048);
    const call_val: u8 = if ((input[3] & 1) == 0) 0 else (input[3] & 0x0f);
    const pre_create_empty = (input[3] & 2) != 0;
    const child_reverts = (input[3] & 4) != 0;

    var code_a = std.ArrayList(u8).empty;
    defer code_a.deinit(allocator);
    var code_b = std.ArrayList(u8).empty;
    defer code_b.deinit(allocator);

    // Callee B: touches storage slot 0, optionally calls RIPEMD-160 (0x03) with 0 value, then RETURN or REVERT.
    try code_b.appendSlice(allocator, &.{ 0x60, input[4], 0x5f, 0x55 }); // SSTORE(0, input[4])
    if ((input[3] & 8) != 0) {
        // CALL(gas=2000, addr=0x03, val=0, 0, 0, 0, 32)
        try code_b.appendSlice(allocator, &.{ 0x60, 0x20, 0x5f, 0x5f, 0x5f, 0x5f, 0x60, 0x03, 0x61, 0x07, 0xd0, 0xf1, 0x50 });
    }
    try code_b.appendSlice(allocator, &.{ 0x60, input[5], 0x5f, 0x52, 0x60, 0x20, 0x5f, if (child_reverts) @as(u8, 0xfd) else @as(u8, 0xf3) });

    switch (mode) {
        0 => {
            // Cold -> Warm repeated CALL / DELEGATECALL / STATICCALL to CONTRACT_B with varying gas budgets.
            const op: u8 = switch (input[4] % 3) {
                0 => 0xf1,
                1 => 0xf4,
                else => 0xfa,
            };
            for (0..2) |_| {
                try code_a.appendSlice(allocator, &.{ 0x60, 0x20, 0x5f, 0x5f, 0x5f });
                if (op == 0xf1) try code_a.appendSlice(allocator, &.{ 0x60, call_val });
                try code_a.appendSlice(allocator, &.{ 0x60, 0x33 }); // CONTRACT_B
                try code_a.appendSlice(allocator, &.{ 0x61, @intCast(sub_gas >> 8), @intCast(sub_gas & 0xff), op });
                try code_a.append(allocator, 0x50); // POP
            }
            // Return CONTRACT_A slot 0 + RETURNDATASIZE.
            try code_a.appendSlice(allocator, &.{ 0x5f, 0x54, 0x3d, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 });
        },
        1 => {
            // EIP-161 empty-account touch via 0-value CALL to EMPTY_TARGET + RIPEMD-160 (0x03) inside nested call that may revert.
            const target_byte: u8 = if ((input[4] & 1) == 0) EMPTY_TARGET.bytes[19] else RIPEMD_ADDR.bytes[19];
            try code_a.appendSlice(allocator, &.{
                0x60, 0x20,        0x5f, 0x5f,                   0x5f,                                                      0x60, call_val,
                0x60, target_byte, 0x61, @intCast(sub_gas >> 8), @intCast(sub_gas & 0xff),                                  0xf1, 0x5f,
                0x52, 0x60,        0x20, 0x5f,                   if ((input[4] & 2) != 0) @as(u8, 0xfd) else @as(u8, 0xf3),
            });
        },
        2 => {
            // EIP-3860 initcode cap boundary: 49150, 49151, 49152, 49153, 49154 on CREATE / CREATE2.
            const size: u16 = 49150 + @as(u16, input[4] % 5);
            const is_create2 = (input[5] & 1) != 0;
            if (is_create2) try code_a.appendSlice(allocator, &.{ 0x60, input[5] }); // salt
            try code_a.appendSlice(allocator, &.{
                0x61, @intCast(size >> 8), @intCast(size & 0xff),
                0x5f, // offset 0
                0x5f, // value 0
                if (is_create2) @as(u8, 0xf5) else @as(u8, 0xf0),
                0x5f,
                0x52,
                0x60,
                0x20,
                0x5f,
                0xf3,
            });
        },
        else => {
            // STATICCALL into CONTRACT_B attempting SSTORE + CALL with value (WriteProtection precedence).
            try code_a.appendSlice(allocator, &.{
                0x60, 0x20, 0x5f, 0x5f,                   0x5f,
                0x60, 0x33, 0x61, @intCast(sub_gas >> 8), @intCast(sub_gas & 0xff),
                0xfa, 0x5f, 0x52, 0x60,                   0x20,
                0x5f, 0xf3,
            });
        },
    }

    var o_t0 = try runTier(Tier0Vm, allocator, code_a.items, code_b.items, gas_limit, pre_create_empty);
    defer o_t0.deinit(allocator);
    var o_t1f = try runTier(Tier1FusedVm, allocator, code_a.items, code_b.items, gas_limit, pre_create_empty);
    defer o_t1f.deinit(allocator);
    var o_t1u = try runTier(Tier1UnfusedVm, allocator, code_a.items, code_b.items, gas_limit, pre_create_empty);
    defer o_t1u.deinit(allocator);

    try std.testing.expectEqual(o_t1u.success, o_t0.success);
    try std.testing.expectEqual(o_t1u.gas_left, o_t0.gas_left);
    try std.testing.expectEqualSlices(u8, o_t1u.output, o_t0.output);
    try std.testing.expectEqualSlices(u8, &o_t1u.state_root, &o_t0.state_root);

    try std.testing.expectEqual(o_t1u.success, o_t1f.success);
    try std.testing.expectEqual(o_t1u.gas_left, o_t1f.gas_left);
    try std.testing.expectEqualSlices(u8, o_t1u.output, o_t1f.output);
    try std.testing.expectEqualSlices(u8, &o_t1u.state_root, &o_t1f.state_root);

    // Reference oracle: MinimalEvm
    const minimal = try evm.MinimalEvm.initPtr(allocator);
    defer minimal.deinitPtr(allocator);
    minimal.setHardfork(.OSAKA);
    minimal.setBlockchainContext(1, 24_000_000, 1_800_000_000, 0, 0, Address.ZERO_ADDRESS, 30_000_000, 7, 1);
    minimal.setTransactionContext(CALLER, 0);
    try minimal.setBalance(CALLER, 10_000_000_000);
    try minimal.setNonce(CALLER, 1);
    try minimal.setBalance(CONTRACT_A, 10_000);
    try minimal.setNonce(CONTRACT_A, 1);
    try minimal.setCode(CONTRACT_A, code_a.items);
    try minimal.setBalance(CONTRACT_B, 5_000);
    try minimal.setNonce(CONTRACT_B, 1);
    try minimal.setCode(CONTRACT_B, code_b.items);
    if (pre_create_empty) {
        try minimal.setBalance(EMPTY_TARGET, 0);
    }

    const mres = try minimal.execute(code_a.items, @intCast(gas_limit), CALLER, CONTRACT_A, 0, &.{});
    try std.testing.expectEqual(mres.success, o_t1u.success);
    try std.testing.expectEqual(mres.gas_left, o_t1u.gas_left);
    try std.testing.expectEqualSlices(u8, mres.output, o_t1u.output);
}

test "fuzz multi-contract CALL/DELEGATECALL/STATICCALL, EIP-161, RIPEMD-160, and EIP-3860" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzCallsEip161AndEip3860), .{
        .corpus = &.{
            &.{ 0, 80, 100, 0, 0, 0x42 },
            &.{ 0, 20, 100, 4, 1, 0x99 },
            &.{ 0, 80, 100, 8, 2, 0x77 },
            &.{ 1, 40, 100, 2, 0, 0x11 },
            &.{ 1, 40, 100, 1, 1, 0x22 },
            &.{ 2, 10, 200, 0, 2, 0 },
            &.{ 2, 10, 200, 0, 3, 1 },
            &.{ 3, 50, 100, 0, 0, 0xaa },
        },
    });
}
