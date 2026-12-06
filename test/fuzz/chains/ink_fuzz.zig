//! Ink (Kraken OP Stack Superchain L2) Fuzz Testing Suite.
//!
//! 1. `fuzzInkHardforkSchedule`: spec monotonicity over arbitrary timestamps on
//!    Mainnet and Sepolia, typed `BeforeGenesis` / `UnmodeledInkUpgrade` errors,
//!    and the one-second block number <-> timestamp roundtrip.
//! 2. `fuzzInkEip1559Invariants`: `nextBaseFee` over Granite constants and
//!    Holocene / Jovian `extraData`: typed errors, direction around the gas
//!    target, the Jovian minimum base fee, and one-second block enforcement.
//! 3. `fuzzInkFeeSettlementConservation`: exact `u256` wei conservation
//!    (`four vaults + refund == upfront`) across arbitrary L1 attributes.
//! 4. `fuzzInkL1AttributesRoundtrip`: `L1Attributes.slots()` written to a real
//!    `Database` read back through `L1BlockInfo.tryFetch` on every spec.
//! 5. `fuzzInkHostAndProfileDifferential`: random user transactions (0x00, 0x01,
//!    0x02) and minting deposits (0x7E) on `InkHost`, verifying exact ETH
//!    conservation across accounts and the four fee vaults, zero leaked
//!    snapshots, and bit-exact parity between `.portable`, `.optimized` and
//!    `.jit_aggressive`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const primitives = @import("voltaire");
const fuzz_alloc = @import("../fuzz_alloc.zig");

const ink = chains.ink;
const sys = ink.system_contracts;
const InkHost = chains.InkHost;
const InkChain = ink.InkChain;
const OpSpecId = ink.OpSpecId;
const L1Attributes = ink.L1Attributes;
const L1BlockInfo = evm.layer2.optimism.L1BlockInfo;
const executor = evm.layer2.executor;
const DepositParts = evm.layer2.optimism.DepositTransactionParts;
const Address = primitives.Address;
const Database = evm.Database;

const SPECS = ink.hardforks.SUPPORTED_SPECS;

fn readIntAt(comptime T: type, input: []const u8, offset: usize) T {
    const size = @sizeOf(T);
    var buf: [size]u8 = @splat(0);
    if (offset < input.len) {
        const avail = @min(size, input.len - offset);
        @memcpy(buf[0..avail], input[offset .. offset + avail]);
    }
    return std.mem.readInt(T, &buf, .big);
}

fn attributesFrom(input: []const u8, offset: usize) L1Attributes {
    return .{
        .l1_base_fee = readIntAt(u64, input, offset),
        .base_fee_scalar = readIntAt(u32, input, offset + 8),
        .blob_base_fee = readIntAt(u64, input, offset + 12),
        .blob_base_fee_scalar = readIntAt(u32, input, offset + 20),
        .operator_fee_scalar = readIntAt(u32, input, offset + 24),
        .operator_fee_constant = readIntAt(u64, input, offset + 28),
        .da_footprint_gas_scalar = readIntAt(u16, input, offset + 36),
    };
}

// ============================================================================
// 1. Hardfork Schedule Invariants
// ============================================================================

pub fn fuzzInkHardforkSchedule(_: void, input: []const u8) anyerror!void {
    const t1 = readIntAt(u64, input, 0);
    const t2 = t1 +| readIntAt(u32, input, 8);

    for ([_]InkChain{ .mainnet, .sepolia }) |chain| {
        const sched = chain.schedule();
        const s1 = sched.specAt(t1) catch |err| {
            switch (err) {
                error.BeforeGenesis => try std.testing.expect(t1 < sched.genesis_time),
                error.UnmodeledInkUpgrade => {
                    try std.testing.expect(t1 >= sched.karst);
                    try std.testing.expectError(error.UnmodeledInkUpgrade, sched.specAt(t2));
                },
            }
            try std.testing.expectError(err, ink.InkConfig.atTimestamp(chain, t1));
            continue;
        };
        try std.testing.expect(ink.hardforks.isSupported(s1));
        try std.testing.expect(t1 >= sched.activation(s1).?);
        try std.testing.expectEqual(s1, (try ink.InkConfig.atTimestamp(chain, t1)).spec);
        try std.testing.expectEqual(t1, try sched.timestampOf(try sched.blockNumberAt(t1)));
        if (sched.specAt(t2)) |s2| {
            try std.testing.expect(s2.isAtLeast(s1));
            try std.testing.expect(s2.toEthHardfork().isAtLeast(s1.toEthHardfork()));
            try std.testing.expect((try sched.blockNumberAt(t2)) >= try sched.blockNumberAt(t1));
        } else |err| {
            try std.testing.expectEqual(error.UnmodeledInkUpgrade, err);
            try std.testing.expect(t2 >= sched.karst);
        }
    }
}

// ============================================================================
// 2. Superchain EIP-1559 Base Fee Invariants (Granite constants, Holocene / Jovian extraData)
// ============================================================================

const BaseFeeCase = struct {
    chain: InkChain,
    spec: OpSpecId,
    parent: ink.eip1559.ParentHeader,
    denominator: u32,
    elasticity: u32,
    min_base_fee: u64,
};

fn baseFeeCase(input: []const u8, extra: *[ink.eip1559.JOVIAN_EXTRA_DATA_LEN]u8) BaseFeeCase {
    const chain: InkChain = if ((readIntAt(u8, input, 0) & 1) == 0) .mainnet else .sepolia;
    const spec = SPECS[(readIntAt(u8, input, 0) >> 1) % SPECS.len];
    const gas_limit = @max(@as(u64, 1_000), readIntAt(u64, input, 1) % 300_000_000);
    const denominator = readIntAt(u32, input, 33) % 1_024;
    const elasticity = readIntAt(u32, input, 37) % 64;
    const min_base_fee = readIntAt(u64, input, 41);
    const extra_data: []const u8 = if (spec.isAtLeast(.JOVIAN))
        ink.eip1559.encodeExtraData(extra, .{
            .denominator = denominator,
            .elasticity = elasticity,
            .min_base_fee = min_base_fee,
        })
    else if (spec.isAtLeast(.HOLOCENE))
        ink.eip1559.encodeExtraData(extra, .{ .denominator = denominator, .elasticity = elasticity })
    else
        &.{};
    return .{
        .chain = chain,
        .spec = spec,
        .parent = .{
            // Consecutive forks are more than 65,536 seconds apart on both networks.
            .timestamp = chain.schedule().activation(spec).? + readIntAt(u16, input, 49),
            .gas_limit = gas_limit,
            .gas_used = readIntAt(u64, input, 9) % (gas_limit + 1),
            .blob_gas_used = readIntAt(u64, input, 51) % (2 * gas_limit),
            .base_fee = readIntAt(u128, input, 17),
            .extra_data = extra_data,
        },
        .denominator = denominator,
        .elasticity = elasticity,
        .min_base_fee = min_base_fee,
    };
}

pub fn fuzzInkEip1559Invariants(_: void, input: []const u8) anyerror!void {
    var extra: [ink.eip1559.JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
    const case = baseFeeCase(input, &extra);
    const parent = case.parent;
    const child = parent.timestamp + 1;
    try std.testing.expectEqual(case.spec, try case.chain.schedule().specAt(parent.timestamp));
    try std.testing.expectError(
        error.NonConsecutiveTimestamp,
        ink.eip1559.nextBaseFee(case.chain, parent, child + 1 + readIntAt(u8, input, 59)),
    );

    const from_header = case.spec.isAtLeast(.HOLOCENE);
    const defaults = ink.eip1559.defaultParams(case.chain);
    const denominator: u64 = if (from_header) case.denominator else defaults.denominator;
    const elasticity: u64 = if (from_header) case.elasticity else defaults.elasticity;
    const result = ink.eip1559.nextBaseFee(case.chain, parent, child);
    if (denominator == 0) return std.testing.expectError(error.ZeroDenominator, result);
    if (elasticity == 0) return std.testing.expectError(error.ZeroElasticity, result);
    const target = try ink.eip1559.gasTarget(parent.gas_limit, elasticity);
    if (target == 0) return std.testing.expectError(error.ZeroGasTarget, result);

    const fee = try result;
    const jovian = case.spec.isAtLeast(.JOVIAN);
    const metered = if (jovian) @max(parent.gas_used, parent.blob_gas_used.?) else parent.gas_used;
    const floor: u256 = if (jovian) case.min_base_fee else 0;
    try std.testing.expect(fee >= floor);
    if (metered == target) {
        try std.testing.expectEqual(@max(parent.base_fee, floor), fee);
    } else if (metered > target) {
        try std.testing.expect(fee > parent.base_fee);
    } else {
        try std.testing.expect(fee <= @max(parent.base_fee, floor));
    }
    if (from_header) {
        const decoded = (try ink.eip1559.decodeExtraData(case.spec, parent.extra_data)).?;
        try std.testing.expectEqual(case.denominator, decoded.denominator);
        try std.testing.expectEqual(case.elasticity, decoded.elasticity);
        try std.testing.expectEqual(if (jovian) @as(?u64, case.min_base_fee) else null, decoded.min_base_fee);
    }
}

// ============================================================================
// 3. Fee Settlement & Four-Vault Wei Conservation
// ============================================================================

pub fn fuzzInkFeeSettlementConservation(_: void, input: []const u8) anyerror!void {
    const spec = SPECS[readIntAt(u8, input, 0) % SPECS.len];
    const attrs = attributesFrom(input, 1);
    const gas_limit = @max(@as(u64, 21_000), readIntAt(u64, input, 39) % 30_000_000);
    const gas_used = readIntAt(u64, input, 47) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u64, input, 55);
    const tip: u256 = readIntAt(u64, input, 63);

    var envelope: [129]u8 = undefined;
    envelope[0] = 0x02;
    const body_len = @min(input.len, envelope.len - 1);
    @memcpy(envelope[1..][0..body_len], input[0..body_len]);
    const tx = envelope[0 .. 1 + body_len];

    const info = attrs.toL1BlockInfo(spec, 1);
    const s = try ink.fees.settle(info, spec, tx, gas_limit, gas_used, base_fee, base_fee + tip);
    try std.testing.expectEqual(s.upfront_fee, s.total());
    try std.testing.expectEqual(@as(u256, gas_used) * base_fee, s.base_fee_vault);
    try std.testing.expectEqual(@as(u256, gas_used) * tip, s.sequencer_fee_vault);
    try std.testing.expect(s.sender_refund >= @as(u256, gas_limit - gas_used) * (base_fee + tip));
    if (spec.isBefore(.ISTHMUS)) try std.testing.expectEqual(@as(u256, 0), s.operator_fee_vault);
    const full = try ink.fees.settle(info, spec, tx, gas_limit, gas_limit, base_fee, base_fee + tip);
    try std.testing.expect(s.operator_fee_vault <= full.operator_fee_vault);
    try std.testing.expectEqual(s.l1_fee_vault, full.l1_fee_vault);
    try std.testing.expectEqual(s.upfront_fee, full.upfront_fee);

    envelope[0] = 0x7E;
    const deposit = try ink.fees.settle(info, spec, tx, gas_limit, gas_used, base_fee, base_fee + tip);
    try std.testing.expectEqual(ink.fees.Settlement.ZERO, deposit);
}

// ============================================================================
// 4. L1Block Storage Roundtrip
// ============================================================================

pub fn fuzzInkL1AttributesRoundtrip(_: void, input: []const u8) anyerror!void {
    const alloc = fuzz_alloc.get();
    const attrs = attributesFrom(input, 0);
    var db = Database.init(alloc);
    defer db.deinit();
    try db.set_account(sys.L1_BLOCK.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    for (attrs.slots()) |write| try db.set_storage(sys.L1_BLOCK.bytes, write.slot, write.value);

    const l2_block: u256 = readIntAt(u64, input, 38);
    for (SPECS) |spec| {
        const fetched = try L1BlockInfo.tryFetch(Database, &db, l2_block, spec);
        try std.testing.expectEqual(attrs.toL1BlockInfo(spec, l2_block), fetched);
    }

    const scalar = (@as(u256, 1) << 248) | (@as(u256, attrs.blob_base_fee_scalar) << 32) | attrs.base_fee_scalar;
    const decoded = try ink.fees.decodeSystemConfigScalar(scalar);
    try std.testing.expectEqual(attrs.base_fee_scalar, decoded.base_fee_scalar);
    try std.testing.expectEqual(attrs.blob_base_fee_scalar, decoded.blob_base_fee_scalar);
}

// ============================================================================
// 5. Host Execution, ETH Conservation & Multi-Profile Differential Parity
// ============================================================================

const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const TARGET = Address.fromU256(0xC0DE);

/// Deterministic contract driven by fuzz calldata:
/// - byte0 == 1: REVERT
/// - byte0 == 2: CLZ, which is not an opcode before Osaka: exceptional halt
/// - else: CALLDATALOAD(0) -> SSTORE(0, val)
const FUZZ_CONTRACT = [_]u8{
    0x60, 0x00, 0x35, // CALLDATALOAD(0)
    0x60, 0xf8, 0x1c, // SHR 248 -> mode byte
    0x80, 0x60, 0x01, 0x14, 0x60, 0x1b, 0x57, // if mode == 1 -> revert @ 0x1b
    0x80, 0x60, 0x02, 0x14, 0x60, 0x20, 0x57, // if mode == 2 -> clz @ 0x20
    0x50, 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00, // store word & STOP
    0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd, // 0x1b: JUMPDEST; REVERT(0, 0)
    0x5b, 0x50, 0x60, 0x00, 0x35, 0x1e, 0x60, 0x00, 0x55, 0x00, // 0x20: JUMPDEST; CLZ; SSTORE; STOP
};

const RunDigest = struct {
    gas_sum: u64,
    success_mask: u64,
    l1_fee_sum: u256,
    sender_bal: u256,
    recip_bal: u256,
    target_bal: u256,
    vaults: [sys.FEE_VAULTS.len]u256,
    slot0: u256,
};

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |account| account.balance else 0;
}

fn stepTransaction(input: []const u8, step: usize, base_fee: u64, nonce: u64, buf: *[2][33]u8) executor.Transaction {
    const off = 44 + step * 8;
    const op = readIntAt(u8, input, off) % 5;
    const tip: u64 = readIntAt(u16, input, off + 1);
    const val: u256 = readIntAt(u32, input, off + 3);
    const data = &buf[0];
    data.* = @splat(0);
    data[0] = op;
    data[31] = readIntAt(u8, input, off + 7);
    const kind: u8 = if (op == 4) 0x7E else switch (step % 3) {
        0 => 0x02,
        1 => 0x00,
        else => 0x01,
    };
    const envelope = &buf[1];
    envelope[0] = kind;
    @memcpy(envelope[1..], data[0..32]);
    return .{
        .sender = SENDER,
        .envelope = envelope,
        .gas_limit = 300_000,
        .fee = if (kind == 0x02)
            .{ .dynamic = .{ .max_fee_per_gas = base_fee + tip, .max_priority_fee_per_gas = tip } }
        else if (kind == 0x7E)
            .{ .legacy = 0 }
        else
            .{ .legacy = base_fee + tip },
        .base_fee = base_fee,
        .value = val,
        .nonce = nonce,
        .to = if (op == 0) RECIPIENT else TARGET,
        .input = if (op == 0) &.{} else data[0..32],
        .deposit = if (kind == 0x7E) DepositParts.deposit(@splat(0x11), @intCast(val), false) else null,
    };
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
    const timestamp = ink.hardforks.MAINNET.jovian + 86_400;
    var host = try InkHost(.mainnet, .JOVIAN, profile).init(alloc, &db, .{
        .chain_id = 57_073,
        .number = timestamp - ink.hardforks.MAINNET.genesis_time,
        .timestamp = timestamp,
        .gas_limit = 30_000_000,
        .coinbase = sys.SEQUENCER_FEE_VAULT,
        .base_fee = base_fee,
    });
    defer host.deinit();
    // Bound the L1 fee so the funded sender always covers it: at most 1000 gwei L1 fees
    // and scalars of 2 (base fee scalar precision is 1e6).
    var attrs = attributesFrom(input, 4);
    attrs.l1_base_fee %= 1_000_000_000_000;
    attrs.blob_base_fee %= 1_000_000_000_000;
    attrs.base_fee_scalar %= 2_000_000;
    attrs.blob_base_fee_scalar %= 2_000_000;
    try host.applyL1Attributes(attrs);

    const steps = @min(@as(usize, 4), (input.len / 8) + 1);
    var digest = std.mem.zeroes(RunDigest);
    var minted: u256 = 0;
    var step: usize = 0;
    while (step < steps) : (step += 1) {
        var buf: [2][33]u8 = undefined;
        const tx = stepTransaction(input, step, base_fee, step, &buf);
        const depth_before = db.snapshot_depth();
        var r = try host.execute(tx);
        defer r.deinit(alloc);
        if (tx.deposit != null) minted += tx.value;
        digest.gas_sum +|= r.gas_used;
        digest.l1_fee_sum += r.l1_fee_paid;
        if (r.success) digest.success_mask |= (@as(u64, 1) << @intCast(step));
        try std.testing.expectEqual(depth_before, db.snapshot_depth());
        try std.testing.expectEqual(@as(u64, step + 1), try db.get_nonce(SENDER.bytes));
    }

    digest.sender_bal = try balanceOf(&db, SENDER);
    digest.recip_bal = try balanceOf(&db, RECIPIENT);
    digest.target_bal = try balanceOf(&db, TARGET);
    var vault_total: u256 = 0;
    for (sys.FEE_VAULTS, 0..) |vault, i| {
        digest.vaults[i] = try balanceOf(&db, vault);
        vault_total += digest.vaults[i];
    }
    digest.slot0 = try db.get_storage(TARGET.bytes, 0);
    // Strict ETH conservation: deposits mint, nothing else creates or destroys wei.
    try std.testing.expectEqual(
        initial_bal + minted,
        digest.sender_bal + digest.recip_bal + digest.target_bal + vault_total,
    );
    try std.testing.expectEqual(digest.l1_fee_sum, digest.vaults[2]);
    return digest;
}

pub fn fuzzInkHostAndProfileDifferential(_: void, input: []const u8) anyerror!void {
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

test "fuzz Ink hardfork schedule monotonicity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzInkHardforkSchedule), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x67\x53\x16\x6b\x00\x00\x00\x01",
            "\x00\x00\x00\x00\x67\xda\xdc\x2f\x00\x00\x00\x01",
            "\x00\x00\x00\x00\x69\x2f\x0e\x80\x01\x1f\x66\x01",
            "\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x01",
        },
    });
}

test "fuzz Ink Superchain EIP-1559 invariants" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzInkEip1559Invariants), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x00\x01\xc9\xc3\x80\x00\x00\x00\x00\x00\x4c\x4b\x40",
            "\x02" ++ "\x00\x00\x00\x00\x01\xc9\xc3\x80" ++ "\x00\x00\x00\x00\x01\x31\x2d\x00" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x00\x98\x96\x80" ++ "\x00\x00\x00\x0a\x00\x00\x00\x02",
            "\x06" ++ "\x00\x00\x00\x00\x01\xc9\xc3\x80" ++ "\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x13\x88" ++
                "\x00\x00\x00\xfa\x00\x00\x00\x06" ++ "\x00\x00\x00\x00\x00\x00\x13\x88",
            "\x07" ++ "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff",
        },
    });
}

test "fuzz Ink fee settlement four-vault wei conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzInkFeeSettlementConservation), .{
        .corpus = &.{
            "",
            "\x03\x00\x00\x00\x06\xfc\x23\xac\x00\x00\x00\x05\x58\x00\x00\x00\x00\x77\x35\x94\x00\x00\x0c\x5f\xc5",
            "\x02" ++ "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff",
            "\x00" ++ "\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11\x11",
        },
    });
}

test "fuzz Ink L1Block attributes storage roundtrip" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzInkL1AttributesRoundtrip), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x06\xfc\x23\xac\x00\x00\x00\x05\x58\x00\x00\x00\x00\x77\x35\x94\x00\x00\x0c\x5f\xc5",
            "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff",
        },
    });
}

test "fuzz Ink host ETH conservation and multi-profile differential parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzInkHostAndProfileDifferential), .{
        .corpus = &.{
            "\x00\x00\x10\x00" ++ ("\x00\x00\x00\x06\xfc\x23\xac\x00\x00\x00\x05\x58\x00\x00\x00\x00\x77\x35\x94\x00" ++
                "\x00\x0c\x5f\xc5\x00\x00\x00\x03\x00\x00\x00\x00\x00\x00\x03\xe8\x01\x90\x00\x00") ++
                "\x00\x00\x64\x00\x00\x00\x05\x00" ++ "\x03\x00\x05\x00\x00\x00\x00\x07" ++
                "\x04\x00\x01\x00\x00\x10\x00\x42" ++ "\x01\x00\x02\x00\x00\x00\x01\x09",
            "\x00\x00\x20\x00" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x02\x00\x05\x00\x00\x00\x00\x02" ++
                "\x04\x00\x01\x00\x00\x00\x00\x42",
        },
    });
}
