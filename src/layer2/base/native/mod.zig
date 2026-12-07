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
        error.OutOfGas, error.WriteProtection => return .{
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

test "native Denim hardening: static write halts, missing intersect is false, storage bounds revert, long revert preserved" {
    const MockHost = struct {
        slot_value: u256 = 0,
        fn host(self: *@This()) context.StatefulHost {
            return .{
                .context = self,
                .sload = sload,
                .sstore = sstore,
                .tload = tload,
                .tstore = tstore,
                .account_has_code = hasCode,
                .install_marker = installMarker,
                .emit_log = emitLog,
                .create_snapshot = createSnap,
                .revert_snapshot = revertSnap,
            };
        }
        fn sload(ptr: *anyopaque, addr: [20]u8, _: u256) anyerror!context.SlotRead {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const val: u256 = if (std.mem.eql(u8, &addr, &activation.ADDRESS)) 1 else self.slot_value;
            return .{ .value = val, .original = val, .is_cold = false };
        }
        fn sstore(_: *anyopaque, _: [20]u8, _: u256, _: u256) anyerror!void {}
        fn tload(_: *anyopaque, _: [20]u8, _: u256) anyerror!u256 {
            return 0;
        }
        fn tstore(_: *anyopaque, _: [20]u8, _: u256, _: u256) anyerror!void {}
        fn hasCode(_: *anyopaque, _: [20]u8) anyerror!context.AccountRead {
            return .{ .has_code = false, .is_cold = false };
        }
        fn installMarker(_: *anyopaque, _: [20]u8, _: []const u8) anyerror!bool {
            return false;
        }
        fn emitLog(_: *anyopaque, _: [20]u8, _: []const u256, _: []const u8) anyerror!void {}
        fn createSnap(_: *anyopaque) anyerror!context.Snapshot {
            return .{ .journal_id = 0, .db_depth = 0, .logs_len = 0, .refund = 0 };
        }
        fn revertSnap(_: *anyopaque, _: context.Snapshot) anyerror!void {}
    };
    var mock = MockHost{};
    const cfg = Config{ .spec = .DENIM };

    // 1. STATICCALL into PolicyRegistry.createPolicy must halt and consume all gas.
    var create_in: [4 + 64]u8 = @splat(0);
    create_in[0..4].* = context.keccak256("createPolicy(address,uint8)")[0..4].*;
    create_in[4 + 31] = 0x11;
    create_in[4 + 63] = 1;
    const static_out = (try execute(&cfg, .{
        .kind = .staticcall,
        .address = policy.ADDRESS,
        .caller = @splat(0x22),
        .origin = @splat(0x22),
        .value = 0,
        .is_static = true,
        .gas_limit = 100_000,
        .chain_id = 8453,
        .timestamp = 1,
        .input = &create_in,
        .allocator = testing.allocator,
        .host = mock.host(),
    })).?;
    defer if (static_out.output.len > 0) testing.allocator.free(static_out.output);
    try testing.expectEqual(context.Status.halt, static_out.status);
    try testing.expectEqual(@as(u64, 100_000), static_out.gas_used);

    // 2. Non-existent composite TYPE_INTERSECT (type=3, index=1 -> id = (3<<56)|1) must return false.
    var auth_in: [4 + 64]u8 = @splat(0);
    auth_in[0..4].* = context.keccak256("isAuthorized(uint64,address)")[0..4].*;
    const missing_intersect_id: u64 = (@as(u64, 3) << 56) | 1;
    std.mem.writeInt(u64, auth_in[4 + 24 .. 4 + 32], missing_intersect_id, .big);
    auth_in[4 + 63] = 0x33;
    const auth_out = (try execute(&cfg, .{
        .kind = .staticcall,
        .address = policy.ADDRESS,
        .caller = @splat(0x22),
        .origin = @splat(0x22),
        .value = 0,
        .is_static = true,
        .gas_limit = 100_000,
        .chain_id = 8453,
        .timestamp = 1,
        .input = &auth_in,
        .allocator = testing.allocator,
        .host = mock.host(),
    })).?;
    defer if (auth_out.output.len > 0) testing.allocator.free(auth_out.output);
    try testing.expectEqual(context.Status.success, auth_out.status);
    try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, auth_out.output[0..32], .big));

    // 3. Storage bounds (> BYTES_LENGTH_MAX and corrupt short length > 31) revert cleanly, never crash.
    var ctx = Context{
        .host = mock.host(),
        .spec = .DENIM,
        .address = @splat(0x44),
        .caller = @splat(0x22),
        .origin = @splat(0x22),
        .value = 0,
        .is_static = false,
        .gas_limit = 500_000,
        .chain_id = 8453,
        .timestamp = 1,
        .allocator = testing.allocator,
    };
    defer ctx.deinit();
    var oversized: [storage.BYTES_LENGTH_MAX + 1]u8 = @splat('a');
    try testing.expectError(error.Revert, storage.store(&ctx, 1, &oversized));
    try testing.expect(ctx.panicked());
    mock.slot_value = 64; // even low byte 64 -> short string length 32 > 31 (corrupt)
    try testing.expectError(error.Revert, storage.load(&ctx, 1));
    try testing.expect(ctx.panicked());

    // 4. Long revert payload (>256 bytes) is preserved in full without truncation.
    var long_rev: [300]u8 = @splat(0xab);
    long_rev[299] = 0xcd;
    try testing.expectEqual(error.Revert, ctx.revert(&long_rev));
    try testing.expectEqualSlices(u8, &long_rev, ctx.revertBuffer());
}
