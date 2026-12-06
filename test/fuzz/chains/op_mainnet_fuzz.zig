//! OP Mainnet (`10`) and OP Sepolia (`11155420`) Fuzz Testing Suite.
//!
//! 1. `fuzzOpMainnetScheduleAndConfig`: fork monotonicity over arbitrary timestamps,
//!    exact error classification before genesis and from Karst on, block-number
//!    monotonicity, and `OpFork` / `OpSpecId` discriminant agreement.
//! 2. `fuzzOpMainnetEip1559Invariants`: `nextBaseFee` direction around the gas
//!    target, the Jovian `minBaseFee` floor, DA-footprint metering, and the
//!    `extraData` encode/decode round trip.
//! 3. `fuzzOpMainnetFeeSettlementConservation`: exact `u256` wei conservation
//!    (`vaults + refund == upfront`) on every fork, zero-fee deposits, and
//!    `GasPriceOracle` agreement with the consensus fee formulas.
//! 4. `fuzzOpMainnetL1AttributesCodec`: arbitrary calldata into `decode` (no crash,
//!    exact re-encode) and structured attributes through `apply` into
//!    `L1BlockInfo.tryFetch`.
//! 5. `fuzzOpMainnetHostAndProfileDifferential`: random user transactions (0x00,
//!    0x01, 0x02) and deposits (0x7E, minting and failing) on `OpMainnetHost`,
//!    verifying ETH conservation across accounts and the four vaults, zero leaked
//!    snapshots, and bit-exact parity between `.portable`, `.optimized`, and
//!    `.jit_aggressive`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const primitives = @import("voltaire");
const fuzz_alloc = @import("../fuzz_alloc.zig");

const op = chains.op_mainnet;
const host_mod = chains.hosts.op_mainnet;
const fees = host_mod.fees;
const eip1559 = host_mod.eip1559;
const l1_attributes = host_mod.l1_attributes;
const gas_price_oracle = host_mod.gas_price_oracle;
const OpMainnetHost = chains.OpMainnetHost;
const OpChain = op.OpChain;
const OpFork = op.OpFork;
const L1BlockInfo = host_mod.L1BlockInfo;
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
// 1. Hardfork Schedule & Config Invariants
// ============================================================================

pub fn fuzzOpMainnetScheduleAndConfig(_: void, input: []const u8) anyerror!void {
    const t1 = readIntAt(u64, input, 0);
    const t2 = t1 +| readIntAt(u32, input, 8);

    for (OpChain.ALL) |chain| {
        const sched = chain.schedule();
        const karst = sched.karst.?;
        const r1 = sched.specAt(t1);
        if (t1 < sched.genesis_time) {
            try std.testing.expectError(error.BeforeGenesis, r1);
            try std.testing.expectError(error.BeforeGenesis, sched.blockNumberAt(t1));
            continue;
        }
        try std.testing.expect(try sched.blockNumberAt(t2) >= try sched.blockNumberAt(t1));
        if (t1 >= karst) {
            try std.testing.expectError(error.UnmodeledOpUpgrade, r1);
            try std.testing.expectError(error.UnmodeledOpUpgrade, sched.specAt(t2));
            continue;
        }
        const f1 = try r1;
        try std.testing.expect(f1 != .BEDROCK);
        try std.testing.expect(sched.isActive(f1, t1));
        try std.testing.expectEqual(f1.toInt(), host_mod.precompiles.opSpecId(f1).toInt());
        try std.testing.expectEqual(f1, (try op.OpMainnetConfig.atTimestamp(chain, t1)).fork);
        if (t2 >= karst) {
            try std.testing.expectError(error.UnmodeledOpUpgrade, sched.specAt(t2));
            continue;
        }
        const f2 = try sched.specAt(t2);
        try std.testing.expect(f2.isAtLeast(f1));
        try std.testing.expect(f2.ethHardfork().isAtLeast(f1.ethHardfork()));
    }
}

// ============================================================================
// 2. EIP-1559 Base Fee Invariants (Canyon / Holocene / Jovian)
// ============================================================================

pub fn fuzzOpMainnetEip1559Invariants(_: void, input: []const u8) anyerror!void {
    const fork = OpFork.ALL[1 + readIntAt(u8, input, 0) % (OpFork.ALL.len - 1)];
    const chain: OpChain = if ((readIntAt(u8, input, 1) & 1) == 0) .mainnet else .sepolia;
    const gas_limit = @max(@as(u64, 1_000), readIntAt(u64, input, 2) % 200_000_000);
    const gas_used = readIntAt(u64, input, 10) % (gas_limit + 1);
    const blob_gas_used = readIntAt(u64, input, 18) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u128, input, 26);
    const params = eip1559.Params{
        .denominator = @max(@as(u32, 1), readIntAt(u16, input, 42)),
        .elasticity = @max(@as(u32, 1), readIntAt(u8, input, 44) % 16),
        .min_base_fee = if (fork.isAtLeast(.JOVIAN)) readIntAt(u32, input, 45) else null,
    };

    var extra_buf: [eip1559.JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
    const extra: []const u8 = if (fork.isAtLeast(.HOLOCENE)) eip1559.encodeExtraData(&extra_buf, params) else &.{};
    const spec = host_mod.precompiles.opSpecId(fork);
    if (fork.isAtLeast(.HOLOCENE)) {
        const decoded = (try eip1559.decodeExtraData(spec, extra)).?;
        try std.testing.expectEqual(params, decoded);
    } else {
        try std.testing.expect((try eip1559.decodeExtraData(spec, extra)) == null);
    }

    const parent = eip1559.ParentHeader{
        .gas_limit = gas_limit,
        .gas_used = gas_used,
        .blob_gas_used = blob_gas_used,
        .base_fee = base_fee,
        .extra_data = extra,
    };
    const constants = eip1559.constants(chain);
    const elasticity: u64 = if (fork.isAtLeast(.HOLOCENE)) params.elasticity else constants.elasticity;
    const target = try eip1559.gasTarget(gas_limit, elasticity);
    const next = eip1559.nextBaseFee(chain, fork, fork, parent);
    if (target == 0) {
        try std.testing.expectError(error.ZeroGasTarget, next);
        return;
    }
    const child_fee = try next;
    const metered = if (fork.isAtLeast(.JOVIAN)) @max(gas_used, blob_gas_used) else gas_used;
    const floor: u256 = params.min_base_fee orelse 0;
    try std.testing.expect(child_fee >= floor);
    if (metered == target) {
        try std.testing.expectEqual(@max(base_fee, floor), child_fee);
    } else if (metered > target) {
        try std.testing.expect(child_fee > base_fee);
    } else {
        try std.testing.expect(child_fee <= @max(base_fee, floor));
    }
}

// ============================================================================
// 3. Fee Settlement Wei Conservation & GasPriceOracle Agreement
// ============================================================================

fn fuzzedInfo(input: []const u8, offset: usize) L1BlockInfo {
    var info = L1BlockInfo.empty();
    info.l1_base_fee = readIntAt(u64, input, offset) % 500_000_000_000;
    info.l1_fee_overhead = readIntAt(u16, input, offset + 8) % 2_100;
    info.l1_base_fee_scalar = readIntAt(u32, input, offset + 10) % 2_000_000;
    info.l1_blob_base_fee = readIntAt(u64, input, offset + 14) % 500_000_000_000;
    info.l1_blob_base_fee_scalar = readIntAt(u32, input, offset + 22) % 2_000_000;
    info.operator_fee_scalar = readIntAt(u32, input, offset + 26) % 5_000_000;
    info.operator_fee_constant = readIntAt(u32, input, offset + 30);
    info.da_footprint_gas_scalar = readIntAt(u16, input, offset + 34);
    return info;
}

pub fn fuzzOpMainnetFeeSettlementConservation(_: void, input: []const u8) anyerror!void {
    const info = fuzzedInfo(input, 0);
    const gas_limit = @max(@as(u64, 21_000), readIntAt(u64, input, 36) % 40_000_000);
    const gas_used = readIntAt(u64, input, 44) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u64, input, 52);
    const gas_price = base_fee + readIntAt(u64, input, 60);
    var envelope_buf: [160]u8 = undefined;
    const envelope_len = 1 + readIntAt(u8, input, 68) % (envelope_buf.len - 1);
    for (envelope_buf[0..envelope_len], 0..) |*byte, i| byte.* = readIntAt(u8, input, 69 + (i % 64));
    envelope_buf[0] = 0x02;
    const envelope = envelope_buf[0..envelope_len];

    for (OpFork.ALL) |fork| {
        const s = try fees.settle(info, fork, envelope, gas_limit, gas_used, base_fee, gas_price);
        try std.testing.expectEqual(s.upfront, s.vaultTotal() + s.sender_refund);
        try std.testing.expectEqual(try fees.upfrontCost(info, fork, envelope, gas_limit, gas_price), s.upfront);
        try std.testing.expectEqual(@as(u256, gas_used) * base_fee, s.base_fee_vault);
        try std.testing.expectEqual(@as(u256, gas_used) * (gas_price - base_fee), s.sequencer_fee_vault);
        if (fork.isBefore(.ISTHMUS)) try std.testing.expectEqual(@as(u256, 0), s.operator_fee_vault);
        if (fork.isBefore(.JOVIAN)) try std.testing.expectEqual(@as(u64, 0), s.da_footprint);

        const flags = gas_price_oracle.Flags.forFork(fork);
        try std.testing.expectEqual(s.operator_fee_vault, gas_price_oracle.getOperatorFee(info, flags, gas_used));
        // The oracle prices an unsigned transaction: it never quotes below the consensus fee.
        try std.testing.expect(gas_price_oracle.getL1Fee(info, flags, envelope) >= s.l1_fee_vault);
        if (flags.is_fjord) {
            // The upper bound prices a size, so it is monotonic in that size.
            const bound = try gas_price_oracle.getL1FeeUpperBound(info, flags, envelope.len);
            try std.testing.expect(try gas_price_oracle.getL1FeeUpperBound(info, flags, envelope.len + 1) >= bound);
        } else {
            try std.testing.expectError(
                error.UpperBoundRequiresFjord,
                gas_price_oracle.getL1FeeUpperBound(info, flags, envelope.len),
            );
        }

        envelope_buf[0] = 0x7e;
        const deposit = try fees.settle(info, fork, envelope, gas_limit, gas_used, base_fee, 0);
        try std.testing.expectEqual(fees.Settlement.ZERO, deposit);
        envelope_buf[0] = 0x02;
    }
}

// ============================================================================
// 4. L1 Attributes Calldata Codec & L1Block Storage Model
// ============================================================================

pub fn fuzzOpMainnetL1AttributesCodec(_: void, input: []const u8) anyerror!void {
    // Arbitrary bytes: decode either rejects or re-encodes to the same bytes.
    if (l1_attributes.decode(input)) |decoded| {
        var out: [l1_attributes.MAX_LEN]u8 = undefined;
        try std.testing.expectEqualSlices(u8, input, l1_attributes.encode(decoded.format, decoded.attributes, &out));
    } else |err| switch (err) {
        error.InvalidLength, error.InvalidSelector, error.ValueOutOfRange => {},
    }

    const formats = [_]l1_attributes.Format{ .bedrock, .ecotone, .isthmus, .jovian };
    const format = formats[readIntAt(u8, input, 0) % formats.len];
    const attributes = l1_attributes.L1Attributes{
        .number = readIntAt(u64, input, 1),
        .timestamp = readIntAt(u64, input, 9),
        .base_fee = readIntAt(u128, input, 17),
        .hash = @splat(readIntAt(u8, input, 33)),
        .sequence_number = readIntAt(u64, input, 34),
        .batcher_hash = @splat(readIntAt(u8, input, 42)),
        .l1_fee_overhead = readIntAt(u64, input, 43),
        .l1_fee_scalar = readIntAt(u64, input, 51),
        .blob_base_fee = readIntAt(u128, input, 59),
        .base_fee_scalar = readIntAt(u32, input, 75),
        .blob_base_fee_scalar = readIntAt(u32, input, 79),
        .operator_fee_scalar = readIntAt(u32, input, 83),
        .operator_fee_constant = readIntAt(u64, input, 87),
        .da_footprint_gas_scalar = readIntAt(u16, input, 95),
    };
    var out: [l1_attributes.MAX_LEN]u8 = undefined;
    const calldata = l1_attributes.encode(format, attributes, &out);
    const decoded = try l1_attributes.decode(calldata);
    try std.testing.expectEqual(format, decoded.format);

    var db = Database.init(fuzz_alloc.get());
    defer db.deinit();
    try l1_attributes.apply(&db, decoded);
    const fork: OpFork = switch (format) {
        .bedrock => .CANYON,
        .ecotone => .GRANITE,
        .isthmus => .ISTHMUS,
        .jovian => .JOVIAN,
    };
    const info = try L1BlockInfo.tryFetch(Database, &db, 1, host_mod.precompiles.opSpecId(fork));
    try std.testing.expectEqual(attributes.base_fee, info.l1_base_fee);
    if (format == .bedrock) {
        try std.testing.expectEqual(@as(u256, attributes.l1_fee_scalar), info.l1_base_fee_scalar);
        try std.testing.expectEqual(@as(u256, attributes.l1_fee_overhead), info.l1_fee_overhead.?);
        return;
    }
    try std.testing.expectEqual(@as(u256, attributes.base_fee_scalar), info.l1_base_fee_scalar);
    try std.testing.expectEqual(@as(u256, attributes.blob_base_fee_scalar), info.l1_blob_base_fee_scalar.?);
    try std.testing.expectEqual(attributes.blob_base_fee, info.l1_blob_base_fee.?);
    if (format == .ecotone) return;
    try std.testing.expectEqual(@as(u256, attributes.operator_fee_scalar), info.operator_fee_scalar.?);
    try std.testing.expectEqual(@as(u256, attributes.operator_fee_constant), info.operator_fee_constant.?);
    if (format == .jovian) try std.testing.expectEqual(attributes.da_footprint_gas_scalar, info.da_footprint_gas_scalar.?);
}

// ============================================================================
// 5. Host Execution, ETH Conservation & Multi-Profile Differential Parity
// ============================================================================

const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const TARGET = Address.fromU256(0xC0DE);
const L1_SENDER = Address.fromU256(0xD3B0517);

/// Contract driven by the first calldata byte:
/// - 1: `REVERT(0, 0)`
/// - 2: `INVALID`
/// - else: `SSTORE(0, CALLDATALOAD(0)); STOP`
const FUZZ_CONTRACT = [_]u8{
    0x60, 0x00, 0x35, // CALLDATALOAD(0)
    0x60, 0xf8, 0x1c, // SHR 248 -> mode byte
    0x80, 0x60, 0x01, 0x14, 0x60, 0x1c, 0x57, // mode == 1 -> revert @ 0x1c
    0x80, 0x60, 0x02, 0x14, 0x60, 0x22, 0x57, // mode == 2 -> invalid @ 0x22
    0x50, 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00, // store word & STOP
    0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd, // 0x1c: JUMPDEST; REVERT(0, 0)
    0x5b, 0xfe, // 0x22: JUMPDEST; INVALID
};

const LEGACY_ENVELOPE = [_]u8{0xf8} ++ @as([70]u8, @splat(0x3c));
const ACCESS_LIST_ENVELOPE = [_]u8{0x01} ++ @as([90]u8, @splat(0x00));
const DYNAMIC_ENVELOPE = [_]u8{0x02} ++ @as([120]u8, @splat(0xa7));
const DEPOSIT_ENVELOPE = l1_attributes.DEPOSIT_ENVELOPE;

const RunDigest = struct {
    gas_sum: u64,
    success_mask: u64,
    reject_mask: u64,
    da_footprint: u64,
    sender_bal: u256,
    recip_bal: u256,
    target_bal: u256,
    l1_sender_bal: u256,
    vaults: [4]u256,
    slot0: u256,
};

fn balanceOf(db: *Database, address: Address) !u256 {
    const account = (try db.get_account(address.bytes)) orelse return 0;
    return account.balance;
}

fn runProfileSequence(comptime profile: chains.EvmProfile, input: []const u8) !RunDigest {
    const alloc = fuzz_alloc.get();
    var db = Database.init(alloc);
    defer db.deinit();

    const initial_bal: u256 = 1_000_000_000_000_000_000_000;
    try db.set_account(SENDER.bytes, .{
        .balance = initial_bal,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    try db.set_account(TARGET.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(&FUZZ_CONTRACT),
        .storage_root = @splat(0),
    });

    const base_fee: u64 = 1_000 + (readIntAt(u32, input, 0) % 50_000);
    var host = try OpMainnetHost(.mainnet, .JOVIAN, profile).init(alloc, &db, .{
        .number = 147_200_612,
        .timestamp = 1_770_000_001,
        .base_fee = base_fee,
    });
    defer host.deinit();
    var info = fees.realJovianInfo();
    info.operator_fee_scalar = readIntAt(u8, input, 4);
    info.operator_fee_constant = readIntAt(u16, input, 5);

    const steps = @min(@as(usize, 4), (input.len / 8) + 1);
    var digest = std.mem.zeroes(RunDigest);
    var nonce: u64 = 0;
    var minted: u256 = 0;

    var step: usize = 0;
    while (step < steps) : (step += 1) {
        const off = 7 + step * 8;
        const op_kind = readIntAt(u8, input, off) % 6;
        const tip: u64 = readIntAt(u16, input, off + 1);
        const val: u256 = readIntAt(u32, input, off + 3);
        var data: [32]u8 = @splat(0);
        data[0] = switch (op_kind) {
            2 => 1,
            5 => 2,
            else => 0,
        };
        data[31] = readIntAt(u8, input, off + 7);
        const is_deposit = op_kind >= 3;
        const to = if (op_kind == 0) RECIPIENT else TARGET;
        const tx_input: []const u8 = if (op_kind == 0) &.{} else &data;
        const depth_before = db.snapshot_depth();

        var tx = host_mod.Transaction{
            .sender = if (is_deposit) L1_SENDER else SENDER,
            .envelope = &DEPOSIT_ENVELOPE,
            .gas_limit = 300_000,
            .base_fee = base_fee,
            .value = val,
            .nonce = nonce,
            .to = to,
            .input = tx_input,
        };
        if (is_deposit) {
            const mint: u128 = @as(u128, readIntAt(u32, input, off + 3)) + readIntAt(u8, input, off + 2);
            tx.deposit = host_mod.DepositTransactionParts.deposit(@splat(0x11), mint, false);
            minted += mint;
        } else switch (step % 3) {
            0 => {
                tx.envelope = &DYNAMIC_ENVELOPE;
                tx.fee = .{ .dynamic = .{ .max_fee_per_gas = base_fee + tip, .max_priority_fee_per_gas = tip } };
            },
            1 => {
                tx.envelope = &LEGACY_ENVELOPE;
                tx.fee = .{ .legacy = base_fee + tip };
            },
            else => {
                tx.envelope = &ACCESS_LIST_ENVELOPE;
                tx.fee = .{ .legacy = base_fee + tip };
                tx.access_list = &.{.{ .address = TARGET, .storage_keys = &.{0} }};
            },
        }

        const receipt = try host.execute(info, tx);
        if (!is_deposit) nonce += 1;
        digest.gas_sum +|= receipt.gas_used;
        if (receipt.success) digest.success_mask |= (@as(u64, 1) << @intCast(step));
        if (receipt.outcome == .halt) digest.reject_mask |= (@as(u64, 1) << @intCast(step));
        try std.testing.expectEqual(depth_before, db.snapshot_depth());
        try std.testing.expect(receipt.gas_used <= tx.gas_limit);
    }

    digest.da_footprint = host.usage.da_footprint;
    digest.sender_bal = try balanceOf(&db, SENDER);
    digest.recip_bal = try balanceOf(&db, RECIPIENT);
    digest.target_bal = try balanceOf(&db, TARGET);
    digest.l1_sender_bal = try balanceOf(&db, L1_SENDER);
    var total = digest.sender_bal + digest.recip_bal + digest.target_bal + digest.l1_sender_bal;
    for (op.system_contracts.FEE_VAULTS, 0..) |vault, i| {
        digest.vaults[i] = try balanceOf(&db, vault);
        total += digest.vaults[i];
    }
    // Strict ETH conservation: the only wei created is the deposit mint.
    try std.testing.expectEqual(initial_bal + minted, total);
    try std.testing.expectEqual(digest.gas_sum, host.usage.gas_used);
    digest.slot0 = try db.get_storage(TARGET.bytes, 0);
    return digest;
}

pub fn fuzzOpMainnetHostAndProfileDifferential(_: void, input: []const u8) anyerror!void {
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

test "fuzz OP Mainnet OpMainnet hardfork schedule and config" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzOpMainnetScheduleAndConfig), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x64\x7f\x5e\xa7\x00\x00\x00\x02",
            "\x00\x00\x00\x00\x69\x2f\x0f\x81\x01\x1f\x60\x00",
            "\x00\x00\x00\x00\x6a\x4e\x76\x81\x00\x00\x00\x01",
            "\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x01",
        },
    });
}

test "fuzz OP Mainnet OpMainnet EIP-1559 base fee invariants" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzOpMainnetEip1559Invariants), .{
        .corpus = &.{
            "",
            "\x07\x00\x00\x00\x00\x00\x02\x62\x5a\x00\x00\x00\x00\x00\x00\xcc\xf1\x02",
            "\x02\x01\x00\x00\x00\x00\x01\xc9\xc3\x80\x00\x00\x00\x00\x00\x98\x96\x80",
            "\x05\x00\x00\x00\x00\x00\x02\x62\x5a\x00\x00\x00\x00\x00\x02\x62\x5a\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x4e\xad\x00\xfa\x02\x00\x00\x61\xa8",
        },
    });
}

test "fuzz OP Mainnet OpMainnet fee settlement wei conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzOpMainnetFeeSettlementConservation), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x06\x9b\xe2\xee\x00\xbc\x00\x00\x14\x6b\x00\x00\x00\x00\x00\x59\x2a\x64\x00\x0f\x79\xc5",
            "\x00\x00\x00\x06\xfc\x23\xac\x00\x00\xbc\x00\x0a\x6f\xe0\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00" ++
                "\x00\x00\x00\x03\x00\x00\x03\xe8\x01\x90\x00\x00\x00\x00\x00\x00\xc3\x50\x00\x00\x00\x00\x00\x00\x52\x08",
        },
    });
}

test "fuzz OP Mainnet OpMainnet L1 attributes codec and L1Block storage" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzOpMainnetL1AttributesCodec), .{
        .corpus = &.{
            "",
            "\x03\x00\x00\x00\x00\x01\x73\xcc\xa2\x00\x00\x00\x00\x69\x80\x0e\x2b",
            "\x3d\xb6\xbe\x2b\x00\x00\x14\x6b\x00\x0f\x79\xc5\x00\x00\x00\x00\x00\x00\x00\x02",
            "\x44\x0a\x5e\x20" ++ @as([160]u8, @splat(0x00)),
            "\x3d\xb6\xbe\x2b" ++ @as([174]u8, @splat(0x01)),
        },
    });
}

test "fuzz OP Mainnet OpMainnet host ETH conservation and multi-profile differential parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzOpMainnetHostAndProfileDifferential), .{
        .corpus = &.{
            "\x00\x00\x10\x00\x03\x03\xe8\x00\x00\x64\x00\x00\x00\x10\x07\x01\x00\x05\x00\x00\x00\x00\x2a",
            "\x00\x00\x20\x00\x00\x00\x00\x03\x00\x05\x00\x00\x00\x09\x42\x05\x00\x01\x00\x00\x00\x01\x42" ++
                "\x02\x00\x02\x00\x00\x00\x00\x01\x04\x00\x00\x00\x00\x00\x07\x33",
        },
    });
}
