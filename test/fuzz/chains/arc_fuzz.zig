//! Arc (Circle) Fuzz Testing Suite.
//!
//! 1. `fuzzArcScheduleAndUsdcScaling`: hardfork schedule monotonicity on Mainnet and
//!    Testnet, block gas limit resolution, and exact 6 <-> 18 decimal USDC scaling
//!    (`toNative` exact, `fromNative` floors, value + dust recomposes).
//! 2. `fuzzArcBaseFeeInvariants`: EMA bounds, `calcNextBaseFee` direction and overflow
//!    safety, ProtocolConfig and chainspec clamps, storage word and `extra_data`
//!    round-trips across arbitrary on-chain fee parameters.
//! 3. `fuzzArcFeeSettlementConservation`: exact `u256` wei conservation with the whole
//!    fee credited to the beneficiary and nothing burned.
//! 4. `fuzzArcNativeCoinPrecompiles`: arbitrary calldata, callers, gas and call kinds
//!    against NativeCoinAuthority, NativeCoinControl and SystemAccounting: never an
//!    error, gas within the limit, and supply/balance conservation on success.
//! 5. `fuzzArcHostAndProfileDifferential`: random native and USDC ERC-20 transactions
//!    (0x00, 0x01, 0x02) on `ArcHost` over the Mainnet genesis contracts, verifying
//!    exact native conservation, zero leaked snapshots, and bit-exact parity between
//!    `.portable`, `.optimized` and `.jit_aggressive`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const primitives = @import("voltaire");
const fuzz_alloc = @import("../fuzz_alloc.zig");

const arc = chains.arc;
const contracts = arc.system_contracts;
const usdc = arc.usdc;
const host_common = chains.host_common;
const ArcHost = chains.ArcHost;
const ArcChain = arc.ArcChain;
const ArcSpecId = arc.ArcSpecId;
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
// 1. Hardfork Schedule, Block Gas Limit & USDC Decimal Scaling
// ============================================================================

pub fn fuzzArcScheduleAndUsdcScaling(_: void, input: []const u8) anyerror!void {
    const t1 = readIntAt(u64, input, 0);
    const t2 = t1 +| readIntAt(u32, input, 8);

    for ([_]ArcChain{ .mainnet, .testnet }) |chain| {
        const sched = chain.schedule();
        if (sched.specAt(t1)) |s1| {
            const s2 = try sched.specAt(t2);
            try std.testing.expect(s2.isAtLeast(s1));
            try std.testing.expect(t1 >= sched.activation(s1));
            try std.testing.expectEqual(primitives.Hardfork.OSAKA, s1.toEthHardfork());
            // Later forks only add rules.
            if (s1.debitMayEmptyAccount()) try std.testing.expect(s2.debitMayEmptyAccount());
            if (s1.callFromActive()) try std.testing.expect(s2.callFromActive());
        } else |err| {
            try std.testing.expectEqual(error.PreZero6Timestamp, err);
            try std.testing.expect(t1 < sched.zero6);
        }
    }

    const limit = arc.hardforks.expectedBlockGasLimit(readIntAt(u64, input, 12));
    try std.testing.expect(limit >= arc.hardforks.BLOCK_GAS_LIMIT_MIN);
    try std.testing.expect(limit <= arc.hardforks.BLOCK_GAS_LIMIT_MAX);

    const native: u256 = readIntAt(u256, input, 20);
    const erc20 = usdc.fromNative(native);
    try std.testing.expect(usdc.dust(native) < usdc.DECIMALS_SCALING_FACTOR);
    try std.testing.expectEqual(native, (try usdc.toNative(erc20)) + usdc.dust(native));
    if (usdc.toNative(native)) |scaled| {
        try std.testing.expectEqual(native, usdc.fromNative(scaled));
        try std.testing.expectEqual(@as(u256, 0), usdc.dust(scaled));
    } else |err| {
        try std.testing.expectEqual(error.AmountOverflow, err);
        try std.testing.expect(native > std.math.maxInt(u256) / usdc.DECIMALS_SCALING_FACTOR);
    }
}

// ============================================================================
// 2. Base Fee: EMA, Formula, Clamps and Encodings
// ============================================================================

pub fn fuzzArcBaseFeeInvariants(_: void, input: []const u8) anyerror!void {
    const fees = arc.eip1559;
    const gas_limit = readIntAt(u64, input, 0);
    const gas_used = readIntAt(u64, input, 8);
    const base_fee = readIntAt(u64, input, 16);
    const parent_smoothed = readIntAt(u64, input, 24);
    const params = arc.FeeParams{
        .alpha = readIntAt(u16, input, 32),
        .k_rate = readIntAt(u16, input, 34),
        .inverse_elasticity_multiplier = readIntAt(u16, input, 36),
        .min_base_fee = readIntAt(u128, input, 38),
        .max_base_fee = readIntAt(u128, input, 54),
        .block_gas_limit = gas_limit,
    };

    const calc = fees.resolveCalcParams(params);
    try std.testing.expect(calc.alpha >= fees.ALPHA.min and calc.alpha <= fees.ALPHA.max);
    try std.testing.expect(calc.k_rate >= fees.K_RATE.min and calc.k_rate <= fees.K_RATE.max);
    const iem = calc.inverse_elasticity_multiplier;
    try std.testing.expect(iem >= fees.INVERSE_ELASTICITY_MULTIPLIER.min);
    try std.testing.expect(iem <= fees.INVERSE_ELASTICITY_MULTIPLIER.max);

    // A resolved alpha is at most 100, so the EMA exists and lies between its inputs.
    const smoothed = fees.emaGasUsed(parent_smoothed, gas_used, calc.alpha).?;
    try std.testing.expect(smoothed >= @min(parent_smoothed, gas_used));
    try std.testing.expect(smoothed <= @max(parent_smoothed, gas_used));
    try std.testing.expect(fees.emaGasUsed(parent_smoothed, gas_used, 101 +| @as(u64, calc.alpha)) == null);

    const next = fees.calcNextBaseFee(smoothed, gas_limit, base_fee, calc.k_rate, iem);
    const target = @as(u128, gas_limit) * iem / fees.FIXED_POINT_SCALE;
    if (target == 0 or smoothed == target) {
        try std.testing.expectEqual(base_fee, next);
    } else if (smoothed > target) {
        try std.testing.expect(next > base_fee or base_fee == std.math.maxInt(u64));
    } else {
        try std.testing.expect(next <= base_fee);
    }

    const values = fees.computeGasValues(
        .{ .gas_used = gas_used, .gas_limit = gas_limit, .base_fee = base_fee },
        parent_smoothed,
        params,
    );
    try std.testing.expectEqual(smoothed, values.gas_used_smoothed);
    try std.testing.expectEqual(fees.clampAbsolute(fees.boundBaseFee(params, next)), values.next_base_fee);
    try std.testing.expect(values.next_base_fee >= fees.ABSOLUTE_MIN_BASE_FEE);
    try std.testing.expect(values.next_base_fee <= fees.ABSOLUTE_MAX_BASE_FEE);
    try std.testing.expectEqual(values, arc.GasValues.unpack(values.pack()));

    const extra = fees.encodeExtraData(values.next_base_fee);
    try fees.verifyExtraData(&extra, values.next_base_fee);
    try fees.verifyChildBaseFee(&extra, values.next_base_fee);
    try std.testing.expect(fees.decodeExtraData(input[0..@min(input.len, 7)]) == null);
}

// ============================================================================
// 3. Fee Settlement: Whole Fee to the Beneficiary
// ============================================================================

pub fn fuzzArcFeeSettlementConservation(_: void, input: []const u8) anyerror!void {
    const gas_limit = @max(@as(u64, 21_000), readIntAt(u64, input, 0) % 30_000_000);
    const gas_used = readIntAt(u64, input, 8) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u64, input, 16);
    const tip: u256 = readIntAt(u64, input, 24);

    const s = try arc.fees.settle(gas_limit, gas_used, base_fee, base_fee + tip);
    try std.testing.expectEqual(s.upfront_gas_cost, s.beneficiary_credit + s.sender_refund);
    try std.testing.expectEqual(s.beneficiary_credit, s.base_fee_part + s.priority_fee_part);
    try std.testing.expectEqual(@as(u256, gas_used) * base_fee, s.base_fee_part);
    try std.testing.expectEqual(@as(u256, gas_used) * tip, s.priority_fee_part);
    try std.testing.expectEqual(@as(u256, 0), s.burned);
    try std.testing.expectError(error.GasUsedExceedsLimit, arc.fees.settle(gas_used, gas_used +| 1, base_fee, base_fee));
    if (base_fee > 0) {
        try std.testing.expectError(error.GasPriceBelowBaseFee, arc.fees.settle(gas_limit, gas_used, base_fee, 0));
    }
}

// ============================================================================
// 4. Stateful Precompiles: Arbitrary Calls Against In-Memory State
// ============================================================================

const ACTORS = [_]Address{
    contracts.NATIVE_FIAT_TOKEN,
    contracts.SYSTEM_ADDRESS,
    Address.fromU256(0xA11CE),
    Address.fromU256(0xB0B),
    primitives.ZERO_ADDRESS,
};

const PRECOMPILE_SELECTORS = [_][4]u8{
    arc.native_coin_authority.MINT_SELECTOR,
    arc.native_coin_authority.BURN_SELECTOR,
    arc.native_coin_authority.TRANSFER_SELECTOR,
    arc.native_coin_authority.TOTAL_SUPPLY_SELECTOR,
    arc.native_coin_control.BLOCKLIST_SELECTOR,
    arc.native_coin_control.IS_BLOCKLISTED_SELECTOR,
    arc.native_coin_control.UNBLOCKLIST_SELECTOR,
    arc.system_accounting.STORE_SELECTOR,
    arc.system_accounting.GET_SELECTOR,
};

fn totalBalance(world: *arc.precompile_mock.World) u256 {
    var total: u256 = 0;
    for (ACTORS) |actor| total += world.balance(actor);
    return total;
}

pub fn fuzzArcNativeCoinPrecompiles(_: void, input: []const u8) anyerror!void {
    var world = arc.precompile_mock.World{};
    const authority = contracts.NATIVE_COIN_AUTHORITY;
    world.setSlot(authority, contracts.TOTAL_SUPPLY_SLOT, 4_000_000);
    for (ACTORS[0..4]) |actor| world.setBalance(actor, 1_000_000);

    const steps = @min(@as(usize, 6), input.len / 12 + 1);
    var step: usize = 0;
    while (step < steps) : (step += 1) {
        const off = step * 12;
        const flags = readIntAt(u8, input, off);
        const spec = ArcSpecId.ALL[flags % ArcSpecId.ALL.len];
        const target = Address.fromU256(authority.toU256() + readIntAt(u8, input, off + 1) % 3);
        // Mostly well-formed calldata over the actor set; sometimes raw fuzz bytes.
        var calldata: [132]u8 = @splat(0);
        var len: usize = 4 + 32 * @as(usize, readIntAt(u8, input, off + 2) % 5);
        calldata[0..4].* = PRECOMPILE_SELECTORS[readIntAt(u8, input, off + 3) % PRECOMPILE_SELECTORS.len];
        const a = ACTORS[readIntAt(u8, input, off + 4) % ACTORS.len];
        const b = ACTORS[readIntAt(u8, input, off + 5) % ACTORS.len];
        std.mem.writeInt(u256, calldata[4..36], a.toU256(), .big);
        std.mem.writeInt(u256, calldata[36..68], b.toU256(), .big);
        std.mem.writeInt(u256, calldata[68..100], readIntAt(u32, input, off + 6), .big);
        const raw_mode = flags & 0x80 != 0;
        if (raw_mode) {
            const raw = input[@min(off, input.len)..];
            len = @min(raw.len, calldata.len);
            @memcpy(calldata[0..len], raw[0..len]);
        }
        const gas_limit: u64 = @as(u64, readIntAt(u16, input, off + 10)) * 2;

        const supply_before = world.slot(authority, contracts.TOTAL_SUPPLY_SLOT);
        const balance_before = totalBalance(&world);
        const saved = world;
        const outcome = (try arc.precompiles.execute(spec, world.state(), target, .{
            .caller = ACTORS[(flags >> 2) % ACTORS.len],
            .is_static = flags & 0x20 != 0,
            .is_delegate = flags & 0x40 != 0,
            .gas_limit = gas_limit,
            .input = calldata[0..len],
        })) orelse return error.ArcPrecompileNotRouted;

        try std.testing.expect(outcome.gas_used <= gas_limit);
        if (outcome.status == .halt) try std.testing.expectEqual(gas_limit, outcome.gas_used);
        if (outcome.status != .success) {
            // The EVM reverts a failed frame: restore the state from before the call.
            world = saved;
            continue;
        }
        try std.testing.expect(outcome.output().len % 32 == 0 and outcome.output().len > 0);
        world.nextTransaction();
        // Raw calldata can move funds to accounts outside the tracked actor set.
        if (raw_mode) continue;
        // Native wei appears and disappears only together with the total supply.
        const supply_after = world.slot(authority, contracts.TOTAL_SUPPLY_SLOT);
        const balance_after = totalBalance(&world);
        try std.testing.expectEqual(
            @as(i512, balance_after) - @as(i512, balance_before),
            @as(i512, supply_after) - @as(i512, supply_before),
        );
    }
}

// ============================================================================
// 5. Host Execution, Native Conservation & Multi-Profile Differential Parity
// ============================================================================

const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const SPENDER = Address.fromU256(0x5BE4DE5);
const TARGET = Address.fromU256(0xC0DE);
const VALIDATOR = Address.fromU256(0xFEE);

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

const RunDigest = struct {
    gas_sum: u64,
    success_mask: u64,
    output_sum: u256,
    sender_bal: u256,
    recip_bal: u256,
    spender_bal: u256,
    validator_bal: u256,
    slot0: u256,
    gas_values: arc.GasValues,
};

const Op = struct {
    from: Address,
    to: Address,
    value: u256 = 0,
    data: [100]u8 = @splat(0),
    len: usize = 0,

    fn set(self: *Op, bytes: []const u8) void {
        @memcpy(self.data[0..bytes.len], bytes);
        self.len = bytes.len;
    }
};

/// Decode one fuzz step into a transaction that is always valid on Arc.
fn decodeOp(input: []const u8, off: usize) Op {
    const kind = readIntAt(u8, input, off) % 8;
    const amount: u256 = readIntAt(u32, input, off + 3);
    const token = contracts.NATIVE_FIAT_TOKEN;
    var op = Op{ .from = SENDER, .to = token };
    switch (kind) {
        0 => op = .{ .from = SENDER, .to = RECIPIENT, .value = amount },
        1 => op.set(&usdc.encodeTransfer(RECIPIENT, amount)),
        2 => op.set(&usdc.encodeApprove(SPENDER, amount)),
        3 => {
            op.from = SPENDER;
            op.set(&usdc.encodeTransferFrom(SENDER, RECIPIENT, amount));
        },
        4 => op.set(&usdc.encodeBalanceOf(RECIPIENT)),
        5 => op.set(&usdc.TOTAL_SUPPLY_SELECTOR),
        6 => {
            // Direct call into a native-coin precompile by a caller it does not trust.
            op.to = contracts.NATIVE_COIN_AUTHORITY;
            op.set(&arc.native_coin_authority.TRANSFER_SELECTOR);
        },
        else => {
            op.to = TARGET;
            op.len = 32;
            op.data[0] = readIntAt(u8, input, off + 1) % 4;
            op.data[31] = readIntAt(u8, input, off + 7);
        },
    }
    return op;
}

fn runProfileSequence(comptime profile: chains.EvmProfile, input: []const u8) !RunDigest {
    const alloc = fuzz_alloc.get();
    var db = Database.init(alloc);
    defer db.deinit();
    try chains.hosts.arc.installMainnetGenesis(&db);

    const initial_bal: u256 = 1_000 * usdc.ONE_USDC_NATIVE;
    for ([_]Address{ SENDER, SPENDER }) |eoa| {
        try db.set_account(eoa.bytes, .{
            .balance = initial_bal,
            .nonce = 0,
            .code_hash = primitives.EMPTY_CODE_HASH,
            .storage_root = @splat(0),
        });
    }
    const code_hash = try db.set_code(&FUZZ_CONTRACT);
    try db.set_account(TARGET.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @splat(0),
    });

    const base_fee: u64 = arc.eip1559.LIVE_MIN_BASE_FEE + (readIntAt(u32, input, 0) % 50_000);
    const blk = host_common.Block{
        .chain_id = 5_042,
        .number = 34_927_732,
        .timestamp = 1_796_550_599,
        .gas_limit = 30_000_000,
        .coinbase = VALIDATOR,
        .base_fee = base_fee,
    };
    var host = try ArcHost(.mainnet, .ZERO8, profile).init(alloc, &db, blk);
    defer host.deinit();

    const steps = @min(@as(usize, 4), (input.len / 8) + 1);
    var nonces = [2]u64{ 0, 0 };
    var digest = std.mem.zeroes(RunDigest);
    var step: usize = 0;
    while (step < steps) : (step += 1) {
        const off = 4 + step * 8;
        const op = decodeOp(input, off);
        const tip: u64 = readIntAt(u16, input, off + 1);
        const kind: host_common.TxKind = switch (step % 3) {
            0 => .eip1559,
            1 => .legacy,
            else => .eip2930,
        };
        const fee: host_common.Fee = if (kind == .eip1559)
            .{ .dynamic = .{ .max_fee_per_gas = base_fee + tip, .max_priority_fee_per_gas = tip } }
        else
            .{ .legacy = base_fee + tip };
        const who: usize = if (op.from.equals(SENDER)) 0 else 1;
        const depth_before = db.snapshot_depth();

        var r = try host.execute(.{
            .kind = kind,
            .sender = op.from,
            .to = op.to,
            .nonce = nonces[who],
            .gas_limit = 300_000,
            .fee = fee,
            .value = op.value,
            .input = op.data[0..op.len],
        });
        defer r.deinit(alloc);
        nonces[who] += 1;
        digest.gas_sum +|= r.gas_used;
        if (r.success) digest.success_mask |= (@as(u64, 1) << @intCast(step));
        if (r.output.len >= 32) digest.output_sum +%= std.mem.readInt(u256, r.output[0..32], .big);
        try std.testing.expectEqual(depth_before, db.snapshot_depth());
    }
    digest.gas_values = try host.finishBlock(digest.gas_sum);

    digest.sender_bal = (try db.get_account(SENDER.bytes)).?.balance;
    digest.spender_bal = (try db.get_account(SPENDER.bytes)).?.balance;
    digest.recip_bal = if (try db.get_account(RECIPIENT.bytes)) |acc| acc.balance else 0;
    digest.validator_bal = if (try db.get_account(VALIDATOR.bytes)) |acc| acc.balance else 0;
    const target_bal = (try db.get_account(TARGET.bytes)).?.balance;
    digest.slot0 = try db.get_storage(TARGET.bytes, 0);

    // Strict native conservation: no wei minted or burned, fees included.
    const total = digest.sender_bal + digest.spender_bal + digest.recip_bal + digest.validator_bal + target_bal;
    try std.testing.expectEqual(2 * initial_bal, total);
    // The fuzzed transactions never mint or burn: total supply is untouched.
    const supply = try db.get_storage(contracts.NATIVE_COIN_AUTHORITY.bytes, contracts.TOTAL_SUPPLY_SLOT);
    try std.testing.expectEqual(arc.genesis.TOTAL_SUPPLY, supply);
    return digest;
}

pub fn fuzzArcHostAndProfileDifferential(_: void, input: []const u8) anyerror!void {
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

test "fuzz Arc hardfork schedule and USDC decimal scaling" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzArcScheduleAndUsdcScaling), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x6a\x02\x6d\x80\x00\x00\x00\x01",
            "\x00\x00\x00\x00\x6b\x21\x56\x70\x00\x10\x00\x00\x00\x00\x00\x00\x01\xc9\xc3\x80",
            "\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x01\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff",
        },
    });
}

test "fuzz Arc base fee EMA, formula and clamp invariants" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzArcBaseFeeInvariants), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x01\xc9\xc3\x80\x00\x00\x00\x00\x01\xc9\xc3\x80\x00\x00\x00\x04\xa8\x17\xc8\x00",
            "\x00\x00\x00\x00\x01\xc9\xc3\x80\x00\x00\x00\x00\x00\x00\x52\x08\x00\x00\x00\x04\xa8\x17\xc8\x00" ++
                "\x00\x00\x00\x00\x00\x00\x10\x68\x00\x14\x00\xc8\x13\x88",
        },
    });
}

test "fuzz Arc fee settlement wei conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzArcFeeSettlementConservation), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x00\x01\x86\xa0\x00\x00\x00\x00\x00\x00\x52\x08\x00\x00\x00\x04\xa8\x17\xc8\x00",
            "\x00\x00\x00\x00\x01\xc9\xc3\x80\x00\x00\x00\x00\x00\x00\xbf\x36\x00\x00\x00\x04\xa8\x17\xc8\x00\x01",
        },
    });
}

test "fuzz Arc native coin precompiles gas bounds and supply conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzArcNativeCoinPrecompiles), .{
        .corpus = &.{
            "",
            "\x02\x00\x03\x02\x02\x03\x00\x00\x03\xe8\xff\xff",
            "\x02\x00\x02\x00\x03\x00\x00\x00\x00\x64\xff\xff\x02\x00\x02\x01\x03\x00\x00\x00\x00\x32\xff\xff",
            "\x02\x01\x01\x04\x02\x00\x00\x00\x00\x00\xff\xff\x06\x02\x04\x07\x00\x00\x00\x00\x00\x07\xff\xff",
            "\x82\x00\xde\xad\xbe\xef\x00\x01\x02\x03\x40\x00",
        },
    });
}

test "fuzz Arc host native conservation and multi-profile differential parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzArcHostAndProfileDifferential), .{
        .corpus = &.{
            "\x00\x00\x10\x00\x01\x00\x05\x00\x13\x12\xd0\x00\x02\x00\x01\x00\x2d\xc6\xc0\x00",
            "\x00\x00\x20\x00\x02\x00\x05\x00\x2d\xc6\xc0\x00\x03\x00\x01\x00\x0f\x42\x40\x00\x04\x00\x00\x00\x00\x00\x00\x00",
            "\x00\x00\x00\x00\x00\x00\x01\x00\x00\x03\xe8\x00\x06\x00\x00\x00\x00\x00\x00\x00\x07\x02\x00\x00\x00\x00\x00\x42",
        },
    });
}
