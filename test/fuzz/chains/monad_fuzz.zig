//! Monad Fuzz Testing Suite.
//!
//! 1. `fuzzMonadRevisionSchedule`: revision monotonicity over timestamps on Mainnet
//!    and Testnet, and monotonic code-size, pricing and staking parameters.
//! 2. `fuzzMonadBaseFeeInvariants`: the base fee controller never overflows inside
//!    its documented input ranges, stays in `[100 gwei, 1e17]`, keeps `trend` and
//!    `moment` in their implicit bounds, holds the fee at the 80% target, and moves
//!    it in the direction of usage.
//! 3. `fuzzMonadFeeSettlementConservation`: exact `u256` wei conservation
//!    (`burned + beneficiary + refund == upfront`) and the reserve balance rule's
//!    sender/non-sender thresholds.
//! 4. `fuzzMonadStakingPrecompile`: arbitrary calldata, sender and value against the
//!    staking contract and its system calls: every outcome is a success or a
//!    revert message, getters never write state, and no memory leaks.
//! 5. `fuzzMonadHostAndProfileDifferential`: random user transactions (0x00, 0x01,
//!    0x02), staking calls and system transactions on `MonadHost`, verifying exact
//!    MON conservation (burned base fees accounted), full gas-limit billing, zero
//!    leaked snapshots, and bit-exact parity between `.portable`, `.optimized` and
//!    `.jit_aggressive`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const primitives = @import("voltaire");
const fuzz_alloc = @import("../fuzz_alloc.zig");

const monad = chains.monad;
const host_common = chains.host_common;
const MonadHost = chains.MonadHost;
const MonadChain = monad.MonadChain;
const MonadRevision = monad.MonadRevision;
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
// 1. Revision Schedule Invariants
// ============================================================================

pub fn fuzzMonadRevisionSchedule(_: void, input: []const u8) anyerror!void {
    const t1 = readIntAt(u64, input, 0);
    const delta = readIntAt(u32, input, 8);
    const t2 = t1 +| delta;

    for ([_]MonadChain{ .mainnet, .testnet }) |chain| {
        const sched = chain.schedule();
        const r1 = sched.revisionAt(t1);
        const r2 = sched.revisionAt(t2);
        try std.testing.expect(r2.isAtLeast(r1));
        try std.testing.expect(r2.maxCodeSize() >= r1.maxCodeSize());
        try std.testing.expect(r2.maxInitCodeSize() >= r1.maxInitCodeSize());
        try std.testing.expect(r2.pricingVersion() >= r1.pricingVersion());
        try std.testing.expect(monad.fees.coldSloadCost(r2) >= monad.fees.coldSloadCost(r1));
        try std.testing.expect(monad.fees.coldAccountAccessCost(r2) >= monad.fees.coldAccountAccessCost(r1));
        try std.testing.expect(@backingInt(r2.toEthHardfork()) >= @backingInt(r1.toEthHardfork()));
        if (r1.stakingActive()) try std.testing.expect(r2.stakingActive());
        if (r1.chargesGasLimit()) try std.testing.expect(r2.chargesGasLimit());
        // The revision is the last one whose activation is at or before the timestamp.
        if (sched.activationOf(r1)) |activation| try std.testing.expect(activation <= t1);
        // `MonadConfig.atTimestamp` agrees with the schedule on what it supports.
        if (monad.MonadConfig.atTimestamp(chain, t1)) |cfg| {
            try std.testing.expectEqual(r1, cfg.revision);
            try std.testing.expect(monad.config.isSupported(r1));
        } else |err| {
            try std.testing.expectEqual(error.UnsupportedRevision, err);
            try std.testing.expect(!monad.config.isSupported(r1));
        }
    }
}

// ============================================================================
// 2. Base Fee Controller Invariants (TFM section 3)
// ============================================================================

pub fn fuzzMonadBaseFeeInvariants(_: void, input: []const u8) anyerror!void {
    const bf = monad.base_fee;
    // Upstream ranges: block gas limit in [100M, 1000M], usage in [0, limit].
    const gas_limit = 100_000_000 + readIntAt(u64, input, 0) % 900_000_001;
    const gas_usage = readIntAt(u64, input, 8) % (gas_limit + 1);
    const target = try bf.gasTarget(gas_limit);
    const trend_ceil: i64 = @intCast(target);
    const trend_floor: i64 = -@as(i64, @intCast(gas_limit * 2 / 10));
    const moment_ceil: u64 = target * target;

    const fee_raw = readIntAt(u64, input, 16);
    const base_fee: u64 = if (fee_raw % 8 == 0)
        bf.GENESIS_BASE_FEE
    else
        bf.MIN_BASE_FEE + fee_raw % (bf.MAX_BASE_FEE - bf.MIN_BASE_FEE + 1);
    const span: u64 = @intCast(trend_ceil - trend_floor);
    const trend: i64 = trend_floor + @as(i64, @intCast(readIntAt(u64, input, 24) % span));
    const moment = readIntAt(u64, input, 32) % (moment_ceil + 1);
    const parent = bf.State{ .base_fee = base_fee, .trend = @bitCast(trend), .moment = moment };

    const child = try bf.next(gas_limit, gas_usage, parent);
    try std.testing.expect(child.base_fee >= bf.MIN_BASE_FEE and child.base_fee <= bf.MAX_BASE_FEE);
    const child_trend: i64 = @bitCast(child.trend);
    try std.testing.expect(child_trend >= trend_floor and child_trend <= trend_ceil);
    try std.testing.expect(child.moment <= moment_ceil);
    try std.testing.expect(try bf.verify(gas_limit, gas_usage, parent, child));

    if (base_fee >= bf.MIN_BASE_FEE) {
        const at_target = try bf.next(gas_limit, target, parent);
        try std.testing.expectEqual(base_fee, at_target.base_fee);
        if (gas_usage > target) try std.testing.expect(child.base_fee >= base_fee);
        if (gas_usage < target) try std.testing.expect(child.base_fee <= base_fee);
    }
    try std.testing.expectError(error.GasUsageExceedsLimit, bf.next(gas_limit, gas_limit + 1, parent));
}

// ============================================================================
// 3. Fee Settlement Conservation & Reserve Balance Thresholds
// ============================================================================

pub fn fuzzMonadFeeSettlementConservation(_: void, input: []const u8) anyerror!void {
    const rev = MonadRevision.ALL[readIntAt(u8, input, 0) % MonadRevision.ALL.len];
    const gas_limit = @max(@as(u64, 21_000), readIntAt(u64, input, 1) % 30_000_001);
    const gas_used = readIntAt(u64, input, 9) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u64, input, 17);
    const tip: u256 = readIntAt(u64, input, 25);

    const s = try monad.fees.settle(rev, gas_limit, gas_used, base_fee, base_fee + tip);
    try std.testing.expectEqual(s.upfront_gas_cost, s.base_fee_burned + s.beneficiary_credit + s.sender_refund);
    if (rev.chargesGasLimit()) {
        try std.testing.expectEqual(gas_limit, s.gas_billed);
        try std.testing.expectEqual(@as(u256, 0), s.sender_refund);
        try std.testing.expectEqual(@as(u256, gas_limit) * tip, s.beneficiary_credit);
    } else {
        try std.testing.expectEqual(gas_used, s.gas_billed);
    }

    // Reserve rule: the threshold never exceeds 10 MON or the original balance.
    const original: u256 = readIntAt(u128, input, 33);
    const current: u256 = readIntAt(u128, input, 49);
    const other = monad.reserve.Subject{ .is_sender = false, .original_balance = original, .current_balance = current };
    const reserve = @min(monad.reserve.MAX_RESERVE, original);
    try std.testing.expectEqual(current < reserve, monad.reserve.violates(other, 0, false));
    const sender = monad.reserve.Subject{ .is_sender = true, .original_balance = original, .current_balance = current };
    // A sender allowed to dip never violates; one that keeps its balance and pays
    // a fee within its reserve never violates either.
    try std.testing.expect(!monad.reserve.violates(sender, s.upfront_gas_cost, true));
    if (s.upfront_gas_cost <= reserve and current >= original - s.upfront_gas_cost) {
        try std.testing.expect(!monad.reserve.violates(sender, s.upfront_gas_cost, false));
    }
}

// ============================================================================
// 4. Staking Precompile Robustness
// ============================================================================

const STAKING_SELECTORS = [_]u32{
    0xf145204c, 0x84994fec, 0x5cf41514, 0xb34fea67, 0xaed2ee73, 0xa76e2ca5, 0x9bdcc3c8, 0xe4b3303b, 0x757991a8,
    0xfbacb0be, 0x2b6d639a, 0x573c1ce0, 0x56fa2045, 0xfb29b729, 0xde66a368, 0x7cb074df, 0x4fd66050, 0xa0843a26,
};

pub fn fuzzMonadStakingPrecompile(_: void, input: []const u8) anyerror!void {
    const staking = monad.staking;
    const alloc = fuzz_alloc.get();
    const rev: MonadRevision = switch (readIntAt(u8, input, 0) % 3) {
        0 => .MONAD_FOUR,
        1 => .MONAD_SEVEN,
        else => .MONAD_EIGHT,
    };
    var memory = staking.MemoryState.init(alloc);
    defer memory.deinit();
    const state = memory.state();

    // Start from a live epoch so getters and syscalls have state to read.
    const epoch = monad.system.encodeOnEpochChange(1 + @as(u64, readIntAt(u8, input, 1)));
    try std.testing.expect((try staking.syscall(state, rev, &epoch, 0)) == null);

    var calldata: [100]u8 = @splat(0);
    const selector_index = readIntAt(u8, input, 2);
    const body = if (input.len > 3) input[3..] else input[0..0];
    const body_len = @min(body.len, calldata.len - 4);
    @memcpy(calldata[4 .. 4 + body_len], body[0..body_len]);
    if (selector_index < STAKING_SELECTORS.len) {
        std.mem.writeInt(u32, calldata[0..4], STAKING_SELECTORS[selector_index], .big);
    } else {
        std.mem.writeInt(u32, calldata[0..4], readIntAt(u32, input, 3), .big);
    }
    // Word-aligned lengths reach the decoders; odd lengths reach `invalid input`.
    const len = if (selector_index % 2 == 0) 4 + (body_len / 32) * 32 else 4 + body_len;
    const sender = Address.fromU256(0xFEED);
    const value: u256 = if (selector_index % 5 == 0) readIntAt(u64, input, 7) else 0;
    try memory.setBalance(staking.STAKING_CA, value);

    const route = staking.dispatch(rev, calldata[0..len]);
    try std.testing.expect(route.gas_cost > 0);
    switch (try staking.execute(alloc, state, rev, calldata[0..len], sender, value)) {
        .success => |output| {
            defer alloc.free(output);
            try std.testing.expect(output.len % 32 == 0);
        },
        .revert => |message| try std.testing.expect(message.len > 0),
    }

    // A system call on arbitrary bytes is a typed failure or a success, never a crash.
    if (try staking.syscall(state, rev, calldata[0..len], 0)) |failure| {
        try std.testing.expect(failure.message().len > 0);
    }
}

// ============================================================================
// 5. Host Execution, MON Conservation & Multi-Profile Differential Parity
// ============================================================================

const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const TARGET = Address.fromU256(0xC0DE);
const COINBASE = Address.fromU256(0xC01B);

/// Deterministic contract driven by fuzz calldata:
/// - byte0 == 1: REVERT
/// - byte0 == 2: SLOAD(CALLDATALOAD(0)) (cold, 8100 gas) + SSTORE(0, value)
/// - else: CALLDATALOAD(0) -> SSTORE(0, val)
const FUZZ_CONTRACT = [_]u8{
    0x60, 0x00, 0x35, // CALLDATALOAD(0)
    0x60, 0xf8, 0x1c, // SHR 248 -> mode byte
    0x80, 0x60, 0x01, 0x14, 0x60, 0x1b, 0x57, // if mode == 1 -> revert @ 0x1b
    0x80, 0x60, 0x02, 0x14, 0x60, 0x20, 0x57, // if mode == 2 -> sload @ 0x20
    0x50, 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00, // store word & STOP
    0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd, // 0x1b: JUMPDEST; REVERT(0, 0)
    0x5b, 0x50, 0x60, 0x00, 0x35, 0x54, 0x60, 0x00, 0x55, 0x00, // 0x20: JUMPDEST; SLOAD; SSTORE; STOP
};

const RunDigest = struct {
    gas_sum: u64,
    billed_sum: u64,
    success_mask: u64,
    sender_bal: u256,
    recip_bal: u256,
    coinbase_bal: u256,
    staking_bal: u256,
    burned: u256,
    slot0: u256,
    epoch_slot: u256,
};

const GAS_LIMIT: u64 = 300_000;

fn runProfileSequence(comptime profile: chains.EvmProfile, input: []const u8) !RunDigest {
    const alloc = fuzz_alloc.get();
    var db = Database.init(alloc);
    defer db.deinit();

    const initial_bal: u256 = 1_000_000_000_000_000_000_000;
    // Live Monad genesis seeds the staking precompile with validator stake so EIP-161
    // does not prune `0x1000` on zero-value `getEpoch()` calls (matches category-labs/monad).
    const initial_staking_bal: u256 = 1_000_000_000_000_000_000;
    try db.set_account(SENDER.bytes, .{
        .balance = initial_bal,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    try db.set_account(monad_host_staking.bytes, .{
        .balance = initial_staking_bal,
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

    const base_fee: u64 = 1_000 + (readIntAt(u32, input, 0) % 50_000);
    const blk = host_common.Block{
        .chain_id = 143,
        .number = 40_000_000,
        .timestamp = 1_763_649_000,
        .gas_limit = 200_000_000,
        .coinbase = COINBASE,
        .base_fee = base_fee,
    };

    var host = try MonadHost(.mainnet, .MONAD_EIGHT, profile).init(alloc, &db, blk);
    defer host.deinit();

    const steps = @min(@as(usize, 4), (input.len / 8) + 1);
    var nonce: u64 = 0;
    var system_nonce: u64 = 0;
    var digest = std.mem.zeroes(RunDigest);

    var step: usize = 0;
    while (step < steps) : (step += 1) {
        const off = 4 + step * 8;
        const op = readIntAt(u8, input, off) % 5;
        const tip: u64 = readIntAt(u16, input, off + 1);
        const val: u256 = readIntAt(u32, input, off + 3);
        const depth_before = db.snapshot_depth();

        if (op == 4) {
            // Staking system transaction: advance the epoch (always valid) .
            const calldata = monad.system.encodeOnEpochChange(system_nonce + 1);
            var r = try host.executeSystemTransaction(.{ .nonce = system_nonce, .input = &calldata });
            defer r.deinit(alloc);
            system_nonce += 1;
            try std.testing.expect(r.success);
            try std.testing.expectEqual(depth_before, db.snapshot_depth());
            digest.success_mask |= (@as(u64, 1) << @intCast(step));
            continue;
        }

        var data: [36]u8 = @splat(0);
        data[0] = op;
        data[31] = readIntAt(u8, input, off + 7);
        var to = TARGET;
        var tx_input: []const u8 = data[0..32];
        if (op == 0) {
            to = RECIPIENT;
            tx_input = &.{};
        } else if (op == 3) {
            // Staking contract: `getEpoch()` (payable value reverts) or a `delegate`
            // to a validator that does not exist.
            to = monad_host_staking;
            const get_epoch = (data[31] & 1) == 0;
            std.mem.writeInt(u32, data[0..4], if (get_epoch) 0x757991a8 else 0x84994fec, .big);
            tx_input = if (get_epoch) data[0..4] else data[0..36];
        }
        const kind: host_common.TxKind = switch (step % 3) {
            0 => .eip1559,
            1 => .legacy,
            else => .eip2930,
        };
        const fee: host_common.Fee = if (kind == .eip1559)
            .{ .dynamic = .{ .max_fee_per_gas = base_fee + tip, .max_priority_fee_per_gas = tip } }
        else
            .{ .legacy = base_fee + tip };

        var r = try host.execute(.{
            .kind = kind,
            .sender = SENDER,
            .to = to,
            .nonce = nonce,
            .gas_limit = GAS_LIMIT,
            .fee = fee,
            .value = val,
            .input = tx_input,
        });
        defer r.deinit(alloc);
        nonce += 1;
        digest.gas_sum +|= r.gas_used;
        digest.billed_sum += r.gas_billed;
        digest.burned += r.base_fee_paid;
        // Monad bills the gas limit whatever execution used.
        try std.testing.expectEqual(GAS_LIMIT, r.gas_billed);
        try std.testing.expect(r.gas_used <= GAS_LIMIT);
        try std.testing.expectEqual(@as(u256, GAS_LIMIT) * base_fee, r.base_fee_paid);
        if (r.success) digest.success_mask |= (@as(u64, 1) << @intCast(step));
        try std.testing.expectEqual(depth_before, db.snapshot_depth());
    }

    digest.sender_bal = (try db.get_account(SENDER.bytes)).?.balance;
    digest.recip_bal = if (try db.get_account(RECIPIENT.bytes)) |a| a.balance else 0;
    const target_bal = (try db.get_account(TARGET.bytes)).?.balance;
    digest.coinbase_bal = if (try db.get_account(COINBASE.bytes)) |a| a.balance else 0;
    digest.staking_bal = if (try db.get_account(monad_host_staking.bytes)) |a| a.balance else 0;

    // Strict MON conservation: every wei is in an account or was burned as base fee.
    try std.testing.expectEqual(
        initial_bal + initial_staking_bal,
        digest.sender_bal + digest.recip_bal + target_bal + digest.coinbase_bal + digest.staking_bal + digest.burned,
    );
    digest.slot0 = try db.get_storage(TARGET.bytes, 0);
    digest.epoch_slot = try db.get_storage(monad_host_staking.bytes, 1);
    try std.testing.expectEqual(@as(u256, system_nonce) << 192, digest.epoch_slot);
    return digest;
}

const monad_host_staking = monad.precompiles.STAKING_ADDRESS;
const ZEROS_31 = "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";

pub fn fuzzMonadHostAndProfileDifferential(_: void, input: []const u8) anyerror!void {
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

test "fuzz Monad revision schedule monotonicity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzMonadRevisionSchedule), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x69\x0e\x0a\x68\x00\x10\x00\x00",
            "\x00\x00\x00\x00\x69\xbc\x0a\x28\x00\x00\x00\x01",
            "\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x01",
        },
    });
}

test "fuzz Monad base fee controller invariants" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzMonadBaseFeeInvariants), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x02\xfa\xf0\x80\x00\x00\x00\x00\x08\xf0\xd1\x80",
            "\x00\x00\x00\x00\x05\xf5\xe1\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x17\x48\x76\xe8\x01" ++
                "\x00\x00\x00\x00\x00\x4c\x4b\x40\x00\x00\x00\x00\x00\x00\x00\x00",
        },
    });
}

test "fuzz Monad fee settlement wei conservation and reserve thresholds" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzMonadFeeSettlementConservation), .{
        .corpus = &.{
            "",
            "\x08\x00\x00\x00\x00\x00\x01\x86\xa0\x00\x00\x00\x00\x00\x00\x52\x08\x00\x00\x00\x17\x48\x76\xe8\x00",
            "\x00\x00\x00\x00\x00\x01\xc9\xc3\x80\x00\x00\x00\x00\x00\x00\x52\x08",
        },
    });
}

test "fuzz Monad staking precompile robustness" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzMonadStakingPrecompile), .{
        .corpus = &.{
            "",
            "\x02\x03\x08",
            "\x01\x01\x01" ++ ZEROS_31 ++ "\x01",
            "\x02\x05\x0a" ++ ZEROS_31 ++ "\x07" ++ ZEROS_31[0..12] ++ "\xfe\xed",
            "\x00\x09\xff\xde\xad\xbe\xef",
            "\x02\xff\x08\x00\x00\x00\x00",
        },
    });
}

test "fuzz Monad host MON conservation and multi-profile differential parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzMonadHostAndProfileDifferential), .{
        .corpus = &.{
            "\x00\x00\x10\x00\x00\x00\x10\x00\x00\x00\x64\x01\x02\x00\x05\x00\x00\x00\x00\x07",
            "\x00\x00\x20\x00\x03\x00\x05\x00\x00\x00\x00\x02\x04\x00\x01\x00\x00\x00\x00\x42",
            "\x00\x00\x20\x00\x03\x00\x05\x00\x00\x00\x09\x01\x02\x00\x01\x00\x00\x00\x00\x42\x04\x00\x00\x00\x00\x00\x00\x00",
            "\x2e\xae\x14\x16\x18\x29\xc9\x0a\x22\xe6\x11\x18\xb5\xd4\x53\xdc\xc0\xfb\xe4\x60\xb0\xc5\xe1\x8d\x1a\x82\xd4\x62\xcb",
        },
    });
}
