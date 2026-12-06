//! Unified Arbitrum precompile router and `Evm.setPrecompileOverrides` adapter.
//!
//! Dispatches all 8 ArbOS system precompiles:
//! - `0x64` ArbSys
//! - `0x65` ArbInfo
//! - `0x66` ArbAddressTable
//! - `0x69` ArbosTest
//! - `0x6c` ArbGasInfo
//! - `0x6d` ArbAggregator
//! - `0x6e` ArbRetryableTx
//! - `0x6f` ArbStatistics
//!
//! Plus RIP-7212 P256VERIFY (`0x100`) on ArbOS 31 Bianca and newer.

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address;
const chain_config = @import("chain_config.zig");
const op_precompiles = @import("../optimism/precompiles.zig");
const sys = @import("precompiles_sys.zig");
const ops = @import("precompiles_ops.zig");
const table = @import("precompiles_table.zig");

pub const Result = sys.Result;
pub const CallFrameInfo = sys.CallFrameInfo;
pub const HostCallbacks = sys.HostCallbacks;
pub const PrecompileContext = sys.PrecompileContext;

/// All 8 Arbitrum ArbOS precompile addresses.
pub const PRECOMPILE_ADDRESSES = [_]Address{
    chain_config.ARBSYS_ADDRESS,
    chain_config.ARBINFO_ADDRESS,
    chain_config.ARB_ADDRESS_TABLE_ADDRESS,
    chain_config.ARBOS_TEST_ADDRESS,
    chain_config.ARB_GAS_INFO_ADDRESS,
    chain_config.ARB_AGGREGATOR_ADDRESS,
    chain_config.ARB_RETRYABLE_TX_ADDRESS,
    chain_config.ARB_STATISTICS_ADDRESS,
};

/// True if `address` is one of the 8 Arbitrum ArbOS precompiles.
pub fn isArbitrumPrecompile(address: Address) bool {
    const raw = address.toU256();
    inline for (PRECOMPILE_ADDRESSES) |addr| {
        if (raw == addr.toU256()) return true;
    }
    return false;
}

/// Dispatch a call to any of the 8 Arbitrum ArbOS precompiles by address.
pub fn execute(
    address: Address,
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!Result {
    const raw = address.toU256();
    if (raw == chain_config.ARBSYS_ADDRESS.toU256()) {
        return sys.executeArbSys(ctx, allocator, input, gas_limit);
    }
    // Only ArbSys.sendTxToL1 and ArbSys.withdrawEth are payable in Arbitrum Nitro.
    // Every other ArbOS precompile rejects non-zero msg.value so ETH is never trapped.
    if (ctx.currentFrame().value > 0) return Result.fail(gas_limit);
    if (raw == chain_config.ARBINFO_ADDRESS.toU256()) {
        return sys.executeArbInfo(ctx, allocator, input, gas_limit);
    }
    if (raw == chain_config.ARB_ADDRESS_TABLE_ADDRESS.toU256()) {
        return table.executeArbAddressTable(ctx, allocator, input, gas_limit);
    }
    if (raw == chain_config.ARBOS_TEST_ADDRESS.toU256()) {
        return sys.executeArbosTest(allocator, input, gas_limit);
    }
    if (raw == chain_config.ARB_GAS_INFO_ADDRESS.toU256()) {
        return ops.executeArbGasInfo(ctx, allocator, input, gas_limit);
    }
    if (raw == chain_config.ARB_AGGREGATOR_ADDRESS.toU256()) {
        return ops.executeArbAggregator(ctx, allocator, input, gas_limit);
    }
    if (raw == chain_config.ARB_RETRYABLE_TX_ADDRESS.toU256()) {
        return ops.executeArbRetryableTx(ctx, allocator, input, gas_limit);
    }
    if (raw == chain_config.ARB_STATISTICS_ADDRESS.toU256()) {
        return sys.executeArbStatistics(ctx, allocator, input, gas_limit);
    }
    return Result.fail(gas_limit);
}

/// Build comptime static precompile overrides for an ArbOS version (RIP-7212 P256VERIFY at 0x100
/// on ArbOS 31 Bianca onward). Compatible with `EvmConfig.precompile_overrides`.
pub fn staticOverrides(
    comptime Override: type,
    comptime version: chain_config.ArbOsVersion,
) []const Override {
    if (comptime version.hasP256Verify()) {
        return op_precompiles.overrides(Override, .FJORD);
    }
    return &.{};
}

/// Build runtime precompile overrides for all 8 ArbOS precompiles wired to `ctx`.
///
/// `RuntimeOverride` matches `evm.RuntimePrecompileOverride`: fields `address: Address`,
/// `context: ?*anyopaque`, and `execute: *const fn (?*anyopaque, Allocator, []const u8, u64) anyerror!Output`.
pub fn buildRuntimeOverrides(
    comptime RuntimeOverride: type,
    ctx: *PrecompileContext,
) [PRECOMPILE_ADDRESSES.len]RuntimeOverride {
    var out: [PRECOMPILE_ADDRESSES.len]RuntimeOverride = undefined;
    inline for (PRECOMPILE_ADDRESSES, 0..) |addr, i| {
        out[i] = .{
            .address = addr,
            .context = ctx,
            .execute = &runtimeAdapter(RuntimeOverride, addr),
        };
    }
    return out;
}

fn RuntimeOutputOf(comptime RuntimeOverride: type) type {
    const exec_ptr = @typeInfo(@FieldType(RuntimeOverride, "execute")).pointer.child;
    const ret = @typeInfo(exec_ptr).@"fn".return_type.?;
    return @typeInfo(ret).error_union.payload;
}

fn runtimeAdapter(
    comptime RuntimeOverride: type,
    comptime addr: Address,
) fn (?*anyopaque, std.mem.Allocator, []const u8, u64) anyerror!RuntimeOutputOf(RuntimeOverride) {
    const Output = RuntimeOutputOf(RuntimeOverride);
    return struct {
        fn run(
            raw_ctx: ?*anyopaque,
            allocator: std.mem.Allocator,
            input: []const u8,
            gas_limit: u64,
        ) anyerror!Output {
            const ctx: *PrecompileContext = @ptrCast(@alignCast(raw_ctx orelse return error.MissingArbOsContext));
            const res = try execute(addr, ctx, allocator, input, gas_limit);
            return Output{
                .output = res.output,
                .gas_used = res.gas_used,
                .success = res.success,
            };
        }
    }.run;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const ArbOsState = @import("arbos_state.zig").ArbOsState;
const abi = @import("abi.zig");

const MockOutput = struct { output: []const u8, gas_used: u64, success: bool };
const MockRuntimeOverride = struct {
    address: Address,
    context: ?*anyopaque = null,
    execute: *const fn (?*anyopaque, std.mem.Allocator, []const u8, u64) anyerror!MockOutput,
};
const MockStaticOverride = struct {
    address: Address,
    execute: *const fn (std.mem.Allocator, []const u8, u64) anyerror!MockOutput,
};

fn noopBalance(_: ?*anyopaque, _: Address) anyerror!u256 {
    return 42;
}
fn noopCode(_: ?*anyopaque, _: std.mem.Allocator, _: Address) anyerror![]u8 {
    return &.{};
}
fn noopLog(_: ?*anyopaque, _: Address, _: []const u256, _: []const u8) anyerror!void {}
fn noopAmt(_: ?*anyopaque, _: Address, _: u256) anyerror!void {}

test "isArbitrumPrecompile identifies all 8 ArbOS addresses and rejects non-precompiles" {
    for (PRECOMPILE_ADDRESSES) |addr| {
        try testing.expect(isArbitrumPrecompile(addr));
    }
    try testing.expect(!isArbitrumPrecompile(Address.fromU256(0x01)));
    try testing.expect(!isArbitrumPrecompile(Address.fromU256(0x63)));
    try testing.expect(!isArbitrumPrecompile(Address.fromU256(0x70)));
}

test "buildRuntimeOverrides routes every precompile through RuntimePrecompileOverride adapter" {
    var arbos = ArbOsState.init(testing.allocator, chain_config.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    arbos.l2_block_number = 9001;
    var ctx = PrecompileContext{
        .arbos = &arbos,
        .host = .{
            .get_balance = noopBalance,
            .get_code = noopCode,
            .emit_log = noopLog,
            .burn_balance = noopAmt,
            .credit_balance = noopAmt,
        },
    };
    const overrides = buildRuntimeOverrides(MockRuntimeOverride, &ctx);
    try testing.expectEqual(@as(usize, 8), overrides.len);

    // ArbSys (index 0): arbBlockNumber() -> 9001.
    const blk = try overrides[0].execute(overrides[0].context, testing.allocator, &sys.SEL_ARB_BLOCK_NUMBER, 50_000);
    defer testing.allocator.free(blk.output);
    try testing.expect(blk.success);
    try testing.expectEqual(@as(u256, 9001), abi.readWord(blk.output, 0).?);

    // ArbInfo (index 1): getBalance(0x1) -> 42.
    const bal_in = try abi.encodeCall(testing.allocator, sys.SEL_GET_BALANCE, &.{1});
    defer testing.allocator.free(bal_in);
    const bal = try overrides[1].execute(overrides[1].context, testing.allocator, bal_in, 50_000);
    defer testing.allocator.free(bal.output);
    try testing.expect(bal.success);
    try testing.expectEqual(@as(u256, 42), abi.readWord(bal.output, 0).?);

    // ArbGasInfo (index 4): getMinimumGasPrice() -> 10_000_000.
    const min_g = try overrides[4].execute(overrides[4].context, testing.allocator, &ops.SEL_GET_MIN_GAS_PRICE, 50_000);
    defer testing.allocator.free(min_g.output);
    try testing.expect(min_g.success);
    try testing.expectEqual(@as(u256, 10_000_000), abi.readWord(min_g.output, 0).?);

    // Static overrides enable P256VERIFY from ArbOS 31 Bianca onward.
    try testing.expectEqual(@as(usize, 0), staticOverrides(MockStaticOverride, .arbos_20_atlas).len);
    try testing.expectEqual(@as(usize, 1), staticOverrides(MockStaticOverride, .arbos_31_bianca).len);
    try testing.expectEqual(@as(usize, 1), staticOverrides(MockStaticOverride, .arbos_40_callisto).len);
}

test "Robinhood Chain NodeInterface is reachable exclusively through Nitro RPC" {
    const rpc = chain_config.NODE_INTERFACE_RPC_ADDRESS;
    try std.testing.expectEqual(@as(u256, 0xc8), rpc.toU256());
    try std.testing.expect(!isArbitrumPrecompile(rpc));
}
