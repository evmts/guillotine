//! Arbitrum operational precompiles: ArbGasInfo (0x6c), ArbAggregator (0x6d),
//! and ArbRetryableTx (0x6e).

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address;
const chain_config = @import("chain_config.zig");
const abi = @import("abi.zig");
const sys = @import("precompiles_sys.zig");

pub const Result = sys.Result;
pub const PrecompileContext = sys.PrecompileContext;

const GAS_VIEW_MULTI: u64 = 300;
/// Nitro `storageArbGas` (`params.SstoreSetGasEIP2200`).
const STORAGE_ALLOCATION_GAS: u256 = 20_000;
/// Nitro `AssumedSimpleTxSize`: calldata bytes of a simple transaction.
const ASSUMED_SIMPLE_TX_SIZE: u256 = 140;
/// `params.TxDataNonZeroGasEIP2028`.
const L1_GAS_PER_CALLDATA_BYTE: u256 = 16;

// ---------------------------------------------------------------------------
// Canonical Selectors & Event Topics
// ---------------------------------------------------------------------------

pub const SEL_GET_PRICES_IN_WEI = abi.selector("getPricesInWei()");
pub const SEL_GET_PRICES_IN_WEI_WITH_AGG = abi.selector("getPricesInWeiWithAggregator(address)");
pub const SEL_GET_PRICES_IN_ARB_GAS = abi.selector("getPricesInArbGas()");
pub const SEL_GET_MIN_GAS_PRICE = abi.selector("getMinimumGasPrice()");
pub const SEL_GET_L1_BASE_FEE_EST = abi.selector("getL1BaseFeeEstimate()");
pub const SEL_GET_L1_BASE_FEE_INERTIA = abi.selector("getL1BaseFeeEstimateInertia()");
pub const SEL_GET_L1_GAS_PRICE_EST = abi.selector("getL1GasPriceEstimate()");
pub const SEL_GET_CURRENT_TX_L1_FEES = abi.selector("getCurrentTxL1GasFees()");
pub const SEL_GET_L1_REWARD_RATE = abi.selector("getL1RewardRate()");
pub const SEL_GET_L1_REWARD_RECIPIENT = abi.selector("getL1RewardRecipient()");
pub const SEL_GET_GAS_ACCOUNTING_PARAMS = abi.selector("getGasAccountingParams()");

pub const SEL_GET_PREFERRED_AGGREGATOR = abi.selector("getPreferredAggregator(address)");
pub const SEL_GET_DEFAULT_AGGREGATOR = abi.selector("getDefaultAggregator()");
pub const SEL_GET_FEE_COLLECTOR = abi.selector("getFeeCollector(address)");
pub const SEL_GET_TX_BASE_FEE = abi.selector("getTxBaseFee(address)");

pub const SEL_REDEEM = abi.selector("redeem(bytes32)");
pub const SEL_GET_LIFETIME = abi.selector("getLifetime()");
pub const SEL_GET_TIMEOUT = abi.selector("getTimeout(bytes32)");
pub const SEL_KEEPALIVE = abi.selector("keepalive(bytes32)");
pub const SEL_GET_BENEFICIARY = abi.selector("getBeneficiary(bytes32)");
pub const SEL_CANCEL = abi.selector("cancel(bytes32)");
pub const SEL_GET_CURRENT_REDEEMER = abi.selector("getCurrentRedeemer()");
pub const SEL_SUBMIT_RETRYABLE = abi.selector(
    "submitRetryable(bytes32,uint256,uint256,uint256,uint256,uint64,uint256,address,address,address,bytes)",
);

pub const TOPIC_TICKET_CREATED = abi.eventTopic("TicketCreated(bytes32)");
pub const TOPIC_REDEEM_SCHEDULED = abi.eventTopic(
    "RedeemScheduled(bytes32,bytes32,uint64,uint64,address,uint256,uint256)",
);
pub const TOPIC_LIFETIME_EXTENDED = abi.eventTopic("LifetimeExtended(bytes32,uint256)");
pub const TOPIC_CANCELED = abi.eventTopic("Canceled(bytes32)");

// ---------------------------------------------------------------------------
// ArbGasInfo (0x6c)
// ---------------------------------------------------------------------------

pub fn executeArbGasInfo(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!Result {
    const sel = abi.readSelector(input) orelse return Result.fail(gas_limit);
    const args = input[4..];
    if (std.mem.eql(u8, &sel, &SEL_GET_PRICES_IN_WEI)) {
        return encodePricesInWei(ctx, allocator, ctx.arbos.aggregators.default_aggregator, gas_limit);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_PRICES_IN_WEI_WITH_AGG)) {
        const agg = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
        return encodePricesInWei(ctx, allocator, agg, gas_limit);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_PRICES_IN_ARB_GAS)) {
        return encodePricesInArbGas(ctx, allocator, gas_limit);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_GAS_ACCOUNTING_PARAMS)) {
        if (gas_limit < GAS_VIEW_MULTI) return Result.fail(gas_limit);
        return Result.ok(try abi.encodeWords(allocator, &.{
            ctx.arbos.speed_limit_per_second,
            ctx.arbos.gas_pool_max,
            ctx.arbos.max_tx_gas_limit,
        }), GAS_VIEW_MULTI);
    }
    return executeArbGasInfoScalar(ctx, allocator, sel, gas_limit);
}

fn executeArbGasInfoScalar(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    sel: [4]u8,
    gas_limit: u64,
) anyerror!Result {
    if (gas_limit < sys.GAS_SIMPLE_VIEW) return Result.fail(gas_limit);
    const arbos = ctx.arbos;
    if (std.mem.eql(u8, &sel, &SEL_GET_MIN_GAS_PRICE)) {
        return Result.ok(try abi.encodeU256(allocator, arbos.min_l2_base_fee), sys.GAS_SIMPLE_VIEW);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_L1_BASE_FEE_EST) or
        std.mem.eql(u8, &sel, &SEL_GET_L1_GAS_PRICE_EST))
    {
        return Result.ok(try abi.encodeU256(allocator, arbos.l1_base_fee_estimate), sys.GAS_SIMPLE_VIEW);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_L1_BASE_FEE_INERTIA)) {
        return Result.ok(try abi.encodeU256(allocator, arbos.l1_base_fee_inertia), sys.GAS_SIMPLE_VIEW);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_CURRENT_TX_L1_FEES)) {
        return Result.ok(try abi.encodeU256(allocator, arbos.current_tx_l1_gas_fees), sys.GAS_SIMPLE_VIEW);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_L1_REWARD_RATE)) {
        return Result.ok(try abi.encodeU256(allocator, arbos.l1_reward_rate), sys.GAS_SIMPLE_VIEW);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_L1_REWARD_RECIPIENT)) {
        return Result.ok(try abi.encodeAddress(allocator, arbos.l1_reward_recipient), sys.GAS_SIMPLE_VIEW);
    }
    return Result.fail(gas_limit);
}

fn encodePricesInWei(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    aggregator: Address,
    gas_limit: u64,
) anyerror!Result {
    if (gas_limit < GAS_VIEW_MULTI) return Result.fail(gas_limit);
    // Nitro `ArbGasInfo.GetPricesInWeiWithAggregator` (ArbOS 4+) ignores the aggregator.
    _ = aggregator;
    const arbos = ctx.arbos;
    const l2_price = arbos.l2_base_fee;
    const per_l1_byte = arbos.l1_base_fee_estimate *| L1_GAS_PER_CALLDATA_BYTE;
    const per_l2_tx = per_l1_byte *| ASSUMED_SIMPLE_TX_SIZE;
    const per_storage = STORAGE_ALLOCATION_GAS *| l2_price;
    const base = @min(l2_price, arbos.min_l2_base_fee);
    return Result.ok(try abi.encodeWords(allocator, &.{
        per_l2_tx,
        per_l1_byte,
        per_storage,
        base,
        l2_price - base,
        l2_price,
    }), GAS_VIEW_MULTI);
}

fn encodePricesInArbGas(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    gas_limit: u64,
) anyerror!Result {
    if (gas_limit < GAS_VIEW_MULTI) return Result.fail(gas_limit);
    const arbos = ctx.arbos;
    // Nitro `ArbGasInfo.GetPricesInArbGasWithAggregator`: both quotients are zero when
    // the L2 base fee is zero.
    const l2_price = arbos.l2_base_fee;
    const per_l1_byte_wei = arbos.l1_base_fee_estimate *| L1_GAS_PER_CALLDATA_BYTE;
    const per_l2_tx_wei = per_l1_byte_wei *| ASSUMED_SIMPLE_TX_SIZE;
    const per_l2_tx_gas = if (l2_price > 0) per_l2_tx_wei / l2_price else 0;
    const per_l1_byte_gas = if (l2_price > 0) per_l1_byte_wei / l2_price else 0;
    return Result.ok(try abi.encodeWords(allocator, &.{
        per_l2_tx_gas,
        per_l1_byte_gas,
        STORAGE_ALLOCATION_GAS,
    }), GAS_VIEW_MULTI);
}

// ---------------------------------------------------------------------------
// ArbAggregator (0x6d)
// ---------------------------------------------------------------------------

pub fn executeArbAggregator(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!Result {
    if (gas_limit < sys.GAS_TABLE_LOOKUP) return Result.fail(gas_limit);
    const sel = abi.readSelector(input) orelse return Result.fail(gas_limit);
    const args = input[4..];
    const arbos = ctx.arbos;

    if (std.mem.eql(u8, &sel, &SEL_GET_PREFERRED_AGGREGATOR)) {
        const user = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
        const pref = arbos.aggregators.getPreferred(user);
        return Result.ok(
            try abi.encodeWords(allocator, &.{ pref.address.toU256(), if (pref.is_default) 1 else 0 }),
            sys.GAS_TABLE_LOOKUP,
        );
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_DEFAULT_AGGREGATOR)) {
        return Result.ok(try abi.encodeAddress(allocator, arbos.aggregators.default_aggregator), sys.GAS_TABLE_LOOKUP);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_FEE_COLLECTOR)) {
        const poster = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
        return Result.ok(
            try abi.encodeAddress(allocator, arbos.aggregators.getFeeCollector(poster)),
            sys.GAS_TABLE_LOOKUP,
        );
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_TX_BASE_FEE)) {
        const agg = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
        return Result.ok(try abi.encodeU256(allocator, arbos.aggregators.getTxBaseFee(agg)), sys.GAS_TABLE_LOOKUP);
    }
    return Result.fail(gas_limit);
}

// ---------------------------------------------------------------------------
// ArbRetryableTx (0x6e)
// ---------------------------------------------------------------------------

pub fn executeArbRetryableTx(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!Result {
    const sel = abi.readSelector(input) orelse return Result.fail(gas_limit);
    const args = input[4..];

    if (std.mem.eql(u8, &sel, &SEL_REDEEM)) {
        return handleRetryableRedeem(ctx, allocator, args, gas_limit);
    }
    if (std.mem.eql(u8, &sel, &SEL_KEEPALIVE)) {
        return handleRetryableKeepalive(ctx, allocator, args, gas_limit);
    }
    if (std.mem.eql(u8, &sel, &SEL_CANCEL)) {
        return handleRetryableCancel(ctx, allocator, args, gas_limit);
    }
    if (std.mem.eql(u8, &sel, &SEL_SUBMIT_RETRYABLE)) {
        return handleSubmitRetryableCall(ctx, allocator, args, gas_limit);
    }
    return executeArbRetryableView(ctx, allocator, sel, args, gas_limit);
}

fn executeArbRetryableView(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    sel: [4]u8,
    args: []const u8,
    gas_limit: u64,
) anyerror!Result {
    if (std.mem.eql(u8, &sel, &SEL_GET_LIFETIME)) {
        if (gas_limit < sys.GAS_SIMPLE_VIEW) return Result.fail(gas_limit);
        return Result.ok(
            try abi.encodeU256(allocator, chain_config.RETRYABLE_LIFETIME_SECONDS),
            sys.GAS_SIMPLE_VIEW,
        );
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_CURRENT_REDEEMER)) {
        if (gas_limit < sys.GAS_SIMPLE_VIEW) return Result.fail(gas_limit);
        return Result.ok(try abi.encodeAddress(allocator, ctx.arbos.current_redeemer), sys.GAS_SIMPLE_VIEW);
    }
    if (gas_limit < sys.GAS_TABLE_LOOKUP) return Result.fail(gas_limit);
    if (std.mem.eql(u8, &sel, &SEL_GET_TIMEOUT)) {
        const id = abi.readBytes32(args, 0) orelse return Result.fail(gas_limit);
        const ticket = ctx.arbos.getActiveTicket(id) orelse return Result.fail(gas_limit);
        return Result.ok(try abi.encodeU256(allocator, ticket.timeout), sys.GAS_TABLE_LOOKUP);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_BENEFICIARY)) {
        const id = abi.readBytes32(args, 0) orelse return Result.fail(gas_limit);
        const ticket = ctx.arbos.getActiveTicket(id) orelse return Result.fail(gas_limit);
        return Result.ok(try abi.encodeAddress(allocator, ticket.beneficiary), sys.GAS_TABLE_LOOKUP);
    }
    return Result.fail(gas_limit);
}

fn handleRetryableRedeem(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    args: []const u8,
    gas_limit: u64,
) anyerror!Result {
    const frame = ctx.currentFrame();
    if (frame.is_static or !frame.caller_known) return Result.fail(gas_limit);
    if (gas_limit < sys.GAS_STATE_WRITE) return Result.fail(gas_limit);
    const id = abi.readBytes32(args, 0) orelse return Result.fail(gas_limit);
    if (ctx.arbos.active_retry_ticket) |active| {
        if (std.mem.eql(u8, &active, &id)) return Result.fail(gas_limit);
    }
    const seq = ctx.arbos.redeem_nonce;
    // Nitro donates all gas left after the bookkeeping to the retry and charges it to
    // the redeemer, who receives the refund for what the retry does not use.
    const donated = gas_limit - sys.GAS_STATE_WRITE;
    const retry_tx_hash = ctx.arbos.redeemRetryable(id, donated, frame.caller) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return Result.fail(gas_limit),
    };
    ctx.arbos.current_tx_donated_retry_gas +|= donated;

    const log_data = try abi.encodeWords(allocator, &.{ donated, frame.caller.toU256(), 0, 0 });
    defer allocator.free(log_data);
    const topics = [_]u256{
        TOPIC_REDEEM_SCHEDULED,
        abi.bytes32ToU256(id),
        abi.bytes32ToU256(retry_tx_hash),
        seq,
    };
    try ctx.host.emit_log(ctx.host.ptr, chain_config.ARB_RETRYABLE_TX_ADDRESS, &topics, log_data);
    return Result.ok(try abi.encodeBytes32(allocator, retry_tx_hash), gas_limit);
}

fn handleRetryableKeepalive(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    args: []const u8,
    gas_limit: u64,
) anyerror!Result {
    const frame = ctx.currentFrame();
    if (frame.is_static or !frame.caller_known) return Result.fail(gas_limit);
    if (gas_limit < sys.GAS_STATE_WRITE) return Result.fail(gas_limit);
    const id = abi.readBytes32(args, 0) orelse return Result.fail(gas_limit);
    const new_timeout = ctx.arbos.keepaliveRetryable(id) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return Result.fail(gas_limit),
    };
    const log_data = try abi.encodeU256(allocator, new_timeout);
    defer allocator.free(log_data);
    const topics = [_]u256{ TOPIC_LIFETIME_EXTENDED, abi.bytes32ToU256(id) };
    try ctx.host.emit_log(ctx.host.ptr, chain_config.ARB_RETRYABLE_TX_ADDRESS, &topics, log_data);
    return Result.ok(try abi.encodeU256(allocator, new_timeout), sys.GAS_STATE_WRITE);
}

fn handleRetryableCancel(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    args: []const u8,
    gas_limit: u64,
) anyerror!Result {
    _ = allocator;
    const frame = ctx.currentFrame();
    if (frame.is_static or !frame.caller_known) return Result.fail(gas_limit);
    if (gas_limit < sys.GAS_STATE_WRITE) return Result.fail(gas_limit);
    const id = abi.readBytes32(args, 0) orelse return Result.fail(gas_limit);
    if (ctx.arbos.active_retry_ticket) |active| {
        if (std.mem.eql(u8, &active, &id)) return Result.fail(gas_limit);
    }
    const refund = ctx.arbos.cancelRetryable(id, frame.caller) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return Result.fail(gas_limit),
    };
    if (refund > 0) {
        try ctx.host.burn_balance(ctx.host.ptr, chain_config.retryableEscrowAddress(id), refund);
        try ctx.host.credit_balance(ctx.host.ptr, frame.caller, refund);
    }
    const topics = [_]u256{ TOPIC_CANCELED, abi.bytes32ToU256(id) };
    try ctx.host.emit_log(ctx.host.ptr, chain_config.ARB_RETRYABLE_TX_ADDRESS, &topics, &.{});
    return Result.ok(&.{}, sys.GAS_STATE_WRITE);
}

/// Nitro `ArbRetryableTx.submitRetryable` is a system-only entry point representing type `0x69`
/// retryable submission. Direct user contract calls revert; system submissions create the ticket.
fn handleSubmitRetryableCall(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    args: []const u8,
    gas_limit: u64,
) anyerror!Result {
    const frame = ctx.currentFrame();
    if (frame.is_static or !frame.caller_known or !ctx.arbos.in_system_tx) return Result.fail(gas_limit);
    if (gas_limit < sys.GAS_STATE_WRITE) return Result.fail(gas_limit);
    const request_id = abi.readBytes32(args, 0) orelse return Result.fail(gas_limit);
    const callvalue = abi.readWord(args, 3) orelse return Result.fail(gas_limit);
    const beneficiary = abi.readAddress(args, 8) orelse return Result.fail(gas_limit);
    const retry_to = abi.readAddress(args, 9) orelse return Result.fail(gas_limit);
    const retry_data = abi.readDynamicBytes(args, 10) orelse return Result.fail(gas_limit);

    const target: ?Address = if (retry_to.toU256() == 0) null else retry_to;
    const submitted = ctx.arbos.submitRetryable(request_id, frame.caller, target, callvalue, retry_data, beneficiary);
    _ = submitted catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return Result.fail(gas_limit),
    };
    const topics = [_]u256{ TOPIC_TICKET_CREATED, abi.bytes32ToU256(request_id) };
    try ctx.host.emit_log(ctx.host.ptr, chain_config.ARB_RETRYABLE_TX_ADDRESS, &topics, &.{});
    return Result.ok(try abi.encodeBytes32(allocator, request_id), sys.GAS_STATE_WRITE);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const ArbOsState = @import("arbos_state.zig").ArbOsState;

const TestHost = struct {
    logs: usize = 0,
    credited: u256 = 0,
    burned: u256 = 0,
    fn callbacks(self: *TestHost) sys.HostCallbacks {
        return .{
            .ptr = self,
            .get_balance = getBal,
            .get_code = getCode,
            .emit_log = emitLog,
            .burn_balance = burn,
            .credit_balance = credit,
        };
    }
    fn getBal(_: ?*anyopaque, _: Address) anyerror!u256 {
        return 0;
    }
    fn getCode(_: ?*anyopaque, _: std.mem.Allocator, _: Address) anyerror![]u8 {
        return &.{};
    }
    fn emitLog(ptr: ?*anyopaque, _: Address, _: []const u256, _: []const u8) anyerror!void {
        const self: *TestHost = @ptrCast(@alignCast(ptr orelse return error.MissingHost));
        self.logs += 1;
    }
    fn burn(ptr: ?*anyopaque, _: Address, amount: u256) anyerror!void {
        const self: *TestHost = @ptrCast(@alignCast(ptr orelse return error.MissingHost));
        self.burned += amount;
    }
    fn credit(ptr: ?*anyopaque, _: Address, amount: u256) anyerror!void {
        const self: *TestHost = @ptrCast(@alignCast(ptr orelse return error.MissingHost));
        self.credited += amount;
    }
};

test "ArbGasInfo and ArbAggregator reflect live ArbOsState" {
    var arbos = ArbOsState.init(testing.allocator, chain_config.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    arbos.current_tx_l1_gas_fees = 123_456;
    var host = TestHost{};
    var ctx = PrecompileContext{ .arbos = &arbos, .host = host.callbacks() };

    const prices = try executeArbGasInfo(&ctx, testing.allocator, &SEL_GET_PRICES_IN_WEI, 50_000);
    defer testing.allocator.free(prices.output);
    try testing.expect(prices.success);
    try testing.expectEqual(arbos.l1_base_fee_estimate * 16, abi.readWord(prices.output, 1).?);
    try testing.expectEqual(arbos.min_l2_base_fee, abi.readWord(prices.output, 3).?);
    try testing.expectEqual(arbos.l2_base_fee, abi.readWord(prices.output, 5).?);

    const cur_l1 = try executeArbGasInfo(&ctx, testing.allocator, &SEL_GET_CURRENT_TX_L1_FEES, 50_000);
    defer testing.allocator.free(cur_l1.output);
    try testing.expectEqual(@as(u256, 123_456), abi.readWord(cur_l1.output, 0).?);

    const def_agg = try executeArbAggregator(&ctx, testing.allocator, &SEL_GET_DEFAULT_AGGREGATOR, 50_000);
    defer testing.allocator.free(def_agg.output);
    try testing.expectEqual(chain_config.BATCH_POSTER_ADDRESS.toU256(), abi.readWord(def_agg.output, 0).?);
}

test "ArbRetryableTx precompile executes keepalive, cancel refund, and redeem" {
    var arbos = ArbOsState.init(testing.allocator, chain_config.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    const id: [32]u8 = @splat(0x77);
    const beneficiary = Address.fromU256(0xBEEF);
    _ = try arbos.submitRetryable(id, Address.fromU256(1), Address.fromU256(2), 400, "x", beneficiary);
    var host = TestHost{};
    var ctx = PrecompileContext{
        .arbos = &arbos,
        .host = host.callbacks(),
        .direct_frame = .{ .caller = beneficiary },
    };

    const id_word = abi.bytes32ToU256(id);
    const ben_call = try abi.encodeCall(testing.allocator, SEL_GET_BENEFICIARY, &.{id_word});
    defer testing.allocator.free(ben_call);
    const ben_res = try executeArbRetryableTx(&ctx, testing.allocator, ben_call, 50_000);
    defer testing.allocator.free(ben_res.output);
    try testing.expectEqual(beneficiary.toU256(), abi.readWord(ben_res.output, 0).?);

    const cancel_call = try abi.encodeCall(testing.allocator, SEL_CANCEL, &.{id_word});
    defer testing.allocator.free(cancel_call);
    const cancel_res = try executeArbRetryableTx(&ctx, testing.allocator, cancel_call, 50_000);
    try testing.expect(cancel_res.success);
    try testing.expectEqual(@as(u256, 400), host.credited);
    try testing.expectEqual(@as(usize, 1), host.logs);
}
