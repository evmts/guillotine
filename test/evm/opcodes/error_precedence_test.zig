//! Spec error-precedence and hardfork-boundary differential tests:
//! - Stack underflow vs Out-of-Gas
//! - STATICCALL WriteProtection vs SSTORE 2300 gas sentry (EIP-2200)
//! - EIP-3860 49152-byte initcode cap on CREATE / CREATE2 (and STATICCALL precedence)
//! - RETURNDATACOPY out-of-bounds (incl. u256 overflow) vs memory-expansion OOG
//! - Osaka EIP-7823 (>1024B ModExp cap), EIP-7883 (ModExp 500 min gas), EIP-7951 (P256VERIFY)
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const common = @import("common.zig");

const caller_addr = common.default_caller;
const contract_addr = common.default_contract;
const target_addr = primitives.Address{ .bytes = [_]u8{0x30} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x03} };

fn runTwoContractDifferential(
    comptime fork: evm.Hardfork,
    allocator: std.mem.Allocator,
    main_code: []const u8,
    target_code: []const u8,
    gas: u64,
) !struct { success: bool, gas_left: u64, output_word: ?u256 } {
    const Engines = if (fork == .OSAKA)
        .{
            evm.Evm(.{ .eips = .{ .hardfork = .OSAKA }, .enable_cold_tier0 = true, .enable_fusion = true }),
            evm.Evm(.{ .eips = .{ .hardfork = .OSAKA }, .enable_cold_tier0 = false, .enable_fusion = true }),
            evm.Evm(.{ .eips = .{ .hardfork = .OSAKA }, .enable_cold_tier0 = false, .enable_fusion = false }),
        }
    else
        .{
            evm.Evm(.{ .eips = .{ .hardfork = fork }, .enable_fusion = true }),
            evm.Evm(.{ .eips = .{ .hardfork = fork }, .enable_fusion = false }),
        };

    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 24_000_000,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 60_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @as([32]u8, @splat(0)),
        .blob_base_fee = 1,
    };
    const tx_ctx = evm.TransactionContext{
        .gas_limit = gas,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var ref_success: bool = undefined;
    var ref_gas_left: u64 = undefined;
    var ref_word: ?u256 = null;

    inline for (Engines, 0..) |Engine, idx| {
        var db = evm.Database.init(allocator);
        defer db.deinit();
        const main_hash = try db.set_code(main_code);
        try db.set_account(contract_addr.bytes, .{
            .balance = 10_000,
            .nonce = 1,
            .code_hash = main_hash,
            .storage_root = @as([32]u8, @splat(0)),
        });
        if (target_code.len > 0) {
            const target_hash = try db.set_code(target_code);
            try db.set_account(target_addr.bytes, .{
                .balance = 0,
                .nonce = 1,
                .code_hash = target_hash,
                .storage_root = @as([32]u8, @splat(0)),
            });
        }
        try db.set_account(caller_addr.bytes, .{
            .balance = 1_000_000_000_000,
            .nonce = 0,
            .code_hash = @as([32]u8, @splat(0)),
            .storage_root = @as([32]u8, @splat(0)),
        });

        var vm = try Engine.init(allocator, &db, block_info, tx_ctx, 0, caller_addr);
        defer vm.deinit();
        var res = vm.call(.{ .call = .{
            .caller = caller_addr,
            .to = contract_addr,
            .value = 0,
            .input = &.{},
            .gas = gas,
        } });
        defer res.deinit(allocator);

        const word: ?u256 = if (res.output.len == 32) std.mem.readInt(u256, res.output[0..32], .big) else null;
        if (idx == 0) {
            ref_success = res.success;
            ref_gas_left = res.gas_left;
            ref_word = word;
        } else {
            try std.testing.expectEqual(ref_success, res.success);
            try std.testing.expectEqual(ref_gas_left, res.gas_left);
            try std.testing.expectEqual(ref_word, word);
        }
    }

    const minimal = try evm.MinimalEvm.initPtr(allocator);
    defer minimal.deinitPtr(allocator);
    minimal.setHardfork(fork);
    minimal.setBlockchainContext(1, 24_000_000, 1_800_000_000, 0, 0, primitives.ZERO_ADDRESS, 60_000_000, 7, 1);
    minimal.setTransactionContext(caller_addr, 0);
    try minimal.setBalance(caller_addr, 1_000_000_000_000);
    try minimal.setBalance(contract_addr, 10_000);
    try minimal.setNonce(contract_addr, 1);
    try minimal.setCode(contract_addr, main_code);
    if (target_code.len > 0) {
        try minimal.setNonce(target_addr, 1);
        try minimal.setCode(target_addr, target_code);
    }
    const mres = try minimal.execute(main_code, @intCast(gas), caller_addr, contract_addr, 0, &.{});
    try std.testing.expectEqual(mres.success, ref_success);
    try std.testing.expectEqual(mres.gas_left, ref_gas_left);
    const mword: ?u256 = if (mres.output.len == 32) std.mem.readInt(u256, mres.output[0..32], .big) else null;
    try std.testing.expectEqual(mword, ref_word);

    return .{ .success = ref_success, .gas_left = ref_gas_left, .output_word = ref_word };
}

test "error precedence: stack underflow vs out-of-gas matches across all 4 engines" {
    const allocator = std.testing.allocator;
    // Empty stack ADD with 0 execution gas (21_000 total) vs ample gas (22_000).
    for ([_]u64{ 21_000, 21_002, 22_000 }) |gas| {
        const out = try common.expectDifferential(allocator, &[_]u8{ 0x01, 0x00 }, .{
            .gas = gas,
            .expected_success = false,
        });
        try std.testing.expectEqual(@as(u64, 0), out.gas_left);
    }
    // Single-item stack SWAP1 underflow with exact/insufficient gas.
    for ([_]u64{ 21_003, 21_006 }) |gas| {
        const out = try common.expectDifferential(allocator, &[_]u8{ 0x5f, 0x90, 0x00 }, .{
            .gas = gas,
            .expected_success = false,
        });
        try std.testing.expectEqual(@as(u64, 0), out.gas_left);
    }
}

test "error precedence: EIP-2200 SSTORE 2300 gas sentry boundary and STATICCALL write protection" {
    const allocator = std.testing.allocator;
    // SSTORE(slot=0, val=0) no-op: PUSH0 (2) + PUSH0 (2) + SSTORE.
    // Remaining gas at SSTORE must be strictly > 2300 (EIP-2200):
    //   21_000 intrinsic + 4 (two PUSH0) + 2300 = 23_304 -> SSTORE sees 2300 -> MUST FAIL!
    //   21_000 intrinsic + 4 (two PUSH0) + 2301 = 23_305 -> SSTORE sees 2301 (cold slot costs 2200: 2100 cold + 100 noop) -> MUST SUCCEED!
    const sstore_noop = [_]u8{ 0x5f, 0x5f, 0x55, 0x00 };
    const fail_2300 = try common.expectDifferential(allocator, &sstore_noop, .{
        .gas = 21_000 + 4 + 2300,
        .expected_success = false,
    });
    try std.testing.expectEqual(@as(u64, 0), fail_2300.gas_left);

    const pass_2301 = try common.expectDifferential(allocator, &sstore_noop, .{
        .gas = 21_000 + 4 + 2301,
        .expected_success = true,
    });
    try std.testing.expectEqual(@as(u64, 101), pass_2301.gas_left);

    // STATICCALL to target executing SSTORE(0, 1) with ample gas must fail inside child (returns 0),
    // and STATICCALL to target executing SSTORE with empty stack must also fail (returns 0).
    const sstore_write = [_]u8{ 0x60, 0x01, 0x5f, 0x55, 0x00 };
    var caller_code = std.ArrayList(u8).empty;
    defer caller_code.deinit(allocator);
    // STATICCALL(gas=50_000, addr=target_addr, argsOff=0, argsSize=0, retOff=0, retSize=0)
    try caller_code.appendSlice(allocator, &[_]u8{ 0x5f, 0x5f, 0x5f, 0x5f });
    try caller_code.append(allocator, 0x73); // PUSH20
    try caller_code.appendSlice(allocator, &target_addr.bytes);
    try caller_code.appendSlice(allocator, &[_]u8{ 0x61, 0xc3, 0x50, 0xfa }); // PUSH2 50000; STATICCALL
    try common.appendReturnTop32(allocator, &caller_code);

    const static_res = try runTwoContractDifferential(.OSAKA, allocator, caller_code.items, &sstore_write, 200_000);
    try std.testing.expect(static_res.success);
    try std.testing.expectEqual(@as(?u256, 0), static_res.output_word);

    // Inside STATICCALL, SSTORE underflow with 50k gas also fails child identically across all 4 engines.
    const static_underflow = try runTwoContractDifferential(.OSAKA, allocator, caller_code.items, &[_]u8{0x55}, 200_000);
    try std.testing.expect(static_underflow.success);
    try std.testing.expectEqual(@as(?u256, 0), static_underflow.output_word);
}

test "error precedence: EIP-3860 49152-byte initcode cap on CREATE and CREATE2" {
    const allocator = std.testing.allocator;
    // Exact limit: size = 49152 (0xc000) -> succeeds (empty runtime deployed, non-zero address).
    // Over limit:  size = 49153 (0xc001) -> exceptional halt (0 gas left) before child executes.
    const create_ok = [_]u8{
        0x61, 0xc0, 0x00, // size = 49152
        0x5f, // offset = 0
        0x5f, // value = 0
        0xf0, // CREATE
        0x5f,
        0x52,
        0x60,
        0x20,
        0x5f,
        0xf3,
    };
    const res_ok = try common.expectDifferential(allocator, &create_ok, .{
        .gas = 500_000,
        .expected_success = true,
    });
    try std.testing.expect(res_ok.output_word.? != 0);

    const create_too_big = [_]u8{
        0x61, 0xc0, 0x01, // size = 49153 (> MAX_INITCODE_SIZE)
        0x5f, // offset = 0
        0x5f, // value = 0
        0xf0, // CREATE
        0x00,
    };
    const res_too_big = try common.expectDifferential(allocator, &create_too_big, .{
        .gas = 500_000,
        .expected_success = false,
    });
    try std.testing.expectEqual(@as(u64, 0), res_too_big.gas_left);

    const create2_too_big = [_]u8{
        0x5f, // salt = 0
        0x61, 0xc0, 0x01, // size = 49153
        0x5f, // offset = 0
        0x5f, // value = 0
        0xf5, // CREATE2
        0x00,
    };
    const res2_too_big = try common.expectDifferential(allocator, &create2_too_big, .{
        .gas = 500_000,
        .expected_success = false,
    });
    try std.testing.expectEqual(@as(u64, 0), res2_too_big.gas_left);
}

test "error precedence: RETURNDATACOPY out-of-bounds and u256 wraparound vs memory expansion" {
    const allocator = std.testing.allocator;
    // Case 1: offset = maxInt(u256), size = 1, destOffset = 0 -> wraparound OOB halt (0 gas left).
    const wrap_oob = [_]u8{
        0x60, 0x01, // size = 1
        0x7f, // offset = maxInt(u256)
    } ++ @as([32]u8, @splat(0xff)) ++ [_]u8{
        0x5f, // destOffset = 0
        0x3e, // RETURNDATACOPY
        0x00,
    };
    const out1 = try common.expectDifferential(allocator, &wrap_oob, .{
        .expected_success = false,
    });
    try std.testing.expectEqual(@as(u64, 0), out1.gas_left);

    // Case 2: size = 0 with offset = 0 on empty returndata MUST SUCCEED and NOT expand memory.
    const zero_copy = [_]u8{
        0x5f, 0x5f, 0x61, 0x10, 0x00, 0x3e, // size=0, offset=0, destOffset=4096, RETURNDATACOPY
        0x59, // MSIZE (must still be 0)
        0x5f,
        0x52,
        0x60,
        0x20,
        0x5f,
        0xf3,
    };
    _ = try common.expectDifferential(allocator, &zero_copy, .{
        .expected_success = true,
        .expected_word = 0,
    });

    // Case 3: size = 0 with offset = 1 on empty returndata -> OOB (1 + 0 > 0) MUST FAIL.
    const zero_copy_oob = [_]u8{
        0x5f, 0x60, 0x01, 0x5f, 0x3e, 0x00,
    };
    const out3 = try common.expectDifferential(allocator, &zero_copy_oob, .{
        .expected_success = false,
    });
    try std.testing.expectEqual(@as(u64, 0), out3.gas_left);
}

test "Osaka hardfork boundaries: EIP-7823 ModExp 1024B cap, EIP-7883 500 gas floor, EIP-7951 P256VERIFY" {
    const allocator = std.testing.allocator;

    // 1) EIP-7883: trivial ModExp(1^1 % 2 = 1) with call gas = 300:
    //    Prague (min gas 200) -> succeeds (returns 1).
    //    Osaka  (min gas 500) -> fails (returns 0).
    // Input at mem[0..99]: baseLen=1, expLen=1, modLen=1, base=1, exp=1, mod=2.
    const modexp_300gas = [_]u8{
        0x60, 0x01, 0x60, 0x00, 0x52, // mem[0..32] = 1 (baseLen)
        0x60, 0x01, 0x60, 0x20, 0x52, // mem[32..64] = 1 (expLen)
        0x60, 0x01, 0x60, 0x40, 0x52, // mem[64..96] = 1 (modLen)
        0x60, 0x01, 0x60, 0x60, 0x53, // mem[96] = 1 (base)
        0x60, 0x01, 0x60, 0x61, 0x53, // mem[97] = 1 (exp)
        0x60, 0x02, 0x60, 0x62, 0x53, // mem[98] = 2 (mod)
        0x60, 0x01, 0x60, 0x80, // retSize=1, retOff=128
        0x60, 0x63, 0x5f, // argsSize=99, argsOff=0
        0x60, 0x05, // precompile 0x05 (MODEXP)
        0x61, 0x01, 0x2c, // gas = 300
        0xfa, // STATICCALL
        0x5f,
        0x52,
        0x60,
        0x20,
        0x5f,
        0xf3,
    };
    const prague_300 = try runTwoContractDifferential(.PRAGUE, allocator, &modexp_300gas, &.{}, 200_000);
    try std.testing.expect(prague_300.success);
    try std.testing.expectEqual(@as(?u256, 1), prague_300.output_word);

    const osaka_300 = try runTwoContractDifferential(.OSAKA, allocator, &modexp_300gas, &.{}, 200_000);
    try std.testing.expect(osaka_300.success);
    try std.testing.expectEqual(@as(?u256, 0), osaka_300.output_word);

    // 2) EIP-7823: ModExp with baseLen = 1025 (0x0401) and ample gas:
    //    Prague -> accepted (returns 1).
    //    Osaka  -> rejected (>1024B cap, returns 0).
    const modexp_1025 = [_]u8{
        0x61, 0x04, 0x01, 0x60, 0x00, 0x52, // baseLen = 1025
        0x60, 0x01, 0x60, 0x20, 0x52, // expLen = 1
        0x60, 0x01, 0x60, 0x40, 0x52, // modLen = 1
        0x5f, 0x5f, // retSize=0, retOff=0
        0x60, 0x60, 0x5f, // argsSize=96 (zero-padded body), argsOff=0
        0x60, 0x05, // precompile 0x05 (MODEXP)
        0x62, 0x05, 0x00, 0x00, // gas = 327_680
        0xfa, // STATICCALL
        0x5f,
        0x52,
        0x60,
        0x20,
        0x5f,
        0xf3,
    };
    const prague_1025 = try runTwoContractDifferential(.PRAGUE, allocator, &modexp_1025, &.{}, 500_000);
    try std.testing.expect(prague_1025.success);
    try std.testing.expectEqual(@as(?u256, 1), prague_1025.output_word);

    const osaka_1025 = try runTwoContractDifferential(.OSAKA, allocator, &modexp_1025, &.{}, 500_000);
    try std.testing.expect(osaka_1025.success);
    try std.testing.expectEqual(@as(?u256, 0), osaka_1025.output_word);

    // 3) EIP-7951: P256VERIFY at 0x0100 with 160-byte all-zero input and 20_000 gas.
    //    Both Prague (empty account call) and Osaka (precompile invalid sig -> empty output, 6900 gas)
    //    must match MinimalEvm identically in gas_left!
    const p256_call = [_]u8{
        0x5f, 0x5f, // retSize=0, retOff=0
        0x60, 0xa0, 0x5f, // argsSize=160, argsOff=0
        0x61, 0x01, 0x00, // address 0x0100 (P256VERIFY)
        0x61, 0x4e, 0x20, // gas = 20_000
        0xfa, // STATICCALL
        0x5f,
        0x52,
        0x60,
        0x20,
        0x5f,
        0xf3,
    };
    const prague_p256 = try runTwoContractDifferential(.PRAGUE, allocator, &p256_call, &.{}, 200_000);
    const osaka_p256 = try runTwoContractDifferential(.OSAKA, allocator, &p256_call, &.{}, 200_000);
    try std.testing.expect(prague_p256.success);
    try std.testing.expect(osaka_p256.success);
    // Osaka charges 6900 gas for P256VERIFY + cold address access difference (precompile is pre-warmed vs cold empty account).
    try std.testing.expect(prague_p256.gas_left != osaka_p256.gas_left);
}
