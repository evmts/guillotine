//! Base native stateful precompiles router (Beryl, Cobalt, Denim).
//!
//! Dispatches calls to Base's native precompiles via `Evm.setStatefulPrecompileDispatcher`:
//! - Beryl+:  ActivationRegistry (0x8453..01), PolicyRegistry (0x8453..02),
//!            B20Factory (0xB20F00..00), B20 Asset & Stablecoin tokens (0xB2..).
//! - Cobalt+: TxContext (0x8130..aa02), NonceManager (0x8130..aa01),
//!            PolicyRegistry V2 (composite), B20 V2 (seize & UI multiplier).
//! - Denim+:  PolicyRegistry V3 (inverted IDs), B20 V3 (receiver & executor rules).

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address;
const OpSpecId = @import("../../optimism/spec.zig").OpSpecId;

pub const abi = @import("abi.zig");
pub const context = @import("context.zig");
pub const storage = @import("storage.zig");
pub const activation = @import("activation.zig");
pub const policy = @import("policy.zig");
pub const tx_context = @import("tx_context.zig");
pub const b20_core = @import("b20_core.zig");
pub const b20_factory = @import("b20_factory.zig");
pub const b20_token = @import("b20_token.zig");

const Context = context.Context;
const Error = context.Error;
const NativeFn = *const fn (*Context, []const u8) Error![]const u8;

/// Runtime configuration for Base native precompile dispatch.
pub const Config = struct {
    spec: OpSpecId,
    activation_admin: ?[20]u8 = null,
};

/// Singleton native precompile addresses warmed at transaction start (EIP-2929).
pub fn warmAddresses(spec: OpSpecId) []const Address {
    if (spec.isBefore(.BERYL)) return &.{};
    const beryl_list = [_]Address{
        .{ .bytes = activation.ADDRESS },
        .{ .bytes = policy.ADDRESS },
        .{ .bytes = b20_factory.ADDRESS },
    };
    if (spec.isBefore(.COBALT)) return &beryl_list;
    const cobalt_list = [_]Address{
        .{ .bytes = activation.ADDRESS },
        .{ .bytes = policy.ADDRESS },
        .{ .bytes = b20_factory.ADDRESS },
        .{ .bytes = tx_context.NONCE_MANAGER_ADDRESS },
        .{ .bytes = tx_context.TX_CONTEXT_ADDRESS },
    };
    return &cobalt_list;
}

/// Look up the native precompile handler for `address` under `spec`, or null if ordinary code.
pub fn lookup(spec: OpSpecId, address: [20]u8) ?NativeFn {
    if (spec.isBefore(.BERYL)) return null;
    if (std.mem.eql(u8, &address, &activation.ADDRESS)) return activation.dispatch;
    if (std.mem.eql(u8, &address, &policy.ADDRESS)) return policy.dispatch;
    if (std.mem.eql(u8, &address, &b20_factory.ADDRESS)) return b20_factory.dispatch;
    if (context.b20Variant(address) != null) return b20_token.dispatch;
    if (spec.isBefore(.COBALT)) return null;
    if (std.mem.eql(u8, &address, &tx_context.TX_CONTEXT_ADDRESS)) return tx_context.dispatchTxContext;
    if (std.mem.eql(u8, &address, &tx_context.NONCE_MANAGER_ADDRESS)) return tx_context.dispatchNonceManager;
    return null;
}

/// Execute a Base native precompile call, returning null if `call.address` is not one.
pub fn execute(cfg: *const Config, call: context.Call) anyerror!?context.Output {
    const handler = lookup(cfg.spec, call.address) orelse return null;
    const is_direct = call.kind == .call or call.kind == .staticcall;
    if (!is_direct) {
        const ret = try call.allocator.dupe(u8, &context.SELECTOR_DELEGATE_CALL_NOT_ALLOWED);
        return .{
            .status = .revert,
            .gas_used = 0,
            .refund = 0,
            .output = ret,
        };
    }
    var native_ctx = Context{
        .host = call.host,
        .spec = cfg.spec,
        .activation_admin = cfg.activation_admin,
        .address = call.address,
        .caller = call.caller,
        .origin = call.origin,
        .value = call.value,
        .is_static = call.is_static,
        .gas_limit = call.gas_limit,
        .chain_id = call.chain_id,
        .timestamp = call.timestamp,
        .allocator = call.allocator,
    };
    defer native_ctx.deinit();
    const output = handler(&native_ctx, call.input) catch |err| switch (err) {
        error.OutOfGas => return .{
            .status = .halt,
            .gas_used = call.gas_limit,
            .refund = 0,
            .output = &.{},
        },
        error.Revert => {
            const rev = native_ctx.revertBuffer();
            const ret = if (rev.len > 0) try call.allocator.dupe(u8, rev) else &.{};
            return .{
                .status = .revert,
                .gas_used = native_ctx.gas_used,
                .refund = 0,
                .output = ret,
            };
        },
        else => |fatal| return fatal,
    };
    const ret = if (output.len > 0) try call.allocator.dupe(u8, output) else &.{};
    return .{
        .status = .success,
        .gas_used = native_ctx.gas_used,
        .refund = native_ctx.refund,
        .output = ret,
    };
}

const testing = std.testing;

test "native router: warmAddresses and lookup gate by Beryl and Cobalt" {
    try testing.expectEqual(@as(usize, 0), warmAddresses(.AZUL).len);
    try testing.expectEqual(@as(usize, 3), warmAddresses(.BERYL).len);
    try testing.expectEqual(@as(usize, 5), warmAddresses(.COBALT).len);
    try testing.expectEqual(@as(usize, 5), warmAddresses(.DENIM).len);
    try testing.expect(lookup(.AZUL, activation.ADDRESS) == null);
    try testing.expect(lookup(.BERYL, activation.ADDRESS) != null);
    try testing.expect(lookup(.BERYL, tx_context.TX_CONTEXT_ADDRESS) == null);
    try testing.expect(lookup(.COBALT, tx_context.TX_CONTEXT_ADDRESS) != null);
    try testing.expect(lookup(.DENIM, tx_context.NONCE_MANAGER_ADDRESS) != null);
}
