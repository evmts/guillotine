//! Tempo Fuzz Testing Suite.
//!
//! 1. `fuzzTempoHardforkSchedule`: timestamp-schedule monotonicity and per-fork
//!    parameter monotonicity on Mainnet and Moderato.
//! 2. `fuzzTempoBaseFeeInvariants`: constant base fee before T7, TIP-1067 bounds,
//!    direction around the gas target and `verifyBaseFee` roundtrip.
//! 3. `fuzzTempoFeeAndAmmConservation`: `ceil(gas * price / 1e12)` properties, exact
//!    settlement conservation, Fee AMM rates and pool slot packing.
//! 4. `fuzzTempoTxRules`: type `0x76` validation, intrinsic gas bounds, signing-hash
//!    separation, and crash-free signature verification on arbitrary bytes.
//! 5. `fuzzTempoHostAndProfileDifferential`: random standard and `0x76` transactions
//!    on `TempoHost`, verifying TIP-20 supply conservation, fee manager custody
//!    (`balance == pool reserves + validator ledger`), zero native balances, zero
//!    leaked snapshots, and bit-exact parity between `.portable`, `.optimized` and
//!    `.jit_aggressive`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const primitives = @import("voltaire");
const fuzz_alloc = @import("../fuzz_alloc.zig");

const tempo = chains.tempo;
const host_common = chains.host_common;
const TempoHost = chains.TempoHost;
const TempoChain = tempo.TempoChain;
const TempoSpecId = tempo.TempoSpecId;
const Address = primitives.Address;
const Database = evm.Database;
const slots = tempo.tip20.slots;
const fm_slots = tempo.fee_manager.slots;
const aw = tempo.storage.addressWord;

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
// 1. Hardfork Schedule Invariants
// ============================================================================

pub fn fuzzTempoHardforkSchedule(_: void, input: []const u8) anyerror!void {
    const t1 = readIntAt(u64, input, 0);
    const t2 = t1 +| readIntAt(u32, input, 8);
    for ([_]TempoChain{ .mainnet, .moderato }) |chain| {
        const sched = chain.schedule();
        const s1 = sched.specAt(t1);
        const s2 = sched.specAt(t2);
        try std.testing.expect(s2.isAtLeast(s1));
        try std.testing.expect(s2.txGasLimitCap() >= s1.txGasLimitCap());
        try std.testing.expect(s2.gasNewNonceKey() >= s1.gasNewNonceKey());
        try std.testing.expect(s2.gasExistingNonceKey() >= s1.gasExistingNonceKey());
        try std.testing.expect(s2.expiringNonceSetCapacity() >= s1.expiringNonceSetCapacity());
        try std.testing.expect(s2.precompileInputWordCost() >= s1.precompileInputWordCost());
        try std.testing.expect(s1.gasNewNonceKey() > s1.gasExistingNonceKey());
        if (sched.activationTimestamp(s1)) |activation| try std.testing.expect(activation <= t1);
        try std.testing.expectEqual(chain, TempoChain.fromChainId(chain.chainId()).?);
        try std.testing.expect(s1 != .T15);

        const limit = tempo.hardforks.BLOCK_GAS_LIMIT;
        const shared = s1.sharedGasLimit(limit);
        try std.testing.expect(shared + s1.generalGasLimit(limit) <= limit);
        try std.testing.expectEqual(s1 == .T0, s1.isExecutable());
        try std.testing.expectEqual(
            tempo.system_contracts.fallbackFeeTokens(s1).len == 2,
            s1.isAtLeast(.T13),
        );
    }
}

// ============================================================================
// 2. Base Fee Invariants (constant before T7, TIP-1067 after)
// ============================================================================

pub fn fuzzTempoBaseFeeInvariants(_: void, input: []const u8) anyerror!void {
    const spec = TempoSpecId.ALL[readIntAt(u8, input, 0) % TempoSpecId.ALL.len];
    const parent = tempo.eip1559.ParentHeader{
        .gas_used = readIntAt(u64, input, 1) % (tempo.hardforks.BLOCK_GAS_LIMIT + 1),
        .base_fee = readIntAt(u64, input, 9),
    };
    const fee = tempo.eip1559.baseFee(spec, parent);
    try tempo.eip1559.verifyBaseFee(spec, parent, fee);
    try std.testing.expectError(error.BaseFeeMismatch, tempo.eip1559.verifyBaseFee(spec, parent, fee + 1));

    if (spec.isBefore(.T1)) {
        try std.testing.expectEqual(tempo.eip1559.T0_BASE_FEE, fee);
    } else if (spec.isBefore(.T7)) {
        try std.testing.expectEqual(tempo.eip1559.T1_BASE_FEE, fee);
    } else {
        try std.testing.expect(fee >= tempo.eip1559.T7_BASE_FEE_FLOOR);
        try std.testing.expect(fee <= tempo.eip1559.T7_BASE_FEE_CAP);
        const in_range = parent.base_fee >= tempo.eip1559.T7_BASE_FEE_FLOOR and
            parent.base_fee <= tempo.eip1559.T7_BASE_FEE_CAP;
        if (in_range) {
            const target = tempo.eip1559.T7_BASE_FEE_GAS_TARGET;
            if (parent.gas_used == target) try std.testing.expectEqual(parent.base_fee, fee);
            if (parent.gas_used > target) try std.testing.expect(fee >= parent.base_fee);
            if (parent.gas_used < target) try std.testing.expect(fee <= parent.base_fee);
        }
    }
}

// ============================================================================
// 3. Fee Conversion, Settlement and Fee AMM Conservation
// ============================================================================

pub fn fuzzTempoFeeAndAmmConservation(_: void, input: []const u8) anyerror!void {
    const gas_limit = @max(@as(u64, 21_000), readIntAt(u64, input, 0) % 500_000_000);
    const gas_used = readIntAt(u64, input, 8) % (gas_limit + 1);
    const price: u256 = readIntAt(u64, input, 16);
    const swap = readIntAt(u8, input, 24) & 1 == 1;

    const amount = tempo.fees.feeAmount(gas_used, price);
    const exact = @as(u256, gas_used) * price;
    try std.testing.expect(amount * tempo.fees.GAS_PRICE_SCALING_FACTOR >= exact);
    if (amount > 0) try std.testing.expect((amount - 1) * tempo.fees.GAS_PRICE_SCALING_FACTOR < exact);

    const s = try tempo.fees.settle(gas_limit, gas_used, price, swap);
    try std.testing.expectEqual(s.collected, s.spent + s.refund);
    try std.testing.expectEqual(s.spent, s.validator_credit + s.lp_spread);
    try std.testing.expect(s.validator_credit <= s.spent);
    if (!swap) try std.testing.expectEqual(@as(u256, 0), s.lp_spread);
    try std.testing.expectError(error.GasUsedExceedsLimit, tempo.fees.settle(gas_used, gas_limit + 1, price, swap));

    const amount_in: u256 = readIntAt(u128, input, 25);
    const out = tempo.fees.computeAmountOut(amount_in).?;
    try std.testing.expect(out <= amount_in);
    try std.testing.expectEqual(amount_in * 9_970 / 10_000, out);
    // Rebalancing costs more validator token than a fee swap of the same size pays out.
    const back = tempo.fees.rebalanceAmountIn(amount_in).?;
    try std.testing.expect(back > out);

    var pool = tempo.fees.Pool{
        .reserve_user_token = readIntAt(u64, input, 41),
        .reserve_validator_token = readIntAt(u64, input, 49),
    };
    try std.testing.expectEqual(pool, tempo.fees.Pool.decode(pool.encode()));
    const before = pool;
    const swap_in: u256 = readIntAt(u64, input, 57);
    const swap_out = tempo.fees.computeAmountOut(swap_in).?;
    if (pool.applySwap(swap_in, swap_out)) |_| {
        try std.testing.expectEqual(@as(u256, before.reserve_user_token) + swap_in, pool.reserve_user_token);
        try std.testing.expectEqual(@as(u256, before.reserve_validator_token) - swap_out, pool.reserve_validator_token);
    } else |err| {
        try std.testing.expectEqual(error.InsufficientLiquidity, err);
        try std.testing.expect(swap_out > before.reserve_validator_token);
        try std.testing.expectEqual(before, pool);
    }
    const a = Address.fromU256(readIntAt(u64, input, 65));
    const b = Address.fromU256(readIntAt(u64, input, 73));
    try std.testing.expectEqual(a.equals(b), tempo.fees.poolId(a, b) == tempo.fees.poolId(b, a));
}

// ============================================================================
// 4. Type 0x76 Validation, Intrinsic Gas, Hashes and Signatures
// ============================================================================

pub fn fuzzTempoTxRules(_: void, input: []const u8) anyerror!void {
    const flags = readIntAt(u8, input, 0);
    const body = if (input.len > 48) input[48..] else input[0..0];
    const target: ?Address = if (flags & 1 == 0) tempo.system_contracts.PATH_USD else Address.fromU256(0xC0DE);
    const calls = [_]tempo.tx.Call{
        .{ .to = if (flags & 2 == 0) target else null, .input = body },
        .{ .to = if (flags & 4 == 0) target else null, .value = flags & 8, .input = body[0 .. body.len / 2] },
    };
    var raw_sig: [128]u8 = @splat(0);
    @memcpy(raw_sig[0..@min(input.len, 128)], input[0..@min(input.len, 128)]);
    const sig: tempo.tx.Signature = switch (flags >> 6) {
        0, 1 => .{ .secp256k1 = .{
            .r = readIntAt(u256, input, 1),
            .s = readIntAt(u256, input, 9),
            .y_parity = flags & 1,
        } },
        2 => .{ .p256 = .{
            .r = raw_sig[0..32].*,
            .s = raw_sig[32..64].*,
            .x = raw_sig[64..96].*,
            .y = raw_sig[96..128].*,
            .pre_hash = flags & 16 != 0,
        } },
        else => .{ .webauthn = .{
            .data = input,
            .r = raw_sig[0..32].*,
            .s = raw_sig[32..64].*,
            .x = raw_sig[64..96].*,
            .y = raw_sig[96..128].*,
        } },
    };
    var tx = tempo.tx.TempoTx{
        .chain_id = 4_217,
        .max_priority_fee_per_gas = readIntAt(u32, input, 17),
        .max_fee_per_gas = readIntAt(u64, input, 21),
        .gas_limit = readIntAt(u64, input, 29),
        .calls = calls[0 .. 1 + (flags >> 5 & 1)],
        .nonce_key = readIntAt(u16, input, 37),
        .nonce = readIntAt(u8, input, 39),
        .valid_before = if (flags & 16 != 0) @as(u64, readIntAt(u32, input, 40)) else null,
        .valid_after = if (flags & 32 != 0) @as(u64, readIntAt(u32, input, 44)) else null,
        .signature = sig,
    };
    const timestamp: u64 = readIntAt(u32, input, 42);

    if (tempo.tx.validate(tx, 4_217, timestamp)) |_| {
        for (tx.calls, 0..) |call, idx| {
            try std.testing.expectEqual(@as(u256, 0), call.value);
            if (idx > 0) try std.testing.expect(call.to != null);
        }
        if (tx.valid_before) |before| try std.testing.expect(timestamp < before);
        if (tx.valid_after) |after| try std.testing.expect(timestamp >= after);
    } else |_| {}
    try std.testing.expectError(error.ChainIdMismatch, tempo.tx.validate(tx, 1, timestamp));

    const gas = tempo.tx.intrinsicGas(tx, .T0, flags & 1 == 1);
    try std.testing.expect(gas.gas >= tempo.tx.TX_BASE_GAS);
    try std.testing.expect(gas.floor >= tempo.tx.TX_BASE_GAS);
    try std.testing.expect(tempo.tx.intrinsicGas(tx, .T2, flags & 1 == 1).gas >= gas.gas);
    try std.testing.expectEqual(tx.calls.len > 0 and tx.calls[0].to == null, tx.isCreate());

    const hash = tempo.tx.signingHash(tx);
    try std.testing.expectEqual(hash, tempo.tx.signingHash(tx));
    try std.testing.expect(!std.mem.eql(u8, &hash, &tempo.tx.feePayerHash(tx, Address.fromU256(1))));
    tx.nonce +%= 1;
    try std.testing.expect(!std.mem.eql(u8, &hash, &tempo.tx.signingHash(tx)));

    // Arbitrary bytes are never a valid P256 or WebAuthn signature, and never crash.
    if (tempo.signature.recover(sig, hash)) |_| {
        try std.testing.expect(sig == .secp256k1);
    } else |err| {
        try std.testing.expect(err == error.InvalidSignature or err == error.InvalidWebAuthnData);
    }
}

// ============================================================================
// 5. Host Execution, TIP-20 Conservation & Multi-Profile Differential Parity
// ============================================================================

const PATH_USD = tempo.system_contracts.PATH_USD;
const USD_B = tempo.system_contracts.tip20Address(2);
const FM = tempo.system_contracts.TIP_FEE_MANAGER;
const VALIDATOR = Address.fromU256(0x7A1);
const TARGET = Address.fromU256(0xC0DE);
const USERS = [_]Address{ Address.fromU256(0xA11CE), Address.fromU256(0xB0B), Address.fromU256(0xCA401) };
const HOLDERS = USERS ++ [_]Address{ VALIDATOR, FM, TARGET };
const INITIAL: u256 = 1_000_000_000;
const POOL_RESERVE: u128 = 500_000_000;
const BASE_FEE: u64 = tempo.eip1559.T0_BASE_FEE;

/// CALLDATALOAD(0) >> 248 selects: 1 -> REVERT, otherwise SSTORE(0, CALLDATALOAD(0)).
const FUZZ_CONTRACT = [_]u8{
    0x60, 0x00, 0x35, 0x60, 0xf8, 0x1c, 0x60, 0x01, 0x14, 0x60, 0x12, 0x57,
    0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00, 0x5b, 0x60, 0x00, 0x60, 0x00,
    0xfd,
};

const RunDigest = struct {
    gas_sum: u64,
    outcome_mask: u64,
    balances: [2][HOLDERS.len]u256,
    pool: u256,
    ledger: u256,
    slot0: u256,
    nonce_2d: u256,
};

fn seedToken(db: *Database, token: Address) !void {
    const hash = try db.set_code(&.{0xEF});
    try db.set_account(token.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    try db.set_storage(token.bytes, slots.CURRENCY, tempo.storage.shortString("USD"));
    try db.set_storage(token.bytes, slots.NEXT_QUOTE_AND_POLICY, slots.policyWord(primitives.ZERO_ADDRESS, 1));
    try db.set_storage(token.bytes, slots.SUPPLY_CAP, std.math.maxInt(u128));
    for (USERS) |user| try db.set_storage(token.bytes, slots.balance(user), INITIAL);
}

fn seedState(db: *Database) !void {
    try seedToken(db, PATH_USD);
    try seedToken(db, USD_B);
    const code_hash = try db.set_code(&FUZZ_CONTRACT);
    try db.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @splat(0) });
    // The validator is paid in USD_B through a funded PathUSD -> USD_B pool.
    try db.set_storage(FM.bytes, fm_slots.validatorToken(VALIDATOR), aw(USD_B));
    const pool = tempo.fees.Pool{ .reserve_validator_token = POOL_RESERVE };
    try db.set_storage(FM.bytes, fm_slots.pool(tempo.fees.poolId(PATH_USD, USD_B)), pool.encode());
    try db.set_storage(USD_B.bytes, slots.balance(FM), POOL_RESERVE);
}

fn transferData(to: Address, amount: u256) [68]u8 {
    var out: [68]u8 = @splat(0);
    out[0..4].* = tempo.abi.tip20.transfer;
    std.mem.writeInt(u256, out[4..36], aw(to), .big);
    std.mem.writeInt(u256, out[36..68], amount, .big);
    return out;
}

fn checkInvariants(db: *Database) !RunDigest {
    var digest: RunDigest = undefined;
    const pool_word = try db.get_storage(FM.bytes, fm_slots.pool(tempo.fees.poolId(PATH_USD, USD_B)));
    const pool = tempo.fees.Pool.decode(pool_word);
    const ledger = try db.get_storage(FM.bytes, fm_slots.collectedFees(VALIDATOR, USD_B));
    for ([_]Address{ PATH_USD, USD_B }, 0..) |token, t| {
        var total: u256 = 0;
        for (HOLDERS, 0..) |holder, h| {
            digest.balances[t][h] = try db.get_storage(token.bytes, slots.balance(holder));
            total += digest.balances[t][h];
            // No native balance exists on Tempo.
            if (try db.get_account(holder.bytes)) |acc| try std.testing.expectEqual(@as(u256, 0), acc.balance);
        }
        // Strict TIP-20 supply conservation: fees and swaps only move tokens.
        const seeded = INITIAL * USERS.len + if (t == 1) @as(u256, POOL_RESERVE) else 0;
        try std.testing.expectEqual(seeded, total);
    }
    // Fee manager custody equals pool reserves plus the validator ledger.
    try std.testing.expectEqual(@as(u256, pool.reserve_user_token), digest.balances[0][4]);
    try std.testing.expectEqual(@as(u256, pool.reserve_validator_token) + ledger, digest.balances[1][4]);
    digest.pool = pool_word;
    digest.ledger = ledger;
    digest.slot0 = try db.get_storage(TARGET.bytes, 0);
    digest.nonce_2d = try db.get_storage(tempo.nonce.ADDRESS.bytes, tempo.nonce.slots.nonce(USERS[0], 9));
    return digest;
}

fn runProfileSequence(comptime profile: chains.EvmProfile, input: []const u8) !RunDigest {
    const alloc = fuzz_alloc.get();
    var db = Database.init(alloc);
    defer db.deinit();
    try seedState(&db);
    var host = try TempoHost(.mainnet, .T0, profile).init(alloc, &db, .{
        .chain_id = 4_217,
        .number = 1_000,
        .timestamp = 1_768_000_000,
        .gas_limit = tempo.hardforks.BLOCK_GAS_LIMIT,
        .coinbase = VALIDATOR,
        .base_fee = BASE_FEE,
    });
    defer host.deinit();

    var nonces: [USERS.len]u64 = @splat(0);
    var nonce_2d: u64 = 0;
    var gas_sum: u64 = 0;
    var outcome_mask: u64 = 0;
    const steps = @min(@as(usize, 4), input.len / 8 + 1);
    for (0..steps) |step| {
        const off = step * 8;
        const op = readIntAt(u8, input, off) % 6;
        const who = readIntAt(u8, input, off + 1) % USERS.len;
        const to = HOLDERS[readIntAt(u8, input, off + 2) % USERS.len];
        const amount: u256 = readIntAt(u32, input, off + 3);
        const tip: u64 = readIntAt(u8, input, off + 7);
        const depth_before = db.snapshot_depth();
        const pay = transferData(to, amount);
        const overdraft = transferData(to, INITIAL * 4);
        var word: [32]u8 = @splat(0);
        word[0] = @intCast(op & 1);
        word[31] = @truncate(amount);
        const set_token = tempo.abi.fee_manager.set_user_token ++ @as([12]u8, @splat(0)) ++ USD_B.bytes;
        const batch = [_]tempo.tx.Call{
            .{ .to = PATH_USD, .input = &pay },
            .{ .to = TARGET, .input = &word },
            .{ .to = USD_B, .input = if (op == 5) &overdraft else &pay },
        };
        const result = if (op >= 4) host.executeTempoRecovered(.{
            .chain_id = 4_217,
            .max_priority_fee_per_gas = tip,
            .max_fee_per_gas = BASE_FEE + tip,
            .gas_limit = 400_000,
            .calls = &batch,
            .nonce_key = 9,
            .nonce = nonce_2d,
            .signature = .{ .secp256k1 = .{ .r = 1, .s = 1, .y_parity = 0 } },
        }, USERS[0], USERS[who]) else host.execute(.{
            .kind = if (step % 2 == 0) .eip1559 else .legacy,
            .sender = USERS[who],
            .to = switch (op) {
                0 => PATH_USD,
                1 => USD_B,
                2 => TARGET,
                else => FM,
            },
            .nonce = nonces[who],
            .gas_limit = 300_000,
            .fee = if (step % 2 == 0)
                .{ .dynamic = .{ .max_fee_per_gas = BASE_FEE + tip, .max_priority_fee_per_gas = tip } }
            else
                .{ .legacy = BASE_FEE + tip },
            .input = switch (op) {
                0, 1 => &pay,
                2 => &word,
                else => &set_token,
            },
        });
        var receipt = result catch |err| {
            // Only resource failures are unexpected; an invalid transaction is an outcome.
            if (err == error.OutOfMemory) return err;
            try std.testing.expectEqual(depth_before, db.snapshot_depth());
            continue;
        };
        defer receipt.deinit(alloc);
        if (op >= 4) nonce_2d += 1 else nonces[who] += 1;
        gas_sum +|= receipt.receipt.gas_used;
        if (receipt.receipt.success) outcome_mask |= @as(u64, 1) << @intCast(step);
        try std.testing.expectEqual(depth_before, db.snapshot_depth());
        try std.testing.expectEqual(receipt.fee_collected >= receipt.fee_spent, true);
    }
    var digest = try checkInvariants(&db);
    digest.gas_sum = gas_sum;
    digest.outcome_mask = outcome_mask;
    return digest;
}

pub fn fuzzTempoHostAndProfileDifferential(_: void, input: []const u8) anyerror!void {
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

test "fuzz Tempo hardfork schedule monotonicity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzTempoHardforkSchedule), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x69\x8d\xf8\xf0\x00\x00\x00\x01",
            "\x00\x00\x00\x00\x6b\x1a\x00\x00\x00\x10\x00\x00",
            "\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x01",
        },
    });
}

test "fuzz Tempo base fee invariants" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzTempoBaseFeeInvariants), .{
        .corpus = &.{
            "",
            "\x01\x00\x00\x00\x00\x00\x98\x96\x80\x00\x00\x00\x02\x54\x0b\xe4\x00",
            "\x0b\x00\x00\x00\x00\x1d\xcd\x65\x00\x00\x00\x00\x00\x23\xc3\x46\x00",
            "\x12\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\xcb\x41\x78\x00",
        },
    });
}

test "fuzz Tempo fee conversion, settlement and Fee AMM conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzTempoFeeAndAmmConservation), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x00\x01\x86\xa0\x00\x00\x00\x00\x00\x00\xcd\xae\x00\x00\x00\x02\x54\x0b\xe4\x00\x01",
            "\x00\x00\x00\x00\x1d\xcd\x65\x00\x00\x00\x00\x00\x00\x00\x52\x08\xff\xff\xff\xff\xff\xff\xff\xff\x00",
        },
    });
}

test "fuzz Tempo type 0x76 validation, intrinsic gas, hashes and signatures" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzTempoTxRules), .{
        .corpus = &.{
            "",
            "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10",
            "\x80" ++ ("\x11\x22\x33\x44\x55\x66\x77\x88" ++ "\x99\xaa\xbb\xcc\xdd\xee\xff\x01") ++ "\x02\x03\x04\x05",
            "\xc0\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05\x05" ++
                "{\"type\":\"webauthn.get\",\"challenge\":\"AAAA\"}",
            "\x3f\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff",
        },
    });
}

test "fuzz Tempo host TIP-20 conservation and multi-profile differential parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzTempoHostAndProfileDifferential), .{
        .corpus = &.{
            "\x00\x00\x01\x00\x00\x03\xe8\x00\x01\x01\x02\x00\x00\x00\x64\x05",
            "\x04\x00\x01\x00\x00\x00\x2a\x02\x05\x01\x02\x00\x00\x00\x07\x00",
            "\x03\x02\x00\x00\x00\x00\x01\x00\x01\x02\x00\x00\x00\x00\x09\x01\x02\x01\x01\x00\x00\x00\x55\x00",
            "\x02\x00\x00\x00\x00\x00\x01\x00\x02\x01\x00\x00\x00\x00\x02\x00\x04\x00\x00\x00\x00\x00\x03\x09",
        },
    });
}
