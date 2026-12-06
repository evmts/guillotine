//! X Layer (OKX OP Stack L2, `196` / `1952`) Fuzz Testing Suite.
//!
//! 1. `fuzzXLayerScheduleAndPredeploys`: spec monotonicity across arbitrary
//!    timestamps on Mainnet and Testnet, the re-genesis guard, `XLayerConfig`
//!    agreement, and predeploy / fee-vault classification.
//! 2. `fuzzXLayerEip1559Invariants`: `extraData` encode/decode roundtrip, direction
//!    of the base fee around the gas target, Jovian DA-footprint metering, the
//!    minimum-base-fee floor, and `verifyBaseFee` accepting only `nextBaseFee`.
//! 3. `fuzzXLayerFeeSettlementConservation`: exact `u256` OKB conservation
//!    (`upfront == four vaults + refund`), the Isthmus and Jovian operator fee
//!    formulas, fee-free deposits, and the `L1Block` slot roundtrip.
//! 4. `fuzzXLayerHostAndProfileDifferential`: random user transactions (`0x00`,
//!    `0x01`, `0x02`) and OKB-minting deposits on `XLayerHost`, verifying exact OKB
//!    conservation across accounts and the four vaults, zero leaked snapshots, and
//!    bit-exact parity between `.portable`, `.optimized`, and `.jit_aggressive`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const primitives = @import("voltaire");
const fuzz_alloc = @import("../fuzz_alloc.zig");

const xl = chains.xlayer;
const sc = xl.system_contracts;
const host_mod = chains.hosts.xlayer;
const XLayerHost = chains.XLayerHost;
const XLayerChain = xl.XLayerChain;
const OpSpecId = xl.OpSpecId;
const op_eip1559 = evm.layer2.optimism.eip1559;
const L1BlockInfo = evm.layer2.optimism.L1BlockInfo;
const Address = primitives.Address;
const Database = evm.Database;

fn readIntAt(comptime T: type, input: []const u8, offset: usize) T {
    const size = @sizeOf(T);
    var buf: [size]u8 = @splat(0);
    if (offset < input.len) {
        const avail = @min(size, input.len - offset);
        @memcpy(buf[0..avail], input[offset .. offset + avail]);
    }
    return std.mem.readInt(T, &buf, .big);
}

// ============================================================================
// 1. Spec Schedule, Re-Genesis Guard & Predeploy Classification
// ============================================================================

pub fn fuzzXLayerScheduleAndPredeploys(_: void, input: []const u8) anyerror!void {
    const t1 = readIntAt(u64, input, 0);
    const delta = readIntAt(u32, input, 8);
    const t2 = t1 +| delta;

    for ([_]XLayerChain{ .mainnet, .testnet }) |chain| {
        const sched = chain.schedule();
        if (sched.specAt(t1)) |s1| {
            const s2 = try sched.specAt(t2);
            try std.testing.expect(s2.isAtLeast(s1));
            try std.testing.expect(xl.hardforks.isSupported(s1));
            try std.testing.expect(t1 >= sched.genesis_timestamp);
            try std.testing.expectEqual(t1 >= sched.jovian_time, s1 == .JOVIAN);
            try std.testing.expectEqual(s1, (try xl.XLayerConfig.atTimestamp(chain, t1)).spec);
            try std.testing.expect(t1 >= sched.activationTime(s1).?);
        } else |err| {
            try std.testing.expectEqual(error.PreOpStackTimestamp, err);
            try std.testing.expect(t1 < sched.genesis_timestamp);
        }
        // Block heights: legacy below the re-genesis block, never above it.
        try std.testing.expectEqual(t1 < sched.genesis_block, sched.isLegacyBlock(t1));
        if (!sched.isLegacyBlock(t1)) try std.testing.expect(!sched.isLegacyBlock(t2));
        try std.testing.expectEqual(chain, XLayerChain.fromChainId(chain.chainId()).?);
    }

    const low = readIntAt(u16, input, 12);
    const addr = Address.fromU256(0x4200000000000000000000000000000000000000 + @as(u256, low));
    try std.testing.expectEqual(low < 0x800, sc.isPredeploy(addr));
    if (sc.isFeeVault(addr)) try std.testing.expect(sc.isPredeploy(addr));
    const arbitrary = Address.fromU256(readIntAt(u128, input, 0));
    try std.testing.expect(!sc.isPredeploy(arbitrary));
    try std.testing.expect(!sc.isFeeVault(arbitrary));
}

// ============================================================================
// 2. OP Stack EIP-1559 Invariants with X Layer Parameters
// ============================================================================

pub fn fuzzXLayerEip1559Invariants(_: void, input: []const u8) anyerror!void {
    const chain: XLayerChain = if ((readIntAt(u8, input, 0) & 1) == 0) .mainnet else .testnet;
    const jovian = (readIntAt(u8, input, 0) & 2) != 0;
    const sched = chain.schedule();
    const ts = if (jovian) sched.jovian_time + readIntAt(u16, input, 1) else sched.genesis_timestamp;
    const params = op_eip1559.Params{
        .denominator = @max(1, readIntAt(u32, input, 3)),
        .elasticity = @max(1, readIntAt(u8, input, 7) % 9),
        .min_base_fee = if (jovian) readIntAt(u32, input, 8) else null,
    };
    var extra_buf: [op_eip1559.JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
    const extra = op_eip1559.encodeExtraData(&extra_buf, params);
    try std.testing.expectEqual(params, try xl.eip1559.decodeExtraData(chain, ts, extra));

    const gas_limit = readIntAt(u64, input, 12) % 250_000_000;
    const gas_used = readIntAt(u64, input, 20) % (gas_limit + 1);
    const footprint = readIntAt(u64, input, 28) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u128, input, 36);
    const parent = xl.eip1559.Parent{
        .gas_limit = gas_limit,
        .gas_used = gas_used,
        .blob_gas_used = if (jovian) footprint else null,
        .base_fee = base_fee,
        .extra_data = extra,
    };

    const target = gas_limit / params.elasticity;
    if (target == 0) {
        try std.testing.expectError(error.ZeroGasTarget, xl.eip1559.nextBaseFee(chain, ts, ts + 1, parent));
        try std.testing.expectError(error.ZeroGasTarget, xl.eip1559.gasTarget(gas_limit, params));
        return;
    }
    try std.testing.expectEqual(target, try xl.eip1559.gasTarget(gas_limit, params));

    const next = try xl.eip1559.nextBaseFee(chain, ts, ts + 1, parent);
    // Roundtrip invariant: `verifyBaseFee` accepts exactly `nextBaseFee`.
    try xl.eip1559.verifyBaseFee(chain, ts, ts + 1, parent, next);
    try std.testing.expectError(
        error.BaseFeeMismatch,
        xl.eip1559.verifyBaseFee(chain, ts, ts + 1, parent, next + 1),
    );

    const floor: u256 = params.min_base_fee orelse 0;
    const metered = if (jovian) @max(gas_used, footprint) else gas_used;
    try std.testing.expect(next >= floor);
    if (metered == target) {
        try std.testing.expectEqual(@max(base_fee, floor), next);
    } else if (metered > target) {
        try std.testing.expect(next > base_fee);
    } else {
        try std.testing.expect(next <= @max(base_fee, floor));
    }
}

// ============================================================================
// 3. OKB Fee Settlement Conservation & L1Block Slot Roundtrip
// ============================================================================

/// `L1Block` storage backed by `L1FeeParams.slots()`; no allocation.
const SlotReader = struct {
    writes: [4]xl.fees.SlotWrite,

    pub fn get_storage(self: *SlotReader, address: [20]u8, slot: u256) !u256 {
        if (!std.mem.eql(u8, &address, &sc.L1_BLOCK.bytes)) return 0;
        for (self.writes) |write| {
            if (write.slot == slot) return write.value;
        }
        return 0;
    }
};

fn operatorFee(spec: OpSpecId, params: xl.L1FeeParams, gas: u64) u256 {
    const scaled = @as(u256, gas) * params.operator_fee_scalar;
    const variable = if (spec == .JOVIAN) scaled * 100 else scaled / 1_000_000;
    return variable + params.operator_fee_constant;
}

pub fn fuzzXLayerFeeSettlementConservation(_: void, input: []const u8) anyerror!void {
    const spec: OpSpecId = if ((readIntAt(u8, input, 0) & 1) == 0) .ISTHMUS else .JOVIAN;
    const params = xl.L1FeeParams{
        .l1_base_fee = readIntAt(u64, input, 1),
        .l1_blob_base_fee = readIntAt(u64, input, 9),
        .base_fee_scalar = readIntAt(u32, input, 17),
        .blob_base_fee_scalar = readIntAt(u32, input, 21),
        .operator_fee_scalar = readIntAt(u32, input, 25),
        .operator_fee_constant = readIntAt(u64, input, 29),
        .da_footprint_gas_scalar = readIntAt(u16, input, 37),
    };
    const info = params.toL1BlockInfo(spec, 1);
    var reader = SlotReader{ .writes = params.slots() };
    try std.testing.expectEqual(info, try L1BlockInfo.tryFetch(SlotReader, &reader, 1, spec));

    const gas_limit = @max(@as(u64, 21_000), readIntAt(u64, input, 39) % 210_000_000);
    const gas_used = readIntAt(u64, input, 47) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u64, input, 55);
    const tip: u256 = readIntAt(u64, input, 63);
    const price = base_fee + tip;

    var envelope_buf: [96]u8 = @splat(0x02);
    const tail = if (input.len > 71) input[71..] else input[0..0];
    const copied = @min(tail.len, envelope_buf.len - 1);
    @memcpy(envelope_buf[1 .. 1 + copied], tail[0..copied]);
    const envelope = envelope_buf[0 .. 1 + copied];

    const s = try xl.fees.settle(info, spec, envelope, gas_limit, gas_used, base_fee, price);
    try std.testing.expectEqual(s.upfront, s.totalFee() + s.sender_refund);
    try std.testing.expectEqual(@as(u256, gas_used) * base_fee, s.base_fee_vault);
    try std.testing.expectEqual(@as(u256, gas_used) * tip, s.sequencer_fee_vault);
    try std.testing.expectEqual(operatorFee(spec, params, gas_used), s.operator_fee_vault);
    try std.testing.expectEqual(
        @as(u256, gas_limit) * price + s.l1_fee_vault + operatorFee(spec, params, gas_limit),
        s.upfront,
    );
    if (params.base_fee_scalar == 0 and params.blob_base_fee_scalar == 0) {
        try std.testing.expectEqual(@as(u256, 0), s.l1_fee_vault);
    }
    // The L1 data fee never falls when the L1 base fee rises.
    var richer = params;
    richer.l1_base_fee = params.l1_base_fee +| 1_000_000_000;
    const s2 = try xl.fees.settle(richer.toL1BlockInfo(spec, 1), spec, envelope, gas_limit, gas_used, base_fee, price);
    try std.testing.expect(s2.l1_fee_vault >= s.l1_fee_vault);

    // Deposits settle to zero and carry no DA footprint.
    envelope_buf[0] = 0x7e;
    const deposit = try xl.fees.settle(info, spec, envelope, gas_limit, gas_used, base_fee, price);
    try std.testing.expectEqual(@as(u256, 0), deposit.upfront);
    try std.testing.expectEqual(@as(u64, 0), xl.fees.daFootprint(info, spec, envelope));
}

// ============================================================================
// 4. Host Execution, OKB Conservation & Multi-Profile Differential Parity
// ============================================================================

const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const TARGET = Address.fromU256(0xC0DE);

/// Deterministic contract driven by fuzz calldata:
/// - byte0 == 1: REVERT
/// - byte0 == 2: NOT(CALLDATALOAD(0)) -> SSTORE(0, value)
/// - else: CALLDATALOAD(0) -> SSTORE(0, value)
const FUZZ_CONTRACT = [_]u8{
    0x60, 0x00, 0x35, // CALLDATALOAD(0)
    0x60, 0xf8, 0x1c, // SHR 248 -> mode byte
    0x80, 0x60, 0x01, 0x14, 0x60, 0x1b, 0x57, // if mode == 1 -> revert @ 0x1b
    0x80, 0x60, 0x02, 0x14, 0x60, 0x20, 0x57, // if mode == 2 -> not @ 0x20
    0x50, 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00, // store word & STOP
    0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd, // 0x1b: JUMPDEST; REVERT(0, 0)
    0x5b, 0x50, 0x60, 0x00, 0x35, 0x19, 0x60, 0x00, 0x55, 0x00, // 0x20: JUMPDEST; NOT; SSTORE; STOP
};

const RunDigest = struct {
    gas_sum: u64,
    success_mask: u64,
    sender_bal: u256,
    recip_bal: u256,
    vault_bals: [4]u256,
    slot0: u256,
};

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |acc| acc.balance else 0;
}

fn seedState(db: *Database, initial_bal: u256) !void {
    try db.set_account(SENDER.bytes, .{
        .balance = initial_bal,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    const code_hash = try db.set_code(&FUZZ_CONTRACT);
    try db.set_account(TARGET.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @splat(0),
    });
}

fn runProfileSequence(comptime profile: chains.EvmProfile, input: []const u8) !RunDigest {
    const alloc = fuzz_alloc.get();
    var db = Database.init(alloc);
    defer db.deinit();
    const initial_bal: u256 = 1_000 * sc.OKB;
    try seedState(&db, initial_bal);

    const base_fee: u64 = 20_000_000 + (readIntAt(u32, input, 0) % 50_000);
    var host = try XLayerHost(.mainnet, .JOVIAN, profile).init(alloc, &db, .{
        .chain_id = 196,
        .number = 77_787_731,
        .timestamp = 1_796_556_767,
        .gas_limit = 210_000_000,
        .coinbase = sc.SEQUENCER_FEE_VAULT,
        .base_fee = base_fee,
    });
    defer host.deinit();
    try host.applyL1Attributes(.{
        .l1_base_fee = 176_631_838,
        .l1_blob_base_fee = 8_281_083,
        .base_fee_scalar = readIntAt(u16, input, 2),
        .blob_base_fee_scalar = readIntAt(u16, input, 1),
        .operator_fee_scalar = readIntAt(u8, input, 3),
        .operator_fee_constant = readIntAt(u8, input, 0),
    });

    const steps = @min(@as(usize, 4), (input.len / 8) + 1);
    var nonce: u64 = 0;
    var minted: u256 = 0;
    var gas_sum: u64 = 0;
    var success_mask: u64 = 0;

    var step: usize = 0;
    while (step < steps) : (step += 1) {
        const off = 4 + step * 8;
        const op = readIntAt(u8, input, off) % 4;
        const tip: u64 = readIntAt(u16, input, off + 1);
        const val: u256 = readIntAt(u32, input, off + 3);
        const depth_before = db.snapshot_depth();

        var data: [32]u8 = @splat(0);
        data[0] = op;
        data[31] = readIntAt(u8, input, off + 7);
        var envelope: [41]u8 = @splat(0);
        @memcpy(envelope[1..33], &data);
        std.mem.writeInt(u64, envelope[33..41], readIntAt(u64, input, off), .big);

        var tx = host_mod.Transaction{
            .sender = SENDER,
            .envelope = &envelope,
            .gas_limit = 300_000,
            .base_fee = base_fee,
            .value = val,
            .nonce = nonce,
            .to = if (op == 0) RECIPIENT else TARGET,
            .input = if (op == 0) &.{} else &data,
        };
        if (op == 3) {
            // Deposit minting OKB: no fee, no nonce check, mint kept on failure.
            envelope[0] = 0x7e;
            tx.deposit = host_mod.DepositParts.deposit(@splat(0xd0), readIntAt(u16, input, off + 5), false);
            minted += readIntAt(u16, input, off + 5);
        } else if (step % 3 == 0) {
            envelope[0] = 0x02;
            tx.fee = .{ .dynamic = .{ .max_fee_per_gas = base_fee + tip, .max_priority_fee_per_gas = tip } };
        } else {
            envelope[0] = if (step % 3 == 1) 0xf8 else 0x01;
            tx.fee = .{ .legacy = base_fee + tip };
        }

        var r = try host.execute(tx);
        defer r.deinit(alloc);
        nonce += 1;
        gas_sum +|= r.gas_used;
        if (r.success) success_mask |= (@as(u64, 1) << @intCast(step));
        try std.testing.expectEqual(depth_before, db.snapshot_depth());
        try std.testing.expect(r.gas_used <= tx.gas_limit);
    }

    var digest = RunDigest{
        .gas_sum = gas_sum,
        .success_mask = success_mask,
        .sender_bal = try balanceOf(&db, SENDER),
        .recip_bal = try balanceOf(&db, RECIPIENT),
        .vault_bals = undefined,
        .slot0 = try db.get_storage(TARGET.bytes, 0),
    };
    var total = digest.sender_bal + digest.recip_bal + try balanceOf(&db, TARGET);
    for (sc.FEE_VAULTS, 0..) |vault, i| {
        digest.vault_bals[i] = try balanceOf(&db, vault);
        total += digest.vault_bals[i];
    }
    // Strict OKB conservation: supply changes only by the deposits' mint.
    try std.testing.expectEqual(initial_bal + minted, total);
    return digest;
}

pub fn fuzzXLayerHostAndProfileDifferential(_: void, input: []const u8) anyerror!void {
    const baseline = try runProfileSequence(.portable, input);
    const profiles = [_]chains.EvmProfile{
        .optimized,
        .jit_aggressive,
    };
    inline for (profiles) |profile| {
        const cur = try runProfileSequence(profile, input);
        try std.testing.expectEqual(baseline, cur);
    }
}

// ============================================================================
// std.testing.fuzz Registrations (with leak checks via fuzz_alloc)
// ============================================================================

test "fuzz XLayer (X Layer) spec schedule and predeploy classification" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzXLayerScheduleAndPredeploys), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x68\xff\x90\x30\x00\x00\x00\x02\x00\x15",
            "\x00\x00\x00\x00\x69\x2f\x0d\x00\x00\x00\x01\x00\x08\x00",
            "\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x01\x07\xff",
        },
    });
}

test "fuzz XLayer (X Layer) OP Stack EIP-1559 invariants" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzXLayerEip1559Invariants), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x00\x00\xfa\x06\x00\x00\x00\x00\x00\x00\x00\x00\x02\xfa\xf0\x80",
            "\x02\x00\x10\x00\x00\x00\x32\x01\x01\x31\x2d\x00\x00\x00\x00\x00\x0c\x84\x58\x80\x00\x00\x00\x00\x00\x27\xa3\x92" ++
                "\x00\x00\x00\x00\x00\x28\x43\xd0\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x31\x2d\x00",
            "\x03\xff\xff\x00\x00\x00\x01\x08\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x07",
        },
    });
}

test "fuzz XLayer (X Layer) OKB fee settlement conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzXLayerFeeSettlementConservation), .{
        .corpus = &.{
            "",
            "\x01\x00\x00\x00\x00\x0a\x87\x30\x1e\x00\x00\x00\x00\x00\x7e\x5b\xfb",
            "\x00\x00\x00\x00\x00\x3b\x9a\xca\x00\x00\x00\x00\x00\x00\x00\x00\x03\x00\x00\x13\x88\x00\x0a\xae\x60" ++
                "\x00\x00\x07\xd0\x00\x00\x00\x00\x00\x00\x00\x0b\x01\x90\x00\x00\x00\x00\x00\x01\x5f\x90" ++
                "\x00\x00\x00\x00\x00\x00\xea\x60\x00\x00\x00\x00\x00\x00\x00\x64\x00\x00\x00\x00\x00\x00\x00\x1e" ++
                "X Layer OKB envelope payload",
        },
    });
}

test "fuzz XLayer (X Layer) host OKB conservation and multi-profile differential parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzXLayerHostAndProfileDifferential), .{
        .corpus = &.{
            "\x00\x00\x10\x00\x00\x00\x10\x00\x00\x00\x64\x01\x02\x00\x05\x00\x00\x00\x00\x07",
            "\x00\x00\x20\x00\x01\x00\x05\x00\x00\x00\x00\x02\x03\x00\x01\x00\x00\x01\x00\x42",
            "\x05\x07\x00\x03\x03\x00\x09\x00\x00\x00\xff\xff\x02\x00\x01\x00\x00\x00\x10\x11",
        },
    });
}
