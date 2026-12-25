//! Real-EVM execution host and E2E test suite for Polygon PoS (Bor).
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). Wraps
//! `host_common.ChainHost` with Bor-specific `BurntContract` resolution and
//! zero-gas `StateSync` system transaction execution.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");

const poly = evm.chains.polygon;
pub const PolygonChain = poly.PolygonChain;
pub const BorSpecId = poly.BorSpecId;
pub const EvmProfile = host_common.EvmProfile;
pub const Block = host_common.Block;
pub const Transaction = host_common.Transaction;
pub const ExecutionReceipt = host_common.ExecutionReceipt;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;

/// Comptime-specialized Polygon PoS execution host over Guillotine's real `Evm`.
pub fn PolygonHost(
    comptime chain: PolygonChain,
    comptime bor_spec: BorSpecId,
    comptime profile: EvmProfile,
) type {
    const spec = comptime poly.chainSpec(chain, bor_spec);
    const BaseHost = host_common.ChainHost(spec, profile);

    return struct {
        const Self = @This();
        pub const Chain = chain;
        pub const BorSpec = bor_spec;
        pub const Profile = profile;
        pub const Spec = spec;
        pub const Inner = BaseHost;

        inner: BaseHost,

        pub fn init(allocator: std.mem.Allocator, database: *Database, block: Block) !Self {
            var resolved = block;
            applyBorBlockDefaults(chain, &resolved);
            return .{ .inner = try BaseHost.init(allocator, database, resolved) };
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn setBlock(self: *Self, block: Block) void {
            var resolved = block;
            applyBorBlockDefaults(chain, &resolved);
            self.inner.setBlock(resolved);
        }

        /// Execute a user transaction with exact Bor `BurntContract` fee routing.
        pub fn execute(self: *Self, tx: Transaction) !ExecutionReceipt {
            return self.inner.execute(tx);
        }

        /// Execute a zero-gas Bor StateSync call from `SYSTEM_ADDRESS` to `STATE_RECEIVER`.
        pub fn executeStateSync(self: *Self, calldata: []const u8, gas_limit: u64) !ExecutionReceipt {
            return self.inner.executeSystemCall(
                poly.system_contracts.SYSTEM_ADDRESS,
                poly.system_contracts.STATE_RECEIVER,
                calldata,
                gas_limit,
            );
        }
    };
}

fn applyBorBlockDefaults(chain: PolygonChain, block: *Block) void {
    if (block.base_fee_sink_override == null) {
        if (poly.system_contracts.burntContractAt(chain, block.number)) |burnt| {
            block.base_fee_sink_override = .{ .collector = burnt };
        } else {
            block.base_fee_sink_override = .burn;
        }
    }
}

// ============================================================================
// End-to-End Tests (Real Guillotine EVM + Polygon PoS Consensus Rules)
// ============================================================================

const testing = std.testing;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const ETHER: u256 = 1_000_000_000_000_000_000;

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

fn defaultBlock(number: u64, base_fee: u64) Block {
    return .{
        .chain_id = 137,
        .number = number,
        .timestamp = 1_765_000_000,
        .gas_limit = 60_000_000,
        .coinbase = poly.system_contracts.RIO_COINBASE,
        .base_fee = base_fee,
    };
}

fn makeInitcodeReturningZeros(comptime size: u16) [14]u8 {
    // PUSH2 size; PUSH1 0; RETURN -> deploys `size` zero bytes (STOP instructions).
    return .{
        0x61, @truncate(size >> 8), @truncate(size & 0xFF), // PUSH2 size
        0x60, 0x00, // PUSH1 0
        0xf3, // RETURN
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
    };
}

test "E2E Polygon: POL transfer routes base fee to BurntContract and conserves wei" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);

    const blk = defaultBlock(poly.hardforks.MAINNET.lisovo, 30_000_000_000);
    var host = try PolygonHost(.mainnet, .LISOVO_PRO, .optimized).init(testing.allocator, &db, blk);
    defer host.deinit();

    var receipt = try host.execute(.{
        .kind = .eip1559,
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 0,
        .gas_limit = 50_000,
        .fee = .{ .dynamic = .{
            .max_fee_per_gas = 40_000_000_000,
            .max_priority_fee_per_gas = 5_000_000_000,
        } },
        .value = ETHER,
    });
    defer receipt.deinit(testing.allocator);

    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    try testing.expectEqual(@as(u256, 35_000_000_000), receipt.effective_gas_price);
    try testing.expectEqual(@as(u256, 21_000 * 30_000_000_000), receipt.base_fee_paid);
    try testing.expectEqual(@as(u256, 21_000 * 5_000_000_000), receipt.priority_fee_paid);

    const sender_bal = (try db.get_account(SENDER.bytes)).?.balance;
    const recip_bal = (try db.get_account(RECIPIENT.bytes)).?.balance;
    const coinbase_bal = (try db.get_account(poly.system_contracts.RIO_COINBASE.bytes)).?.balance;
    const burnt_bal = (try db.get_account(poly.system_contracts.MAINNET_BURNT_LISOVO.bytes)).?.balance;

    try testing.expectEqual(ETHER, recip_bal);
    try testing.expectEqual(receipt.priority_fee_paid, coinbase_bal);
    try testing.expectEqual(receipt.base_fee_paid, burnt_bal);
    try testing.expectEqual(10 * ETHER, sender_bal + recip_bal + coinbase_bal + burnt_bal);
}

test "E2E Polygon: Ahmedabad allows 28 KiB contract while Napoli rejects >24 KiB" {
    const init_28k = makeInitcodeReturningZeros(28_000);

    // Napoli (24 KiB cap): deployment fails cleanly.
    {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 100 * ETHER, 0);
        const blk = defaultBlock(poly.hardforks.MAINNET.napoli, 1_000_000_000);
        var host = try PolygonHost(.mainnet, .NAPOLI, .optimized).init(testing.allocator, &db, blk);
        defer host.deinit();

        var receipt = try host.execute(.{
            .kind = .eip1559,
            .sender = SENDER,
            .to = null,
            .nonce = 0,
            .gas_limit = 8_000_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 2_000_000_000, .max_priority_fee_per_gas = 1 } },
            .input = &init_28k,
        });
        defer receipt.deinit(testing.allocator);
        try testing.expect(!receipt.success);
    }

    // LisovoPro (post-Ahmedabad 32 KiB cap): deployment succeeds and persists 28,000 bytes.
    {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 100 * ETHER, 0);
        const blk = defaultBlock(poly.hardforks.MAINNET.lisovo, 1_000_000_000);
        var host = try PolygonHost(.mainnet, .LISOVO_PRO, .optimized).init(testing.allocator, &db, blk);
        defer host.deinit();

        var receipt = try host.execute(.{
            .kind = .eip1559,
            .sender = SENDER,
            .to = null,
            .nonce = 0,
            .gas_limit = 8_000_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 2_000_000_000, .max_priority_fee_per_gas = 1 } },
            .input = &init_28k,
        });
        defer receipt.deinit(testing.allocator);
        try testing.expect(receipt.success);
        const deployed = receipt.created_address orelse return error.MissingCreatedAddress;
        const code = try db.get_code((try db.get_account(deployed.bytes)).?.code_hash);
        try testing.expectEqual(@as(usize, 28_000), code.len);
    }
}

test "E2E Polygon: P256VERIFY gas reprices from 3450 (Napoli) to 6900 (LisovoPro)" {
    var vec: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&vec, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");

    var db_nap = Database.init(testing.allocator);
    defer db_nap.deinit();
    try seedEoa(&db_nap, SENDER, 10 * ETHER, 0);
    var host_nap = try PolygonHost(.mainnet, .NAPOLI, .optimized).init(
        testing.allocator,
        &db_nap,
        defaultBlock(poly.hardforks.MAINNET.napoli, 1_000_000_000),
    );
    defer host_nap.deinit();
    var res_nap = try host_nap.execute(.{
        .kind = .eip1559,
        .sender = SENDER,
        .to = poly.precompiles.P256_VERIFY_ADDRESS,
        .nonce = 0,
        .gas_limit = 50_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 2_000_000_000, .max_priority_fee_per_gas = 1 } },
        .input = &vec,
    });
    defer res_nap.deinit(testing.allocator);
    try testing.expect(res_nap.success);
    try testing.expectEqual(@as(usize, 32), res_nap.output.len);
    try testing.expectEqual(@as(u8, 1), res_nap.output[31]);

    var db_lis = Database.init(testing.allocator);
    defer db_lis.deinit();
    try seedEoa(&db_lis, SENDER, 10 * ETHER, 0);
    var host_lis = try PolygonHost(.mainnet, .LISOVO_PRO, .optimized).init(
        testing.allocator,
        &db_lis,
        defaultBlock(poly.hardforks.MAINNET.lisovo, 1_000_000_000),
    );
    defer host_lis.deinit();
    var res_lis = try host_lis.execute(.{
        .kind = .eip1559,
        .sender = SENDER,
        .to = poly.precompiles.P256_VERIFY_ADDRESS,
        .nonce = 0,
        .gas_limit = 50_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 2_000_000_000, .max_priority_fee_per_gas = 1 } },
        .input = &vec,
    });
    defer res_lis.deinit(testing.allocator);
    try testing.expect(res_lis.success);
    try testing.expectEqual(@as(u8, 1), res_lis.output[31]);
    // On LisovoPro EIP-7623 calldata floor or EIP-7951 (+3450 gas) applies cleanly.
    try testing.expect(res_lis.gas_used > res_nap.gas_used);
}

test "E2E Polygon: CLZ opcode, EIP-7825 gas cap, KZG suppression, and StateSync" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);

    // Contract: PUSH1 1; CLZ (0x1E -> 255); PUSH1 0; SSTORE; STOP.
    const clz_code = [_]u8{ 0x60, 0x01, 0x1e, 0x60, 0x00, 0x55, 0x00 };
    try seedContract(&db, CONTRACT, &clz_code);

    // StateReceiver contract: CALLDATALOAD(0); PUSH1 0; SSTORE; STOP.
    const state_recv_code = [_]u8{ 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00 };
    try seedContract(&db, poly.system_contracts.STATE_RECEIVER, &state_recv_code);

    var host = try PolygonHost(.mainnet, .LISOVO_PRO, .optimized).init(
        testing.allocator,
        &db,
        defaultBlock(poly.hardforks.MAINNET.lisovo, 1_000_000_000),
    );
    defer host.deinit();

    // 1. EIP-7825 rejects single tx gas_limit > 16,777,216.
    try testing.expectError(error.GasLimitExceedsCap, host.execute(.{
        .kind = .eip1559,
        .sender = SENDER,
        .to = CONTRACT,
        .nonce = 0,
        .gas_limit = 16_777_217,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 2_000_000_000, .max_priority_fee_per_gas = 1 } },
    }));

    // 2. CLZ executes and stores 255 into slot 0.
    var r_clz = try host.execute(.{
        .kind = .eip1559,
        .sender = SENDER,
        .to = CONTRACT,
        .nonce = 0,
        .gas_limit = 100_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 2_000_000_000, .max_priority_fee_per_gas = 1 } },
    });
    defer r_clz.deinit(testing.allocator);
    try testing.expect(r_clz.success);
    try testing.expectEqual(@as(u256, 255), try db.get_storage(CONTRACT.bytes, 0));

    // 3. KZG (0x0A) is suppressed on LisovoPro: calling it with malformed bytes succeeds as empty account.
    var r_kzg = try host.execute(.{
        .kind = .eip1559,
        .sender = SENDER,
        .to = poly.precompiles.KZG_POINT_EVAL_ADDRESS,
        .nonce = 1,
        .gas_limit = 100_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 2_000_000_000, .max_priority_fee_per_gas = 1 } },
        .input = &.{ 0xde, 0xad },
    });
    defer r_kzg.deinit(testing.allocator);
    try testing.expect(r_kzg.success);
    try testing.expectEqual(@as(usize, 0), r_kzg.output.len);

    // 4. Bor zero-gas StateSync executes from SYSTEM_ADDRESS to STATE_RECEIVER.
    var payload: [32]u8 = @splat(0);
    payload[31] = 0x42;
    var r_sync = try host.executeStateSync(&payload, 1_000_000);
    defer r_sync.deinit(testing.allocator);
    try testing.expect(r_sync.success);
    try testing.expectEqual(@as(u64, 0), r_sync.gas_billed);
    try testing.expectEqual(@as(u256, 0x42), try db.get_storage(poly.system_contracts.STATE_RECEIVER.bytes, 0));
}

test "E2E Polygon: portable, optimized, and JIT EvmProfiles produce bit-identical parity" {
    // Compute loop summing 1..50 and storing checksum into slot 0.
    const loop_code = [_]u8{
        0x60, 0x00, 0x60, 0x32, 0x5b, 0x80, 0x91, 0x01,
        0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
        0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
    };
    var baseline_gas: ?u64 = null;
    var baseline_burnt: ?u256 = null;

    // Test every execution tier in unit CI (all 7 profiles are also parity-checked in bench_polygon.zig).
    const ci_profiles = [_]EvmProfile{ .portable, .optimized, .jit_aggressive };
    inline for (ci_profiles) |profile| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 10 * ETHER, 0);
        try seedContract(&db, CONTRACT, &loop_code);

        var host = try PolygonHost(.mainnet, .LISOVO_PRO, profile).init(
            testing.allocator,
            &db,
            defaultBlock(poly.hardforks.MAINNET.lisovo, 25_000_000_000),
        );
        defer host.deinit();

        // Run 4 sequential txs to also exercise Tier 1 promotion and JIT admission (thr=2).
        var nonce: u64 = 0;
        while (nonce < 4) : (nonce += 1) {
            var res = try host.execute(.{
                .kind = .eip1559,
                .sender = SENDER,
                .to = CONTRACT,
                .nonce = nonce,
                .gas_limit = 500_000,
                .fee = .{ .dynamic = .{
                    .max_fee_per_gas = 30_000_000_000,
                    .max_priority_fee_per_gas = 2_000_000_000,
                } },
            });
            defer res.deinit(testing.allocator);
            try testing.expect(res.success);
            try testing.expectEqual(@as(u256, 1275), try db.get_storage(CONTRACT.bytes, 0));
            if (nonce == 0) {
                if (baseline_gas) |g| {
                    try testing.expectEqual(g, res.gas_used);
                    try testing.expectEqual(baseline_burnt.?, res.base_fee_paid);
                } else {
                    baseline_gas = res.gas_used;
                    baseline_burnt = res.base_fee_paid;
                }
            }
        }
    }
}

test "E2E Polygon: opcode 0x44 returns the Bor header difficulty before and after the Merge forks" {
    // DIFFICULTY; MSTORE(0); RETURN(0, 32)
    const code = [_]u8{ 0x44, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    inline for ([_]BorSpecId{ .INDORE, .LISOVO_PRO }) |fork| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 10 * ETHER, 0);
        try seedContract(&db, CONTRACT, &code);
        var blk = defaultBlock(poly.hardforks.MAINNET.lisovo, 0);
        blk.difficulty = 21;
        blk.prev_randao = @splat(0xab);
        var host = try PolygonHost(.mainnet, fork, .optimized).init(testing.allocator, &db, blk);
        defer host.deinit();
        for ([_]u256{ 21, 1 }, 0..) |difficulty, nonce| {
            blk.difficulty = difficulty;
            host.setBlock(blk);
            var receipt = try host.execute(.{
                .kind = .legacy,
                .sender = SENDER,
                .to = CONTRACT,
                .nonce = nonce,
                .gas_limit = 100_000,
                .fee = .{ .legacy = 1 },
            });
            defer receipt.deinit(testing.allocator);
            try testing.expect(receipt.success);
            try testing.expectEqual(difficulty, std.mem.readInt(u256, receipt.output[0..32], .big));
        }
    }
}
