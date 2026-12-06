//! HyperEVM (Hyperliquid) Fuzz Testing Suite.
//!
//! 1. `fuzzHyperEvmDualBlockAndSchedule`: HL spec and small-block gas limit monotonicity over
//!    arbitrary heights, and `verifyHeaderGas` accepting exactly the scheduled limits.
//! 2. `fuzzHyperEvmEip1559Invariants`: `calcBaseFee` overflow safety, the 0.1 gwei floor, the
//!    1/8 change bound, direction around the gas target, `verifyBaseFee` roundtrip, and
//!    independence of the small and big block fee tracks.
//! 3. `fuzzHyperEvmFeeSettlementConservation`: exact `u256` wei conservation
//!    (`burned + zero_address + refund == upfront`).
//! 4. `fuzzHyperEvmCoreWriterCodec`: `decodeAction` never traps on arbitrary bytes, decoded
//!    actions re-encode to a fixed point, and `sendRawAction` calldata roundtrips its log.
//! 5. `fuzzHyperEvmReadPrecompiles`: arbitrary read precompile calls either halt or return
//!    word-aligned output at exactly the spec's gas formula, deterministically.
//! 6. `fuzzHyperEvmHostAndProfileDifferential`: random transfers, contract calls, read
//!    precompile calls, CoreWriter actions, HYPE bridge deposits, system calls and block kind
//!    switches on `HyperEvmHost`, checking exact HYPE conservation, zero leaked snapshots, and
//!    bit-exact parity between `.portable`, `.optimized` and `.jit_aggressive`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const primitives = @import("voltaire");
const fuzz_alloc = @import("../fuzz_alloc.zig");

const hyper = chains.hyperevm;
const host_common = chains.host_common;
const HyperEvmHost = chains.HyperEvmHost;
const HyperEvmChain = hyper.HyperEvmChain;
const HlSpecId = hyper.HlSpecId;
const DualBlockKind = hyper.DualBlockKind;
const CoreState = hyper.CoreState;
const Address = primitives.Address;
const Database = evm.Database;

fn readIntAt(comptime T: type, input: []const u8, offset: usize) T {
    const size = @divExact(@typeInfo(T).int.bits, 8);
    var buf: [size]u8 = @splat(0);
    if (offset < input.len) {
        const avail = @min(size, input.len - offset);
        @memcpy(buf[0..avail], input[offset .. offset + avail]);
    }
    return std.mem.readInt(T, &buf, .big);
}

// ============================================================================
// 1. Dual-Block Architecture & Activation Schedule
// ============================================================================

pub fn fuzzHyperEvmDualBlockAndSchedule(_: void, input: []const u8) anyerror!void {
    const b1 = readIntAt(u64, input, 0);
    const b2 = b1 +| readIntAt(u32, input, 8);
    const foreign = readIntAt(u64, input, 12);

    for ([_]HyperEvmChain{ .mainnet, .testnet }) |chain| {
        const sched = chain.schedule();
        try std.testing.expect(sched.specAt(b2).isAtLeast(sched.specAt(b1)));
        try std.testing.expectEqual(b1 >= sched.mrb, sched.specAt(b1) == .V2);
        try std.testing.expect(sched.activationBlock(sched.specAt(b1)) <= b1);
        if (sched.coreWriterDeployed(b1)) try std.testing.expect(sched.coreWriterDeployed(b2));
        if (sched.readPrecompilesWarm(b1)) try std.testing.expect(sched.readPrecompilesWarm(b2));

        for (DualBlockKind.ALL) |kind| {
            const limit = kind.gasLimit(chain, b1);
            try std.testing.expect(kind.gasLimit(chain, b2) >= limit);
            try std.testing.expect(limit <= kind.tipGasLimit());
            try std.testing.expectEqual(kind, DualBlockKind.fromGasLimit(limit).?);
            try std.testing.expectEqual(kind, try hyper.dual_block.verifyHeaderGas(chain, b1, limit, limit));
            try std.testing.expectError(
                error.GasUsedExceedsLimit,
                hyper.dual_block.verifyHeaderGas(chain, b1, limit, limit + 1),
            );
        }
        try std.testing.expect(DualBlockKind.small.gasLimit(chain, b1) < DualBlockKind.big.gasLimit(chain, b1));

        if (hyper.dual_block.verifyHeaderGas(chain, b1, foreign, 0)) |kind| {
            try std.testing.expectEqual(foreign, kind.gasLimit(chain, b1));
        } else |err| {
            try std.testing.expect(err == error.UnknownBlockKind or err == error.GasLimitMismatch);
        }
    }
}

// ============================================================================
// 2. EIP-1559 Base Fee Invariants (0.1 gwei floor, per-kind tracks)
// ============================================================================

pub fn fuzzHyperEvmEip1559Invariants(_: void, input: []const u8) anyerror!void {
    const eip1559 = hyper.eip1559;
    const limits = [_]u64{ 2_000_000, 3_000_000, 30_000_000 };
    const gas_limit = limits[readIntAt(u8, input, 0) % limits.len];
    const gas_used = readIntAt(u64, input, 1) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u128, input, 9);
    const parent = eip1559.ParentHeader{ .gas_limit = gas_limit, .gas_used = gas_used, .base_fee = base_fee };
    const target = gas_limit / eip1559.ELASTICITY_MULTIPLIER;

    const raw = try eip1559.calcUnflooredBaseFee(parent);
    const child = try eip1559.calcBaseFee(parent);
    try std.testing.expect(child >= eip1559.MIN_BASE_FEE);
    try std.testing.expectEqual(@max(eip1559.MIN_BASE_FEE, raw), child);
    try eip1559.verifyBaseFee(parent, child);
    try std.testing.expectError(error.BaseFeeMismatch, eip1559.verifyBaseFee(parent, child + 1));

    // Direction around the target and the 1/8 change bound (at least 1 wei upward).
    const bound = @max(@as(u256, 1), base_fee / eip1559.BASE_FEE_CHANGE_DENOMINATOR);
    if (gas_used == target) {
        try std.testing.expectEqual(base_fee, raw);
    } else if (gas_used > target) {
        try std.testing.expect(raw > base_fee);
        try std.testing.expect(raw - base_fee <= bound);
    } else {
        try std.testing.expect(raw <= base_fee);
        try std.testing.expect(base_fee - raw <= bound);
    }

    // The two tracks never influence each other.
    var tracks = eip1559.BaseFeeTracks{};
    const kind: DualBlockKind = if ((readIntAt(u8, input, 25) & 1) == 0) .small else .big;
    const other: DualBlockKind = if (kind == .small) .big else .small;
    const first = eip1559.ParentHeader{
        .gas_limit = kind.tipGasLimit(),
        .gas_used = readIntAt(u64, input, 26) % (kind.tipGasLimit() + 1),
        .base_fee = eip1559.INITIAL_BASE_FEE,
    };
    try tracks.accept(kind, first);
    try std.testing.expectEqual(eip1559.INITIAL_BASE_FEE, try tracks.next(other));
    try std.testing.expectEqual(try eip1559.calcBaseFee(first), try tracks.next(kind));
}

// ============================================================================
// 3. Fee Settlement & Burn Conservation
// ============================================================================

pub fn fuzzHyperEvmFeeSettlementConservation(_: void, input: []const u8) anyerror!void {
    const gas_limit = @max(@as(u64, 21_000), readIntAt(u64, input, 0) % 30_000_001);
    const gas_used = readIntAt(u64, input, 8) % (gas_limit + 1);
    const base_fee: u256 = readIntAt(u64, input, 16);
    const tip: u256 = readIntAt(u64, input, 24);

    const s = try hyper.fees.settle(gas_limit, gas_used, base_fee, base_fee + tip);
    try std.testing.expectEqual(s.upfront_gas_cost, s.base_fee_burned + s.zero_address_credit + s.sender_refund);
    try std.testing.expectEqual(@as(u256, gas_used) * base_fee, s.base_fee_burned);
    try std.testing.expectEqual(@as(u256, gas_used) * tip, s.zero_address_credit);
    if (tip > 0) {
        try std.testing.expectError(
            error.GasPriceBelowBaseFee,
            hyper.fees.settle(gas_limit, gas_used, base_fee + tip, base_fee),
        );
    }
    try std.testing.expectError(
        error.GasUsedExceedsLimit,
        hyper.fees.settle(gas_limit, gas_limit + 1, base_fee, base_fee + tip),
    );
}

// ============================================================================
// 4. CoreWriter Action Codec
// ============================================================================

pub fn fuzzHyperEvmCoreWriterCodec(_: void, input: []const u8) anyerror!void {
    const core_writer = hyper.core_writer;
    var encode_buf: [1_200]u8 = undefined;
    var second_buf: [1_200]u8 = undefined;

    if (core_writer.decodeAction(input)) |action| {
        // Decoded actions re-encode canonically and decode back to the same value.
        const encoded = try core_writer.encodeAction(action, &encode_buf);
        try std.testing.expectEqual(core_writer.ENCODING_VERSION, encoded[0]);
        try std.testing.expectEqualSlices(u8, input[1..4], encoded[1..4]);
        const again = try core_writer.decodeAction(encoded);
        try std.testing.expectEqualDeep(action, again);
        try std.testing.expectEqualSlices(u8, encoded, try core_writer.encodeAction(again, &second_buf));
    } else |err| switch (err) {
        error.ActionTooShort => try std.testing.expect(input.len < core_writer.HEADER_LEN),
        error.UnsupportedVersion => try std.testing.expect(input[0] != core_writer.ENCODING_VERSION),
        error.UnknownActionId => {
            const id = std.mem.readInt(u24, input[1..4], .big);
            try std.testing.expect(core_writer.ActionId.fromInt(id) == null);
        },
        error.PayloadTooShort, error.ValueOutOfRange, error.InvalidOffset => {},
        error.BufferTooSmall => return error.UnexpectedBufferTooSmall,
    }

    // `sendRawAction(bytes)` calldata minus its selector is exactly the event data.
    const user = readIntAt(u160, input, 0);
    const calldata = try core_writer.encodeSendRawAction(input, &encode_buf);
    try std.testing.expectEqual(@as(usize, 0), (calldata.len - 4) % 32);
    const topics = [_]u256{ core_writer.RAW_ACTION_TOPIC, user };
    const parsed = core_writer.parseRawActionLog(core_writer.ADDRESS, &topics, calldata[4..]) orelse {
        return error.RawActionLogRejected;
    };
    try std.testing.expectEqualSlices(u8, input, parsed.data);
    try std.testing.expectEqual(user, std.mem.readInt(u160, &parsed.user.bytes, .big));
    // Arbitrary bytes as a log never trap.
    _ = core_writer.parseRawActionLog(core_writer.ADDRESS, &topics, input);
}

// ============================================================================
// 5. HyperCore Read Precompiles
// ============================================================================

const ALICE = Address.fromU256(0xA11CE);
const VAULT = Address.fromU256(0x7A017);

const FUZZ_CORE = CoreState{
    .l1_block_number = 1_247_320_174,
    .perps = &.{
        .{
            .info = .{
                .coin = "BTC",
                .margin_table_id = 56,
                .sz_decimals = 5,
                .max_leverage = 40,
                .only_isolated = false,
            },
            .mark_px = 440_944,
            .oracle_px = 440_900,
            .bbo = .{ .bid = 439_300, .ask = 439_390 },
            .default_leverage = 20,
        },
        .{
            .info = .{
                .coin = "A-PERP-WITH-A-NAME-LONGER-THAN-ONE-ABI-WORD",
                .margin_table_id = 1,
                .sz_decimals = 0,
                .max_leverage = 3,
                .only_isolated = true,
            },
            .mark_px = 7,
            .oracle_px = 9,
        },
    },
    .spots = &.{.{
        .info = .{ .name = "PURR/USDC", .tokens = .{ 1, 0 } },
        .px = 6_202_500,
        .bbo = .{ .bid = 1, .ask = 2 },
    }},
    .tokens = &.{
        .{
            .info = .{ .name = "USDC", .sz_decimals = 8, .wei_decimals = 8, .evm_extra_wei_decimals = -2 },
            .supply = .{ .non_circulating_user_balances = &.{.{ .user = ALICE, .balance = 7 }} },
        },
        .{ .info = .{ .name = "PURR", .spots = &.{0}, .sz_decimals = 0, .wei_decimals = 5 } },
    },
    .vaults = &.{VAULT},
    .users = &.{.{
        .address = ALICE,
        .withdrawable = 565_136_441,
        .positions = &.{.{ .perp = 0, .position = .{ .szi = -3, .entry_ntl = 9, .leverage = 5, .is_isolated = true } }},
        .spot_balances = &.{.{ .token = 1, .balance = .{ .total = 100, .hold = 1, .entry_ntl = 2 } }},
        .vault_equities = &.{.{ .vault = VAULT, .equity = .{ .equity = 77, .locked_until_timestamp = 5 } }},
        .delegations = &.{.{ .validator = VAULT, .amount = 11, .locked_until_timestamp = 12 }},
        .delegator_summary = .{ .delegated = 11 },
        .margin_summaries = &.{.{ .dex = 0, .summary = .{ .account_value = -4, .raw_usd = 8 } }},
    }},
    .recorded = &.{.{ .precompile = 0x812, .input = &.{}, .gas_limit = 77_777, .result = .err }},
};

pub fn fuzzHyperEvmReadPrecompiles(_: void, input: []const u8) anyerror!void {
    const read = hyper.read_precompiles;
    const alloc = fuzz_alloc.get();
    const precompile: u16 = read.FIRST_ADDRESS + readIntAt(u8, input, 0) % @as(u16, read.ADDRESS_COUNT);
    const gas_limit: u64 = readIntAt(u32, input, 1) % 200_000;
    const mode = readIntAt(u8, input, 5);
    const tail: []const u8 = if (input.len > 6) input[6..] else &.{};

    // Mode 0..2: structured args that usually hit known users/assets; otherwise raw bytes.
    var args: [96]u8 = @splat(0);
    if (mode % 4 != 3) {
        const user_word: u256 = if (mode & 4 == 0) 0xA11CE else 0x7A017;
        std.mem.writeInt(u256, args[0..32], if (mode % 4 == 1) readIntAt(u8, tail, 0) % 3 else user_word, .big);
        std.mem.writeInt(u256, args[32..64], if (mode % 4 == 2) 0x7A017 else readIntAt(u8, tail, 1) % 3, .big);
    }
    const call_input: []const u8 = if (mode % 4 == 3) tail else args[0 .. 32 * (1 + mode % 3)];

    inline for (.{ HlSpecId.V1, HlSpecId.V2 }) |spec| {
        const first = try read.execute(alloc, &FUZZ_CORE, spec, precompile, call_input, gas_limit);
        defer if (first == .ok) alloc.free(first.ok.output);
        const second = try read.execute(alloc, &FUZZ_CORE, spec, precompile, call_input, gas_limit);
        defer if (second == .ok) alloc.free(second.ok.output);
        try std.testing.expectEqual(std.meta.activeTag(first), std.meta.activeTag(second));
        if (first == .ok) {
            const ok = first.ok;
            try std.testing.expectEqualSlices(u8, ok.output, second.ok.output);
            try std.testing.expect(ok.output.len >= 32 and ok.output.len % 32 == 0);
            try std.testing.expectEqual(read.gasCost(spec, call_input.len, ok.output.len), ok.gas_used);
            try std.testing.expect(ok.gas_used <= gas_limit);
            try std.testing.expect(std.enums.fromInt(read.ReadPrecompile, precompile) != null);
        }
    }

    // Every successful V1 call is also affordable under the cheaper V2 formula.
    const v1 = try read.execute(alloc, &FUZZ_CORE, .V1, precompile, call_input, gas_limit);
    defer if (v1 == .ok) alloc.free(v1.ok.output);
    if (v1 == .ok) {
        const v2 = try read.execute(alloc, &FUZZ_CORE, .V2, precompile, call_input, gas_limit);
        defer if (v2 == .ok) alloc.free(v2.ok.output);
        try std.testing.expect(v2 == .ok);
        try std.testing.expectEqualSlices(u8, v1.ok.output, v2.ok.output);
        try std.testing.expect(v2.ok.gas_used < v1.ok.gas_used);
    }
}

// ============================================================================
// 6. Host Execution, HYPE Conservation & Multi-Profile Differential Parity
// ============================================================================

const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const TARGET = Address.fromU256(0xC0DE);
const INITIAL_BALANCE: u256 = 1_000_000_000_000_000_000_000;

/// Deterministic contract driven by calldata:
/// - byte0 == 1: REVERT
/// - byte0 == 2: STATICCALL oraclePx(byte31) at 0x807 with 20,000 gas; SSTORE(1, success);
///   SSTORE(0, memory word 0)
/// - else: SSTORE(0, calldata word 0)
const FUZZ_CONTRACT = [_]u8{
    0x60, 0x00, 0x35, // CALLDATALOAD(0)
    0x60, 0xf8, 0x1c, // SHR 248 -> mode byte
    0x80, 0x60, 0x01, 0x14, 0x60, 0x1c, 0x57, // if mode == 1 -> revert @ 0x1c
    0x80, 0x60, 0x02, 0x14, 0x60, 0x22, 0x57, // if mode == 2 -> read @ 0x22
    0x50, 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00, // store word & STOP
    0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd, // 0x1c: JUMPDEST; REVERT(0, 0)
    0x5b, 0x50, // 0x22: JUMPDEST; POP
    0x60, 0x00, 0x35, 0x60, 0xff, 0x16, 0x60, 0x00, 0x52, // MSTORE(0, calldata word & 0xff)
    0x60, 0x20, 0x60, 0x00, 0x60, 0x20, 0x60, 0x00, 0x61, 0x08, 0x07, 0x61, 0x4e, 0x20, 0xfa, // STATICCALL
    0x60, 0x01, 0x55, // SSTORE(1, success)
    0x60, 0x00, 0x51, 0x60, 0x00, 0x55, 0x00, // SSTORE(0, MLOAD(0)); STOP
};

const RunDigest = struct {
    gas_sum: u64,
    success_mask: u64,
    burned: u256,
    sender_bal: u256,
    recip_bal: u256,
    zero_bal: u256,
    bridge_bal: u256,
    slot0: u256,
    slot1: u256,
    raw_actions: u64,
    raw_action_bytes: u64,
};

fn fuzzBlock(kind: DualBlockKind, base_fee: u64) host_common.Block {
    return .{
        .chain_id = 999,
        .number = hyper.hardforks.MAINNET.mrb,
        .timestamp = 1_796_536_860,
        .gas_limit = kind.gasLimit(.mainnet, hyper.hardforks.MAINNET.mrb),
        .coinbase = hyper.system_contracts.COINBASE,
        .base_fee = base_fee,
    };
}

fn seedState(db: *Database) !void {
    try db.set_account(SENDER.bytes, .{
        .balance = INITIAL_BALANCE,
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
    try chains.hosts.hyperevm.installCoreWriter(db);
    try chains.hosts.hyperevm.installHypeSystemContract(db);
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |acc| acc.balance else 0;
}

fn runProfileSequence(comptime profile: chains.EvmProfile, input: []const u8) !RunDigest {
    const alloc = fuzz_alloc.get();
    var db = Database.init(alloc);
    defer db.deinit();
    try seedState(&db);

    const base_fee: u64 = 100_000_000 + (readIntAt(u32, input, 0) % 1_000_000_000);
    var host = try HyperEvmHost(.mainnet, .V2, profile).init(alloc, &db, fuzzBlock(.small, base_fee));
    defer host.deinit();
    host.setCoreState(&FUZZ_CORE);

    const system = hyper.system_contracts.tokenSystemAddress(readIntAt(u8, input, 3));
    const bridge = hyper.system_contracts.HYPE_SYSTEM_ADDRESS;
    var digest = std.mem.zeroes(RunDigest);
    var nonce: u64 = 0;
    const steps = @min(@as(usize, 4), (input.len / 8) + 1);
    var step: usize = 0;
    while (step < steps) : (step += 1) {
        const off = 4 + step * 8;
        const op = readIntAt(u8, input, off) % 7;
        const tip: u64 = readIntAt(u16, input, off + 1);
        const val: u256 = readIntAt(u32, input, off + 3);
        const depth_before = db.snapshot_depth();
        var data: [32]u8 = @splat(0);
        data[0] = op;
        data[31] = readIntAt(u8, input, off + 7);
        var calldata_buf: [128]u8 = undefined;

        if (op == 6) try host.setBlock(fuzzBlock(if (data[31] & 1 == 0) .small else .big, base_fee));
        var r = if (op == 5)
            try host.executeSystemCall(system, TARGET, &data, 200_000)
        else
            try host.execute(.{
                .kind = if (step % 2 == 0) .eip1559 else .legacy,
                .sender = SENDER,
                .to = switch (op) {
                    0, 6 => RECIPIENT,
                    3 => hyper.core_writer.ADDRESS,
                    4 => bridge,
                    else => TARGET,
                },
                .nonce = nonce,
                .gas_limit = 300_000,
                .fee = if (step % 2 == 0)
                    .{ .dynamic = .{ .max_fee_per_gas = base_fee + tip, .max_priority_fee_per_gas = tip } }
                else
                    .{ .legacy = base_fee + tip },
                .value = if (op == 3) 0 else val,
                .input = switch (op) {
                    0, 4, 6 => &.{},
                    3 => try hyper.core_writer.encodeSendRawAction(data[0 .. 4 + data[31] % 28], &calldata_buf),
                    else => &data,
                },
            });
        defer r.deinit(alloc);
        try std.testing.expectEqual(depth_before, db.snapshot_depth());
        if (op != 5) nonce += 1;
        digest.gas_sum +|= r.gas_used;
        digest.burned += r.base_fee_paid;
        if (r.success) digest.success_mask |= (@as(u64, 1) << @intCast(step));
        var actions = host.rawActions();
        while (actions.next()) |action| {
            try std.testing.expect(action.user.equals(SENDER));
            digest.raw_actions += 1;
            digest.raw_action_bytes += action.data.len;
        }
    }

    digest.sender_bal = try balanceOf(&db, SENDER);
    digest.recip_bal = try balanceOf(&db, RECIPIENT);
    digest.zero_bal = try balanceOf(&db, primitives.ZERO_ADDRESS);
    digest.bridge_bal = try balanceOf(&db, bridge);
    digest.slot0 = try db.get_storage(TARGET.bytes, 0);
    digest.slot1 = try db.get_storage(TARGET.bytes, 1);
    // Strict HYPE conservation: only the burned base fee leaves the EVM supply.
    const held = digest.sender_bal + digest.recip_bal + digest.zero_bal + digest.bridge_bal +
        try balanceOf(&db, TARGET) + try balanceOf(&db, hyper.core_writer.ADDRESS);
    try std.testing.expectEqual(INITIAL_BALANCE, held + digest.burned);
    return digest;
}

pub fn fuzzHyperEvmHostAndProfileDifferential(_: void, input: []const u8) anyerror!void {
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

test "fuzz HyperEvm dual-block schedule and header gas limits" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzHyperEvmDualBlockAndSchedule), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x01\x13\x09\x01\x00\x00\x00\x02\x00\x00\x00\x00\x00\x2d\xc6\xc0",
            "\x00\x00\x00\x00\x03\x0a\x07\x47\x00\x00\x00\x01\x00\x00\x00\x00\x01\xc9\xc3\x80",
            "\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x01\x00\x00\x00\x00\x00\x1e\x84\x80",
        },
    });
}

test "fuzz HyperEvm EIP-1559 base fee floor and per-kind tracks" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzHyperEvmEip1559Invariants), .{
        .corpus = &.{
            "",
            "\x01\x00\x00\x00\x00\x00\x1e\xcc\xba\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x0b\x1f\x3d\xc5",
            "\x02\x00\x00\x00\x00\x01\xc9\xc3\x80\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x05\xf5\xe1\x00\x01",
            "\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff",
        },
    });
}

test "fuzz HyperEvm fee settlement burn conservation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzHyperEvmFeeSettlementConservation), .{
        .corpus = &.{
            "",
            "\x00\x00\x00\x00\x00\x01\x86\xa0\x00\x00\x00\x00\x00\x00\x52\x08\x00\x00\x00\x00\x05\xf5\xe1\x00",
            "\x00\x00\x00\x00\x01\xc9\xc3\x80\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff",
        },
    });
}

test "fuzz HyperEvm CoreWriter action codec" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzHyperEvmCoreWriterCodec), .{
        .corpus = &.{
            "",
            "\x01\x00\x00\x07\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x0f\x42\x40" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01",
            "\x01\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x09",
            "\x01\x00\x00\x09\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x0b" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x40" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x03bot",
            "\x02\x00\x00\x01",
            "\x01\x00\x00\x0e",
        },
    });
}

test "fuzz HyperEvm read precompile ABI and gas" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzHyperEvmReadPrecompiles), .{
        .corpus = &.{
            "",
            "\x07\x00\x01\x86\xa0\x01\x00",
            "\x00\x00\x01\x86\xa0\x00\x00\x00",
            "\x0a\x00\x01\x86\xa0\x01\x01",
            "\x0c\x00\x01\x86\xa0\x01\x00",
            "\x02\x00\x01\x86\xa0\x02",
            "\x09\x00\x00\x08\x08\x03",
            "\x12\x00\x01\x2f\xd1\x03",
        },
    });
}

test "fuzz HyperEvm host HYPE conservation and multi-profile differential parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzHyperEvmHostAndProfileDifferential), .{
        .corpus = &.{
            "\x00\x00\x10\x00\x00\x00\x10\x00\x00\x00\x64\x01\x02\x00\x05\x00\x00\x00\x00\x00",
            "\x00\x00\x20\x00\x03\x00\x05\x00\x00\x00\x00\x07\x04\x00\x01\x00\x00\x00\x09\x42",
            "\x00\x01\x00\xc8\x05\x00\x00\x00\x00\x00\x00\x2a\x06\x00\x02\x00\x00\x00\x01\x01" ++
                "\x02\x00\x00\x00\x00\x00\x00\x09",
        },
    });
}
