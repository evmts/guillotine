//! ActivationRegistry (Beryl+), the feature gate for Base native precompiles.
//! Mirrors base/base `crates/common/precompiles/src/activation` and needlefish
//! `src/execution/evm/native_activation.zig`.

const std = @import("std");
const ctx_mod = @import("context.zig");
const abi = @import("abi.zig");
const Context = ctx_mod.Context;
const Error = ctx_mod.Error;

fn hex20(comptime text: *const [40]u8) [20]u8 {
    var out: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch @compileError("invalid hex20");
    return out;
}

fn hex32(comptime text: *const [64]u8) [32]u8 {
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch @compileError("invalid hex32");
    return out;
}

pub const ADDRESS = hex20("8453000000000000000000000000000000000001");
pub const ROOT: u256 = 0x43ee1bbe25e988521cccd8b2c8fbd38c8287ebff8e074e825a70dfd3885cce00;
const ADMIN_SLOT: u256 = ROOT + 1;
const ZERO_ADDRESS: [20]u8 = @splat(0);

pub const FEATURE_POLICY_REGISTRY: u256 = 0xb582ebae03f16fee49a6763f78df482fb11ae73f103ed0d330bbe556aa90a43f;
pub const FEATURE_B20_STABLECOIN: u256 = 0xecfa0def2c10020caaf65e6155aa69c84b24892aaef76eeac52e0e2b3a0b8601;
pub const FEATURE_B20_ASSET: u256 = 0xcdcc772fe4cbdb1029f822861176d09e646db96723d4c1e82ddfdeb8163ef54c;

pub const SELECTOR_IS_ACTIVATED = [4]u8{ 0xba, 0x87, 0xaf, 0x80 };
pub const SELECTOR_CHECK_ACTIVATED = [4]u8{ 0xde, 0x5b, 0xfd, 0x9b };
pub const SELECTOR_ADMIN = [4]u8{ 0xf8, 0x51, 0xa4, 0x40 };
pub const SELECTOR_SET_ADMIN = [4]u8{ 0x70, 0x4b, 0x6c, 0x02 };
pub const SELECTOR_ACTIVATE = [4]u8{ 0x59, 0xdb, 0x6e, 0x85 };
pub const SELECTOR_DEACTIVATE = [4]u8{ 0x22, 0xee, 0xe8, 0x4c };

pub const ERROR_UNAUTHORIZED = [4]u8{ 0x8e, 0x4a, 0x23, 0xd6 };
pub const ERROR_ALREADY_ACTIVATED = [4]u8{ 0x86, 0x6b, 0x00, 0x41 };
pub const ERROR_FEATURE_NOT_ACTIVATED = [4]u8{ 0xb9, 0xb2, 0xa4, 0x25 };
pub const ERROR_STATIC_CALL_NOT_ALLOWED = [4]u8{ 0xbe, 0xab, 0xa5, 0xb7 };
pub const ERROR_ADMIN_STORAGE_NOT_ENABLED = [4]u8{ 0xec, 0xcf, 0x51, 0x25 };
pub const ERROR_ZERO_ADMIN_ADDRESS = [4]u8{ 0x3e, 0xf3, 0x9b, 0x81 };

pub const EVENT_FEATURE_ACTIVATED = hex32("8c7a0ecdbb8d96e867e43ec1aef80027976ee493c18bef399fa799ed19752451");
pub const EVENT_FEATURE_DEACTIVATED = hex32("15bf65a782c3258c63268ba9d7aed710cf9f9315d3687d9a4632ccdad7926c84");
pub const EVENT_ADMIN_CHANGED = hex32("4eb572e99196bed0270fbd5b17a948e19c3f50a97838cb0d2a75a823ff8e6c50");

fn isZero(account: [20]u8) bool {
    return std.mem.eql(u8, &account, &ZERO_ADDRESS);
}

fn addressFromU160(value: u160) [20]u8 {
    var result: [20]u8 = undefined;
    std.mem.writeInt(u160, &result, value, .big);
    return result;
}

pub fn featureSlot(feature: [32]u8) u256 {
    return ctx_mod.mappingSlot(feature, ROOT);
}

pub fn dispatch(context: *Context, input: []const u8) Error![]const u8 {
    if (context.isCobalt() and context.value != 0) {
        return context.revertSelector(ctx_mod.SELECTOR_NON_PAYABLE);
    }
    try context.chargeCalldata(input);
    const selector = ctx_mod.selectorOf(input);
    const eql = std.mem.eql;
    if (!context.isCobalt() and eql(u8, &selector, &SELECTOR_SET_ADMIN)) {
        return context.revertSelector(selector);
    }
    if (eql(u8, &selector, &SELECTOR_ADMIN)) {
        return context.writeWord(ctx_mod.addressWord(try admin(context)));
    }
    if (eql(u8, &selector, &SELECTOR_SET_ADMIN)) {
        const kinds = [_]abi.Kind{.address};
        const word = ctx_mod.argument(input, 0) orelse
            return context.revertDecode(selector, "(address)", .overrun, input[4..], &kinds);
        const new_admin = ctx_mod.argumentAddress(word) orelse
            return context.revertDecode(selector, "(address)", .type_check, input[4..], &kinds);
        try setAdmin(context, new_admin);
        return context.out[0..0];
    }
    const is_known = eql(u8, &selector, &SELECTOR_IS_ACTIVATED) or
        eql(u8, &selector, &SELECTOR_CHECK_ACTIVATED) or
        eql(u8, &selector, &SELECTOR_ACTIVATE) or
        eql(u8, &selector, &SELECTOR_DEACTIVATE);
    if (!is_known) return context.revertSelector(selector);
    const feature = (ctx_mod.argument(input, 0) orelse
        return context.revertDecode(selector, "(bytes32)", .overrun, input[4..], &.{.bytes32})).*;
    if (eql(u8, &selector, &SELECTOR_ACTIVATE)) return setActivated(context, feature, true);
    if (eql(u8, &selector, &SELECTOR_DEACTIVATE)) return setActivated(context, feature, false);
    const activated = try context.sload(featureSlot(feature)) != 0;
    if (eql(u8, &selector, &SELECTOR_IS_ACTIVATED)) {
        return context.writeWord(ctx_mod.u256Word(@intFromBool(activated)));
    }
    if (!activated) return context.revertWord(ERROR_FEATURE_NOT_ACTIVATED, feature);
    return context.out[0..0];
}

fn admin(context: *Context) Error![20]u8 {
    if (context.isCobalt()) {
        const stored: u160 = @truncate(try context.sload(ADMIN_SLOT));
        if (stored != 0) return addressFromU160(stored);
    }
    return context.activation_admin orelse ZERO_ADDRESS;
}

fn requireAdminCaller(context: *Context) Error![20]u8 {
    const caller = context.caller;
    const unauthorized = ctx_mod.addressWord(caller);
    if (isZero(caller)) return context.revertWord(ERROR_UNAUTHORIZED, unauthorized);
    const current = try admin(context);
    if (isZero(current) or !std.mem.eql(u8, &current, &caller)) {
        return context.revertWord(ERROR_UNAUTHORIZED, unauthorized);
    }
    return caller;
}

fn setActivated(context: *Context, feature: [32]u8, activated: bool) Error![]const u8 {
    if (context.is_static) return context.revertSelector(ERROR_STATIC_CALL_NOT_ALLOWED);
    const caller = try requireAdminCaller(context);
    const slot = featureSlot(feature);
    const current = try context.sload(slot) != 0;
    if (activated and current) return context.revertWord(ERROR_ALREADY_ACTIVATED, feature);
    if (!activated and !current) return context.revertWord(ERROR_FEATURE_NOT_ACTIVATED, feature);
    const topics = [3][32]u8{
        if (activated) EVENT_FEATURE_ACTIVATED else EVENT_FEATURE_DEACTIVATED,
        feature,
        ctx_mod.addressWord(caller),
    };
    if (activated) try context.installMarker();
    try context.sstore(slot, @intFromBool(activated));
    try context.emit(&topics, &.{});
    return context.out[0..0];
}

fn setAdmin(context: *Context, new_admin: [20]u8) Error!void {
    if (context.is_static) return context.revertSelector(ERROR_STATIC_CALL_NOT_ALLOWED);
    if (isZero(new_admin)) return context.revertSelector(ERROR_ZERO_ADMIN_ADDRESS);
    const caller = try requireAdminCaller(context);
    try context.installMarker();
    try context.sstore(ADMIN_SLOT, std.mem.readInt(u160, &new_admin, .big));
    const caller_word = ctx_mod.addressWord(caller);
    const topics = [4][32]u8{
        EVENT_ADMIN_CHANGED,
        caller_word,
        ctx_mod.addressWord(new_admin),
        caller_word,
    };
    try context.emit(&topics, &.{});
}

const testing = std.testing;

test "activation: selectors, events, and ERC-7201 root match their definitions" {
    const checks = .{
        .{ "isActivated(bytes32)", &SELECTOR_IS_ACTIVATED },
        .{ "checkActivated(bytes32)", &SELECTOR_CHECK_ACTIVATED },
        .{ "admin()", &SELECTOR_ADMIN },
        .{ "setAdmin(address)", &SELECTOR_SET_ADMIN },
        .{ "activate(bytes32)", &SELECTOR_ACTIVATE },
        .{ "deactivate(bytes32)", &SELECTOR_DEACTIVATE },
        .{ "Unauthorized(address)", &ERROR_UNAUTHORIZED },
        .{ "AlreadyActivated(bytes32)", &ERROR_ALREADY_ACTIVATED },
        .{ "FeatureNotActivated(bytes32)", &ERROR_FEATURE_NOT_ACTIVATED },
        .{ "StaticCallNotAllowed()", &ERROR_STATIC_CALL_NOT_ALLOWED },
        .{ "ZeroAdminAddress()", &ERROR_ZERO_ADMIN_ADDRESS },
        .{ "FeatureActivated(bytes32,address)", &EVENT_FEATURE_ACTIVATED },
        .{ "FeatureDeactivated(bytes32,address)", &EVENT_FEATURE_DEACTIVATED },
        .{ "AdminChanged(address,address,address)", &EVENT_ADMIN_CHANGED },
    };
    inline for (checks) |check| {
        const expected: []const u8 = check[1];
        try testing.expectEqualSlices(u8, ctx_mod.keccak256(check[0])[0..expected.len], expected);
    }
    const id = std.mem.readInt(u256, &ctx_mod.keccak256("base.activation_registry"), .big);
    const outer = ctx_mod.keccak256(&ctx_mod.u256Word(id - 1));
    try testing.expectEqual(ROOT, std.mem.readInt(u256, &outer, .big) & ~@as(u256, 0xff));
}
