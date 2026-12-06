//! Tempo precompile configuration and native-precompile routing.
//!
//! Mirrors `tempoxyz/tempo` `crates/precompiles/src/lib.rs`
//! (`TempoPrecompiles::base_precompiles`, `PrecompileProvider::execute`).
//! - The Ethereum precompile set is Prague before T1C: `P256VERIFY` (`0x100`) is
//!   absent and `MODEXP` (`0x05`) keeps EIP-2565 pricing even though opcodes are Osaka.
//! - From T1C the set is Osaka (`P256VERIFY` at `6900` gas, EIP-7883 `MODEXP`).
//! - Tempo native precompiles are stateful; `dispatch` routes the three this module
//!   models and reports every other active one as `error.Unmodeled`.

const std = @import("std");
const primitives = @import("voltaire");
const eth_precompiles = @import("precompiles");
const chain_spec = @import("../chain_spec.zig");
const abi = @import("abi.zig");
const fee_manager = @import("fee_manager.zig");
const hardforks = @import("hardforks.zig");
const nonce = @import("nonce.zig");
const storage = @import("storage.zig");
const system_contracts = @import("system_contracts.zig");
const tip20 = @import("tip20.zig");

pub const Address = primitives.Address;
pub const TempoSpecId = hardforks.TempoSpecId;
pub const PrecompileEntry = chain_spec.PrecompileEntry;

pub const MODEXP_ADDRESS: Address = Address.fromU256(0x05);
pub const P256_VERIFY_ADDRESS: Address = eth_precompiles.p256verify.P256VERIFY_ADDRESS;
pub const P256_GAS_EIP7951: u64 = eth_precompiles.p256verify.GAS_COST_EIP7951;

/// `MODEXP` with Prague (EIP-2565) pricing and no EIP-7823 input bound.
pub fn modexpPrague(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) eth_precompiles.PrecompileError!eth_precompiles.PrecompileResult {
    return eth_precompiles.modexp.execute(allocator, input, gas_limit, .PRAGUE);
}

/// Stateless precompile replacements for `spec` on top of the Osaka EVM.
pub fn entries(comptime spec: TempoSpecId) []const PrecompileEntry {
    if (spec.isBefore(.T1C)) {
        return &.{.{ .address = MODEXP_ADDRESS, .execute = &modexpPrague }};
    }
    return &.{};
}

/// Built-in Osaka precompiles that do not exist under `spec`.
pub fn disabledPrecompiles(comptime spec: TempoSpecId) []const Address {
    if (spec.isBefore(.T1C)) return &.{P256_VERIFY_ADDRESS};
    return &.{};
}

/// How a call reached the precompile address.
pub const CallKind = enum { call, staticcall, delegatecall, callcode };

/// Run the Tempo native precompile at `address`, or return false when `address` is
/// not one. Delegate-style calls revert with `DelegateCallNotAllowed()` before any
/// gas is charged. The result is in `ctx`; failures are `storage.Error` values.
pub fn dispatch(
    ctx: *storage.Ctx,
    kind: CallKind,
    address: Address,
    caller: Address,
    input: []const u8,
) anyerror!bool {
    if (!system_contracts.isTempoPrecompile(address, ctx.spec)) return false;
    if (kind == .delegatecall or kind == .callcode) return ctx.revert(abi.DelegateCallNotAllowed);
    if (system_contracts.isTip20(address)) {
        try tip20.call(ctx, address, caller, input);
    } else if (address.equals(system_contracts.TIP_FEE_MANAGER)) {
        try fee_manager.call(ctx, caller, input);
    } else if (address.equals(system_contracts.NONCE_MANAGER)) {
        try nonce.call(ctx, input);
    } else {
        return error.Unmodeled;
    }
    return true;
}

const testing = std.testing;
const MemState = @import("mem_state_test.zig").MemState;

test "Tempo precompile set is Prague before T1C and Osaka after" {
    try testing.expectEqual(@as(usize, 1), entries(.T0).len);
    try testing.expect(entries(.T0)[0].address.equals(MODEXP_ADDRESS));
    try testing.expectEqual(@as(usize, 1), entries(.T1B).len);
    try testing.expectEqual(@as(usize, 0), entries(.T1C).len);
    try testing.expectEqual(@as(usize, 1), disabledPrecompiles(.T0).len);
    try testing.expect(disabledPrecompiles(.T0)[0].equals(P256_VERIFY_ADDRESS));
    try testing.expectEqual(@as(usize, 0), disabledPrecompiles(.T2).len);
    try testing.expectEqual(@as(u64, 6_900), P256_GAS_EIP7951);

    // base = 3, exp = 2, mod = 5 -> 4. EIP-2565 minimum is 200 gas; EIP-7883 raises it to 500.
    var input: [99]u8 = @splat(0);
    input[31] = 1;
    input[63] = 1;
    input[95] = 1;
    input[96] = 3;
    input[97] = 2;
    input[98] = 5;
    const result = try modexpPrague(testing.allocator, &input, 10_000);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 200), result.gas_used);
    try testing.expectEqualSlices(u8, &.{4}, result.output);
}

test "dispatch routes modeled precompiles and refuses unmodeled or delegated ones" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    var ctx = storage.Ctx{ .state = mem.state(), .gas_left = 1_000_000 };
    const caller = Address.fromU256(0xA11CE);

    try testing.expect(!try dispatch(&ctx, .call, Address.fromU256(0xC0DE), caller, &.{}));
    try testing.expect(!try dispatch(&ctx, .call, P256_VERIFY_ADDRESS, caller, &.{}));
    try testing.expect(try dispatch(&ctx, .staticcall, system_contracts.TIP_FEE_MANAGER, caller, &abi.fee_manager.m));
    try testing.expectEqual(@as(u8, 0xf2), ctx.output()[31]);
    try testing.expectEqual(@as(u8, 0x26), ctx.output()[30]);
    try testing.expectError(
        error.Unmodeled,
        dispatch(&ctx, .call, system_contracts.STABLECOIN_DEX, caller, &.{ 1, 2, 3, 4 }),
    );
    try testing.expectError(
        error.Revert,
        dispatch(&ctx, .delegatecall, system_contracts.PATH_USD, caller, &abi.tip20.decimals),
    );
    try testing.expectEqualSlices(u8, &abi.DelegateCallNotAllowed, ctx.revertData());
    // Not yet active at T0: an ordinary (empty) account.
    try testing.expect(!try dispatch(&ctx, .call, system_contracts.SIGNATURE_VERIFIER, caller, &.{}));
    // An uninitialized TIP-20 address is still a precompile.
    try testing.expectError(error.Revert, dispatch(
        &ctx,
        .call,
        system_contracts.tip20Address(5),
        caller,
        &abi.tip20.decimals,
    ));
    try testing.expectEqualSlices(u8, &abi.tip20.Uninitialized, ctx.revertData());
}
