//! World Chain (`480`, Jovian) benchmark workloads shared by the 7-profile sweep
//! (`bench_worldchain.zig`) and the cross-EVM bridge (`guillotine_worldchain_bridge.zig`).
//!
//! Block and fee parameters are World Chain Mainnet's at block 38,610,628: 280M gas
//! limit, base fee at the 500,000 wei `minBaseFee`, and the `L1Block` fee scalars
//! (`baseFeeScalar` 8697, `blobBaseFeeScalar` 906223, DA footprint scalar 400).
//! Mainnet's operator fee is zero; the workloads set a non-zero scalar and constant so
//! the Jovian operator fee rule is exercised and compared.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

const wc = chains.worldchain;
const sc = wc.system_contracts;
const pbh = wc.pbh;
const encode = wc.pbh_encode;
const vectors = wc.semaphore.test_vectors;
const host_mod = chains.hosts.worldchain;

pub const Address = voltaire.Address;
pub const Database = evm.Database;
pub const EvmProfile = chains.EvmProfile;
pub const WorldChainHost = chains.WorldChainHost;
pub const Transaction = host_mod.Transaction;

pub const ETHER: u256 = 1_000_000_000_000_000_000;
pub const SENDER = Address.fromU256(0xA11CE);
pub const RECIPIENT = Address.fromU256(0xB0B);
pub const CONTRACT = Address.fromU256(0xC0DE);
pub const START_BALANCE: u256 = 10_000 * ETHER;

pub const TIMESTAMP: u64 = wc.hardforks.MAINNET.jovian + 1;
pub const BLOCK_NUMBER: u64 = (TIMESTAMP - wc.hardforks.MAINNET.genesis_time) / wc.hardforks.BLOCK_TIME_SECONDS;
pub const BLOCK_GAS_LIMIT: u64 = 280_000_000;
pub const BASE_FEE: u64 = 500_000;
pub const MAX_FEE: u64 = 1_000_000;
pub const PRIORITY_FEE: u64 = 100_000;

pub const L1_ATTRIBUTES = blk: {
    var attrs = wc.L1Attributes.MAINNET_OBSERVED;
    attrs.operator_fee_scalar = 2;
    attrs.operator_fee_constant = 1_000;
    break :blk attrs;
};

/// 200 iterations of `acc += i * i + i`, then `SSTORE(0, acc)` (2,706,800).
const COMPUTE_CODE = [_]u8{
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x80, 0x02, 0x81, 0x01, 0x90, 0x91, 0x01, 0x90,
    0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// 64 `keccak256(abi.encode(1, 2))` mapping-slot derivations XORed into slot 0.
const KECCAK_MAPPING_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60, 0x20, 0x52, 0x60, 0x40,
    0x60, 0x00, 0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60,
    0x00, 0x55, 0x00,
};

/// 64 constant-product AMM quotes `dx * 997 * y / (x * 1000 + dx * 997)` summed into slot 0.
const AMM_QUOTE_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84, 0x80, 0x61, 0x03,
    0xe8, 0x61, 0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61, 0x03, 0xe8, 0x02, 0x01, 0x90, 0x04,
    0x91, 0x50, 0x50, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60,
    0x00, 0x55, 0x00,
};

/// `SSTORE(0, keccak256(calldata))`: the hashing `PBHEntryPoint.handleAggregatedOps`
/// performs over the bundle it receives.
const CALLDATA_HASH_CODE = [_]u8{
    0x36, 0x60, 0x00, 0x60, 0x00, 0x37, 0x36, 0x60, 0x00, 0x20, 0x60, 0x00, 0x55, 0x00,
};

/// Stand-in for `PBHEntryPointImplV1.spendNullifierHashes`: reverts unless
/// `authorizedBuilder[msg.sender]`, then writes `nullifierHashes[hash] = block.number`.
const SPEND_NULLIFIERS_CODE = [_]u8{
    0x60, 0x00, 0x35, 0x60, 0xe0, 0x1c, 0x63, 0x62, 0x09, 0xdc, 0xcd, 0x14, 0x60, 0x10, 0x57, 0x00, 0x5b,
    0x33, 0x60, 0x00, 0x52, 0x60, 0x34, 0x60, 0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0x20, 0x54, 0x60, 0x28,
    0x57, 0x60, 0x00, 0x60, 0x00, 0xfd, 0x5b, 0x60, 0x24, 0x35, 0x60, 0x00, 0x5b, 0x81, 0x81, 0x10, 0x15,
    0x60, 0x53, 0x57, 0x80, 0x60, 0x20, 0x02, 0x60, 0x44, 0x01, 0x35, 0x60, 0x00, 0x52, 0x60, 0x33, 0x60,
    0x20, 0x52, 0x43, 0x60, 0x40, 0x60, 0x00, 0x20, 0x55, 0x60, 0x01, 0x01, 0x60, 0x2e, 0x56, 0x5b, 0x00,
};

const P256_VECTOR = blk: {
    var out: [160]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e") catch |err| @compileError(@errorName(err));
    break :blk out;
};

fn payloadOf(vector: vectors.Vector, proof: [8]u256) pbh.PbhPayload {
    return .{
        .root = vectors.ROOT,
        .external_nullifier = vector.external_nullifier,
        .nullifier_hash = vector.nullifier_hash,
        .proof = proof,
    };
}

const PBH_GROUPS = [_]encode.GroupSpec{.{
    .ops = &.{
        .{ .sender = SENDER, .nonce = 7, .call_data = &.{ 0xde, 0xad, 0xbe, 0xef } },
        .{ .sender = SENDER, .nonce = 8, .call_data = &.{ 0xca, 0xfe } },
    },
    .aggregator = sc.MAINNET_PBH_SIGNATURE_AGGREGATOR,
    .payloads = &.{
        payloadOf(vectors.OP0, vectors.OP0.proof),
        payloadOf(vectors.OP1, vectors.OP1.compressed ++ [_]u256{ 0, 0, 0, 0 }),
    },
}};

/// A two-UserOp `handleAggregatedOps` bundle with real depth-30 Semaphore proofs
/// (one uncompressed, one compressed).
pub const PBH_BUNDLE = blk: {
    @setEvalBranchQuota(200_000);
    const len = encode.bundleLen(&PBH_GROUPS) catch |err| @compileError(@errorName(err));
    var out: [len]u8 = undefined;
    _ = encode.encodeBundle(&out, &PBH_GROUPS, RECIPIENT) catch |err| @compileError(@errorName(err));
    break :blk out;
};

/// `spendNullifierHashes` over the bundle's two nullifier hashes.
pub const SPEND_CALLDATA = blk: {
    @setEvalBranchQuota(20_000);
    var out: [4 + 64 + 64]u8 = undefined;
    const hashes = [_]u256{ vectors.OP0.nullifier_hash, vectors.OP1.nullifier_hash };
    _ = encode.encodeSpendNullifierHashes(&out, &hashes) catch |err| @compileError(@errorName(err));
    break :blk out;
};

/// Stand-in for the signed transaction fields that precede the calldata in an envelope.
const ENVELOPE_HEADER = blk: {
    var out: [110]u8 = undefined;
    for (&out, 0..) |*byte, i| byte.* = @truncate(i * 37 + 11);
    break :blk out;
};

fn envelopeOf(comptime tx_type: u8, comptime input: []const u8) [1 + ENVELOPE_HEADER.len + input.len]u8 {
    return [_]u8{tx_type} ++ ENVELOPE_HEADER ++ input[0..input.len].*;
}

/// `authorizedBuilder[SENDER]` and `nullifierHashes[OP0]` storage keys (comptime keccak256).
const BUILDER_SLOT: u256 = blk: {
    @setEvalBranchQuota(200_000);
    break :blk pbh.authorizedBuilderSlot(SENDER);
};
const SPENT_SLOT: u256 = blk: {
    @setEvalBranchQuota(200_000);
    break :blk pbh.nullifierSlot(vectors.OP0.nullifier_hash);
};

pub const StorageSeed = struct {
    slot: u256,
    value: u256,
};

/// One benchmark transaction with the state it runs against.
pub const Spec = struct {
    name: []const u8,
    /// Call target. Every workload is a call.
    to: Address,
    /// Runtime code installed at `to`, or empty for an EOA or precompile target.
    code: []const u8 = &.{},
    /// Storage seeded at `to`.
    seeds: []const StorageSeed = &.{},
    input: []const u8 = &.{},
    envelope: []const u8,
    gas_limit: u64,
    value: u256 = 0,
    /// Deposit mint in wei; null for a user transaction.
    deposit_mint: ?u128 = null,
    /// Storage slot of `to` reported next to slot 0.
    probe_slot: u256 = 0,
    warmup: u32 = 24,
    iters: u32 = 80,
};

pub const ALL = [_]Spec{
    .{
        .name = "eth_transfer_fee_vaults",
        .to = RECIPIENT,
        .envelope = &envelopeOf(0x02, &.{}),
        .gas_limit = 50_000,
        .value = 1_000_000_000,
    },
    .{
        .name = "compute_loop_200",
        .to = CONTRACT,
        .code = &COMPUTE_CODE,
        .envelope = &envelopeOf(0x02, &.{}),
        .gas_limit = 1_000_000,
    },
    .{
        .name = "keccak_mapping_slot_64",
        .to = CONTRACT,
        .code = &KECCAK_MAPPING_CODE,
        .envelope = &envelopeOf(0x02, &.{}),
        .gas_limit = 1_000_000,
    },
    .{
        .name = "amm_constant_product_64",
        .to = CONTRACT,
        .code = &AMM_QUOTE_CODE,
        .envelope = &envelopeOf(0x02, &.{}),
        .gas_limit = 1_000_000,
    },
    .{
        .name = "p256_verify_rip7212",
        .to = wc.precompiles.P256_VERIFY_ADDRESS,
        .input = &P256_VECTOR,
        .envelope = &envelopeOf(0x02, &P256_VECTOR),
        .gas_limit = 200_000,
    },
    .{
        .name = "pbh_bundle_2_userops",
        .to = sc.PBH_ENTRY_POINT,
        .code = &CALLDATA_HASH_CODE,
        .input = &PBH_BUNDLE,
        .envelope = &envelopeOf(0x02, &PBH_BUNDLE),
        .gas_limit = 1_000_000,
    },
    .{
        .name = "pbh_spend_nullifier_hashes_2",
        .to = sc.PBH_ENTRY_POINT,
        .code = &SPEND_NULLIFIERS_CODE,
        .seeds = &.{.{ .slot = BUILDER_SLOT, .value = 1 }},
        .input = &SPEND_CALLDATA,
        .envelope = &envelopeOf(0x02, &SPEND_CALLDATA),
        .gas_limit = wc.pbh_builder.dynGasLimit(2),
        .probe_slot = SPENT_SLOT,
    },
    .{
        .name = "deposit_mint_transfer",
        .to = RECIPIENT,
        .envelope = &envelopeOf(0x7E, &.{}),
        .gas_limit = 100_000,
        .value = ETHER / 2,
        .deposit_mint = 1_000_000_000_000_000_000,
    },
};

/// Post-transaction facts every profile and every peer EVM must agree on exactly.
pub const Digest = struct {
    success: bool,
    gas_used: u64,
    sender_balance: u256,
    sequencer_vault: u256,
    base_vault: u256,
    l1_vault: u256,
    operator_vault: u256,
    slot0: u256,
    probe: u256,
};

pub const Stats = struct {
    median_ns: f64,
    p95_ns: f64,
    mgas_per_sec: f64,
    digest: Digest,
};

pub fn block() host_mod.Block {
    return .{
        .chain_id = 480,
        .number = BLOCK_NUMBER,
        .timestamp = TIMESTAMP,
        .gas_limit = BLOCK_GAS_LIMIT,
        .coinbase = sc.SEQUENCER_FEE_VAULT,
        .base_fee = BASE_FEE,
    };
}

pub fn transaction(spec: Spec) Transaction {
    var tx = Transaction{
        .sender = SENDER,
        .envelope = spec.envelope,
        .gas_limit = spec.gas_limit,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = MAX_FEE, .max_priority_fee_per_gas = PRIORITY_FEE } },
        .base_fee = BASE_FEE,
        .value = spec.value,
        .to = spec.to,
        .input = spec.input,
    };
    if (spec.deposit_mint) |mint| {
        tx.fee = .{ .legacy = 0 };
        tx.deposit = host_mod.DepositParts.deposit(@as([32]u8, @splat(0x11)), mint, false);
    }
    return tx;
}

fn seedState(db: *Database, spec: Spec) !void {
    try db.set_account(SENDER.bytes, .{
        .balance = START_BALANCE,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    if (spec.code.len == 0) return;
    const hash = try db.set_code(spec.code);
    try db.set_account(spec.to.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    for (spec.seeds) |seed| try db.set_storage(spec.to.bytes, seed.slot, seed.value);
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |account| account.balance else 0;
}

fn statsOf(samples: []u64, digest: Digest) Stats {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const n = samples.len;
    const median: f64 = if (n % 2 == 1)
        @floatFromInt(samples[n / 2])
    else
        @as(f64, @floatFromInt(samples[n / 2 - 1] + samples[n / 2])) / 2.0;
    const p95: f64 = @floatFromInt(samples[@min(n - 1, (n * 95 + 99) / 100 - 1)]);
    const mgas = if (median > 0) @as(f64, @floatFromInt(digest.gas_used)) * 1_000.0 / median else 0;
    return .{ .median_ns = median, .p95_ns = p95, .mgas_per_sec = mgas, .digest = digest };
}

/// Run `spec` on a `WorldChainHost` specialized for `profile`: `warmup` untimed and
/// `iters` timed executions, each rolled back so every run starts from the same state.
pub fn run(
    comptime profile: EvmProfile,
    io: std.Io,
    allocator: std.mem.Allocator,
    spec: Spec,
    warmup: usize,
    iters: usize,
) !Stats {
    var db = Database.init(allocator);
    defer db.deinit();
    try seedState(&db, spec);
    var host = try WorldChainHost(.mainnet, .JOVIAN, profile).init(allocator, &db, block());
    defer host.deinit();
    try host.applyL1Attributes(L1_ATTRIBUTES);

    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);
    const tx = transaction(spec);
    var digest: Digest = undefined;
    var i: usize = 0;
    while (i < warmup + iters) : (i += 1) {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        var receipt = try host.execute(tx);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        defer receipt.deinit(allocator);
        digest = .{
            .success = receipt.success,
            .gas_used = receipt.gas_used,
            .sender_balance = try balanceOf(&db, SENDER),
            .sequencer_vault = try balanceOf(&db, sc.SEQUENCER_FEE_VAULT),
            .base_vault = try balanceOf(&db, sc.BASE_FEE_VAULT),
            .l1_vault = try balanceOf(&db, sc.L1_FEE_VAULT),
            .operator_vault = try balanceOf(&db, sc.OPERATOR_FEE_VAULT),
            .slot0 = try db.get_storage(spec.to.bytes, 0),
            .probe = try db.get_storage(spec.to.bytes, spec.probe_slot),
        };
        try db.revert_to_snapshot(snap);
        if (i >= warmup) samples[i - warmup] = dt;
    }
    return statsOf(samples, digest);
}
