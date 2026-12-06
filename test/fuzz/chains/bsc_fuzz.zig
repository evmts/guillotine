//! BNB Smart Chain (BSC) Fuzz Testing Suite.
//!
//! 1. `fuzzBscHardforksAndSystemContracts`: timestamp-schedule monotonicity on Mainnet
//!    and Chapel, per-spec parameter monotonicity, and system-contract classification.
//! 2. `fuzzBscHeaderRules`: BEP-226 zero base fee, Parlia gas-limit bounds against an
//!    independent formulation, and BEP-336/BEP-657 blob header roundtrips.
//! 3. `fuzzBscFeeSettlementAndBep95`: exact `u256` wei conservation of transaction
//!    settlement and of the `BSCValidatorSet.deposit` burn split.
//! 4. `fuzzBscPrecompiles`: arbitrary bytes into every BSC precompile (`0x64`..`0x69`):
//!    no crash, exact gas for each exit class, and secp256k1 recover/verify consistency.
//! 5. `fuzzBscHostAndProfileDifferential`: random user transactions, precompile calls,
//!    and `distributeIncoming` sweeps on `BscHost`, verifying exact BNB conservation,
//!    zero leaked snapshots, and bit-exact parity between `.portable`, `.optimized`,
//!    and `.jit_aggressive`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const primitives = @import("voltaire");
const fuzz_alloc = @import("../fuzz_alloc.zig");

const bsc = chains.bsc;
const host_common = chains.host_common;
const BscHost = chains.BscHost;
const BscChain = bsc.BscChain;
const BscSpecId = bsc.BscSpecId;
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
// 1. Hardfork Schedule & System Contracts
// ============================================================================

pub fn fuzzBscHardforksAndSystemContracts(_: void, input: []const u8) anyerror!void {
    const t1 = readIntAt(u64, input, 0);
    const t2 = t1 +| readIntAt(u32, input, 8);

    for ([_]BscChain{ .mainnet, .chapel }) |chain| {
        const sched = chain.schedule();
        const s1 = sched.specAt(t1) catch |err| {
            switch (err) {
                error.PrePascalTimestamp => try std.testing.expect(t1 < sched.pascal_time),
                error.JennerNotSupported => try std.testing.expect(t1 >= sched.jenner_time),
            }
            continue;
        };
        try std.testing.expect(t1 >= sched.activationTime(s1));
        const s2 = sched.specAt(t2) catch |err| {
            try std.testing.expectEqual(error.JennerNotSupported, err);
            try std.testing.expect(t2 >= sched.jenner_time);
            continue;
        };
        try std.testing.expect(s2.isAtLeast(s1));
        try std.testing.expect(s2.blockIntervalMs() <= s1.blockIntervalMs());
        try std.testing.expect(s2.epochLength() >= s1.epochLength());
        try std.testing.expect(s2.gasLimitBoundDivisor() >= s1.gasLimitBoundDivisor());
        try std.testing.expect(s2.p256VerifyGas() >= s1.p256VerifyGas());
        try std.testing.expect(s2.toEthHardfork().isAtLeast(s1.toEthHardfork()));
        const cfg = try bsc.BscConfig.atTimestamp(chain, t1);
        try std.testing.expectEqual(s1, cfg.spec);
        try std.testing.expectEqual(chain.chainId(), cfg.chainId());
    }

    var addr_bytes: [20]u8 = @splat(0);
    addr_bytes[18] = readIntAt(u8, input, 12);
    addr_bytes[19] = readIntAt(u8, input, 13);
    const addr = Address{ .bytes = addr_bytes };
    const word = (@as(u16, addr_bytes[18]) << 8) | addr_bytes[19];
    const expected = (word >= 0x1000 and word <= 0x1008) or (word >= 0x2000 and word <= 0x2007) or word == 0x3000;
    try std.testing.expectEqual(expected, bsc.system_contracts.isSystemContract(addr));
    const calldata = bsc.system_contracts.encodeDeposit(addr);
    try std.testing.expectEqualSlices(u8, &addr.bytes, calldata[16..36]);
}

// ============================================================================
// 2. Header Rules: BEP-226 Base Fee, Gas Limit Bounds, BEP-336/657 Blobs
// ============================================================================

pub fn fuzzBscHeaderRules(_: void, input: []const u8) anyerror!void {
    const spec = BscSpecId.ALL[readIntAt(u8, input, 0) % BscSpecId.ALL.len];
    const parent_limit = readIntAt(u64, input, 1) % 400_000_000;
    const gas_limit = switch (readIntAt(u8, input, 9) % 3) {
        0 => parent_limit +| (readIntAt(u32, input, 10) % 2_000_000),
        1 => parent_limit -| (readIntAt(u32, input, 10) % 2_000_000),
        else => readIntAt(u64, input, 10),
    };
    const gas_used = readIntAt(u64, input, 18) % (gas_limit +| 1);

    try std.testing.expectEqual(@as(u256, 0), bsc.eip1559.calcBaseFee(spec, parent_limit, gas_used));
    try bsc.eip1559.verifyBaseFee(spec, parent_limit, gas_used, 0);

    const diff: u128 = if (parent_limit > gas_limit) parent_limit - gas_limit else gas_limit - parent_limit;
    // `diff < floor(parent / divisor)` restated without division: `(diff + 1) * divisor <= parent`.
    const in_bounds = (diff + 1) * spec.gasLimitBoundDivisor() <= parent_limit;
    const should_pass = gas_limit <= bsc.eip1559.MAX_GAS_LIMIT and in_bounds and gas_limit >= 5_000;
    if (bsc.eip1559.verifyGasLimit(spec, parent_limit, gas_limit, gas_used)) |_| {
        try std.testing.expect(should_pass);
        try std.testing.expect(diff <= bsc.eip1559.maxGasLimitDelta(spec, parent_limit));
    } else |_| {
        try std.testing.expect(!should_pass);
    }

    // Blob header roundtrip: a child built from `calcExcessBlobGas` always verifies.
    const cfg = bsc.blobs.blobConfig(spec);
    const parent = bsc.blobs.BlobHeader{
        .number = readIntAt(u64, input, 26) % 1_000_000_000,
        .excess_blob_gas = readIntAt(u32, input, 34),
        .blob_gas_used = (readIntAt(u8, input, 38) % (cfg.max + 1)) * bsc.blobs.GAS_PER_BLOB,
    };
    const child_number = parent.number + 1;
    const eligible = bsc.blobs.isBlobEligibleBlock(spec, child_number);
    const blobs_wanted = readIntAt(u8, input, 39) % (cfg.max + 1);
    const child = bsc.blobs.BlobHeader{
        .number = child_number,
        .excess_blob_gas = bsc.blobs.calcExcessBlobGas(spec, parent),
        .blob_gas_used = if (eligible) blobs_wanted * bsc.blobs.GAS_PER_BLOB else 0,
    };
    try bsc.blobs.verifyBlobHeader(spec, parent, child);
    if (!eligible and blobs_wanted > 0) {
        var bad = child;
        bad.blob_gas_used = blobs_wanted * bsc.blobs.GAS_PER_BLOB;
        try std.testing.expectError(error.BlobsNotAllowedInBlock, bsc.blobs.verifyBlobHeader(spec, parent, bad));
    }
    if (spec.blobEligibleBlockInterval()) |interval| {
        if (parent.number % interval != 0) try std.testing.expectEqual(parent.excess_blob_gas, child.excess_blob_gas);
    }
    // The blob base fee never falls below 1 wei, never decreases with excess blob gas,
    // and overflows monotonically once e^(excess / update_fraction) >= 2^256.
    if (bsc.blobs.blobBaseFee(spec, child.excess_blob_gas)) |fee_lo| {
        try std.testing.expect(fee_lo >= 1);
        if (bsc.blobs.blobBaseFee(spec, child.excess_blob_gas +| bsc.blobs.GAS_PER_BLOB)) |fee_hi| {
            try std.testing.expect(fee_hi >= fee_lo);
        } else |err| {
            try std.testing.expectEqual(error.BlobFeeOverflow, err);
        }
    } else |err| {
        try std.testing.expectEqual(error.BlobFeeOverflow, err);
        try std.testing.expectError(
            error.BlobFeeOverflow,
            bsc.blobs.blobBaseFee(spec, child.excess_blob_gas +| bsc.blobs.GAS_PER_BLOB),
        );
    }
}

// ============================================================================
// 3. Fee Settlement & BEP-95 Burn Split Conservation
// ============================================================================

pub fn fuzzBscFeeSettlementAndBep95(_: void, input: []const u8) anyerror!void {
    const gas_limit = @max(@as(u64, 21_000), readIntAt(u64, input, 0) % 140_000_000);
    const gas_used = readIntAt(u64, input, 8) % (gas_limit + 1);
    const gas_price: u256 = readIntAt(u64, input, 16);
    const blob_gas = (readIntAt(u8, input, 24) % 7) * bsc.blobs.GAS_PER_BLOB;
    const blob_fee: u256 = readIntAt(u32, input, 25);

    const s = try bsc.fees.settle(gas_limit, gas_used, 0, gas_price, blob_gas, blob_fee);
    try std.testing.expectEqual(s.upfront_gas_cost, s.system_address_credit + s.sender_refund);
    try std.testing.expectEqual(@as(u256, 0), s.base_fee_burned);
    try std.testing.expectEqual(@as(u256, gas_used) * gas_price, s.system_address_credit);
    try std.testing.expectEqual(@as(u256, blob_gas) * blob_fee, s.blob_fee_credit);

    const value: u256 = readIntAt(u128, input, 29);
    const block_number = readIntAt(u64, input, 45);
    const ratios = bsc.fees.BlockFeeRatios{
        .system_reward_base = readIntAt(u16, input, 53) % 5_001,
        .system_reward_anti_mev = readIntAt(u16, input, 55) % 2_501,
        .burn = readIntAt(u16, input, 57) % 2_500,
        .turn_length = @as(u64, readIntAt(u8, input, 59) % 64) + 1,
    };
    // base + anti-MEV + burn <= 10000, so the contract's SafeMath never reverts.
    const split = try bsc.fees.splitBlockFees(value, block_number, ratios);
    try std.testing.expectEqual(value, split.to_system_reward + split.to_burn + split.to_validator);
    try std.testing.expectEqual(value * ratios.burn / 10_000, split.to_burn);
    try std.testing.expect(split.to_system_reward <= value * 7_501 / 10_000);

    const init_split = try bsc.fees.splitBlockFees(value, block_number, bsc.fees.BlockFeeRatios.INIT);
    try std.testing.expectEqual(value / 10, init_split.to_burn);
    try std.testing.expectEqual(value / 16, init_split.to_system_reward);
}

// ============================================================================
// 4. Precompiles 0x64..0x69: Robustness and Gas Exit Classes
// ============================================================================

fn expectRawGas(result: bsc.precompiles.PrecompileError!bsc.precompiles.PrecompileResult, exact: ?u64) !void {
    const alloc = fuzz_alloc.get();
    if (result) |ok| {
        defer ok.deinit(alloc);
        if (exact) |gas| try std.testing.expectEqual(gas, ok.gas_used);
    } else |err| switch (err) {
        error.InvalidInput, error.InvalidSignature, error.InvalidPoint, error.InvalidPairing => {},
        else => return err,
    }
}

fn checkOutcome(outcome: bsc.precompiles.Outcome, required: u64, gas_limit: u64) !void {
    defer fuzz_alloc.get().free(outcome.output);
    switch (outcome.status) {
        .success => try std.testing.expectEqual(required, outcome.gas_used),
        .revert => {
            try std.testing.expectEqual(required, outcome.gas_used);
            try std.testing.expectEqual(@as(usize, 0), outcome.output.len);
        },
        .halt => try std.testing.expectEqual(gas_limit, outcome.gas_used),
    }
    try std.testing.expect(outcome.gas_used <= gas_limit);
}

pub fn fuzzBscPrecompiles(_: void, input: []const u8) anyerror!void {
    const alloc = fuzz_alloc.get();
    const pre = bsc.precompiles;
    const gas_limit: u64 = 10_000_000;

    try expectRawGas(pre.tendermint.tmHeaderValidate(alloc, input, gas_limit), 3_000);
    try expectRawGas(pre.tendermint.iavlMerkleProofValidatePlato(alloc, input, gas_limit), 3_000);
    try expectRawGas(pre.cometbft.lightBlockValidateHertz(alloc, input, gas_limit), 3_000);
    try expectRawGas(pre.cometbft.lightBlockValidatePasteur(alloc, input, gas_limit), 3_000 + 16 * input.len);
    try expectRawGas(pre.secp256k1SignatureRecover(alloc, input, gas_limit), 3_000);
    try std.testing.expectError(error.InvalidInput, pre.tmHeaderValidateDeprecated(alloc, input, gas_limit));
    try std.testing.expectError(error.InvalidInput, pre.iavlMerkleProofValidateDeprecated(alloc, input, gas_limit));
    try std.testing.expectError(error.OutOfGas, pre.tendermint.tmHeaderValidate(alloc, input, 2_999));
    try std.testing.expectError(error.OutOfGas, pre.cometbft.lightBlockValidateHertz(alloc, input, 2_999));

    try checkOutcome(try pre.bls_signature.run(alloc, input, gas_limit), pre.bls_signature.requiredGas(input.len), gas_limit);
    try checkOutcome(try pre.double_sign.run(alloc, input, gas_limit), pre.double_sign.GAS, gas_limit);
    const starved = try pre.double_sign.run(alloc, input, 9_999);
    try std.testing.expectEqual(bsc.outcome.Status.halt, starved.status);

    // The strict RLP reader accepts only encodings that re-encode to themselves.
    if (bsc.rlp_view.readItem(input)) |read| {
        try std.testing.expectEqual(input.len, read.item.raw.len + read.rest.len);
        if (!read.item.is_list and !(read.item.payload.len == 1 and read.item.payload[0] < 0x80)) {
            var scratch: [9]u8 = undefined;
            const head = bsc.rlp_view.writeHeader(&scratch, read.item.payload.len, false);
            try std.testing.expectEqualSlices(u8, head, read.item.raw[0..head.len]);
        }
    } else |err| try std.testing.expectEqual(error.InvalidRlp, err);

    // Recover/verify consistency: a key recovered with id 0 or 1 always verifies its signature.
    var hash: [32]u8 = @splat(0);
    @memcpy(hash[0..@min(32, input.len)], input[0..@min(32, input.len)]);
    const r = readIntAt(u256, input, 32);
    const s = readIntAt(u256, input, 64);
    const id = readIntAt(u8, input, 96) % 5;
    if (bsc.secp256k1.recoverPublicKey(&hash, r, s, id)) |key| {
        var compressed: [33]u8 = undefined;
        compressed[0] = 0x02 | (key[63] & 1);
        @memcpy(compressed[1..33], key[0..32]);
        const point = bsc.secp256k1.parseCompressed(&compressed) orelse return error.RecoveredKeyOffCurve;
        try std.testing.expectEqual(std.mem.readInt(u256, key[32..64], .big), point.y);
        if (id < 2) try std.testing.expect(bsc.secp256k1.verify(point, &hash, r, s));
    } else if (id > 3) {
        // Recovery ids above 3 never recover a key.
        try std.testing.expect(bsc.secp256k1.recoverPublicKey(&hash, 1, 1, id) == null);
    }
}

// ============================================================================
// 5. Host Execution, BNB Conservation & Multi-Profile Differential Parity
// ============================================================================

const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const TARGET = Address.fromU256(0xC0DE);
const VALIDATOR = Address.fromU256(0x7A11D);

/// Deterministic contract driven by fuzz calldata:
/// - byte0 == 1: REVERT
/// - byte0 == 2: CLZ(CALLDATALOAD(0)) + SSTORE(0, clz)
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

/// Test double of `BSCValidatorSet.deposit`: 625/10000 to SystemReward, 1000/10000 to
/// `0x...dEaD`, validator income in slot 0, validator address in slot 1.
const VALIDATOR_SET_DOUBLE = [_]u8{
    0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00,
    0x61, 0x27, 0x10, 0x61, 0x02, 0x71, 0x34, 0x02,
    0x04, 0x61, 0x10, 0x02, 0x5a, 0xf1, 0x50, 0x60,
    0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x61,
    0x27, 0x10, 0x61, 0x03, 0xe8, 0x34, 0x02, 0x04,
    0x61, 0xde, 0xad, 0x5a, 0xf1, 0x50, 0x61, 0x27,
    0x10, 0x61, 0x03, 0xe8, 0x34, 0x02, 0x04, 0x61,
    0x27, 0x10, 0x61, 0x02, 0x71, 0x34, 0x02, 0x04,
    0x01, 0x34, 0x03, 0x60, 0x00, 0x55, 0x60, 0x04,
    0x35, 0x60, 0x01, 0x55, 0x00,
};

const RunDigest = struct {
    gas_sum: u64,
    success_mask: u64,
    swept: u256,
    sender_bal: u256,
    recip_bal: u256,
    system_bal: u256,
    burn_bal: u256,
    reward_bal: u256,
    validator_set_bal: u256,
    coinbase_nonce: u64,
    slot0: u256,
};

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |acc| acc.balance else 0;
}

fn seedCode(db: *Database, addr: Address, code: []const u8) !void {
    const code_hash = try db.set_code(code);
    try db.set_account(addr.bytes, .{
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

    const initial_bal: u256 = 1_000_000_000_000_000_000_000;
    try db.set_account(SENDER.bytes, .{
        .balance = initial_bal,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    try seedCode(&db, TARGET, &FUZZ_CONTRACT);
    try seedCode(&db, bsc.system_contracts.VALIDATOR_SET, &VALIDATOR_SET_DOUBLE);

    const blk = host_common.Block{
        .chain_id = 56,
        .number = 60_000_000 + @as(u64, readIntAt(u8, input, 0)),
        .timestamp = bsc.hardforks.MAINNET.pasteur_time,
        .gas_limit = 55_000_000,
        .coinbase = VALIDATOR,
        .base_fee = 0,
    };
    var host = try BscHost(.mainnet, .PASTEUR, profile).init(alloc, &db, blk);
    defer host.deinit();

    const steps = @min(@as(usize, 5), (input.len / 8) + 1);
    var nonce: u64 = 0;
    var digest = std.mem.zeroes(RunDigest);

    var step: usize = 0;
    while (step < steps) : (step += 1) {
        const off = 4 + step * 8;
        const op = readIntAt(u8, input, off) % 7;
        const price: u64 = readIntAt(u16, input, off + 1);
        const val: u256 = readIntAt(u32, input, off + 3);
        const depth_before = db.snapshot_depth();

        if (op == 3) {
            const distribution = try host.distributeIncoming(VALIDATOR);
            digest.swept += distribution.amount;
            digest.gas_sum +|= distribution.gas_used;
            try std.testing.expectEqual(depth_before, db.snapshot_depth());
            continue;
        }

        var data: [32]u8 = @splat(0);
        data[0] = op;
        data[31] = readIntAt(u8, input, off + 7);
        const to = switch (op) {
            0 => RECIPIENT,
            4 => bsc.precompiles.BLS_SIGNATURE_VERIFY_ADDRESS,
            5 => bsc.precompiles.DOUBLE_SIGN_EVIDENCE_ADDRESS,
            6 => bsc.precompiles.TM_HEADER_VALIDATE_ADDRESS,
            else => TARGET,
        };
        const kind: host_common.TxKind = switch (step % 3) {
            0 => .eip1559,
            1 => .legacy,
            else => .eip2930,
        };
        const fee: host_common.Fee = if (kind == .eip1559)
            .{ .dynamic = .{ .max_fee_per_gas = @as(u256, price) + 7, .max_priority_fee_per_gas = price } }
        else
            .{ .legacy = price };

        var r = try host.execute(.{
            .kind = kind,
            .sender = SENDER,
            .to = to,
            .nonce = nonce,
            .gas_limit = 300_000,
            .fee = fee,
            .value = if (op >= 4) 0 else val,
            .input = if (op == 0) &.{} else &data,
        });
        defer r.deinit(alloc);
        nonce += 1;
        digest.gas_sum +|= r.gas_used;
        if (r.success) digest.success_mask |= (@as(u64, 1) << @intCast(step));
        try std.testing.expectEqual(depth_before, db.snapshot_depth());
        try std.testing.expectEqual(@as(u256, 0), r.base_fee_paid);
        // Reverting precompiles keep unused gas; the deprecated 0x64 burns the whole limit.
        if (op == 4 or op == 5) try std.testing.expect(!r.success and r.gas_used < 300_000);
        if (op == 6) try std.testing.expect(!r.success and r.gas_used == 300_000);
    }

    digest.sender_bal = try balanceOf(&db, SENDER);
    digest.recip_bal = try balanceOf(&db, RECIPIENT);
    digest.system_bal = try balanceOf(&db, bsc.system_contracts.SYSTEM_ADDRESS);
    digest.burn_bal = try balanceOf(&db, bsc.system_contracts.BURN_ADDRESS);
    digest.reward_bal = try balanceOf(&db, bsc.system_contracts.SYSTEM_REWARD);
    digest.validator_set_bal = try balanceOf(&db, bsc.system_contracts.VALIDATOR_SET);
    digest.coinbase_nonce = if (try db.get_account(VALIDATOR.bytes)) |acc| acc.nonce else 0;
    digest.slot0 = try db.get_storage(TARGET.bytes, 0);

    // Strict BNB conservation: zero wei minted or destroyed across the whole sequence.
    const target_bal = try balanceOf(&db, TARGET);
    const coinbase_bal = try balanceOf(&db, VALIDATOR);
    try std.testing.expectEqual(@as(u256, 0), coinbase_bal);
    try std.testing.expectEqual(
        initial_bal,
        digest.sender_bal + digest.recip_bal + target_bal + digest.system_bal +
            digest.burn_bal + digest.reward_bal + digest.validator_set_bal,
    );
    // Every swept wei is split between burn, SystemReward, and validator income.
    try std.testing.expectEqual(digest.swept, digest.burn_bal + digest.reward_bal + digest.validator_set_bal);
    return digest;
}

pub fn fuzzBscHostAndProfileDifferential(_: void, input: []const u8) anyerror!void {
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

test "fuzz Bsc hardfork schedule and system contracts" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBscHardforksAndSystemContracts), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x67\xdb\x79\x38\x00\x00\x00\x01\x10\x00",
            "\x00\x00\x00\x00\x69\x67\x07\x28\x00\x89\x1c\x80\x20\x02",
            "\x00\x00\x00\x00\x6b\x17\x3c\x67\x00\x00\x00\x02\xde\xad",
            "\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x01\x30\x00",
        },
    });
}

test "fuzz Bsc header rules: base fee, gas limit bounds, blobs" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBscHeaderRules), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x00\x08\x58\x3b\x00\x00\x00\x08\x58\x3a\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x0e\x00\x00\x00\x00\x06\x03",
            "\x04\x00\x00\x00\x00\x03\x47\x3b\xc0\x01\x00\x00\x10\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x0f\x00\x06\x00\x00\x06\x06",
            "\x05\x00\x00\x00\x00\x00\x00\x00\xc8\x02\x00\x00\x00\x00\x00\x00\x13\x88",
        },
    });
}

test "fuzz Bsc fee settlement and BEP-95 burn split conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBscFeeSettlementAndBep95), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x00\x01\x86\xa0\x00\x00\x00\x00\x00\x00\x52\x08\x00\x00\x00\x00\x3b\x9a\xca\x00\x01",
            "\x00\x00\x00\x00\x08\x58\x3b\x00\x00\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x06\x00\x00\x00\x09\x00\x00\x00\x00\x00\x00\x00\x00\x0d\xe0\xb6\xb3\xa7\x64\x00\x00\x00\x00\x00\x00\x03\x93\x87\x00\x02\x71\x0b\xb8\x03\xe8\x0f",
        },
    });
}

// hash || r = 7 || s = 9 || recovery id 1.
const SEED_RECOVER: [97]u8 = blk: {
    var seed: [97]u8 = @splat(0);
    @memset(seed[0..32], 0x11);
    seed[63] = 0x07;
    seed[95] = 0x09;
    seed[96] = 0x01;
    break :blk seed;
};
// msg || infinity signature || infinity public key: well-framed BLS input that must revert.
const SEED_BLS_INFINITY: [176]u8 = blk: {
    var seed: [176]u8 = @splat(0);
    @memset(seed[0..32], 0x42);
    seed[32] = 0xc0;
    seed[128] = 0xc0;
    break :blk seed;
};

test "fuzz Bsc precompiles 0x64..0x69 robustness and gas exit classes" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBscPrecompiles), .{
        .corpus = &.{
            "",
            "\xc0",
            "\xf8\x47\x38\xb8\x20\xde\xad\xbe\xef",
            "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x20",
            &SEED_RECOVER,
            &SEED_BLS_INFINITY,
        },
    });
}

test "fuzz Bsc host BNB conservation and multi-profile differential parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBscHostAndProfileDifferential), .{
        .corpus = &.{
            "\x00\x00\x10\x00\x00\x00\x10\x00\x00\x00\x64\x01\x02\x00\x05\x00\x00\x00\x00\x07\x03\x00\x00\x00\x00\x00\x00\x00",
            "\x05\x00\x20\x00\x01\x00\x05\x00\x00\x00\x00\x02\x04\x00\x01\x00\x00\x00\x00\x42\x05\x00\x09\x00\x00\x00\x00\x00\x06\x00\x03\x00\x00\x00\x00\x00\x03",
            "\x09\x00\x00\x00\x00\xff\xff\x00\x00\x00\x01\x00\x03\x00\x00\x00\x00\x00\x00\x00\x02\x00\x01\x00\x00\x00\x00\x09\x03",
        },
    });
}
