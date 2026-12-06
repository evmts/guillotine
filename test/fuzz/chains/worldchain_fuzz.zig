//! World Chain Fuzz Testing Suite.
//!
//! 1. `fuzzWorldChainHardforkSchedule`: spec monotonicity over arbitrary timestamps on
//!    Mainnet and Sepolia, fail-closed handling before genesis and from Karst, and
//!    the two-second block grid.
//! 2. `fuzzWorldChainEip1559Invariants`: `nextBaseFee` direction around the gas target,
//!    the Jovian minimum base fee, and Holocene/Jovian `extraData` roundtrips.
//! 3. `fuzzWorldChainFeeSettlementConservation`: exact `u256` wei conservation
//!    (four vaults + refund == up-front debit) and the `L1Block` slot roundtrip.
//! 4. `fuzzWorldChainPbhNullifierAndQuota`: external nullifier encode/decode, period
//!    and monthly-quota checks against the Gregorian calendar, and blockspace accounting.
//! 5. `fuzzWorldChainPbhCalldata`: the `handleAggregatedOps` decoder and PBH validator
//!    on arbitrary and mutated calldata: never a crash, encode/decode roundtrip exact.
//! 6. `fuzzWorldChainHostAndProfileDifferential`: random user transactions, deposits
//!    and entry point calls on `WorldChainHost`, with exact ETH conservation, zero
//!    leaked snapshots, and bit-exact parity between `.portable`, `.optimized` and
//!    `.jit_aggressive`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const primitives = @import("voltaire");
const fuzz_alloc = @import("../fuzz_alloc.zig");

const wc = chains.worldchain;
const sc = wc.system_contracts;
const pbh = wc.pbh;
const host_mod = chains.hosts.worldchain;
const WorldChainHost = chains.WorldChainHost;
const WorldChain = wc.WorldChain;
const OpSpecId = wc.OpSpecId;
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
// 1. Hardfork Schedule
// ============================================================================

pub fn fuzzWorldChainHardforkSchedule(_: void, input: []const u8) anyerror!void {
    const t1 = readIntAt(u64, input, 0);
    const delta = readIntAt(u32, input, 8);
    const t2 = t1 +| delta;

    for ([_]WorldChain{ .mainnet, .sepolia }) |chain| {
        const sched = chain.schedule();
        if (sched.specAt(t1)) |s1| {
            try std.testing.expect(wc.hardforks.isSupported(s1));
            try std.testing.expect(t1 >= sched.activation(s1).?);
            try std.testing.expectEqual(s1, (try wc.WorldChainConfig.atTimestamp(chain, t1)).spec);
            if (sched.specAt(t2)) |s2| {
                try std.testing.expect(s2.isAtLeast(s1));
                try std.testing.expect(s2.toEthHardfork().isAtLeast(s1.toEthHardfork()));
            } else |err| {
                try std.testing.expectEqual(error.UnmodeledKarstUpgrade, err);
                try std.testing.expect(t2 >= sched.karst);
            }
        } else |err| switch (err) {
            error.BeforeGenesis => try std.testing.expect(t1 < sched.genesis_time),
            error.UnmodeledKarstUpgrade => try std.testing.expect(t1 >= sched.karst),
        }
        if (sched.blockNumberAt(t1)) |number| {
            try std.testing.expectEqual(t1, try sched.blockTimestamp(number));
        }
        const number = readIntAt(u32, input, 12);
        const ts = try sched.blockTimestamp(number);
        try std.testing.expectEqual(@as(?u64, number), sched.blockNumberAt(ts));
    }
}

// ============================================================================
// 2. EIP-1559 Base Fee
// ============================================================================

pub fn fuzzWorldChainEip1559Invariants(_: void, input: []const u8) anyerror!void {
    const chain: WorldChain = if (readIntAt(u8, input, 0) & 1 == 0) .mainnet else .sepolia;
    const sched = chain.schedule();
    const spec = wc.hardforks.SUPPORTED_SPECS[readIntAt(u8, input, 1) % wc.hardforks.SUPPORTED_SPECS.len];
    // A parent two blocks into `spec`, so the child shares the spec.
    const parent_time = sched.activation(spec).? + 4;
    const gas_limit = @max(@as(u64, 1_000), readIntAt(u64, input, 2) % 400_000_000);
    const gas_used = readIntAt(u64, input, 10) % (gas_limit + 1);
    const blob_gas_used = readIntAt(u64, input, 18) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u64, input, 26);
    const denominator = @max(@as(u32, 1), readIntAt(u16, input, 34));
    const elasticity = @max(@as(u32, 1), readIntAt(u8, input, 36));
    const min_base_fee: u64 = readIntAt(u32, input, 37);

    var buf: [wc.eip1559.JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
    const holocene_plus = spec.isAtLeast(.HOLOCENE);
    const jovian = spec.isAtLeast(.JOVIAN);
    const extra: []const u8 = if (holocene_plus) wc.eip1559.encodeExtraData(&buf, .{
        .denominator = denominator,
        .elasticity = elasticity,
        .min_base_fee = if (jovian) min_base_fee else null,
    }) else &.{};
    if (holocene_plus) {
        const decoded = (try wc.eip1559.decodeExtraData(spec, extra)).?;
        try std.testing.expectEqual(denominator, decoded.denominator);
        try std.testing.expectEqual(elasticity, decoded.elasticity);
        try std.testing.expectEqual(@as(?u64, if (jovian) min_base_fee else null), decoded.min_base_fee);
    }

    const parent = wc.eip1559.Parent{
        .gas_limit = gas_limit,
        .gas_used = gas_used,
        .blob_gas_used = if (jovian) blob_gas_used else null,
        .base_fee = base_fee,
        .extra_data = extra,
    };
    const effective_elasticity: u64 = if (holocene_plus) elasticity else wc.eip1559.CONSTANTS.elasticity;
    const target = gas_limit / effective_elasticity;
    const next = wc.eip1559.nextBaseFee(chain, parent_time, parent) catch |err| {
        try std.testing.expectEqual(error.ZeroGasTarget, err);
        try std.testing.expectEqual(@as(u64, 0), target);
        return;
    };
    try wc.eip1559.verifyBaseFee(chain, parent_time, parent, next);
    try std.testing.expectError(error.BaseFeeMismatch, wc.eip1559.verifyBaseFee(chain, parent_time, parent, next + 1));

    const floor: u256 = if (jovian) min_base_fee else 0;
    const metered = if (jovian) @max(gas_used, blob_gas_used) else gas_used;
    try std.testing.expect(next >= floor);
    if (metered == target) {
        try std.testing.expectEqual(@max(base_fee, floor), next);
    } else if (metered > target) {
        try std.testing.expect(next > base_fee or next == floor);
    } else {
        try std.testing.expect(next <= @max(base_fee, floor));
    }
}

// ============================================================================
// 3. Fee Settlement
// ============================================================================

pub fn fuzzWorldChainFeeSettlementConservation(_: void, input: []const u8) anyerror!void {
    const spec = wc.hardforks.SUPPORTED_SPECS[readIntAt(u8, input, 0) % wc.hardforks.SUPPORTED_SPECS.len];
    const gas_limit = @max(@as(u64, 21_000), readIntAt(u64, input, 1) % 100_000_000);
    const gas_used = readIntAt(u64, input, 9) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u64, input, 17);
    const tip: u256 = readIntAt(u64, input, 25);
    const attrs = wc.L1Attributes{
        .l1_base_fee = readIntAt(u64, input, 33),
        .base_fee_scalar = readIntAt(u32, input, 41),
        .blob_base_fee = readIntAt(u64, input, 45),
        .blob_base_fee_scalar = readIntAt(u32, input, 53),
        .operator_fee_scalar = readIntAt(u32, input, 57),
        .operator_fee_constant = readIntAt(u64, input, 61),
        .da_footprint_gas_scalar = readIntAt(u16, input, 69),
    };
    var envelope: [1 + 96]u8 = undefined;
    envelope[0] = 0x02;
    for (envelope[1..], 0..) |*byte, i| byte.* = readIntAt(u8, input, 71 + i % 32);

    const info = attrs.toL1BlockInfo(spec, 7);
    const s = try wc.fees.settle(info, spec, &envelope, gas_limit, gas_used, base_fee, base_fee + tip);
    try std.testing.expectEqual(s.upfront_fee, s.total());
    try std.testing.expectEqual(@as(u256, gas_used) * base_fee, s.base_fee_vault);
    try std.testing.expectEqual(@as(u256, gas_used) * tip, s.sequencer_fee_vault);
    if (spec.isBefore(.ISTHMUS)) try std.testing.expectEqual(@as(u256, 0), s.operator_fee_vault);
    try std.testing.expectError(
        error.GasUsedExceedsGasLimit,
        wc.fees.settle(info, spec, &envelope, gas_limit, gas_limit + 1, base_fee, base_fee + tip),
    );
    envelope[0] = 0x7E;
    const deposit = try wc.fees.settle(info, spec, &envelope, gas_limit, gas_used, base_fee, base_fee + tip);
    try std.testing.expectEqual(wc.fees.Settlement.ZERO, deposit);

    // The slots a block's L1 attributes deposit writes read back as the same `L1BlockInfo`.
    var db = Database.init(fuzz_alloc.get());
    defer db.deinit();
    for (attrs.slots()) |write| try db.set_storage(sc.L1_BLOCK.bytes, write.slot, write.value);
    const fetched = try wc.fees.L1BlockInfo.tryFetch(Database, &db, 7, spec);
    try std.testing.expectEqual(info, fetched);
}

// ============================================================================
// 4. PBH External Nullifier, Monthly Quota and Verified Blockspace
// ============================================================================

pub fn fuzzWorldChainPbhNullifierAndQuota(_: void, input: []const u8) anyerror!void {
    const nullifier = wc.pbh_nullifier;
    const timestamp = readIntAt(u64, input, 0) % 8_000_000_000;
    const quota = readIntAt(u16, input, 8);
    const nonce = readIntAt(u16, input, 10);
    const marker = nullifier.DateMarker.fromTimestamp(timestamp);
    try std.testing.expect(marker.month >= 1 and marker.month <= 12);
    try std.testing.expect(marker.year >= 1970);
    // A later timestamp never maps to an earlier period.
    const later = nullifier.DateMarker.fromTimestamp(timestamp + readIntAt(u32, input, 12));
    try std.testing.expect(later.year > marker.year or (later.year == marker.year and later.month >= marker.month));

    const current = nullifier.ExternalNullifier{ .year = @intCast(marker.year), .month = marker.month, .nonce = nonce };
    const word = try current.encode();
    try std.testing.expect(word <= nullifier.MAX_ENCODED);
    try std.testing.expectEqual(current, try nullifier.ExternalNullifier.decode(word));
    if (nullifier.verify(word, quota, timestamp)) |ok| {
        try std.testing.expect(nonce < quota);
        try std.testing.expectEqual(current, ok);
        try std.testing.expectEqual(quota - nonce - 1, nullifier.remainingQuota(nonce, quota));
    } else |err| {
        try std.testing.expectEqual(error.NonceOverQuota, err);
        try std.testing.expect(nonce >= quota);
        try std.testing.expectEqual(@as(u16, 0), nullifier.remainingQuota(nonce, quota));
    }
    // An arbitrary word decodes only when it fits 48 bits with version 1.
    const raw: u256 = readIntAt(u128, input, 16);
    if (nullifier.ExternalNullifier.decode(raw)) |decoded| {
        try std.testing.expect(raw <= nullifier.MAX_ENCODED and decoded.version == nullifier.VERSION_V1);
    } else |_| {
        try std.testing.expect(raw > nullifier.MAX_ENCODED or @as(u8, @truncate(raw)) != nullifier.VERSION_V1);
    }

    // Verified blockspace: PBH gas never exceeds the capacity share of the block.
    const alloc = fuzz_alloc.get();
    const block_gas = @max(@as(u64, 1_000_000), readIntAt(u64, input, 32) % 400_000_000);
    const capacity = readIntAt(u8, input, 40) % 101;
    var space = try wc.pbh_builder.BlockSpace.init(block_gas, capacity);
    defer space.deinit(alloc);
    var pbh_gas: u64 = 0;
    for (0..6) |step| {
        const gas = readIntAt(u32, input, 41 + step * 5) % 20_000_000;
        const hash: u256 = readIntAt(u8, input, 45 + step * 5) % 8;
        const used_before = space.spentHashes().len;
        switch (try space.admitPbh(alloc, gas, &.{hash})) {
            .admitted => {
                space.reserveSpendGas(1) catch |err| {
                    try std.testing.expectEqual(error.BlockGasExhausted, err);
                    return;
                };
                try space.commit(gas);
                pbh_gas += gas;
                try std.testing.expectEqual(used_before + 1, space.spentHashes().len);
            },
            .rejected => |reason| if (reason == .duplicate_nullifier) {
                try std.testing.expectEqual(used_before, space.spentHashes().len);
            },
        }
    }
    try std.testing.expect(pbh_gas <= space.verified_gas_limit);
    try std.testing.expect(@as(u128, space.verified_gas_limit) * 100 <= @as(u128, block_gas) * capacity);
    const spent = space.spentHashes().len;
    if (spent == 0) {
        try std.testing.expect(space.spendGasLimit() == null);
        try std.testing.expectEqual(block_gas, space.effective_gas_limit);
    } else {
        try std.testing.expectEqual(block_gas - space.spendGasLimit().?, space.effective_gas_limit);
    }
}

// ============================================================================
// 5. PBH Calldata Decoder and Validator
// ============================================================================

const FuzzRoots = struct {
    pub fn contains(_: *const FuzzRoots, root: u256) bool {
        return root & 1 == 0;
    }
};

pub fn fuzzWorldChainPbhCalldata(_: void, input: []const u8) anyerror!void {
    const abi = wc.pbh_abi;
    const encode = wc.pbh_encode;
    const roots = FuzzRoots{};
    const ctx = pbh.Context(FuzzRoots){
        .entry_point = sc.PBH_ENTRY_POINT,
        .signature_aggregator = sc.MAINNET_PBH_SIGNATURE_AGGREGATOR,
        .limits = .{ .num_pbh_per_month = readIntAt(u16, input, 0), .gas_limit = 15_000_000 },
        .timestamp = wc.hardforks.MAINNET.jovian + readIntAt(u32, input, 2),
        .roots = &roots,
    };

    // Arbitrary bytes behind the selector: an error or a self-consistent bundle, never a crash.
    var raw: [4 + 1024]u8 = undefined;
    @memcpy(raw[0..4], &abi.HANDLE_AGGREGATED_OPS_SELECTOR);
    const raw_len = @min(input.len, raw.len - 4);
    @memcpy(raw[4 .. 4 + raw_len], input[0..raw_len]);
    if (abi.decodeBundle(raw[0 .. 4 + raw_len])) |bundle| {
        for (0..@min(bundle.groupCount(), 4)) |g| {
            const group = try bundle.group(g);
            for (0..@min(group.opCount(), 4)) |i| _ = (try group.userOp(i)).signalHash();
        }
    } else |_| {}
    if (pbh.classify(sc.PBH_ENTRY_POINT, 1_000_000, raw[0 .. 4 + raw_len], ctx)) |verdict| {
        try std.testing.expect(verdict == .pbh or verdict == .ordinary);
    } else |_| {}
    try std.testing.expect((try pbh.classify(sc.L1_BLOCK, 1_000_000, raw[0 .. 4 + raw_len], ctx)) == .ordinary);
    try std.testing.expectError(error.PbhGasLimitExceeded, pbh.classify(sc.PBH_ENTRY_POINT, 15_000_001, input, ctx));

    // A canonical bundle built from the input decodes back to the same fields.
    const op_count: usize = 1 + readIntAt(u8, input, 6) % 3;
    const data_len: usize = readIntAt(u8, input, 7) % 40;
    var call_data: [40]u8 = undefined;
    for (&call_data, 0..) |*byte, i| byte.* = readIntAt(u8, input, 8 + i % 16);
    var ops: [3]encode.UserOpSpec = undefined;
    var payloads: [3]pbh.PbhPayload = undefined;
    for (0..op_count) |i| {
        ops[i] = .{
            .sender = Address.fromU256(readIntAt(u64, input, 24 + i)),
            .nonce = readIntAt(u64, input, 32 + i),
            .call_data = call_data[0..data_len],
            .signature = call_data[0 .. data_len / 2],
        };
        payloads[i] = .{
            .root = readIntAt(u64, input, 40 + i),
            .external_nullifier = readIntAt(u64, input, 48 + i) & 0xFFFF_FFFF_FFFF,
            .nullifier_hash = readIntAt(u64, input, 56 + i),
            .proof = @splat(readIntAt(u64, input, 64 + i)),
        };
        // Half the inputs carry a well-formed quota claim (known root, current period,
        // distinct nonces and hashes), so validation reaches the Semaphore verifier.
        if (readIntAt(u8, input, 77) & 1 == 0) {
            const now = wc.pbh_nullifier.DateMarker.fromTimestamp(ctx.timestamp);
            const claim = wc.pbh_nullifier.ExternalNullifier{
                .year = @intCast(now.year),
                .month = now.month,
                .nonce = @intCast(i),
            };
            payloads[i].root &= ~@as(u256, 1);
            payloads[i].external_nullifier = try claim.encode();
            payloads[i].nullifier_hash = (payloads[i].nullifier_hash << 2) | i;
        }
    }
    const groups = [_]encode.GroupSpec{.{
        .ops = ops[0..op_count],
        .aggregator = sc.MAINNET_PBH_SIGNATURE_AGGREGATOR,
        .payloads = payloads[0..op_count],
    }};
    var buf: [4096]u8 = undefined;
    const calldata = try encode.encodeBundle(&buf, &groups, Address.fromU256(0xBEEF));
    try std.testing.expectEqual(try encode.bundleLen(&groups), calldata.len);
    const bundle = try abi.decodeBundle(calldata);
    const group = try bundle.group(0);
    const decoded_payloads = try abi.PayloadArray.decode(group.signature);
    try std.testing.expectEqual(op_count, group.opCount());
    try std.testing.expectEqual(op_count, decoded_payloads.count);
    for (0..op_count) |i| {
        const op = try group.userOp(i);
        try std.testing.expect(op.sender.equals(ops[i].sender));
        try std.testing.expectEqual(ops[i].nonce, op.nonce);
        try std.testing.expectEqualSlices(u8, ops[i].call_data, op.call_data);
        try std.testing.expectEqual(payloads[i], try decoded_payloads.get(i));
    }
    // The proofs are random words, so validation must end in a PBH error, not acceptance.
    if (pbh.validateBundle(calldata, ctx)) |_| return error.ForgedProofAccepted else |_| {}

    // One flipped byte and every truncation: still no crash, and no acceptance.
    var mutated: [4096]u8 = undefined;
    @memcpy(mutated[0..calldata.len], calldata);
    mutated[4 + readIntAt(u16, input, 72) % (calldata.len - 4)] ^= readIntAt(u8, input, 74) | 1;
    if (pbh.validateBundle(mutated[0..calldata.len], ctx)) |_| return error.ForgedProofAccepted else |_| {}
    const cut = 4 + readIntAt(u16, input, 75) % (calldata.len - 4);
    try std.testing.expectError(error.InvalidCalldata, pbh.validateBundle(calldata[0..cut], ctx));
}

// ============================================================================
// 6. Real-EVM Host Conservation & Multi-Profile Differential
// ============================================================================

const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const TARGET = Address.fromU256(0xC0DE);

/// Deterministic contract driven by fuzz calldata:
/// - byte0 == 1: REVERT
/// - byte0 == 2: INVALID (halts and burns all gas)
/// - else: CALLDATALOAD(0) -> SSTORE(0, word)
const FUZZ_CONTRACT = [_]u8{
    0x60, 0x00, 0x35, // CALLDATALOAD(0)
    0x60, 0xf8, 0x1c, // SHR 248 -> mode byte
    0x80, 0x60, 0x01, 0x14, 0x60, 0x1b, 0x57, // if mode == 1 -> revert @ 0x1b
    0x80, 0x60, 0x02, 0x14, 0x60, 0x21, 0x57, // if mode == 2 -> invalid @ 0x21
    0x50, 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00, // store word & STOP
    0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd, // 0x1b: JUMPDEST; REVERT(0, 0)
    0x5b, 0xfe, // 0x21: JUMPDEST; INVALID
};

const RunDigest = struct {
    gas_sum: u64,
    success_mask: u64,
    reject_mask: u64,
    sender_bal: u256,
    recip_bal: u256,
    sequencer_vault: u256,
    base_vault: u256,
    l1_vault: u256,
    operator_vault: u256,
    slot0: u256,
};

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |account| account.balance else 0;
}

fn seedHostState(db: *Database, initial: u256) !void {
    try db.set_account(SENDER.bytes, .{
        .balance = initial,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    for ([_]Address{ TARGET, sc.PBH_ENTRY_POINT }) |addr| {
        const code_hash = try db.set_code(&FUZZ_CONTRACT);
        try db.set_account(addr.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = code_hash,
            .storage_root = @splat(0),
        });
    }
    try db.set_storage(sc.PBH_ENTRY_POINT.bytes, pbh.PBH_GAS_LIMIT_SLOT, pbh.MAINNET_PBH_GAS_LIMIT);
    try db.set_storage(sc.PBH_ENTRY_POINT.bytes, pbh.PBH_NONCE_LIMIT_SLOT, @as(u256, 30) << 160);
}

fn runProfileSequence(comptime profile: chains.EvmProfile, input: []const u8) !RunDigest {
    const alloc = fuzz_alloc.get();
    var db = Database.init(alloc);
    defer db.deinit();
    const initial: u256 = 1_000_000_000_000_000_000_000;
    try seedHostState(&db, initial);

    const base_fee: u256 = 1_000 + (readIntAt(u32, input, 0) % 1_000_000);
    const timestamp = wc.hardforks.MAINNET.jovian + 1;
    var host = try WorldChainHost(.mainnet, .JOVIAN, profile).init(alloc, &db, .{
        .chain_id = 480,
        .number = wc.hardforks.MAINNET.blockNumberAt(timestamp).?,
        .timestamp = timestamp,
        .gas_limit = 100_000_000,
        .coinbase = sc.SEQUENCER_FEE_VAULT,
        .base_fee = base_fee,
    });
    defer host.deinit();
    var attrs = wc.L1Attributes.MAINNET_OBSERVED;
    attrs.operator_fee_scalar = readIntAt(u8, input, 4);
    attrs.operator_fee_constant = readIntAt(u16, input, 5);
    try host.applyL1Attributes(attrs);

    const steps = @min(@as(usize, 4), (input.len / 8) + 1);
    var digest = std.mem.zeroes(RunDigest);
    var minted: u256 = 0;
    var nonce: u64 = 0;
    var step: usize = 0;
    while (step < steps) : (step += 1) {
        const off = 7 + step * 8;
        const op = readIntAt(u8, input, off) % 6;
        const tip: u256 = readIntAt(u16, input, off + 1);
        var data: [36]u8 = @splat(0);
        data[0] = op;
        data[31] = readIntAt(u8, input, off + 7);
        var envelope: [64]u8 = @splat(readIntAt(u8, input, off + 6));
        envelope[0] = if (op == 5) 0x7E else 0x02;
        const mint: u128 = readIntAt(u32, input, off + 3);
        var tx = host_mod.Transaction{
            .sender = SENDER,
            .envelope = &envelope,
            .gas_limit = 300_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = base_fee + tip, .max_priority_fee_per_gas = tip } },
            .base_fee = base_fee,
            .value = if (op == 0) readIntAt(u32, input, off + 3) else 0,
            .nonce = nonce,
            .to = switch (op) {
                0 => RECIPIENT,
                3, 4 => sc.PBH_ENTRY_POINT,
                else => TARGET,
            },
            .input = if (op == 0) &.{} else &data,
        };
        // op 3: a `handleAggregatedOps` selector with a garbage body, rejected as
        // undecodable PBH calldata. op 4: any other call to the entry point is ordinary.
        if (op == 3) @memcpy(data[0..4], &wc.pbh_abi.HANDLE_AGGREGATED_OPS_SELECTOR);
        if (op == 5) {
            tx.fee = .{ .legacy = 0 };
            tx.deposit = host_mod.DepositParts.deposit(@as([32]u8, @splat(0xD0)), mint, false);
        }
        const depth_before = db.snapshot_depth();
        if (host.include(tx)) |included| {
            var receipt = included.receipt;
            defer receipt.deinit(alloc);
            try std.testing.expect(!included.is_pbh);
            nonce += 1;
            if (op == 5) minted += mint;
            digest.gas_sum +|= receipt.gas_used;
            if (receipt.success) digest.success_mask |= (@as(u64, 1) << @intCast(step));
        } else |err| {
            try std.testing.expectEqual(error.InvalidCalldata, err);
            try std.testing.expectEqual(@as(u8, 3), op);
            digest.reject_mask |= (@as(u64, 1) << @intCast(step));
        }
        try std.testing.expectEqual(depth_before, db.snapshot_depth());
    }

    digest.sender_bal = try balanceOf(&db, SENDER);
    digest.recip_bal = try balanceOf(&db, RECIPIENT);
    digest.sequencer_vault = try balanceOf(&db, sc.SEQUENCER_FEE_VAULT);
    digest.base_vault = try balanceOf(&db, sc.BASE_FEE_VAULT);
    digest.l1_vault = try balanceOf(&db, sc.L1_FEE_VAULT);
    digest.operator_vault = try balanceOf(&db, sc.OPERATOR_FEE_VAULT);
    digest.slot0 = try db.get_storage(TARGET.bytes, 0);
    // Strict ETH conservation: the only new wei is what deposits minted.
    const vaults = digest.sequencer_vault + digest.base_vault + digest.l1_vault + digest.operator_vault;
    try std.testing.expectEqual(initial + minted, digest.sender_bal + digest.recip_bal + vaults);
    try std.testing.expectEqual(digest.gas_sum, host.space.cumulative_gas_used);
    return digest;
}

pub fn fuzzWorldChainHostAndProfileDifferential(_: void, input: []const u8) anyerror!void {
    const baseline = try runProfileSequence(.portable, input);
    const profiles = [_]chains.EvmProfile{ .optimized, .jit_aggressive };
    inline for (profiles) |profile| {
        const cur = try runProfileSequence(profile, input);
        try std.testing.expectEqual(baseline, cur);
    }
}

// ============================================================================
// std.testing.fuzz Registrations (with leak checks via fuzz_alloc)
// ============================================================================

test "fuzz World Chain (WorldChain) hardfork schedule monotonicity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzWorldChainHardforkSchedule), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x66\x7a\xf7\x17\x00\x00\x00\x02\x00\x00\x00\x01",
            "\x00\x00\x00\x00\x69\xf3\xeb\x80\x00\x00\x00\x01\x00\x00\x10\x00",
            "\x00\x00\x00\x00\x6a\xb1\x1d\x3f\x00\x00\x00\x01\x01\xbc\x7a\x55",
            "\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x01",
        },
    });
}

test "fuzz World Chain (WorldChain) EIP-1559 base fee invariants" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzWorldChainEip1559Invariants), .{
        .corpus = &.{
            "",
            "\x00\x02\x00\x00\x00\x00\x05\xf5\xe1\x00\x00\x00\x00\x00\x05\xf5\xe1\x00",
            "\x01\x05\x00\x00\x00\x00\x10\xb0\x76\x00\x00\x00\x00\x00\x00\x0f\x42\x40" ++
                "\x00\x00\x00\x00\x00\x06\x1a\x80" ++
                "\x00\x00\x00\x00\x00\x07\xa1\x20\x00\x64\x16\x00\x07\xa1\x20",
            "\x00\x03\x00\x00\x00\x00\x00\x00\x03\xe8\x00\x00\x00\x00\x00\x00\x00\x01" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x01\xff",
        },
    });
}

test "fuzz World Chain (WorldChain) fee settlement wei conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzWorldChainFeeSettlementConservation), .{
        .corpus = &.{
            "",
            "\x05\x00\x00\x00\x00\x00\x01\x86\xa0\x00\x00\x00\x00\x00\x00\xa8\x61\x00\x00\x00\x00\x00\x07\xa1\x20",
            "\x04\x00\x00\x00\x00\x00\x00\x52\x08\x00\x00\x00\x00\x00\x00\x52\x08\x00\x00\x00\x00\x00\x00\x00\x01" ++
                "\x00\x00\x00\x00\x00\x00\x00\x02\x00\x00\x00\x00\x09\xea\x7c\x16\x00\x00\x21\xf9",
        },
    });
}

test "fuzz World Chain (WorldChain) PBH external nullifier and monthly quota" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzWorldChainPbhNullifierAndQuota), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x69\xf3\xeb\x80\x00\x1e\x00\x1d\x00\x27\x8d\x00",
            "\x00\x00\x00\x00\x69\xf3\xeb\x7f\xff\xff\xff\xff\x00\x00\x00\x01" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x07\xea\x05\x00\x00\x01" ++
                "\x00\x00\x00\x00\x05\xf5\xe1\x00\x46\x00\x0f\x42\x40\x01\x00\x0f\x42\x40\x01",
        },
    });
}

test "fuzz World Chain (WorldChain) PBH calldata decoder and validator" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzWorldChainPbhCalldata), .{
        .corpus = &.{
            "",
            "\x00\x1e\x00\x00\x00\x01\x02\x04\xde\xad\xbe\xef",
            "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x00\x00\x00\x00\x00\x40\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xbe\xef",
        },
    });
}

test "fuzz World Chain (WorldChain) host ETH conservation and multi-profile differential parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzWorldChainHostAndProfileDifferential), .{
        .corpus = &.{
            "\x00\x00\x10\x00\x02\x03\xe8\x00\x00\x64\x00\x00\x10\x00\x07\x05\x00\x05\x00\x0f\x42\x40\x00\x00",
            "\x00\x07\xa1\x20\x00\x00\x00\x01\x00\x01\x00\x00\x00\x00\x2a\x03\x00\x00\x00\x00\x00\x00\x00" ++
                "\x02\x00\x02\x00\x00\x00\x00\x09\x04\x00\x00\x00\x00\x00\x00\x00",
        },
    });
}
