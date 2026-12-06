//! B-20 token factory (Beryl+) at 0xB20F00..00: deterministic token addresses,
//! creation with privileged init calls, and B-20 address queries.
//! Mirrors base/base `crates/common/precompiles/src/b20_factory` and needlefish
//! `src/execution/evm/native_b20_factory.zig`.

const std = @import("std");
const ctx_mod = @import("context.zig");
const abi = @import("abi.zig");
const activation = @import("activation.zig");
const b20 = @import("b20_core.zig");
const token_mod = @import("b20_token.zig");
const storage = @import("storage.zig");
const Context = ctx_mod.Context;
const Error = ctx_mod.Error;
const Arguments = abi.Arguments;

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

const word = ctx_mod.u256Word;
const addressWord = ctx_mod.addressWord;

pub const ADDRESS = hex20("b20f000000000000000000000000000000000000");
const VARIANT_MAX: u8 = @backingInt(ctx_mod.B20Variant.stablecoin);
const PARAMS_VERSION: u8 = 1;
const ADDRESS_HASH_GAS: u64 = 42;

const ERROR_TOKEN_ALREADY_EXISTS = [4]u8{ 0x15, 0xef, 0x3a, 0x57 };
const ERROR_UNSUPPORTED_VERSION = [4]u8{ 0xc0, 0xd8, 0xb4, 0xe0 };
const ERROR_INVALID_DECIMALS = [4]u8{ 0xca, 0x95, 0x03, 0x91 };
const ERROR_INIT_CALL_FAILED = [4]u8{ 0x4e, 0xae, 0x08, 0x60 };
const ERROR_MISSING_REQUIRED_FIELD = [4]u8{ 0x4a, 0x43, 0xae, 0x87 };
const ERROR_INVALID_CURRENCY = [4]u8{ 0x99, 0x7c, 0x1d, 0xe8 };
const EVENT_B20_CREATED = hex32("fd9bf2730513a1709722ff379a0844dfd8f997d600693c2bcc659e188bbdba0d");

pub const Tag = enum { create_b20, get_b20_address, is_b20, is_b20_initialized };

const Function = struct {
    tag: Tag,
    selector: [4]u8,
    parameters: []const u8,
    kinds: []const abi.Kind,
};

pub const FUNCTIONS = [_]Function{
    .{
        .tag = .create_b20,
        .selector = .{ 0x62, 0x97, 0x5e, 0x6a },
        .parameters = "(uint8,bytes32,bytes,bytes[])",
        .kinds = &.{ .enumeration, .bytes32, .bytes, .bytes_array },
    },
    .{
        .tag = .get_b20_address,
        .selector = .{ 0x8c, 0x30, 0x26, 0x0f },
        .parameters = "(uint8,address,bytes32)",
        .kinds = &.{ .enumeration, .address, .bytes32 },
    },
    .{ .tag = .is_b20, .selector = .{ 0xfa, 0x19, 0xb9, 0x27 }, .parameters = "(address)", .kinds = &.{.address} },
    .{
        .tag = .is_b20_initialized,
        .selector = .{ 0x6a, 0x45, 0xba, 0x98 },
        .parameters = "(address)",
        .kinds = &.{.address},
    },
};

pub fn selectorOf(tag: Tag) [4]u8 {
    return FUNCTIONS[@backingInt(tag)].selector;
}

pub fn dispatch(context: *Context, input: []const u8) Error![]const u8 {
    if (context.value != 0) return context.revertSelector(ctx_mod.SELECTOR_NON_PAYABLE);
    try context.chargeCalldata(input);
    const selector = ctx_mod.selectorOf(input);
    const function = for (&FUNCTIONS) |*f| {
        if (std.mem.eql(u8, &f.selector, &selector)) break f;
    } else return context.revertUnknown(selector);
    if (input.len < 4 + 32) return context.revertDecode(selector, "IB20FactoryCalls", .short, input, &.{});
    var failure: ctx_mod.DecodeFailure = .overrun;
    const args = abi.decodeArguments(input[4..], function.kinds, VARIANT_MAX, &failure) orelse
        return context.revertDecode(selector, function.parameters, failure, input[4..], function.kinds);
    switch (function.tag) {
        .create_b20 => return context.writeWord(addressWord(try create(context, &args))),
        .get_b20_address => {
            try context.charge(ADDRESS_HASH_GAS);
            const variant: ctx_mod.B20Variant = @fromBackingInt(@intCast(args.small(0)));
            return context.writeWord(addressWord(tokenAddress(variant, args.address(1), args.words[2])));
        },
        .is_b20 => return context.writeWord(word(@intFromBool(prefixed(args.address(0))))),
        .is_b20_initialized => {
            const token = args.address(0);
            const initialized = prefixed(token) and try context.accountHasCode(token);
            return context.writeWord(word(@intFromBool(initialized)));
        },
    }
}

fn prefixed(account: [20]u8) bool {
    if (account[0] != 0xb2) return false;
    for (account[1..10]) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

pub fn tokenAddress(variant: ctx_mod.B20Variant, creator: [20]u8, salt: *const [32]u8) [20]u8 {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    hasher.update(&addressWord(creator));
    hasher.update(salt);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    var token: [20]u8 = @splat(0);
    token[0] = 0xb2;
    token[10] = @backingInt(variant);
    token[11..20].* = digest[0..9].*;
    return token;
}

const Params = struct {
    variant: ctx_mod.B20Variant,
    version: u8,
    name: []const u8,
    symbol: []const u8,
    initial_admin: [20]u8,
    decimals: u8,
    currency: []const u8,
};

fn decodeParams(context: *Context, variant: ctx_mod.B20Variant, params: []const u8) Error!Params {
    const selector = selectorOf(.create_b20);
    const name = switch (variant) {
        .asset => "B20AssetCreateParams",
        .stablecoin => "B20StablecoinCreateParams",
    };
    const last: abi.Kind = if (variant == .asset) .uint8 else .string;
    const kinds = [_]abi.Kind{ .uint8, .string, .string, .address, last };
    var failure: ctx_mod.DecodeFailure = .overrun;
    if (params.len < 32) return context.revertDecode(selector, name, failure, params, &kinds);
    const head = params[0..32];
    const offset = for (head[0..24]) |byte| {
        if (byte != 0) return context.revertDecode(selector, name, .{ .offset = head.* }, params, &kinds);
    } else std.mem.readInt(u64, head[24..32], .big);
    if (offset > params.len) return context.revertDecode(selector, name, failure, params, &kinds);
    const tuple = params[@intCast(offset)..];
    const args = abi.decodeArguments(tuple, &kinds, 0, &failure) orelse
        return context.revertDecode(selector, name, failure, tuple, &kinds);
    const is_asset = variant == .asset;
    return .{
        .variant = variant,
        .version = args.small(0),
        .name = args.bytes(1),
        .symbol = args.bytes(2),
        .initial_admin = args.address(3),
        .decimals = if (is_asset) args.small(4) else token_mod.DECIMALS_MIN,
        .currency = if (is_asset) &.{} else args.bytes(4),
    };
}

fn ensureActivated(context: *Context, feature: u256) Error!void {
    if (try context.sloadAt(activation.ADDRESS, activation.featureSlot(word(feature))) != 0) return;
    return context.revertWord(activation.ERROR_FEATURE_NOT_ACTIVATED, word(feature));
}

fn create(context: *Context, args: *const Arguments) Error![20]u8 {
    try context.charge(ADDRESS_HASH_GAS);
    const variant: ctx_mod.B20Variant = @fromBackingInt(@intCast(args.small(0)));
    const feature = switch (variant) {
        .asset => activation.FEATURE_B20_ASSET,
        .stablecoin => activation.FEATURE_B20_STABLECOIN,
    };
    try ensureActivated(context, feature);
    const params = try decodeParams(context, variant, args.bytes(2));
    if (params.version != PARAMS_VERSION) {
        return b20.revertWords(
            context,
            ERROR_UNSUPPORTED_VERSION,
            &.{ word(params.version), word(@backingInt(variant)) },
        );
    }
    if (params.decimals < token_mod.DECIMALS_MIN or params.decimals > token_mod.DECIMALS_MAX) {
        return context.revertWord(ERROR_INVALID_DECIMALS, word(params.decimals));
    }
    const token = tokenAddress(variant, context.caller, args.words[1]);
    if (try context.accountHasCode(token)) return context.revertWord(ERROR_TOKEN_ALREADY_EXISTS, addressWord(token));
    try context.installMarkerAt(token);
    try initialize(context, token, &params);
    try emitCreated(context, token, variant, &params);
    try runInitCalls(context, token, &params, args);
    return token;
}

const TokenScope = struct {
    address: [20]u8,
    caller: [20]u8,

    fn enter(context: *Context, token: [20]u8) TokenScope {
        const saved = TokenScope{ .address = context.address, .caller = context.caller };
        context.address = token;
        context.caller = ADDRESS;
        return saved;
    }

    fn leave(saved: TokenScope, context: *Context) void {
        context.address = saved.address;
        context.caller = saved.caller;
    }
};

fn initialize(context: *Context, token: [20]u8, params: *const Params) Error!void {
    const scope = TokenScope.enter(context, token);
    defer scope.leave(context);
    if (params.variant == .stablecoin) try validateCurrency(context, params.currency);
    try storage.store(context, b20.SLOT_NAME, params.name);
    try storage.store(context, b20.SLOT_SYMBOL, params.symbol);
    try context.sstore(b20.SLOT_SUPPLY_CAP, b20.SUPPLY_CAP_MAX);
    if (params.variant == .stablecoin) {
        try storage.store(context, token_mod.STABLECOIN_ROOT, params.currency);
        return;
    }
    const decimals_word = try context.sload(token_mod.ASSET_ROOT);
    try context.sstore(token_mod.ASSET_ROOT, (decimals_word & ~@as(u256, 0xff)) | params.decimals);
    try context.sstore(token_mod.ASSET_ROOT + 1, 0);
}

fn validateCurrency(context: *Context, currency: []const u8) Error!void {
    if (currency.len == 0) return revertString(context, ERROR_MISSING_REQUIRED_FIELD, "currency");
    for (currency) |byte| {
        if (byte < 'A' or byte > 'Z') return revertString(context, ERROR_INVALID_CURRENCY, currency);
    }
}

fn padded32(len: usize) error{OutOfMemory}!usize {
    const sum = std.math.add(usize, len, 31) catch return error.OutOfMemory;
    return sum & ~@as(usize, 31);
}

fn revertString(context: *Context, selector: [4]u8, text: []const u8) Error!void {
    const padded = try padded32(text.len);
    const total_len = std.math.add(usize, 68, padded) catch return error.OutOfMemory;
    const out = try context.ensureOut(total_len);
    out[0..4].* = selector;
    out[4..36].* = word(0x20);
    out[36..68].* = word(text.len);
    @memset(out[68..][0..padded], 0);
    @memcpy(out[68..][0..text.len], text);
    return context.revert(out[0..total_len]);
}

fn emitCreated(context: *Context, token: [20]u8, variant: ctx_mod.B20Variant, params: *const Params) Error!void {
    const name_pad = try padded32(params.name.len);
    const sym_pad = try padded32(params.symbol.len);
    var total_len: usize = 4 * 32;
    total_len = std.math.add(usize, total_len, 32) catch return error.OutOfMemory;
    total_len = std.math.add(usize, total_len, name_pad) catch return error.OutOfMemory;
    total_len = std.math.add(usize, total_len, 32) catch return error.OutOfMemory;
    total_len = std.math.add(usize, total_len, sym_pad) catch return error.OutOfMemory;
    if (variant == .asset) {
        total_len = std.math.add(usize, total_len, 32) catch return error.OutOfMemory;
    } else {
        const cur_pad = try padded32(params.currency.len);
        total_len = std.math.add(usize, total_len, 160) catch return error.OutOfMemory;
        total_len = std.math.add(usize, total_len, cur_pad) catch return error.OutOfMemory;
    }
    const out = try context.ensureOut(total_len);
    out[64..96].* = word(params.decimals);
    var length: usize = 4 * 32;
    length = appendBytes(out, 0, length, params.name);
    length = appendBytes(out, 1, length, params.symbol);
    out[96..128].* = word(length);
    if (variant == .asset) {
        out[length..][0..32].* = word(0);
        length += 32;
    } else {
        const padded = try padded32(params.currency.len);
        out[length..][0..32].* = word(4 * 32 + padded);
        out[length + 32 ..][0..32].* = word(0x20);
        out[length + 64 ..][0..32].* = word(1);
        out[length + 96 ..][0..32].* = word(0x40);
        length = appendTail(out, length + 128, params.currency);
    }
    const topics = [3][32]u8{ EVENT_B20_CREATED, addressWord(token), word(@backingInt(variant)) };
    try context.emit(&topics, out[0..length]);
}

fn appendBytes(out: []u8, head: usize, length: usize, bytes: []const u8) usize {
    out[32 * head ..][0..32].* = word(length);
    return appendTail(out, length, bytes);
}

fn appendTail(out: []u8, length: usize, bytes: []const u8) usize {
    out[length..][0..32].* = word(bytes.len);
    const padded = std.mem.alignForward(usize, bytes.len, 32);
    @memset(out[length + 32 ..][0..padded], 0);
    @memcpy(out[length + 32 ..][0..bytes.len], bytes);
    return length + 32 + padded;
}

fn runInitCalls(context: *Context, token: [20]u8, params: *const Params, args: *const Arguments) Error!void {
    const scope = TokenScope.enter(context, token);
    defer scope.leave(context);
    if (!b20.isZero(params.initial_admin)) {
        try b20.grantRoleUnchecked(context, b20.ROLE_DEFAULT_ADMIN, params.initial_admin, ADDRESS);
    }
    var index: u32 = 0;
    while (index < args.bytesCount(3)) : (index += 1) {
        const call = args.bytesItem(3, index);
        _ = token_mod.route(context, call, true) catch |err| switch (err) {
            error.Revert => {
                if (context.revert_len != 0 and context.revert_custom) return error.Revert;
                if (context.panicked()) return error.Revert;
                return context.revertWord(ERROR_INIT_CALL_FAILED, word(index));
            },
            else => |other| return other,
        };
    }
}

const testing = std.testing;

test "b20_factory: deterministic address derivation and selectors" {
    const salt: [32]u8 = @splat(0x11);
    const creator: [20]u8 = @splat(0x22);
    const asset_addr = tokenAddress(.asset, creator, &salt);
    const stable_addr = tokenAddress(.stablecoin, creator, &salt);
    try testing.expectEqual(ctx_mod.B20Variant.asset, ctx_mod.b20Variant(asset_addr).?);
    try testing.expectEqual(ctx_mod.B20Variant.stablecoin, ctx_mod.b20Variant(stable_addr).?);
    try testing.expectEqualSlices(u8, asset_addr[11..20], stable_addr[11..20]);
    try testing.expectEqualSlices(u8, ctx_mod.keccak256("isB20(address)")[0..4], &selectorOf(.is_b20));
    try testing.expectEqualSlices(
        u8,
        ctx_mod.keccak256("isB20Initialized(address)")[0..4],
        &selectorOf(.is_b20_initialized),
    );
}
