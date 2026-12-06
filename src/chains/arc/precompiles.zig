//! Arc precompile set: Ethereum Osaka precompiles plus the stateful `0x1800...` family.
//!
//! Mirrors `circlefin/arc-node` v0.9.0 `crates/precompiles/src/precompile_provider.rs`.
//! The base set is revm's full Osaka set (`0x01`..`0x11` and P256VERIFY `0x100`). Arc
//! rejects blob transactions but does not remove the KZG point evaluation precompile
//! (`0x0A`), so nothing is disabled here.
//!
//! The three precompiles behind native USDC and the fee market are executed by this
//! package. CallFrom, SLH-DSA and Ed25519 are not: `execute` returns
//! `error.ArcPrecompileNotModeled` for them once active, which fails the transaction
//! loudly instead of running the genesis placeholder code.

const std = @import("std");
const primitives = @import("voltaire");
const hardforks = @import("hardforks.zig");
const native_coin_authority = @import("native_coin_authority.zig");
const native_coin_control = @import("native_coin_control.zig");
const precompile_state = @import("precompile_state.zig");
const system_accounting = @import("system_accounting.zig");
const system_contracts = @import("system_contracts.zig");

pub const Address = primitives.Address;
pub const ArcSpecId = hardforks.ArcSpecId;
pub const State = precompile_state.State;
pub const CallInfo = precompile_state.CallInfo;
pub const Outcome = precompile_state.Outcome;

pub const KZG_POINT_EVAL_ADDRESS: Address = Address.fromU256(0x0A);
pub const P256_VERIFY_ADDRESS: Address = Address.fromU256(0x100);

pub const Kind = enum {
    native_coin_authority,
    native_coin_control,
    system_accounting,
    call_from,
    pq_verify,
    ed25519_verify,

    /// True when this package executes the precompile.
    pub fn isModeled(self: Kind) bool {
        return switch (self) {
            .native_coin_authority, .native_coin_control, .system_accounting => true,
            .call_from, .pq_verify, .ed25519_verify => false,
        };
    }
};

/// The Arc precompile registered at `address` under `spec`, or null.
pub fn lookup(spec: ArcSpecId, address: Address) ?Kind {
    if (!system_contracts.isArcPrecompileRange(address)) return null;
    return switch (address.bytes[19]) {
        0x00 => .native_coin_authority,
        0x01 => .native_coin_control,
        0x02 => .system_accounting,
        0x03 => if (spec.callFromActive()) .call_from else null,
        0x04 => .pq_verify,
        0x06 => if (spec.ed25519Active()) .ed25519_verify else null,
        else => null,
    };
}

/// Run the Arc precompile at `address`. Null when `address` is not an Arc precompile
/// under `spec`: the account's own code runs instead.
pub fn execute(spec: ArcSpecId, state: State, address: Address, call: CallInfo) anyerror!?Outcome {
    const kind = lookup(spec, address) orelse return null;
    var run = precompile_state.Run{ .state = state, .spec = spec, .call = call };
    return switch (kind) {
        .native_coin_authority => try native_coin_authority.execute(&run),
        .native_coin_control => try native_coin_control.execute(&run),
        .system_accounting => try system_accounting.execute(&run),
        .call_from, .pq_verify, .ed25519_verify => error.ArcPrecompileNotModeled,
    };
}

/// Built-in Ethereum precompiles suppressed on Arc: none.
pub fn disabledPrecompiles(_: ArcSpecId) []const Address {
    return &.{};
}

/// Addresses warm at the start of every transaction beyond the Ethereum precompiles.
/// `validate_against_state_and_deduct_caller` loads NativeCoinControl before the
/// blocklist check. The other `0x1800...` precompiles are resolved by a lookup function,
/// not listed in revm's warm set, and start cold.
pub fn warmAddresses(_: ArcSpecId) []const Address {
    return &.{system_contracts.NATIVE_COIN_CONTROL};
}

const testing = std.testing;
const mock = @import("precompile_mock.zig");

test "Arc precompile lookup follows the hardfork gates" {
    try testing.expectEqual(Kind.native_coin_authority, lookup(.ZERO6, system_contracts.NATIVE_COIN_AUTHORITY).?);
    try testing.expectEqual(Kind.native_coin_control, lookup(.ZERO6, system_contracts.NATIVE_COIN_CONTROL).?);
    try testing.expectEqual(Kind.system_accounting, lookup(.ZERO6, system_contracts.SYSTEM_ACCOUNTING).?);
    try testing.expectEqual(Kind.pq_verify, lookup(.ZERO6, system_contracts.PQ_VERIFY).?);
    try testing.expect(lookup(.ZERO6, system_contracts.CALL_FROM) == null);
    try testing.expectEqual(Kind.call_from, lookup(.ZERO7, system_contracts.CALL_FROM).?);
    try testing.expect(lookup(.ZERO8, system_contracts.ED25519_VERIFY) == null);
    try testing.expectEqual(Kind.ed25519_verify, lookup(.ZERO9, system_contracts.ED25519_VERIFY).?);
    // 0x1800...05 and the rest of the placeholder range are plain accounts.
    try testing.expect(lookup(.ZERO9, Address.fromU256(system_contracts.NATIVE_COIN_AUTHORITY.toU256() + 5)) == null);
    try testing.expect(lookup(.ZERO9, system_contracts.NATIVE_FIAT_TOKEN) == null);
    try testing.expect(lookup(.ZERO9, KZG_POINT_EVAL_ADDRESS) == null);
    try testing.expect(Kind.system_accounting.isModeled());
    try testing.expect(!Kind.pq_verify.isModeled());

    try testing.expectEqual(@as(usize, 0), disabledPrecompiles(.ZERO8).len);
    try testing.expectEqual(@as(usize, 1), warmAddresses(.ZERO8).len);
    try testing.expect(warmAddresses(.ZERO8)[0].equals(system_contracts.NATIVE_COIN_CONTROL));
}

test "Arc precompile execute routes modeled precompiles and refuses unmodeled ones" {
    var world = mock.World{};
    world.setSlot(system_contracts.NATIVE_COIN_AUTHORITY, system_contracts.TOTAL_SUPPLY_SLOT, 77);
    const call = CallInfo{
        .caller = Address.fromU256(0xCAFE),
        .is_static = true,
        .is_delegate = false,
        .gas_limit = 10_000,
        .input = &native_coin_authority.TOTAL_SUPPLY_SELECTOR,
    };
    const supply = (try execute(.ZERO8, world.state(), system_contracts.NATIVE_COIN_AUTHORITY, call)).?;
    try testing.expectEqual(@as(u256, 77), std.mem.readInt(u256, supply.output()[0..32], .big));

    try testing.expect((try execute(.ZERO8, world.state(), Address.fromU256(0xCAFE), call)) == null);
    try testing.expect((try execute(.ZERO6, world.state(), system_contracts.CALL_FROM, call)) == null);
    try testing.expectError(
        error.ArcPrecompileNotModeled,
        execute(.ZERO7, world.state(), system_contracts.CALL_FROM, call),
    );
    try testing.expectError(
        error.ArcPrecompileNotModeled,
        execute(.ZERO8, world.state(), system_contracts.PQ_VERIFY, call),
    );
    try testing.expectError(
        error.ArcPrecompileNotModeled,
        execute(.ZERO9, world.state(), system_contracts.ED25519_VERIFY, call),
    );
}
