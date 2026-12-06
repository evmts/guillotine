//! Arbitrum system precompiles: ArbSys (0x64), ArbInfo (0x65), ArbosTest (0x69) and
//! ArbStatistics (0x6f). ArbAddressTable (0x66) lives in precompiles_table.zig.
//!
//! All state reads/writes flow through `PrecompileContext` (`ArbOsState` + `HostCallbacks`)
//! so these precompiles execute identically in unit tests and inside live Guillotine `Evm` frames.

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address;
const chain_config = @import("chain_config.zig");
const arbos_state = @import("arbos_state.zig");
const abi = @import("abi.zig");

pub const ArbOsState = arbos_state.ArbOsState;

/// Standard output of an Arbitrum precompile invocation.
pub const Result = struct {
    output: []const u8,
    gas_used: u64,
    success: bool,

    pub fn fail(gas_limit: u64) Result {
        return .{ .output = &.{}, .gas_used = gas_limit, .success = false };
    }

    pub fn ok(output: []const u8, gas_used: u64) Result {
        return .{ .output = output, .gas_used = gas_used, .success = true };
    }
};

/// Active EVM call frame metadata provided to stateful Arbitrum precompiles.
pub const CallFrameInfo = struct {
    caller: Address = Address.fromU256(0),
    /// The caller of the frame that called the precompile; null for a top-level call.
    parent_caller: ?Address = null,
    /// Transaction origin.
    origin: Address = Address.fromU256(0),
    value: u256 = 0,
    /// EVM frames active when the precompile is called: 0 when the transaction calls
    /// it directly, 1 when the transaction's own contract calls it (Nitro depth - 1).
    depth: u16 = 0,
    is_static: bool = false,
    /// False when the host cannot tell who called the precompile, with what value, or
    /// whether the call is static. State-changing methods then fail: acting on a guessed
    /// caller or value could move funds wrongly.
    caller_known: bool = true,
};

/// Host state bridge allowing Arbitrum precompiles to query real Database accounts/code,
/// emit EVM logs, and adjust balances (e.g. ETH burn on `sendTxToL1` or retryable refunds).
pub const HostCallbacks = struct {
    ptr: ?*anyopaque = null,
    get_balance: *const fn (ptr: ?*anyopaque, addr: Address) anyerror!u256,
    get_code: *const fn (ptr: ?*anyopaque, allocator: std.mem.Allocator, addr: Address) anyerror![]u8,
    emit_log: *const fn (ptr: ?*anyopaque, addr: Address, topics: []const u256, data: []const u8) anyerror!void,
    burn_balance: *const fn (ptr: ?*anyopaque, addr: Address, amount: u256) anyerror!void,
    credit_balance: *const fn (ptr: ?*anyopaque, addr: Address, amount: u256) anyerror!void,
};

/// Shared runtime context passed through `RuntimePrecompileOverride.context`.
pub const PrecompileContext = struct {
    arbos: *ArbOsState,
    host: HostCallbacks,
    frame_provider: ?*const fn (ptr: ?*anyopaque) CallFrameInfo = null,
    frame_provider_ptr: ?*anyopaque = null,
    direct_frame: CallFrameInfo = .{},

    pub fn currentFrame(self: *const PrecompileContext) CallFrameInfo {
        if (self.frame_provider) |provider| {
            return provider(self.frame_provider_ptr);
        }
        return self.direct_frame;
    }
};

// ---------------------------------------------------------------------------
// Gas Constants
// ---------------------------------------------------------------------------

pub const GAS_SIMPLE_VIEW: u64 = 100;
pub const GAS_TABLE_LOOKUP: u64 = 200;
pub const GAS_STATE_WRITE: u64 = 5_000;
pub const GAS_ARBINFO_BALANCE: u64 = 400;
pub const GAS_ARBINFO_CODE_BASE: u64 = 400;
pub const GAS_COPY_WORD: u64 = 3;
pub const GAS_LOG_BASE: u64 = 375;
pub const GAS_LOG_TOPIC: u64 = 375;
pub const GAS_LOG_BYTE: u64 = 8;

// ---------------------------------------------------------------------------
// Canonical Selectors & Event Topics
// ---------------------------------------------------------------------------

pub const SEL_ARB_BLOCK_NUMBER = abi.selector("arbBlockNumber()");
pub const SEL_ARB_BLOCK_HASH = abi.selector("arbBlockHash(uint256)");
pub const SEL_ARB_CHAIN_ID = abi.selector("arbChainID()");
pub const SEL_ARBOS_VERSION = abi.selector("arbOSVersion()");
pub const SEL_GET_STORAGE_GAS_AVAILABLE = abi.selector("getStorageGasAvailable()");
pub const SEL_IS_TOP_LEVEL_CALL = abi.selector("isTopLevelCall()");
pub const SEL_MAP_L1_SENDER_TO_L2_ALIAS = abi.selector("mapL1SenderContractAddressToL2Alias(address,address)");
pub const SEL_WAS_MY_CALLERS_ADDR_ALIASED = abi.selector("wasMyCallersAddressAliased()");
pub const SEL_MY_CALLERS_ADDR_WITHOUT_ALIAS = abi.selector("myCallersAddressWithoutAliasing()");
pub const SEL_SEND_TX_TO_L1 = abi.selector("sendTxToL1(address,bytes)");
pub const SEL_WITHDRAW_ETH = abi.selector("withdrawEth(address)");

pub const TOPIC_L2_TO_L1_TX = abi.eventTopic(
    "L2ToL1Tx(address,address,uint256,uint256,uint256,uint256,uint256,uint256,bytes)",
);

pub const SEL_GET_BALANCE = abi.selector("getBalance(address)");
pub const SEL_GET_CODE = abi.selector("getCode(address)");

pub const SEL_BURN_ARB_GAS = abi.selector("burnArbGas(uint256)");

pub const SEL_GET_STATS = abi.selector("getStats()");
pub const GAS_STATS_VIEW: u64 = 300;

// ---------------------------------------------------------------------------
// ArbSys (0x64)
// ---------------------------------------------------------------------------

pub fn executeArbSys(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!Result {
    const sel = abi.readSelector(input) orelse return Result.fail(gas_limit);
    const args = input[4..];
    if (std.mem.eql(u8, &sel, &SEL_SEND_TX_TO_L1)) {
        const dest = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
        const data = abi.readDynamicBytes(args, 1) orelse return Result.fail(gas_limit);
        return handleSendTxToL1(ctx, allocator, dest, data, gas_limit);
    }
    if (std.mem.eql(u8, &sel, &SEL_WITHDRAW_ETH)) {
        const dest = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
        return handleSendTxToL1(ctx, allocator, dest, &.{}, gas_limit);
    }
    if (ctx.currentFrame().value > 0) return Result.fail(gas_limit);
    return executeArbSysView(ctx, allocator, sel, args, gas_limit);
}

/// Opening ArbOS state reads its format version at the EIP-2200 SLOAD price.
pub const STATE_OPEN_GAS: u64 = 800;

fn identityResult(allocator: std.mem.Allocator, value: u256, args: usize, gas: u64) !Result {
    const words = args / 32 + @intFromBool(args % 32 != 0);
    const cost = STATE_OPEN_GAS + GAS_COPY_WORD * (1 + @as(u64, @intCast(words)));
    if (cost > gas) return Result.fail(gas);
    return Result.ok(try abi.encodeU256(allocator, value), cost);
}

/// Shared implementation of the three ArbSys identity queries for legacy and Orbit hosts.
pub const Identity = struct {
    chain: u64,
    block: u64,
    version: u64,

    pub fn valueFor(self: Identity, sel: [4]u8) !?u64 {
        return if (std.mem.eql(u8, &sel, &SEL_ARB_BLOCK_NUMBER))
            self.block
        else if (std.mem.eql(u8, &sel, &SEL_ARB_CHAIN_ID))
            self.chain
        else if (std.mem.eql(u8, &sel, &SEL_ARBOS_VERSION))
            std.math.add(u64, self.version, chain_config.ArbOsVersion.ARBSYS_VERSION_OFFSET) catch
                return error.InvalidArbOSVersion
        else
            null;
    }

    pub const encode = identityResult;
};

fn executeArbSysView(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    sel: [4]u8,
    args: []const u8,
    gas_limit: u64,
) anyerror!Result {
    if (gas_limit < GAS_SIMPLE_VIEW) return Result.fail(gas_limit);
    const frame = ctx.currentFrame();
    const arbos = ctx.arbos;

    const identity = Identity{
        .chain = arbos.config.chainId(),
        .block = arbos.l2_block_number,
        .version = arbos.config.arbos_version.versionNumber(),
    };
    if (try identity.valueFor(sel)) |value| return identityResult(allocator, value, args.len, gas_limit);
    if (std.mem.eql(u8, &sel, &SEL_ARB_BLOCK_HASH)) {
        const num = abi.readU64(args, 0) orelse return Result.fail(gas_limit);
        const hash = arbos.getBlockHash(num) orelse return Result.fail(gas_limit);
        return Result.ok(try abi.encodeBytes32(allocator, hash), GAS_SIMPLE_VIEW);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_STORAGE_GAS_AVAILABLE)) {
        return Result.ok(try abi.encodeU256(allocator, arbos.storage_gas_available), GAS_SIMPLE_VIEW);
    }
    if (std.mem.eql(u8, &sel, &SEL_IS_TOP_LEVEL_CALL)) {
        return Result.ok(try abi.encodeBool(allocator, frame.depth <= 1), GAS_SIMPLE_VIEW);
    }
    if (std.mem.eql(u8, &sel, &SEL_MAP_L1_SENDER_TO_L2_ALIAS)) {
        const sender = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
        _ = abi.readAddress(args, 1) orelse return Result.fail(gas_limit);
        return Result.ok(try abi.encodeAddress(allocator, chain_config.applyL1ToL2Alias(sender)), GAS_SIMPLE_VIEW);
    }
    if (std.mem.eql(u8, &sel, &SEL_WAS_MY_CALLERS_ADDR_ALIASED)) {
        const aliased = frame.depth <= 1 and isTopLevel(frame) and arbos.tx_caller_aliased;
        return Result.ok(try abi.encodeBool(allocator, aliased), GAS_SIMPLE_VIEW);
    }
    if (std.mem.eql(u8, &sel, &SEL_MY_CALLERS_ADDR_WITHOUT_ALIAS)) {
        const parent = frame.parent_caller orelse return Result.ok(
            try abi.encodeAddress(allocator, Address.fromU256(0)),
            GAS_SIMPLE_VIEW,
        );
        const resolved = if (frame.depth <= 1 and isTopLevel(frame) and arbos.tx_caller_aliased)
            chain_config.undoL1ToL2Alias(parent)
        else
            parent;
        return Result.ok(try abi.encodeAddress(allocator, resolved), GAS_SIMPLE_VIEW);
    }
    return Result.fail(gas_limit);
}

/// Nitro `ArbSys.isTopLevel`: the precompile's caller was called by the transaction
/// origin (or the transaction calls the precompile itself).
fn isTopLevel(frame: CallFrameInfo) bool {
    if (frame.depth == 0) return true;
    const parent = frame.parent_caller orelse return false;
    return parent.equals(frame.origin);
}

fn handleSendTxToL1(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    destination: Address,
    data: []const u8,
    gas_limit: u64,
) anyerror!Result {
    const frame = ctx.currentFrame();
    if (frame.is_static or !frame.caller_known) return Result.fail(gas_limit);
    const data_cost = @as(u64, @intCast(data.len)) *| GAS_LOG_BYTE;
    const cost = GAS_STATE_WRITE +| GAS_LOG_BASE +| (4 * GAS_LOG_TOPIC) +| data_cost;
    if (gas_limit < cost) return Result.fail(gas_limit);

    if (frame.value > 0) {
        try ctx.host.burn_balance(ctx.host.ptr, chain_config.ARBSYS_ADDRESS, frame.value);
    }
    const send = try ctx.arbos.recordL2ToL1Send(frame.caller, destination, frame.value, data);
    const log_data = try abi.encodeHeadAndBytes(allocator, &.{
        frame.caller.toU256(),
        send.arb_block_num,
        send.eth_block_num,
        send.timestamp,
        send.callvalue,
    }, data);
    defer allocator.free(log_data);

    const topics = [_]u256{
        TOPIC_L2_TO_L1_TX,
        destination.toU256(),
        abi.bytes32ToU256(send.leaf_hash),
        send.position,
    };
    try ctx.host.emit_log(ctx.host.ptr, chain_config.ARBSYS_ADDRESS, &topics, log_data);
    return Result.ok(try abi.encodeU256(allocator, send.position), cost);
}

// ---------------------------------------------------------------------------
// ArbInfo (0x65)
// ---------------------------------------------------------------------------

pub fn executeArbInfo(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!Result {
    const sel = abi.readSelector(input) orelse return Result.fail(gas_limit);
    const args = input[4..];
    if (std.mem.eql(u8, &sel, &SEL_GET_BALANCE)) {
        if (gas_limit < GAS_ARBINFO_BALANCE) return Result.fail(gas_limit);
        const addr = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
        const balance = try ctx.host.get_balance(ctx.host.ptr, addr);
        return Result.ok(try abi.encodeU256(allocator, balance), GAS_ARBINFO_BALANCE);
    }
    if (std.mem.eql(u8, &sel, &SEL_GET_CODE)) {
        const addr = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
        const code = try ctx.host.get_code(ctx.host.ptr, allocator, addr);
        defer if (code.len > 0) allocator.free(code);
        const words: u64 = (@as(u64, @intCast(code.len)) + 31) / 32;
        const cost = GAS_ARBINFO_CODE_BASE +| (words *| GAS_COPY_WORD);
        if (gas_limit < cost) return Result.fail(gas_limit);
        const encoded = abi.encodeDynamicBytes(allocator, code) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.Overflow => return Result.fail(gas_limit),
        };
        return Result.ok(encoded, cost);
    }
    return Result.fail(gas_limit);
}

// ---------------------------------------------------------------------------
// ArbosTest (0x69)
// ---------------------------------------------------------------------------

pub fn executeArbosTest(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!Result {
    _ = allocator;
    const sel = abi.readSelector(input) orelse return Result.fail(gas_limit);
    if (!std.mem.eql(u8, &sel, &SEL_BURN_ARB_GAS)) return Result.fail(gas_limit);
    const amount = abi.readU64(input[4..], 0) orelse return Result.fail(gas_limit);
    const total = std.math.add(u64, GAS_SIMPLE_VIEW, amount) catch return Result.fail(gas_limit);
    if (total > gas_limit) return Result.fail(gas_limit);
    return Result.ok(&.{}, total);
}

// ---------------------------------------------------------------------------
// ArbStatistics (0x6f)
// ---------------------------------------------------------------------------

pub fn executeArbStatistics(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!Result {
    if (gas_limit < GAS_STATS_VIEW) return Result.fail(gas_limit);
    const sel = abi.readSelector(input) orelse return Result.fail(gas_limit);
    if (!std.mem.eql(u8, &sel, &SEL_GET_STATS)) return Result.fail(gas_limit);
    const stats = ctx.arbos.stats;
    return Result.ok(try abi.encodeWords(allocator, &.{
        ctx.arbos.l2_block_number,
        stats.num_accounts,
        stats.total_storage_bytes,
        stats.total_gas_spent,
        stats.num_transactions,
        stats.num_contracts,
    }), GAS_STATS_VIEW);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

const MockHost = struct {
    balance: u256 = 9_999,
    code: []const u8 = &.{ 0x60, 0x01, 0x00 },
    burned: u256 = 0,
    logs: usize = 0,

    fn callbacks(self: *MockHost) HostCallbacks {
        return .{
            .ptr = self,
            .get_balance = getBalance,
            .get_code = getCode,
            .emit_log = emitLog,
            .burn_balance = burnBalance,
            .credit_balance = creditBalance,
        };
    }
    fn getBalance(ptr: ?*anyopaque, _: Address) anyerror!u256 {
        const self: *MockHost = @ptrCast(@alignCast(ptr orelse return error.MissingHost));
        return self.balance;
    }
    fn getCode(ptr: ?*anyopaque, allocator: std.mem.Allocator, _: Address) anyerror![]u8 {
        const self: *MockHost = @ptrCast(@alignCast(ptr orelse return error.MissingHost));
        return allocator.dupe(u8, self.code);
    }
    fn emitLog(ptr: ?*anyopaque, _: Address, _: []const u256, _: []const u8) anyerror!void {
        const self: *MockHost = @ptrCast(@alignCast(ptr orelse return error.MissingHost));
        self.logs += 1;
    }
    fn burnBalance(ptr: ?*anyopaque, _: Address, amount: u256) anyerror!void {
        const self: *MockHost = @ptrCast(@alignCast(ptr orelse return error.MissingHost));
        self.burned += amount;
    }
    fn creditBalance(_: ?*anyopaque, _: Address, _: u256) anyerror!void {}
};

test "ArbSys sendTxToL1 burns value, records outbox send, and emits L2ToL1Tx log" {
    var arbos = ArbOsState.init(testing.allocator, chain_config.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    var mock = MockHost{};
    var ctx = PrecompileContext{
        .arbos = &arbos,
        .host = mock.callbacks(),
        .direct_frame = .{ .caller = Address.fromU256(0xA11CE), .value = 777, .depth = 1 },
    };
    const args = try abi.encodeHeadAndBytes(testing.allocator, &.{0xB0B}, "bridge");
    defer testing.allocator.free(args);
    const calldata = try testing.allocator.alloc(u8, 4 + args.len);
    defer testing.allocator.free(calldata);
    @memcpy(calldata[0..4], &SEL_SEND_TX_TO_L1);
    @memcpy(calldata[4..], args);

    const res = try executeArbSys(&ctx, testing.allocator, calldata, 100_000);
    defer testing.allocator.free(res.output);
    try testing.expect(res.success);
    try testing.expectEqual(@as(u256, 0), abi.readWord(res.output, 0).?);
    try testing.expectEqual(@as(u256, 777), mock.burned);
    try testing.expectEqual(@as(usize, 1), mock.logs);
    try testing.expectEqual(@as(usize, 1), arbos.l2_to_l1_sends.items.len);

    // STATICCALL rejects sendTxToL1.
    ctx.direct_frame.is_static = true;
    const static_res = try executeArbSys(&ctx, testing.allocator, calldata, 100_000);
    try testing.expect(!static_res.success);
}

test "ArbInfo reads balance and code; ArbosTest burns gas; ArbStatistics reports counters" {
    var arbos = ArbOsState.init(testing.allocator, chain_config.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    var mock = MockHost{};
    var ctx = PrecompileContext{ .arbos = &arbos, .host = mock.callbacks() };

    const bal_call = try abi.encodeCall(testing.allocator, SEL_GET_BALANCE, &.{0x123});
    defer testing.allocator.free(bal_call);
    const bal_res = try executeArbInfo(&ctx, testing.allocator, bal_call, 50_000);
    defer testing.allocator.free(bal_res.output);
    try testing.expect(bal_res.success);
    try testing.expectEqual(@as(u256, 9_999), abi.readWord(bal_res.output, 0).?);

    const code_call = try abi.encodeCall(testing.allocator, SEL_GET_CODE, &.{0x123});
    defer testing.allocator.free(code_call);
    const code_res = try executeArbInfo(&ctx, testing.allocator, code_call, 50_000);
    defer testing.allocator.free(code_res.output);
    try testing.expect(code_res.success);
    try testing.expectEqualSlices(u8, mock.code, abi.readDynamicBytes(code_res.output, 0).?);

    const burn_call = try abi.encodeCall(testing.allocator, SEL_BURN_ARB_GAS, &.{1_234});
    defer testing.allocator.free(burn_call);
    const burn_ok = try executeArbosTest(testing.allocator, burn_call, 5_000);
    try testing.expect(burn_ok.success);
    try testing.expectEqual(@as(u64, 1_334), burn_ok.gas_used);
    const burn_oog = try executeArbosTest(testing.allocator, burn_call, 500);
    try testing.expect(!burn_oog.success);
    try testing.expectEqual(@as(u64, 500), burn_oog.gas_used);

    arbos.l2_block_number = 55;
    arbos.stats = .{ .num_accounts = 12, .total_gas_spent = 900_000, .num_transactions = 7 };
    const stats = try executeArbStatistics(&ctx, testing.allocator, &SEL_GET_STATS, 50_000);
    defer testing.allocator.free(stats.output);
    try testing.expect(stats.success);
    try testing.expectEqual(@as(u256, 55), abi.readWord(stats.output, 0).?);
    try testing.expectEqual(@as(u256, 12), abi.readWord(stats.output, 1).?);
    try testing.expectEqual(@as(u256, 900_000), abi.readWord(stats.output, 3).?);
    try testing.expectEqual(@as(u256, 7), abi.readWord(stats.output, 4).?);
}

test "Robinhood Chain traced ArbSys identity reads charge storage and ABI copy gas" {
    var arbos = ArbOsState.init(testing.allocator, chain_config.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    var mock = MockHost{};
    var ctx = PrecompileContext{ .arbos = &arbos, .host = mock.callbacks() };
    for ([_][4]u8{ SEL_ARBOS_VERSION, SEL_ARB_CHAIN_ID, SEL_ARB_BLOCK_NUMBER }) |selector| {
        const short = try executeArbSys(&ctx, testing.allocator, &selector, 802);
        try testing.expect(!short.success);
        try testing.expectEqual(@as(u64, 802), short.gas_used);
        const exact = try executeArbSys(&ctx, testing.allocator, &selector, 803);
        defer testing.allocator.free(exact.output);
        try testing.expect(exact.success);
        try testing.expectEqual(@as(u64, 803), exact.gas_used);
        const padded = selector ++ @as([33]u8, @splat(0));
        const extra = try executeArbSys(&ctx, testing.allocator, &padded, 809);
        defer testing.allocator.free(extra.output);
        try testing.expect(extra.success);
        try testing.expectEqual(@as(u64, 809), extra.gas_used);
        try testing.expectEqualSlices(u8, exact.output, extra.output);
    }
}
