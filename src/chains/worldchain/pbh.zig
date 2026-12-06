//! Priority Blockspace for Humans (PBH): transaction classification and validation.
//!
//! Port of `worldcoin/world-chain` `crates/pool/src/validator.rs`
//! (`WorldChainTransactionValidator`), `crates/pool/src/ordering.rs`
//! (`WorldChainPriority`) and `crates/pbh/src/payload.rs` (`PBHPayload::validate`).
//!
//! A transaction is a PBH transaction when it calls
//! `PBHEntryPoint.handleAggregatedOps` with one valid `PBHPayload` per UserOp:
//! 1. `to == PBHEntryPoint`, else it is an ordinary transaction.
//! 2. `gas_limit <= pbhGasLimit` (storage slot 53), else `PbhGasLimitExceeded`.
//! 3. Any other selector is an ordinary transaction without priority.
//! 4. The calldata decodes; no group and no UserOp array is empty; every group names
//!    the `PBHSignatureAggregator`; each group carries one payload per UserOp.
//! 5. No nullifier hash repeats inside the transaction.
//! 6. Each payload: root in the 7-day World ID root window, external nullifier in the
//!    block's month with `pbhNonce < numPbhPerMonth` (slot 50), and a Semaphore proof
//!    over `(root, nullifierHash, signalHash, externalNullifier)`.
//!
//! The monthly nonce quota is what makes a human's transactions sponsored: bundlers
//! pay the OP Stack fees of the bundle transaction, and a World ID can claim at most
//! `numPbhPerMonth` prioritized UserOps per calendar month.

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("pbh_abi.zig");
const nullifier = @import("pbh_nullifier.zig");
const semaphore = @import("semaphore.zig");

pub const Address = primitives.Address;
pub const PbhPayload = abi.PbhPayload;
pub const Bundle = abi.Bundle;

/// `PBHEntryPointImplV1` storage layout behind `Base`'s 49-slot gap.
pub const WORLD_ID_SLOT: u256 = 49;
/// Packs `entryPoint` (160 bits) and `numPbhPerMonth` (16 bits at bit 160).
pub const PBH_NONCE_LIMIT_SLOT: u256 = 50;
pub const PBH_NONCE_LIMIT_OFFSET: u8 = 160;
/// `mapping(uint256 nullifierHash => uint256 blockNumber) nullifierHashes`.
pub const NULLIFIER_HASHES_SLOT: u256 = 51;
/// `mapping(address builder => bool authorized) authorizedBuilder`.
pub const AUTHORIZED_BUILDER_SLOT: u256 = 52;
pub const PBH_GAS_LIMIT_SLOT: u256 = 53;

/// `numPbhPerMonth` on World Chain Mainnet at block 38,610,628.
pub const MAINNET_NUM_PBH_PER_MONTH: u16 = 65_535;
/// `pbhGasLimit` on World Chain Mainnet at block 38,610,628.
pub const MAINNET_PBH_GAS_LIMIT: u64 = 15_000_000;

pub const ValidationError = error{
    PbhGasLimitExceeded,
    InvalidCalldata,
    MissingPbhPayload,
    InvalidSignatureAggregator,
    DuplicateNullifierHash,
    InvalidRoot,
    InvalidExternalNullifierPeriod,
    InvalidExternalNullifierNonce,
    InvalidProof,
    OutOfMemory,
};

/// Storage key of `mapping(uint256 => ...)[key]` at `slot`: `keccak256(abi.encode(key, slot))`.
pub fn mappingSlot(key: u256, slot: u256) u256 {
    var preimage: [64]u8 = undefined;
    std.mem.writeInt(u256, preimage[0..32], key, .big);
    std.mem.writeInt(u256, preimage[32..64], slot, .big);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&preimage, &digest, .{});
    return std.mem.readInt(u256, &digest, .big);
}

/// Storage key of `nullifierHashes[hash]`.
pub fn nullifierSlot(hash: u256) u256 {
    return mappingSlot(hash, NULLIFIER_HASHES_SLOT);
}

/// Storage key of `authorizedBuilder[builder]`.
pub fn authorizedBuilderSlot(builder: Address) u256 {
    return mappingSlot(builder.toU256(), AUTHORIZED_BUILDER_SLOT);
}

/// PBH limits the validator reads from `PBHEntryPoint` storage at each new head.
pub const Limits = struct {
    /// `numPbhPerMonth`: PBH nonces `0 .. num_pbh_per_month - 1` are valid each month.
    num_pbh_per_month: u16,
    /// `pbhGasLimit`: largest gas limit of a transaction to `PBHEntryPoint`.
    gas_limit: u64,

    pub const MAINNET = Limits{
        .num_pbh_per_month = MAINNET_NUM_PBH_PER_MONTH,
        .gas_limit = MAINNET_PBH_GAS_LIMIT,
    };

    /// Decode the raw words of slots 50 and 53. A gas limit above `u64` saturates.
    pub fn fromSlots(nonce_slot: u256, gas_slot: u256) Limits {
        return .{
            .num_pbh_per_month = @truncate(nonce_slot >> PBH_NONCE_LIMIT_OFFSET),
            .gas_limit = std.math.cast(u64, gas_slot) orelse std.math.maxInt(u64),
        };
    }

    /// Read the limits from `entry_point` storage.
    /// `Database` is duck-typed: `get_storage(*Database, [20]u8, u256) !u256`.
    pub fn fetch(comptime Database: type, db: *Database, entry_point: Address) !Limits {
        const nonce_slot = try db.get_storage(entry_point.bytes, PBH_NONCE_LIMIT_SLOT);
        const gas_slot = try db.get_storage(entry_point.bytes, PBH_GAS_LIMIT_SLOT);
        return fromSlots(nonce_slot, gas_slot);
    }

    /// Both limits zero: the contract is not deployed or not initialized.
    pub fn isDisabled(self: Limits) bool {
        return self.num_pbh_per_month == 0 and self.gas_limit == 0;
    }
};

/// Pool priority of a transaction: PBH first, then the effective tip per gas.
pub const Priority = struct {
    is_pbh: bool,
    /// Null when the transaction cannot pay the base fee.
    effective_tip_per_gas: ?u256,

    /// `WorldChainPriority`'s derived ordering: `is_pbh`, then the tip (`None` lowest).
    pub fn order(a: Priority, b: Priority) std.math.Order {
        if (a.is_pbh != b.is_pbh) return if (a.is_pbh) .gt else .lt;
        const tip_a = a.effective_tip_per_gas orelse return if (b.effective_tip_per_gas == null) .eq else .lt;
        const tip_b = b.effective_tip_per_gas orelse return .gt;
        return std.math.order(tip_a, tip_b);
    }

    /// Effective tip of an EIP-1559 fee pair at `base_fee`, or null below the base fee.
    pub fn effectiveTip(max_fee_per_gas: u256, max_priority_fee_per_gas: u256, base_fee: u256) ?u256 {
        if (max_fee_per_gas < base_fee) return null;
        return @min(max_priority_fee_per_gas, max_fee_per_gas - base_fee);
    }
};

/// Inputs of PBH validation that come from chain state and the clock.
pub fn Context(comptime Roots: type) type {
    return struct {
        entry_point: Address,
        signature_aggregator: Address,
        limits: Limits,
        /// Timestamp the external nullifier period is checked against.
        timestamp: u64,
        /// Valid World ID roots: `contains(u256) bool`.
        roots: *const Roots,
    };
}

/// A validated PBH transaction: the decoded bundle and its payload count.
pub const PbhTransaction = struct {
    bundle: Bundle,
    payload_count: usize,

    /// Copy the nullifier hashes in bundle order into `out`; `out.len` must be `payload_count`.
    pub fn nullifierHashes(self: PbhTransaction, out: []u256) error{ BufferTooSmall, InvalidCalldata }!void {
        if (out.len < self.payload_count) return error.BufferTooSmall;
        var written: usize = 0;
        for (0..self.bundle.groupCount()) |g| {
            const group = self.bundle.group(g) catch return error.InvalidCalldata;
            const payloads = abi.PayloadArray.decode(group.signature) catch return error.InvalidCalldata;
            for (0..payloads.count) |i| {
                out[written] = (payloads.get(i) catch return error.InvalidCalldata).nullifier_hash;
                written += 1;
            }
        }
    }
};

/// Outcome of classifying one transaction.
pub const Classification = union(enum) {
    /// Not a PBH transaction: ordinary pool validation and ordering apply.
    ordinary,
    /// A valid PBH bundle: priority inclusion inside the verified blockspace.
    pbh: PbhTransaction,
};

/// `PBHPayload::validate`: root, external nullifier, then the Semaphore proof.
pub fn validatePayload(
    payload: PbhPayload,
    signal_hash: u256,
    limits: Limits,
    timestamp: u64,
    roots: anytype,
) ValidationError!void {
    if (!roots.contains(payload.root)) return error.InvalidRoot;
    _ = nullifier.verify(payload.external_nullifier, limits.num_pbh_per_month, timestamp) catch |err| switch (err) {
        error.InvalidPeriod => return error.InvalidExternalNullifierPeriod,
        error.NonceOverQuota => return error.InvalidExternalNullifierNonce,
        // `validateGroup` converts every payload before any is validated.
        error.LeadingBits, error.InvalidVersion, error.InvalidMonth => return error.InvalidCalldata,
    };
    const inputs = semaphore.PublicInputs{
        payload.root,
        payload.nullifier_hash,
        signal_hash,
        payload.external_nullifier,
    };
    semaphore.verify(payload.proof, inputs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidProof, error.PublicInputNotInField => return error.InvalidProof,
    };
}

/// True when `hash` already appears among the first `upto` payloads of the bundle
/// (groups before `group_index` plus the first `payload_index` payloads of that group).
fn seenBefore(bundle: Bundle, group_index: usize, payload_index: usize, hash: u256) ValidationError!bool {
    for (0..group_index + 1) |g| {
        const group = bundle.group(g) catch return error.InvalidCalldata;
        const payloads = abi.PayloadArray.decode(group.signature) catch return error.InvalidCalldata;
        const limit = if (g == group_index) payload_index else payloads.count;
        for (0..limit) |i| {
            const earlier = payloads.get(i) catch return error.InvalidCalldata;
            if (earlier.nullifier_hash == hash) return true;
        }
    }
    return false;
}

fn validateGroup(bundle: Bundle, group_index: usize, ctx: anytype) ValidationError!usize {
    const group = bundle.group(group_index) catch return error.InvalidCalldata;
    const payloads = abi.PayloadArray.decode(group.signature) catch return error.InvalidCalldata;
    if (payloads.count != group.opCount()) return error.MissingPbhPayload;
    // Convert every payload, then reject duplicates, before any proof is verified.
    for (0..payloads.count) |i| {
        const payload = payloads.get(i) catch return error.InvalidCalldata;
        _ = nullifier.ExternalNullifier.decode(payload.external_nullifier) catch return error.InvalidCalldata;
    }
    for (0..payloads.count) |i| {
        const payload = payloads.get(i) catch return error.InvalidCalldata;
        if (try seenBefore(bundle, group_index, i, payload.nullifier_hash)) return error.DuplicateNullifierHash;
    }
    for (0..payloads.count) |i| {
        const payload = payloads.get(i) catch return error.InvalidCalldata;
        const op = group.userOp(i) catch return error.InvalidCalldata;
        try validatePayload(payload, op.signalHash(), ctx.limits, ctx.timestamp, ctx.roots);
    }
    return payloads.count;
}

/// `validate_pbh_bundle`: validate `handleAggregatedOps` calldata as a PBH bundle.
pub fn validateBundle(input: []const u8, ctx: anytype) ValidationError!PbhTransaction {
    const bundle = abi.decodeBundle(input) catch return error.InvalidCalldata;
    if (bundle.groupCount() == 0) return error.MissingPbhPayload;
    for (0..bundle.groupCount()) |g| {
        const group = bundle.group(g) catch return error.InvalidCalldata;
        if (group.opCount() == 0) return error.MissingPbhPayload;
    }
    for (0..bundle.groupCount()) |g| {
        const group = bundle.group(g) catch return error.InvalidCalldata;
        if (!group.aggregator.equals(ctx.signature_aggregator)) return error.InvalidSignatureAggregator;
    }
    var payload_count: usize = 0;
    for (0..bundle.groupCount()) |g| {
        payload_count += try validateGroup(bundle, g, ctx);
    }
    if (payload_count == 0) return error.MissingPbhPayload;
    return .{ .bundle = bundle, .payload_count = payload_count };
}

/// `validate_transaction`: classify a transaction to `to` with `gas_limit` and `input`.
/// The caller has already run ordinary OP Stack transaction validation.
pub fn classify(to: ?Address, gas_limit: u64, input: []const u8, ctx: anytype) ValidationError!Classification {
    const target = to orelse return .ordinary;
    if (!target.equals(ctx.entry_point)) return .ordinary;
    if (gas_limit > ctx.limits.gas_limit) return error.PbhGasLimitExceeded;
    if (!abi.isHandleAggregatedOps(input)) return .ordinary;
    return .{ .pbh = try validateBundle(input, ctx) };
}

const testing = std.testing;
const encode = @import("pbh_encode.zig");
const vectors = semaphore.test_vectors;

const TestRoots = struct {
    valid: u256,

    pub fn contains(self: *const TestRoots, root: u256) bool {
        return root == self.valid;
    }
};

const ENTRY_POINT = Address.fromU256(0x0000000000A21818Ee9F93BB4f2AAad305b5397C);
const AGGREGATOR = Address.fromU256(0xd21306C75C956142c73c0C3BAb282Be68595081E);
const SENDER = Address.fromU256(0xA11CE);
const JOVIAN: u64 = 1_777_593_600;
const ROOTS = TestRoots{ .valid = vectors.ROOT };

fn context(limits: Limits, timestamp: u64) Context(TestRoots) {
    return .{
        .entry_point = ENTRY_POINT,
        .signature_aggregator = AGGREGATOR,
        .limits = limits,
        .timestamp = timestamp,
        .roots = &ROOTS,
    };
}

fn payloadOf(vector: vectors.Vector) PbhPayload {
    return .{
        .root = vectors.ROOT,
        .external_nullifier = vector.external_nullifier,
        .nullifier_hash = vector.nullifier_hash,
        .proof = vector.proof,
    };
}

const OPS = [_]encode.UserOpSpec{
    .{ .sender = SENDER, .nonce = 7, .call_data = &.{ 0xde, 0xad, 0xbe, 0xef } },
    .{ .sender = SENDER, .nonce = 8, .call_data = &.{ 0xca, 0xfe } },
};

test "PBH storage keys follow the Solidity mapping layout" {
    // keccak256(abi.encode(0, 51)) is not a small number; two keys never collide.
    try testing.expect(nullifierSlot(0) != nullifierSlot(1));
    try testing.expect(nullifierSlot(1) != mappingSlot(1, AUTHORIZED_BUILDER_SLOT));
    try testing.expectEqual(mappingSlot(0xA11CE, 52), authorizedBuilderSlot(SENDER));
    var preimage: [64]u8 = @splat(0);
    preimage[31] = 7;
    preimage[63] = 51;
    try testing.expectEqual(nullifier.hashToField(&preimage), nullifierSlot(7) >> 8);

    // Raw words of slots 50 and 53 on World Chain Mainnet at block 38,610,628.
    const live = Limits.fromSlots(0x00000000000000000000ffff0000000071727de22e5e9d8baf0edac6f37da032, 0xe4e1c0);
    try testing.expectEqual(Limits.MAINNET, live);
    try testing.expect(!live.isDisabled());
    try testing.expect(Limits.fromSlots(0, 0).isDisabled());
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), Limits.fromSlots(0, std.math.maxInt(u256)).gas_limit);
}

test "PBH priority orders humans first, then by effective tip" {
    const human_low = Priority{ .is_pbh = true, .effective_tip_per_gas = 100 };
    const bot_high = Priority{ .is_pbh = false, .effective_tip_per_gas = 10_000 };
    try testing.expectEqual(std.math.Order.gt, Priority.order(human_low, bot_high));
    try testing.expectEqual(std.math.Order.lt, Priority.order(bot_high, human_low));
    for ([_]bool{ true, false }) |is_pbh| {
        const low = Priority{ .is_pbh = is_pbh, .effective_tip_per_gas = 100 };
        const high = Priority{ .is_pbh = is_pbh, .effective_tip_per_gas = 10_000 };
        const none = Priority{ .is_pbh = is_pbh, .effective_tip_per_gas = null };
        try testing.expectEqual(std.math.Order.gt, Priority.order(high, low));
        try testing.expectEqual(std.math.Order.eq, Priority.order(low, low));
        try testing.expectEqual(std.math.Order.lt, Priority.order(none, low));
        try testing.expectEqual(std.math.Order.gt, Priority.order(low, none));
        try testing.expectEqual(std.math.Order.eq, Priority.order(none, none));
    }
    try testing.expectEqual(@as(?u256, 5), Priority.effectiveTip(20, 5, 10));
    try testing.expectEqual(@as(?u256, 2), Priority.effectiveTip(12, 5, 10));
    try testing.expect(Priority.effectiveTip(9, 5, 10) == null);
}

test "PBH classify accepts a real two-UserOp bundle and extracts its nullifier hashes" {
    const payloads = [_]PbhPayload{ payloadOf(vectors.OP0), payloadOf(vectors.OP1) };
    const groups = [_]encode.GroupSpec{.{ .ops = &OPS, .aggregator = AGGREGATOR, .payloads = &payloads }};
    var buf: [4096]u8 = undefined;
    const calldata = try encode.encodeBundle(&buf, &groups, SENDER);
    const ctx = context(Limits.MAINNET, JOVIAN);

    const verdict = try classify(ENTRY_POINT, 1_000_000, calldata, ctx);
    try testing.expectEqual(@as(usize, 2), verdict.pbh.payload_count);
    var hashes: [2]u256 = undefined;
    try verdict.pbh.nullifierHashes(&hashes);
    try testing.expectEqual(vectors.OP0.nullifier_hash, hashes[0]);
    try testing.expectEqual(vectors.OP1.nullifier_hash, hashes[1]);
    var short: [1]u256 = undefined;
    try testing.expectError(error.BufferTooSmall, verdict.pbh.nullifierHashes(&short));

    // The same calldata is ordinary anywhere but the entry point, and creations are ordinary.
    try testing.expect((try classify(SENDER, 1_000_000, calldata, ctx)) == .ordinary);
    try testing.expect((try classify(null, 1_000_000, calldata, ctx)) == .ordinary);
    // Other entry point functions get no priority but still obey the gas limit.
    const spend = &abi.SPEND_NULLIFIER_HASHES_SELECTOR;
    try testing.expect((try classify(ENTRY_POINT, 15_000_000, spend, ctx)) == .ordinary);
    try testing.expectError(error.PbhGasLimitExceeded, classify(ENTRY_POINT, 15_000_001, calldata, ctx));
    try testing.expectError(error.PbhGasLimitExceeded, classify(ENTRY_POINT, 15_000_001, &.{}, ctx));
}

/// Encode `groups` and validate the bundle at `timestamp` under `limits`.
fn validateGroups(groups: []const encode.GroupSpec, limits: Limits, timestamp: u64) !PbhTransaction {
    var buf: [8192]u8 = undefined;
    const calldata = try encode.encodeBundle(&buf, groups, SENDER);
    return validateBundle(calldata, context(limits, timestamp));
}

fn groupOf(ops: []const encode.UserOpSpec, aggregator: Address, payloads: []const PbhPayload) [1]encode.GroupSpec {
    return .{.{ .ops = ops, .aggregator = aggregator, .payloads = payloads }};
}

test "PBH validation enforces the monthly quota, period, root and proof binding" {
    const payloads = [_]PbhPayload{ payloadOf(vectors.OP0), payloadOf(vectors.OP1) };
    const groups = groupOf(&OPS, AGGREGATOR, &payloads);
    const mainnet = Limits.MAINNET;

    // Quota of one PBH transaction per month: the second UserOp (nonce 1) is over quota.
    const one_per_month = Limits{ .num_pbh_per_month = 1, .gas_limit = 15_000_000 };
    try testing.expectError(error.InvalidExternalNullifierNonce, validateGroups(&groups, one_per_month, JOVIAN));
    _ = try validateGroups(&groups, .{ .num_pbh_per_month = 2, .gas_limit = 1 }, JOVIAN);
    // The proofs are for May 2026: April and June blocks reject them.
    try testing.expectError(error.InvalidExternalNullifierPeriod, validateGroups(&groups, mainnet, JOVIAN - 1));
    const june = JOVIAN + 31 * 86_400;
    try testing.expectError(error.InvalidExternalNullifierPeriod, validateGroups(&groups, mainnet, june));
    _ = try validateGroups(&groups, mainnet, june - 1);

    var buf: [4096]u8 = undefined;
    const calldata = try encode.encodeBundle(&buf, &groups, SENDER);
    const stale_roots = TestRoots{ .valid = vectors.ROOT + 1 };
    var stale = context(mainnet, JOVIAN);
    stale.roots = &stale_roots;
    try testing.expectError(error.InvalidRoot, validateBundle(calldata, stale));

    // Swapping the payloads binds each proof to the other UserOp's signal.
    const swapped = [_]PbhPayload{ payloadOf(vectors.OP1), payloadOf(vectors.OP0) };
    const swapped_groups = groupOf(&OPS, AGGREGATOR, &swapped);
    try testing.expectError(error.InvalidProof, validateGroups(&swapped_groups, mainnet, JOVIAN));
}

test "PBH validation rejects malformed bundles in the validator's order" {
    const ctx = context(Limits.MAINNET, JOVIAN);
    const mainnet = Limits.MAINNET;
    const p0 = payloadOf(vectors.OP0);

    try testing.expectError(error.InvalidCalldata, validateBundle(&abi.HANDLE_AGGREGATED_OPS_SELECTOR, ctx));
    try testing.expectError(error.MissingPbhPayload, validateGroups(&.{}, mainnet, JOVIAN));
    const no_ops = groupOf(&.{}, AGGREGATOR, &.{});
    try testing.expectError(error.MissingPbhPayload, validateGroups(&no_ops, mainnet, JOVIAN));

    const wrong_aggregator = groupOf(OPS[0..1], SENDER, &.{p0});
    try testing.expectError(error.InvalidSignatureAggregator, validateGroups(&wrong_aggregator, mainnet, JOVIAN));
    const missing = groupOf(&OPS, AGGREGATOR, &.{p0});
    try testing.expectError(error.MissingPbhPayload, validateGroups(&missing, mainnet, JOVIAN));

    // The same (UserOp, payload) pair twice: rejected before any proof is verified,
    // inside one group and across two groups.
    const twice = [_]encode.UserOpSpec{ OPS[0], OPS[0] };
    const dup = groupOf(&twice, AGGREGATOR, &.{ p0, p0 });
    try testing.expectError(error.DuplicateNullifierHash, validateGroups(&dup, mainnet, JOVIAN));
    const one = groupOf(OPS[0..1], AGGREGATOR, &.{p0})[0];
    const across = [_]encode.GroupSpec{ one, one };
    try testing.expectError(error.DuplicateNullifierHash, validateGroups(&across, mainnet, JOVIAN));

    // A payload whose external nullifier has the wrong version is undecodable calldata.
    var bad_version = p0;
    bad_version.external_nullifier = 0x07ea05000002;
    const undecodable = groupOf(OPS[0..1], AGGREGATOR, &.{bad_version});
    try testing.expectError(error.InvalidCalldata, validateGroups(&undecodable, mainnet, JOVIAN));
    var forged = p0;
    forged.nullifier_hash += 1;
    const forged_group = groupOf(OPS[0..1], AGGREGATOR, &.{forged});
    try testing.expectError(error.InvalidProof, validateGroups(&forged_group, mainnet, JOVIAN));
}
