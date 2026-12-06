//! Plasma Fuzz Testing Suite.
//!
//! 1. `fuzzPlasmaScheduleAndBaseFee`: Prague-from-genesis schedule on both
//!    networks, `calcBaseFee` overflow safety, direction around the gas target,
//!    the 12.5% step bound, and `verifyBaseFee` roundtrip acceptance.
//! 2. `fuzzPlasmaFeeSettlementConservation`: exact `u256` wei conservation
//!    (`burned + beneficiary + refund == upfront`) in the standard and the
//!    sponsored lane, and zero sender charge in the sponsored lane.
//! 3. `fuzzPlasmaPaymasterPolicy`: calldata classification never accepts a
//!    malformed or unlisted call, and the rate window never admits more than
//!    the per-window limit.
//! 4. `fuzzPlasmaGasTokenSettlement`: `charge + refund == prepay`, round-up
//!    exactness, and quote validation for arbitrary rates and gas tuples.
//! 5. `fuzzPlasmaHostAndProfileDifferential`: random standard, sponsored, and
//!    gas-token transactions on `PlasmaHost`, verifying exact XPL and USDT0
//!    conservation, zero sender XPL charge in the sponsored lane, zero leaked
//!    snapshots, and bit-exact parity between `.portable`, `.optimized`, and
//!    `.jit_aggressive`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const primitives = @import("voltaire");
const fuzz_alloc = @import("../fuzz_alloc.zig");

const plasma = chains.plasma;
const pm = plasma.paymaster;
const gt = plasma.gas_token;
const host_common = chains.host_common;
const PlasmaHost = chains.PlasmaHost;
const PlasmaChain = plasma.PlasmaChain;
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
// 1. Hardfork Schedule & EIP-1559 Base Fee Invariants
// ============================================================================

pub fn fuzzPlasmaScheduleAndBaseFee(_: void, input: []const u8) anyerror!void {
    const block_number = readIntAt(u64, input, 0);
    const timestamp = readIntAt(u64, input, 8);
    for (PlasmaChain.ALL) |chain| {
        const spec = chain.schedule().specAt(block_number, timestamp) orelse return error.PragueNotActive;
        try std.testing.expectEqual(plasma.PlasmaSpecId.PRAGUE, spec);
        try std.testing.expect(spec.txGasLimitCap() == null);
        try std.testing.expectEqual(chain, PlasmaChain.fromChainId(chain.chainId()).?);
    }

    // Even limits keep `gas_used - target <= target`, so the 12.5% bound is exact.
    const gas_limit = @max(@as(u64, 2), (readIntAt(u64, input, 16) % 200_000_000) & ~@as(u64, 1));
    const gas_used = readIntAt(u64, input, 24) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u128, input, 0);
    const parent = plasma.eip1559.ParentHeader{ .gas_limit = gas_limit, .gas_used = gas_used, .base_fee = base_fee };
    const target = plasma.eip1559.calcParentGasTarget(parent);

    const child = try plasma.eip1559.calcBaseFee(parent);
    // Roundtrip invariant: `verifyBaseFee` must ALWAYS accept `calcBaseFee`.
    try plasma.eip1559.verifyBaseFee(parent, child);
    try std.testing.expectError(error.BaseFeeMismatch, plasma.eip1559.verifyBaseFee(parent, child + 1));

    if (gas_used == target) {
        try std.testing.expectEqual(base_fee, child);
    } else if (gas_used > target) {
        try std.testing.expect(child > base_fee);
    } else {
        try std.testing.expect(child <= base_fee);
    }
    // Step bound: |child - parent| <= max(1, parent / 8).
    const diff = if (child >= base_fee) child - base_fee else base_fee - child;
    try std.testing.expect(diff <= @max(@as(u256, 1), base_fee / plasma.eip1559.BASE_FEE_CHANGE_DENOMINATOR));
}

// ============================================================================
// 2. Fee Settlement Wei Conservation (Standard + Sponsored Lane)
// ============================================================================

pub fn fuzzPlasmaFeeSettlementConservation(_: void, input: []const u8) anyerror!void {
    const lane: plasma.fees.Lane = if ((readIntAt(u8, input, 0) & 1) == 0) .standard else .sponsored_zero;
    const gas_limit = @max(@as(u64, 21_000), readIntAt(u64, input, 1) % 36_000_000);
    const gas_used = readIntAt(u64, input, 9) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u64, input, 17);
    const tip: u256 = readIntAt(u64, input, 25);
    const price = base_fee + tip;

    const s = try plasma.fees.settle(lane, gas_limit, gas_used, base_fee, price);
    try std.testing.expectEqual(s.upfront_gas_cost, s.base_fee_burned + s.beneficiary_credit + s.payer_refund);
    try std.testing.expectEqual(@as(u256, gas_used) * base_fee, s.base_fee_burned);
    try std.testing.expectEqual(@as(u256, gas_used) * tip, s.beneficiary_credit);
    try std.testing.expectEqual(s.totalCharge(), s.user_charge + s.paymaster_charge);
    switch (lane) {
        .standard => try std.testing.expectEqual(@as(u256, 0), s.paymaster_charge),
        .sponsored_zero => try std.testing.expectEqual(@as(u256, 0), s.user_charge),
    }
    if (gas_used < gas_limit) {
        try std.testing.expectError(
            error.GasUsedExceedsLimit,
            plasma.fees.settle(lane, gas_used, gas_limit, base_fee, price),
        );
    }
}

// ============================================================================
// 3. Paymaster Calldata Classification & Rate Window
// ============================================================================

pub fn fuzzPlasmaPaymasterPolicy(_: void, input: []const u8) anyerror!void {
    if (pm.classify(input)) |call| {
        try std.testing.expectEqual(call.calldataLen(), input.len);
        try std.testing.expectEqual(call.selector(), std.mem.readInt(u32, input[0..4], .big));
        for (0..call.addressArgs()) |arg| {
            try std.testing.expect(std.mem.allEqual(u8, input[4 + 32 * arg ..][0..12], 0));
        }
    } else |err| switch (err) {
        error.NotSponsoredSelector, error.MalformedCalldata => {},
        else => return err,
    }

    const policy = pm.Policy{
        .gas_cap = readIntAt(u32, input, 0),
        .window_seconds = 1 + @as(u64, readIntAt(u16, input, 4)),
        .max_calls_per_window = readIntAt(u8, input, 6) % 6,
    };
    var window = pm.RateWindow.unpack(@as(u256, readIntAt(u128, input, 7)));
    try std.testing.expectEqual(window, pm.RateWindow.unpack(window.pack()));
    var now: u64 = readIntAt(u32, input, 23);
    var step: usize = 0;
    while (step < 12) : (step += 1) {
        now += readIntAt(u8, input, 27 + step);
        const expired = now < window.start or now - window.start >= policy.window_seconds;
        if (pm.admit(policy, window, now)) |next| {
            try std.testing.expectEqual(if (expired) @as(u32, 1) else window.count + 1, next.count);
            try std.testing.expectEqual(if (expired) now else window.start, next.start);
            try std.testing.expect(next.count <= policy.max_calls_per_window);
            try std.testing.expect(next.start <= now and now - next.start < policy.window_seconds);
            window = next;
        } else |err| {
            try std.testing.expectEqual(error.RateLimitExceeded, err);
            try std.testing.expect(expired or window.count >= policy.max_calls_per_window);
        }
    }
}

// ============================================================================
// 4. Custom Gas Token Settlement
// ============================================================================

pub fn fuzzPlasmaGasTokenSettlement(_: void, input: []const u8) anyerror!void {
    const gas_limit = @max(@as(u64, 21_000), readIntAt(u64, input, 0) % 36_000_000);
    const gas_used = readIntAt(u64, input, 8) % (gas_limit + 1);
    const max_fee: u256 = readIntAt(u64, input, 16);
    const price: u256 = if (max_fee == 0) 0 else readIntAt(u64, input, 24) % (max_fee + 1);
    const rate: u256 = readIntAt(u128, input, 32);
    const reference: u256 = readIntAt(u128, input, 48);
    const now: u64 = readIntAt(u32, input, 64);
    const age: u64 = readIntAt(u16, input, 68);
    const limits = gt.Limits{
        .max_rate_deviation_bps = readIntAt(u16, input, 70) % 10_001,
        .max_quote_age_seconds = 300,
    };
    const quote = gt.Quote{
        .rate = rate,
        .reference_rate = reference,
        .issued_at = now -| age,
        .max_token_cost = std.math.maxInt(u256),
    };

    const s = gt.settle(limits, quote, now, gas_limit, gas_used, max_fee, price) catch |err| switch (err) {
        error.ZeroExchangeRate => return std.testing.expectEqual(@as(u256, 0), rate),
        error.ZeroReferenceRate => return std.testing.expectEqual(@as(u256, 0), reference),
        error.StaleQuote => return std.testing.expect(now - quote.issued_at > 300),
        error.RateDeviationTooHigh => return std.testing.expect(rate != reference),
        else => return err,
    };
    try std.testing.expectEqual(s.token_prepay, s.token_charge + s.token_refund);
    try std.testing.expect(s.xpl_spent <= s.xpl_reserved);
    // Round-up exactness: charge is the least amount covering `xpl_spent` at `rate`.
    const owed = @as(u512, s.xpl_spent) * rate;
    try std.testing.expect(@as(u512, s.token_charge) * gt.WEI_PER_XPL >= owed);
    if (s.token_charge > 0) try std.testing.expect(@as(u512, s.token_charge - 1) * gt.WEI_PER_XPL < owed);

    var capped = quote;
    capped.max_token_cost = s.token_prepay -| 1;
    if (s.token_prepay > 0) {
        try std.testing.expectError(
            error.TokenCostExceedsMax,
            gt.settle(limits, capped, now, gas_limit, gas_used, max_fee, price),
        );
    }
}

// ============================================================================
// 5. Host Execution, XPL/USDT0 Conservation & Multi-Profile Differential Parity
// ============================================================================

const SENDER = Address.fromU256(0xA11CE);
const USER = Address.fromU256(0x05E4);
const RECIPIENT = Address.fromU256(0xB0B);
const TARGET = Address.fromU256(0xC0DE);
const PAYMASTER = Address.fromU256(0xFA7E);
const USDT0 = plasma.system_contracts.USDT0;
const BENEFICIARY = plasma.system_contracts.MAINNET_BENEFICIARY;

/// Deterministic contract driven by fuzz calldata:
/// - byte0 == 1: REVERT
/// - else: CALLDATALOAD(0) -> SSTORE(0, val)
const FUZZ_CONTRACT = [_]u8{
    0x60, 0x00, 0x35, // CALLDATALOAD(0)
    0x60, 0xf8, 0x1c, // SHR 248 -> mode byte
    0x60, 0x01, 0x14, 0x60, 0x13, 0x57, // if mode == 1 -> revert @ 0x13
    0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00, // store word & STOP
    0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd, // 0x13: JUMPDEST; REVERT(0, 0)
};

/// Minimal ERC-20: `transfer` and `transferFrom` with a `Transfer` log.
/// `balanceOf[a]` is slot `a`; `allowance[from][spender]` is slot `keccak256(from ++ spender)`.
const TOKEN_CODE = [_]u8{
    0x60, 0x00, 0x35, 0x60, 0xe0, 0x1c, 0x80, 0x63, 0xa9, 0x05, 0x9c, 0xbb, 0x14, 0x61, 0x00, 0x22,
    0x57, 0x80, 0x63, 0x23, 0xb8, 0x72, 0xdd, 0x14, 0x61, 0x00, 0x2f, 0x57, 0x5b, 0x60, 0x00, 0x60,
    0x00, 0xfd, 0x5b, 0x50, 0x33, 0x60, 0x04, 0x35, 0x60, 0x24, 0x35, 0x61, 0x00, 0x55, 0x56, 0x5b,
    0x50, 0x60, 0x04, 0x35, 0x60, 0x24, 0x35, 0x60, 0x44, 0x35, 0x82, 0x60, 0x00, 0x52, 0x33, 0x60,
    0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0x20, 0x80, 0x54, 0x82, 0x81, 0x10, 0x61, 0x00, 0x1c, 0x57,
    0x82, 0x90, 0x03, 0x90, 0x55, 0x5b, 0x82, 0x54, 0x81, 0x81, 0x10, 0x61, 0x00, 0x1c, 0x57, 0x81,
    0x90, 0x03, 0x83, 0x55, 0x81, 0x54, 0x81, 0x01, 0x82, 0x55, 0x60, 0x00, 0x52, 0x90, 0x7f, 0xdd,
    0xf2, 0x52, 0xad, 0x1b, 0xe2, 0xc8, 0x9b, 0x69, 0xc2, 0xb0, 0x68, 0xfc, 0x37, 0x8d, 0xaa, 0x95,
    0x2b, 0xa7, 0xf1, 0x63, 0xc4, 0xa1, 0x16, 0x28, 0xf5, 0x5a, 0x4d, 0xf5, 0x23, 0xb3, 0xef, 0x60,
    0x20, 0x60, 0x00, 0xa3, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
};

const INITIAL_XPL: u256 = 1_000_000_000_000_000_000_000;
const INITIAL_USDT0: u256 = 1_000_000_000_000;
const TIMESTAMP: u64 = 1_790_000_000;

const RunDigest = struct {
    gas_sum: u64,
    success_mask: u64,
    reject_mask: u64,
    burned: u256,
    sender_xpl: u256,
    paymaster_xpl: u256,
    beneficiary_xpl: u256,
    user_usdt0: u256,
    paymaster_usdt0: u256,
    slot0: u256,
};

fn word(addr: Address) u256 {
    return std.mem.readInt(u160, &addr.bytes, .big);
}

fn xplOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |acc| acc.balance else 0;
}

fn seedState(db: *Database) !void {
    const eoa = evm.Account{
        .balance = INITIAL_XPL,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    };
    try db.set_account(SENDER.bytes, eoa);
    try db.set_account(PAYMASTER.bytes, eoa);
    const contracts = [_]struct { Address, []const u8 }{ .{ TARGET, &FUZZ_CONTRACT }, .{ USDT0, &TOKEN_CODE } };
    for (contracts) |entry| {
        const hash = try db.set_code(entry[1]);
        try db.set_account(entry[0].bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    }
    try db.set_storage(USDT0.bytes, word(USER), INITIAL_USDT0);
    try db.set_storage(USDT0.bytes, word(SENDER), INITIAL_USDT0);
    var preimage: [64]u8 = @splat(0);
    @memcpy(preimage[12..32], &SENDER.bytes);
    @memcpy(preimage[44..64], &PAYMASTER.bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&preimage, &digest, .{});
    try db.set_storage(USDT0.bytes, std.mem.readInt(u256, &digest, .big), std.math.maxInt(u256));
}

fn runProfileSequence(comptime profile: chains.EvmProfile, input: []const u8) !RunDigest {
    const alloc = fuzz_alloc.get();
    var db = Database.init(alloc);
    defer db.deinit();
    try seedState(&db);

    const base_fee: u64 = 1_000_000_000 + (readIntAt(u32, input, 0) % 50_000);
    var host = try PlasmaHost(.mainnet, profile).init(alloc, &db, .{
        .chain_id = 9_745,
        .number = 33_300_000,
        .timestamp = TIMESTAMP,
        .gas_limit = 36_000_000,
        .coinbase = BENEFICIARY,
        .base_fee = base_fee,
    });
    defer host.deinit();
    const tip_policy: u64 = readIntAt(u8, input, 3);
    host.sponsor = .{ .paymaster = PAYMASTER, .policy = .{
        .gas_cap = 120_000,
        .window_seconds = 86_400,
        .max_calls_per_window = 2,
        .priority_fee_per_gas = tip_policy,
    } };
    host.gas_token = .{ .paymaster = PAYMASTER, .limits = .{ .max_rate_deviation_bps = 500, .max_quote_age_seconds = 300 } };

    var out = std.mem.zeroes(RunDigest);
    var sender_nonce: u64 = 0;
    var user_nonce: u64 = 0;
    const steps = @min(@as(usize, 4), (input.len / 8) + 1);
    var step: usize = 0;
    while (step < steps) : (step += 1) {
        const off = 4 + step * 8;
        const op = readIntAt(u8, input, off) % 4;
        const tip: u64 = readIntAt(u16, input, off + 1);
        const val: u256 = readIntAt(u32, input, off + 3);
        const depth_before = db.snapshot_depth();
        const bit = @as(u64, 1) << @intCast(step);
        const fee: host_common.Fee = .{ .dynamic = .{ .max_fee_per_gas = base_fee + tip, .max_priority_fee_per_gas = tip } };
        var data: [68]u8 = @splat(0);
        std.mem.writeInt(u32, data[0..4], pm.SELECTOR_TRANSFER, .big);
        std.mem.writeInt(u256, data[4..36], word(RECIPIENT), .big);
        std.mem.writeInt(u256, data[36..68], val, .big);
        var call: [32]u8 = @splat(0);
        call[0] = readIntAt(u8, input, off + 7) % 3;
        call[31] = @truncate(val);

        switch (op) {
            0, 3 => {
                // Standard lane: XPL transfer (0) or USDT0 transfer paid in XPL (3).
                var r = try host.execute(.{
                    .kind = if (step % 2 == 0) .eip1559 else .legacy,
                    .sender = SENDER,
                    .to = if (op == 0) RECIPIENT else USDT0,
                    .nonce = sender_nonce,
                    .gas_limit = 300_000,
                    .fee = if (step % 2 == 0) fee else .{ .legacy = base_fee + tip },
                    .value = if (op == 0) val else 0,
                    .input = if (op == 0) &.{} else &data,
                });
                defer r.deinit(alloc);
                sender_nonce += 1;
                out.gas_sum +|= r.gas_used;
                out.burned += r.base_fee_paid;
                if (r.success) out.success_mask |= bit;
            },
            1 => {
                // Sponsored lane: USER holds no XPL; the third call per window is rejected.
                if (host.executeSponsored(.{
                    .sender = USER,
                    .to = USDT0,
                    .nonce = user_nonce,
                    .gas_limit = 100_000,
                    .input = &data,
                })) |sponsored| {
                    var r = sponsored;
                    defer r.deinit(alloc);
                    user_nonce += 1;
                    out.gas_sum +|= r.receipt.gas_used;
                    out.burned += r.receipt.base_fee_paid;
                    try std.testing.expectEqual(@as(u256, 0), r.settlement.user_charge);
                    if (r.receipt.success) out.success_mask |= bit;
                } else |err| {
                    try std.testing.expectEqual(error.RateLimitExceeded, err);
                    out.reject_mask |= bit;
                }
                try std.testing.expectEqual(@as(u256, 0), try xplOf(&db, USER));
            },
            else => {
                // Gas token lane: SENDER pays the gas of a contract call in USDT0.
                const rate: u256 = 1 + @as(u256, readIntAt(u32, input, off + 3));
                var r = try host.executeWithGasToken(.{
                    .sender = SENDER,
                    .to = TARGET,
                    .nonce = sender_nonce,
                    .gas_limit = 300_000,
                    .fee = fee,
                    .input = &call,
                }, .{ .rate = rate, .reference_rate = rate, .issued_at = TIMESTAMP, .max_token_cost = INITIAL_USDT0 });
                defer r.deinit(alloc);
                sender_nonce += 1;
                out.gas_sum +|= r.receipt.gas_used;
                out.burned += r.receipt.base_fee_paid;
                try std.testing.expectEqual(r.settlement.token_prepay, r.settlement.token_charge + r.settlement.token_refund);
                if (r.receipt.success) out.success_mask |= bit;
            },
        }
        try std.testing.expectEqual(depth_before, db.snapshot_depth());
    }

    out.sender_xpl = try xplOf(&db, SENDER);
    out.paymaster_xpl = try xplOf(&db, PAYMASTER);
    out.beneficiary_xpl = try xplOf(&db, BENEFICIARY);
    out.user_usdt0 = try db.get_storage(USDT0.bytes, word(USER));
    out.paymaster_usdt0 = try db.get_storage(USDT0.bytes, word(PAYMASTER));
    out.slot0 = try db.get_storage(TARGET.bytes, 0);

    // Strict XPL conservation: only the burned base fee leaves supply.
    const xpl = out.sender_xpl + out.paymaster_xpl + out.beneficiary_xpl + try xplOf(&db, RECIPIENT) +
        try xplOf(&db, TARGET) + try xplOf(&db, USDT0) + try xplOf(&db, USER);
    try std.testing.expectEqual(2 * INITIAL_XPL, xpl + out.burned);
    // Strict USDT0 conservation across holders.
    const usdt0 = out.user_usdt0 + out.paymaster_usdt0 + try db.get_storage(USDT0.bytes, word(SENDER)) +
        try db.get_storage(USDT0.bytes, word(RECIPIENT));
    try std.testing.expectEqual(2 * INITIAL_USDT0, usdt0);
    return out;
}

pub fn fuzzPlasmaHostAndProfileDifferential(_: void, input: []const u8) anyerror!void {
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

test "fuzz Plasma schedule and EIP-1559 base fee invariants" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzPlasmaScheduleAndBaseFee), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x3b\x9a\xca\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x25\x51\x00",
            "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x07\x00\x00\x00\x00\x02\x25\x51\x00" ++
                "\x00\x00\x00\x00\x02\x25\x51\x00",
            "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x02" ++
                "\x00\x00\x00\x00\x00\x00\x00\x02",
        },
    });
}

test "fuzz Plasma fee settlement wei conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzPlasmaFeeSettlementConservation), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x00\x00\x01\x86\xa0\x00\x00\x00\x00\x00\x00\x52\x08\x00\x00\x00\x02\x54\x0b\xe4\x00",
            "\x01\x00\x00\x00\x00\x00\x01\x38\x80\x00\x00\x00\x00\x00\x00\xc8\x22\x00\x00\x00\x00\x00\x00\x00\x07" ++
                "\x00\x00\x00\x00\x3b\x9a\xca\x00",
        },
    });
}

test "fuzz Plasma paymaster calldata policy and rate window" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzPlasmaPaymasterPolicy), .{
        .corpus = &.{
            "",
            "\xa9\x05\x9c\xbb" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x0b" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x01",
            "\x23\xb8\x72\xdd" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x0a" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x0b" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x01",
            "\xa9\x05\x9c\xbb\x01\x00\x03\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x10\x01\x01\x01\xff\xff\x01\x01",
        },
    });
}

test "fuzz Plasma custom gas token settlement" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzPlasmaGasTokenSettlement), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x00\x01\x86\xa0\x00\x00\x00\x00\x00\x00\xea\x60\x00\x00\x00\x02\x54\x0b\xe4\x00" ++
                "\x00\x00\x00\x01\xdc\xd6\x50\x00" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x03\xd0\x90" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
                "\x03\xd0\x90\x6a\xb1\x7c\x80\x00\x0a\x01\xf4",
        },
    });
}

test "fuzz Plasma host XPL and USDT0 conservation and multi-profile differential parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzPlasmaHostAndProfileDifferential), .{
        .corpus = &.{
            "\x00\x00\x10\x02\x01\x00\x05\x00\x00\x00\x64\x00\x00\x00\x09\x00\x00\x03\xe8\x00",
            "\x00\x00\x20\x00\x01\x00\x05\x00\x00\x00\x01\x00\x01\x00\x01\x00\x00\x00\x02\x00" ++
                "\x01\x00\x01\x00\x00\x00\x03\x00\x02\x00\x07\x00\x00\x10\x00\x01",
            "\x00\x00\x30\x01\x02\x00\x02\x00\x01\x00\x00\x02\x03\x00\x01\x00\x00\x00\x2a\x00",
        },
    });
}
