//! HyperEVM host E2E tests for precompiles, MRB repricing, system calls, and profile parity.
//!
//! Split from `host.zig` to keep both files small. Owned by `src/chains_package.zig`.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");
const host_mod = @import("host.zig");

const hyper = evm.chains.hyperevm;
const HyperEvmHost = host_mod.HyperEvmHost;
const HlSpecId = hyper.HlSpecId;
const DualBlockKind = hyper.DualBlockKind;
const CoreState = hyper.CoreState;
const EvmProfile = host_common.EvmProfile;
const Block = host_common.Block;
const Address = primitives.Address;
const Database = evm.Database;

const testing = std.testing;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const ETHER: u256 = 1_000_000_000_000_000_000;
const GWEI: u64 = 1_000_000_000;
const MRB_BLOCK: u64 = hyper.hardforks.MAINNET.mrb;

fn seedEoa(db: *Database, addr: Address, balance: u256, nonce: u64) !void {
    try db.set_account(addr.bytes, .{
        .balance = balance,
        .nonce = nonce,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
}

fn seedContract(db: *Database, addr: Address, code: []const u8) !void {
    const hash = try db.set_code(code);
    try db.set_account(addr.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = hash,
        .storage_root = @splat(0),
    });
}

fn blockOf(kind: DualBlockKind, number: u64, base_fee: u64) Block {
    return .{
        .chain_id = 999,
        .number = number,
        .timestamp = 1_796_536_860,
        .gas_limit = kind.gasLimit(.mainnet, number),
        .coinbase = hyper.system_contracts.COINBASE,
        .base_fee = base_fee,
    };
}

const TEST_CORE = CoreState{
    .l1_block_number = 1_247_320_174,
    .perps = &.{.{
        .info = .{ .coin = "BTC", .margin_table_id = 56, .sz_decimals = 5, .max_leverage = 40, .only_isolated = false },
        .mark_px = 440_944,
        .oracle_px = 440_900,
        .default_leverage = 20,
    }},
};

/// STATICCALL oraclePx(0) at 0x807 with all gas; SSTORE(1, success); SSTORE(0, returned word).
const READ_ORACLE_CODE = [_]u8{
    0x60, 0x20, 0x60, 0x00, 0x60, 0x20, 0x60, 0x00, 0x61, 0x08, 0x07, 0x5a, 0xfa,
    0x60, 0x01, 0x55, 0x60, 0x00, 0x51, 0x60, 0x00, 0x55, 0x00,
};

test "E2E HyperEvm: read precompiles charge the live MRB gas formula and fail closed" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    try seedContract(&db, CONTRACT, &READ_ORACLE_CODE);
    const fee = host_common.Fee{ .dynamic = .{ .max_fee_per_gas = GWEI, .max_priority_fee_per_gas = 0 } };

    const Host = HyperEvmHost(.mainnet, .V2, .optimized);
    var host = try Host.init(testing.allocator, &db, blockOf(.small, MRB_BLOCK, GWEI / 10));
    defer host.deinit();
    host.setCoreState(&TEST_CORE);

    // Live mainnet: the cheapest successful `eth_call` gas to l1BlockNumber() is 23,056.
    const l1 = hyper.read_precompiles.ReadPrecompile.l1_block_number.address();
    var r_l1 = try host.execute(.{ .sender = SENDER, .to = l1, .nonce = 0, .gas_limit = 100_000, .fee = fee });
    defer r_l1.deinit(testing.allocator);
    try testing.expect(r_l1.success);
    try testing.expectEqual(@as(u64, 23_056), r_l1.gas_used);
    try testing.expectEqual(@as(u256, 1_247_320_174), std.mem.readInt(u256, r_l1.output[0..32], .big));

    // Live mainnet: markPx(0) needs 24,240 gas (21,000 + 128 calldata + 1,000 + 33 * 64).
    const perp_zero: [32]u8 = @splat(0);
    const mark = hyper.read_precompiles.ReadPrecompile.mark_px.address();
    var r_mark = try host.execute(.{
        .sender = SENDER,
        .to = mark,
        .nonce = 1,
        .gas_limit = 100_000,
        .fee = fee,
        .input = &perp_zero,
    });
    defer r_mark.deinit(testing.allocator);
    try testing.expect(r_mark.success);
    try testing.expectEqual(@as(u64, 24_240), r_mark.gas_used);
    try testing.expectEqual(@as(u256, 440_944), std.mem.readInt(u256, r_mark.output[0..32], .big));

    // An invalid asset fails and consumes all gas passed to the precompile frame.
    var perp_bad: [32]u8 = @splat(0);
    perp_bad[31] = 9;
    var r_bad = try host.execute(.{
        .sender = SENDER,
        .to = mark,
        .nonce = 2,
        .gas_limit = 100_000,
        .fee = fee,
        .input = &perp_bad,
    });
    defer r_bad.deinit(testing.allocator);
    try testing.expect(!r_bad.success);
    try testing.expectEqual(@as(u64, 100_000), r_bad.gas_used);

    // A contract reads the oracle price through STATICCALL; the precompile address is warm.
    var r_call = try host.execute(.{ .sender = SENDER, .to = CONTRACT, .nonce = 3, .gas_limit = 200_000, .fee = fee });
    defer r_call.deinit(testing.allocator);
    try testing.expect(r_call.success);
    try testing.expectEqual(@as(u256, 440_900), try db.get_storage(CONTRACT.bytes, 0));
    try testing.expectEqual(@as(u256, 1), try db.get_storage(CONTRACT.bytes, 1));

    // Detached HyperCore state: the read precompile burns all gas passed to its frame.
    host.setCoreState(null);
    var r_none = try host.execute(.{ .sender = SENDER, .to = CONTRACT, .nonce = 4, .gas_limit = 200_000, .fee = fee });
    defer r_none.deinit(testing.allocator);
    // The failed STATICCALL keeps 63/64 of the gas, so the following SSTORE runs out of gas.
    try testing.expect(!r_none.success);
    try testing.expectEqual(@as(u64, 200_000), r_none.gas_used);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(CONTRACT.bytes, 1));
}

test "E2E HyperEvm: MRB reprices ECRECOVER and read precompiles between V1 and V2" {
    const ecrecover = Address.fromU256(0x01);
    const zeros: [128]u8 = @splat(0);
    const perp_zero: [32]u8 = @splat(0);
    const oracle = hyper.read_precompiles.ReadPrecompile.oracle_px.address();
    const fee = host_common.Fee{ .dynamic = .{ .max_fee_per_gas = GWEI, .max_priority_fee_per_gas = 0 } };
    var gas: [2][2]u64 = undefined;

    inline for (.{ HlSpecId.V1, HlSpecId.V2 }, 0..) |hl_spec, i| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 10 * ETHER, 0);
        const number = if (hl_spec == .V1) MRB_BLOCK - 1 else MRB_BLOCK;
        var host = try HyperEvmHost(.mainnet, hl_spec, .optimized).init(
            testing.allocator,
            &db,
            blockOf(.small, number, GWEI / 10),
        );
        defer host.deinit();
        host.setCoreState(&TEST_CORE);

        var r_ec = try host.execute(.{
            .sender = SENDER,
            .to = ecrecover,
            .nonce = 0,
            .gas_limit = 100_000,
            .fee = fee,
            .input = &zeros,
        });
        defer r_ec.deinit(testing.allocator);
        try testing.expect(r_ec.success);
        gas[i][0] = r_ec.gas_used;

        var r_px = try host.execute(.{
            .sender = SENDER,
            .to = oracle,
            .nonce = 1,
            .gas_limit = 100_000,
            .fee = fee,
            .input = &perp_zero,
        });
        defer r_px.deinit(testing.allocator);
        try testing.expect(r_px.success);
        gas[i][1] = r_px.gas_used;
    }
    // 128 zero calldata bytes cost 512 gas; ECRECOVER 3,000 on V1 and 15,000 on V2 (live).
    try testing.expectEqual(@as(u64, 21_000 + 512 + 3_000), gas[0][0]);
    try testing.expectEqual(@as(u64, 21_000 + 512 + 15_000), gas[1][0]);
    // Read precompile: documented 2000 + 65 * 64 on V1, measured 1000 + 33 * 64 on V2.
    try testing.expectEqual(@as(u64, 21_000 + 128 + 6_160), gas[0][1]);
    try testing.expectEqual(@as(u64, 21_000 + 128 + 3_112), gas[1][1]);
}

test "E2E HyperEvm: Cancun without Prague/Osaka features and zero-fee system calls" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    // PUSH1 1; CLZ (0x1e, Osaka only); PUSH1 0; SSTORE; STOP.
    try seedContract(&db, CONTRACT, &.{ 0x60, 0x01, 0x1e, 0x60, 0x00, 0x55, 0x00 });
    // Linked token: SSTORE(0, BASEFEE + 1); SSTORE(1, CALLER); STOP.
    const token = Address.fromU256(0x70CE);
    try seedContract(&db, token, &.{ 0x48, 0x60, 0x01, 0x01, 0x60, 0x00, 0x55, 0x33, 0x60, 0x01, 0x55, 0x00 });
    const fee = host_common.Fee{ .dynamic = .{ .max_fee_per_gas = GWEI, .max_priority_fee_per_gas = 0 } };

    const Host = HyperEvmHost(.mainnet, .V2, .optimized);
    var host = try Host.init(testing.allocator, &db, blockOf(.small, MRB_BLOCK, GWEI / 10));
    defer host.deinit();

    // CLZ is not activated: the call halts and burns its gas.
    var r_clz = try host.execute(.{ .sender = SENDER, .to = CONTRACT, .nonce = 0, .gas_limit = 60_000, .fee = fee });
    defer r_clz.deinit(testing.allocator);
    try testing.expect(!r_clz.success);
    try testing.expectEqual(@as(u64, 60_000), r_clz.gas_used);

    // P256VERIFY (0x100) and the Prague BLS precompiles (0x0b) are empty accounts.
    inline for (.{ 0x100, 0x0b }, 1..) |target, nonce| {
        var r_empty = try host.execute(.{
            .sender = SENDER,
            .to = Address.fromU256(target),
            .nonce = nonce,
            .gas_limit = 60_000,
            .fee = fee,
            .input = &.{ 0xde, 0xad },
        });
        defer r_empty.deinit(testing.allocator);
        try testing.expect(r_empty.success);
        try testing.expectEqual(@as(usize, 0), r_empty.output.len);
        try testing.expectEqual(@as(u64, 21_032), r_empty.gas_used);
    }

    // KZG point evaluation (0x0a) is still a precompile: malformed input fails.
    var r_kzg = try host.execute(.{
        .sender = SENDER,
        .to = Address.fromU256(0x0a),
        .nonce = 3,
        .gas_limit = 60_000,
        .fee = fee,
        .input = &.{ 0xde, 0xad },
    });
    defer r_kzg.deinit(testing.allocator);
    try testing.expect(!r_kzg.success);
    try testing.expectEqual(@as(u64, 60_000), r_kzg.gas_used);

    // System calls come from a system address, pay nothing, and observe BASEFEE = 0.
    const system = hyper.system_contracts.tokenSystemAddress(200);
    try testing.expectError(error.NotSystemSender, host.executeSystemCall(SENDER, token, &.{}, 100_000));
    var r_sys = try host.executeSystemCall(system, token, &.{}, 100_000);
    defer r_sys.deinit(testing.allocator);
    try testing.expect(r_sys.success);
    try testing.expectEqual(@as(u64, 0), r_sys.gas_billed);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(token.bytes, 0));
    try testing.expectEqual(@as(u256, 0x20 << 152 | 200), try db.get_storage(token.bytes, 1));
    try testing.expectEqual(@as(u64, GWEI / 10), host.inner.block.base_fee);
}

test "E2E HyperEvm: portable, optimized, and JIT EvmProfiles produce bit-identical parity" {
    // Sum 1..50 into slot 2, then read oraclePx(0) through STATICCALL into slot 0.
    const code = [_]u8{
        0x60, 0x00, 0x60, 0x32, 0x5b, 0x80, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80,
        0x60, 0x04, 0x57, 0x50, 0x60, 0x02, 0x55,
    } ++ READ_ORACLE_CODE;
    var baseline_gas: ?u64 = null;

    // All 7 profiles are parity-checked in bench_hyperevm.zig; unit CI covers each tier.
    const ci_profiles = [_]EvmProfile{ .portable, .optimized, .jit_aggressive };
    inline for (ci_profiles) |profile| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 10 * ETHER, 0);
        try seedContract(&db, CONTRACT, &code);

        var host = try HyperEvmHost(.mainnet, .V2, profile).init(
            testing.allocator,
            &db,
            blockOf(.small, MRB_BLOCK, GWEI / 10),
        );
        defer host.deinit();
        host.setCoreState(&TEST_CORE);

        // Four sequential txs exercise Tier 1 promotion and JIT admission (threshold 2).
        var nonce: u64 = 0;
        while (nonce < 4) : (nonce += 1) {
            var res = try host.execute(.{
                .kind = .eip1559,
                .sender = SENDER,
                .to = CONTRACT,
                .nonce = nonce,
                .gas_limit = 500_000,
                .fee = .{ .dynamic = .{ .max_fee_per_gas = GWEI, .max_priority_fee_per_gas = GWEI / 100 } },
            });
            defer res.deinit(testing.allocator);
            try testing.expect(res.success);
            try testing.expectEqual(@as(u256, 1_275), try db.get_storage(CONTRACT.bytes, 2));
            try testing.expectEqual(@as(u256, 440_900), try db.get_storage(CONTRACT.bytes, 0));
            if (nonce != 0) continue;
            if (baseline_gas) |expected| {
                try testing.expectEqual(expected, res.gas_used);
            } else {
                baseline_gas = res.gas_used;
            }
        }
    }
}
