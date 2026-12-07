//! PolicyRegistry (Beryl V1, Cobalt V2 composite, Denim V3 inverted policy IDs).
//! Mirrors base/base `crates/common/precompiles/src/policy` and needlefish
//! `src/execution/evm/native_policy.zig`.

const std = @import("std");
const invariant = @import("../../invariant.zig");
const ctx_mod = @import("context.zig");
const abi = @import("abi.zig");
const activation = @import("activation.zig");
const Context = ctx_mod.Context;
const Error = ctx_mod.Error;
const Arguments = abi.Arguments;
const Array = abi.Array;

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

pub const ADDRESS = hex20("8453000000000000000000000000000000000002");
pub const ROOT: u256 = 0x00503aeb06982fa1fe3151dc68f90b3946c55c449dfd447e49dcaece71ba4a00;
const MEMBERS_BASE: u256 = ROOT + 1;
const PENDING_ADMINS_BASE: u256 = ROOT + 2;
const NEXT_COUNTER_SLOT: u256 = ROOT + 3;
const CHILDREN_BASE: u256 = ROOT + 4;
const ZERO_ADDRESS: [20]u8 = @splat(0);

pub const Version = enum(u8) { v1, v2, v3 };

pub fn versionOf(context: *const Context) Version {
    if (context.isDenim()) return .v3;
    if (context.isCobalt()) return .v2;
    return .v1;
}

pub const TYPE_BLOCKLIST: u8 = 0;
pub const TYPE_ALLOWLIST: u8 = 1;
pub const TYPE_UNION: u8 = 2;
pub const TYPE_INTERSECT: u8 = 3;
pub const CHILDREN_MIN: u32 = 2;
pub const CHILDREN_MAX: u32 = 4;
const INVERTED_BIT: u64 = 1 << 63;
pub const ALWAYS_ALLOW_ID: u64 = 0;
pub const ALWAYS_BLOCK_ID: u64 = (1 << 56) | 1;
const BUILTIN_POLICY_COUNT: u64 = 2;
const COUNTER_MASK: u64 = (1 << 56) - 1;
pub const ACCOUNTS_PER_BATCH_MAX: u32 = 64;
const EXISTS_BIT: u256 = 1 << 255;
const PANIC_OVERFLOW: u256 = 0x11;

pub const Tag = enum {
    create_policy,
    create_policy_with_accounts,
    stage_update_admin,
    finalize_update_admin,
    renounce_admin,
    update_allowlist,
    update_blocklist,
    is_authorized,
    policy_exists,
    policy_admin,
    pending_policy_admin,
    create_composite_policy,
    update_composite,
    min_composite_child_policies,
    max_composite_child_policies,
    composite_policy_child_ids,
    inverted_policy_id,
};

const Function = struct {
    tag: Tag,
    selector: [4]u8,
    parameters: []const u8,
    kinds: []const abi.Kind,
    mutating: bool,
    since: Version = .v1,
};

pub const FUNCTIONS = [_]Function{
    .{
        .tag = .create_policy,
        .selector = .{ 0xca, 0x5d, 0x55, 0xf6 },
        .parameters = "(address,uint8)",
        .kinds = &.{ .address, .enumeration },
        .mutating = true,
    },
    .{
        .tag = .create_policy_with_accounts,
        .selector = .{ 0xa2, 0xd3, 0x04, 0x4f },
        .parameters = "(address,uint8,address[])",
        .kinds = &.{ .address, .enumeration, .address_array },
        .mutating = true,
    },
    .{
        .tag = .stage_update_admin,
        .selector = .{ 0x1d, 0x7a, 0xe6, 0x95 },
        .parameters = "(uint64,address)",
        .kinds = &.{ .uint64, .address },
        .mutating = true,
    },
    .{
        .tag = .finalize_update_admin,
        .selector = .{ 0x33, 0x03, 0x1a, 0x9c },
        .parameters = "(uint64)",
        .kinds = &.{.uint64},
        .mutating = true,
    },
    .{
        .tag = .renounce_admin,
        .selector = .{ 0xef, 0xdb, 0x7f, 0xa3 },
        .parameters = "(uint64)",
        .kinds = &.{.uint64},
        .mutating = true,
    },
    .{
        .tag = .update_allowlist,
        .selector = .{ 0x33, 0x88, 0xfb, 0x5b },
        .parameters = "(uint64,bool,address[])",
        .kinds = &.{ .uint64, .bool, .address_array },
        .mutating = true,
    },
    .{
        .tag = .update_blocklist,
        .selector = .{ 0x5c, 0x4e, 0x51, 0xb8 },
        .parameters = "(uint64,bool,address[])",
        .kinds = &.{ .uint64, .bool, .address_array },
        .mutating = true,
    },
    .{
        .tag = .is_authorized,
        .selector = .{ 0x55, 0xa1, 0x17, 0x9e },
        .parameters = "(uint64,address)",
        .kinds = &.{ .uint64, .address },
        .mutating = false,
    },
    .{
        .tag = .policy_exists,
        .selector = .{ 0x33, 0x0f, 0x56, 0x37 },
        .parameters = "(uint64)",
        .kinds = &.{.uint64},
        .mutating = false,
    },
    .{
        .tag = .policy_admin,
        .selector = .{ 0x09, 0xdd, 0x0a, 0x47 },
        .parameters = "(uint64)",
        .kinds = &.{.uint64},
        .mutating = false,
    },
    .{
        .tag = .pending_policy_admin,
        .selector = .{ 0x01, 0x75, 0x48, 0xb7 },
        .parameters = "(uint64)",
        .kinds = &.{.uint64},
        .mutating = false,
    },
    .{
        .tag = .create_composite_policy,
        .selector = .{ 0x6f, 0xdd, 0x14, 0x91 },
        .parameters = "(address,uint8,uint64[])",
        .kinds = &.{ .address, .enumeration, .uint64_array },
        .mutating = true,
        .since = .v2,
    },
    .{
        .tag = .update_composite,
        .selector = .{ 0xbf, 0xe1, 0x42, 0xc0 },
        .parameters = "(uint64,uint64[])",
        .kinds = &.{ .uint64, .uint64_array },
        .mutating = true,
        .since = .v2,
    },
    .{
        .tag = .min_composite_child_policies,
        .selector = .{ 0xb3, 0xae, 0x29, 0xf7 },
        .parameters = "()",
        .kinds = &.{},
        .mutating = false,
        .since = .v2,
    },
    .{
        .tag = .max_composite_child_policies,
        .selector = .{ 0x54, 0x30, 0x98, 0x70 },
        .parameters = "()",
        .kinds = &.{},
        .mutating = false,
        .since = .v2,
    },
    .{
        .tag = .composite_policy_child_ids,
        .selector = .{ 0x7c, 0x40, 0xdf, 0x74 },
        .parameters = "(uint64)",
        .kinds = &.{.uint64},
        .mutating = false,
        .since = .v2,
    },
    .{
        .tag = .inverted_policy_id,
        .selector = .{ 0x6b, 0x46, 0x89, 0x33 },
        .parameters = "(uint64)",
        .kinds = &.{.uint64},
        .mutating = false,
        .since = .v3,
    },
};

pub const ERROR_UNAUTHORIZED = [4]u8{ 0x82, 0xb4, 0x29, 0x00 };
pub const ERROR_POLICY_NOT_FOUND = [4]u8{ 0x72, 0x0c, 0xaa, 0x4f };
pub const ERROR_INCOMPATIBLE_POLICY_TYPE = [4]u8{ 0xf1, 0x01, 0x1e, 0xf5 };
pub const ERROR_ZERO_ADDRESS = [4]u8{ 0xd9, 0x2e, 0x23, 0x3d };
pub const ERROR_BATCH_SIZE_TOO_LARGE = [4]u8{ 0x08, 0x3e, 0x2f, 0x67 };
pub const ERROR_NO_PENDING_ADMIN = [4]u8{ 0xb4, 0x53, 0x9a, 0xfa };
pub const ERROR_CHILD_POLICIES_OUTSIDE_OF_RANGE = [4]u8{ 0x69, 0x7e, 0xc8, 0x68 };
pub const ERROR_INVALID_CHILD_POLICY = [4]u8{ 0x46, 0x50, 0x8e, 0xf6 };

pub const EVENT_POLICY_CREATED = hex32("718d87917f0c4cfd1263707ef0e77c656ed8d8bfaca06152bdb0b8094142ec27");
pub const EVENT_POLICY_ADMIN_STAGED = hex32("dbf3b34a4c956c56ca05cd4b8f9293a4347ad61994445a4b89817d4a19561136");
pub const EVENT_POLICY_ADMIN_UPDATED = hex32("98925cfb1bc09c5b43dd0dd56d3d95aa04fb3300927580cc588c3f5dd58c15e1");
pub const EVENT_ALLOWLIST_UPDATED = hex32("18c46532f90187ba11e436e21da087b684801d7f0787f2043f26f079c91e9ef0");
pub const EVENT_BLOCKLIST_UPDATED = hex32("2ff63c102b1b9fd7f5d39f83039c5d6aaf50a414a4f2def2704e41be2628f1e3");
pub const EVENT_COMPOSITE_POLICY_UPDATED = hex32("4ff6adaab31b0df87aa7b8b7320c52b8b3b5eede3bf28a6baaaa8b8b7e1d6363");

fn find(selector: [4]u8, version: Version) ?*const Function {
    for (&FUNCTIONS) |*function| {
        if (@backingInt(function.since) > @backingInt(version)) continue;
        if (std.mem.eql(u8, &function.selector, &selector)) return function;
    }
    return null;
}

pub fn dispatch(context: *Context, input: []const u8) Error![]const u8 {
    if (context.value != 0) return context.revertSelector(ctx_mod.SELECTOR_NON_PAYABLE);
    try context.chargeCalldata(input);
    const selector = ctx_mod.selectorOf(input);
    const version = versionOf(context);
    const function = find(selector, version) orelse return context.revertSelector(selector);
    if (version == .v1 and input.len < 4 + 32) {
        return context.revertDecode(selector, "IPolicyRegistryCalls", .short, input, &.{});
    }
    var failure: ctx_mod.DecodeFailure = .overrun;
    const enum_max = if (version == .v1) TYPE_ALLOWLIST else TYPE_INTERSECT;
    const args = abi.decodeArguments(input[4..], function.kinds, enum_max, &failure) orelse
        return context.revertDecode(selector, function.parameters, failure, input[4..], function.kinds);
    if (function.mutating) try ensureActivated(context);
    return route(context, function.tag, &args);
}

fn ensureActivated(context: *Context) Error!void {
    const feature = ctx_mod.u256Word(activation.FEATURE_POLICY_REGISTRY);
    if (try context.sloadAt(activation.ADDRESS, activation.featureSlot(feature)) != 0) return;
    return context.revertWord(activation.ERROR_FEATURE_NOT_ACTIVATED, feature);
}

fn route(context: *Context, tag: Tag, args: *const Arguments) Error![]const u8 {
    const id = args.uint64(0);
    const version = versionOf(context);
    switch (tag) {
        .create_policy, .create_policy_with_accounts, .create_composite_policy => {
            const created = try createPolicy(context, tag, args);
            return context.writeWord(ctx_mod.u256Word(created));
        },
        .stage_update_admin => try stageUpdateAdmin(context, id, args.address(1)),
        .finalize_update_admin => try finalizeUpdateAdmin(context, id),
        .renounce_admin => try renounceAdmin(context, id),
        .update_allowlist => try updateMembership(context, id, TYPE_ALLOWLIST, args),
        .update_blocklist => try updateMembership(context, id, TYPE_BLOCKLIST, args),
        .update_composite => try updateComposite(context, id, args.array),
        .is_authorized => return context.writeWord(ctx_mod.u256Word(@intFromBool(try isAuthorized(context, id, args.address(1))))),
        .policy_exists => return context.writeWord(ctx_mod.u256Word(@intFromBool(try policyExists(context, version, id)))),
        .policy_admin => return context.writeWord(ctx_mod.addressWord(try policyAdmin(context, version, id))),
        .pending_policy_admin => return context.writeWord(ctx_mod.addressWord(try pendingPolicyAdmin(context, version, id))),
        .min_composite_child_policies => return context.writeWord(ctx_mod.u256Word(CHILDREN_MIN)),
        .max_composite_child_policies => return context.writeWord(ctx_mod.u256Word(CHILDREN_MAX)),
        .composite_policy_child_ids => return compositePolicyChildIds(context, version, id),
        .inverted_policy_id => return context.writeWord(ctx_mod.u256Word(id ^ INVERTED_BIT)),
    }
    return &.{};
}

fn idWord(id: u64) [32]u8 {
    return ctx_mod.u256Word(id);
}

fn policySlot(id: u64) u256 {
    return ctx_mod.mappingSlot(idWord(id), ROOT);
}

pub fn memberSlot(id: u64, account: [20]u8) u256 {
    const inner = ctx_mod.mappingSlot(idWord(id), MEMBERS_BASE);
    return ctx_mod.mappingSlot(ctx_mod.addressWord(account), inner);
}

fn pendingSlot(id: u64) u256 {
    return ctx_mod.mappingSlot(idWord(id), PENDING_ADMINS_BASE);
}

fn packPolicy(admin_addr: [20]u8) u256 {
    return EXISTS_BIT | std.mem.readInt(u160, &admin_addr, .big);
}

fn toAddress(value: u160) [20]u8 {
    var result: [20]u8 = undefined;
    std.mem.writeInt(u160, &result, value, .big);
    return result;
}

fn packedAdmin(word: u256) [20]u8 {
    return toAddress(@truncate(word));
}

fn idType(id: u64) u8 {
    return @intCast(id >> 56);
}

fn baseId(version: Version, id: u64) u64 {
    return if (version == .v3) id & ~INVERTED_BIT else id;
}

fn isWellFormed(version: Version, id: u64) bool {
    const type_max = if (version == .v1) TYPE_ALLOWLIST else TYPE_INTERSECT;
    return idType(id) <= type_max;
}

fn isComposite(id: u64) bool {
    return idType(id) == TYPE_UNION or idType(id) == TYPE_INTERSECT;
}

fn childrenLengthSlot(id: u64) u256 {
    return ctx_mod.mappingSlot(idWord(id), CHILDREN_BASE);
}

const Children = struct {
    ids: [CHILDREN_MAX]u64 = @splat(0),
    count: u32 = 0,
};

fn readChildren(context: *Context, id: u64) Error!Children {
    const length_slot = childrenLengthSlot(id);
    const length = try context.sloadAt(ADDRESS, length_slot);
    if (length > CHILDREN_MAX) return context.revertWord(ctx_mod.ERROR_PANIC, ctx_mod.u256Word(PANIC_OVERFLOW));
    var children = Children{ .count = @intCast(length) };
    if (children.count == 0) return children;
    const data_slot = std.mem.readInt(u256, &ctx_mod.keccak256(&ctx_mod.u256Word(length_slot)), .big);
    const word = try context.sloadAt(ADDRESS, data_slot);
    for (0..children.count) |index| children.ids[index] = @truncate(word >> @intCast(64 * index));
    return children;
}

fn writeChildren(context: *Context, id: u64, children: Array) Error!void {
    invariant.assert(
        children.count() >= CHILDREN_MIN and children.count() <= CHILDREN_MAX,
        "PolicyRegistry.writeChildren: child count out of [2, 4] range",
    );
    if (context.is_static) return error.WriteProtection;
    const length_slot = childrenLengthSlot(id);
    const old_length = try context.sloadAt(ADDRESS, length_slot);
    if (old_length > std.math.maxInt(u32)) return context.revertWord(
        ctx_mod.ERROR_PANIC,
        ctx_mod.u256Word(PANIC_OVERFLOW),
    );
    try context.sstore(length_slot, children.count());
    var word: u256 = 0;
    for (0..children.count()) |index| {
        word |= @as(u256, children.uint64(@intCast(index))) << @intCast(64 * index);
    }
    const data_slot = std.mem.readInt(u256, &ctx_mod.keccak256(&ctx_mod.u256Word(length_slot)), .big);
    try context.sstore(data_slot, word);
}

fn isBuiltin(id: u64) bool {
    return id == ALWAYS_ALLOW_ID or id == ALWAYS_BLOCK_ID;
}

fn same(a: [20]u8, b: [20]u8) bool {
    return std.mem.eql(u8, &a, &b);
}

fn requireCustom(context: *Context, id: u64) Error!u256 {
    const word = try context.sloadAt(ADDRESS, policySlot(id));
    if (word & EXISTS_BIT == 0) return context.revertSelector(ERROR_POLICY_NOT_FOUND);
    return word;
}

fn requireAdmin(context: *Context, id: u64) Error!u256 {
    const word = try requireCustom(context, id);
    if (!same(packedAdmin(word), context.caller)) return context.revertSelector(ERROR_UNAUTHORIZED);
    return word;
}

fn requireBatch(context: *Context, accounts: Array) Error!void {
    if (accounts.count() <= ACCOUNTS_PER_BATCH_MAX) return;
    return context.revertWord(ERROR_BATCH_SIZE_TOO_LARGE, ctx_mod.u256Word(64));
}

fn ensureInitialized(context: *Context) Error!u64 {
    const counter: u64 = @truncate(try context.sloadAt(ADDRESS, NEXT_COUNTER_SLOT));
    if (counter >= BUILTIN_POLICY_COUNT) return counter;
    try context.installMarker();
    try context.sstore(policySlot(ALWAYS_ALLOW_ID), EXISTS_BIT);
    try context.sstore(policySlot(ALWAYS_BLOCK_ID), EXISTS_BIT);
    try context.sstore(NEXT_COUNTER_SLOT, BUILTIN_POLICY_COUNT);
    return BUILTIN_POLICY_COUNT;
}

fn createPolicy(context: *Context, tag: Tag, args: *const Arguments) Error!u64 {
    const admin_addr = args.address(0);
    const policy_type = args.small(1);
    const version = versionOf(context);
    if (same(admin_addr, ZERO_ADDRESS)) return context.revertSelector(ERROR_ZERO_ADDRESS);
    const composite = tag == .create_composite_policy;
    const type_valid = if (composite) policy_type >= TYPE_UNION else policy_type <= TYPE_ALLOWLIST;
    if (!type_valid) return context.revertSelector(ERROR_INCOMPATIBLE_POLICY_TYPE);
    if (composite) try validateChildren(context, version, args.array);
    if (tag == .create_policy_with_accounts) try requireBatch(context, args.array);
    const id = try createPolicyInner(context, admin_addr, policy_type);
    if (tag == .create_policy_with_accounts) {
        for (0..args.array.count()) |index| {
            const account = args.array.word(@intCast(index))[12..32].*;
            try context.sstore(memberSlot(id, account), 1);
        }
        try emitMembership(context, id, policy_type, true, args.array);
    } else if (tag == .create_composite_policy) {
        try writeChildren(context, id, args.array);
        try emitChildren(context, id, args.array);
    }
    return id;
}

fn createPolicyInner(context: *Context, admin_addr: [20]u8, policy_type: u8) Error!u64 {
    const counter = try ensureInitialized(context);
    if (counter >= COUNTER_MASK) return context.revertWord(ctx_mod.ERROR_PANIC, ctx_mod.u256Word(PANIC_OVERFLOW));
    try context.sstore(NEXT_COUNTER_SLOT, counter + 1);
    const id = (@as(u64, policy_type) << 56) | (counter & COUNTER_MASK);
    invariant.assert(!isBuiltin(id), "PolicyRegistry.createPolicyInner: generated id collides with builtin");
    try context.sstore(policySlot(id), packPolicy(admin_addr));
    const created = [3][32]u8{ EVENT_POLICY_CREATED, idWord(id), ctx_mod.addressWord(context.caller) };
    try context.emit(&created, &ctx_mod.u256Word(policy_type));
    const updated = [4][32]u8{
        EVENT_POLICY_ADMIN_UPDATED,
        idWord(id),
        ctx_mod.addressWord(ZERO_ADDRESS),
        ctx_mod.addressWord(admin_addr),
    };
    try context.emit(&updated, &.{});
    return id;
}

fn validateChildren(context: *Context, version: Version, children: Array) Error!void {
    const cnt = children.count();
    if (cnt < CHILDREN_MIN or cnt > CHILDREN_MAX) return context.revertSelector(ERROR_CHILD_POLICIES_OUTSIDE_OF_RANGE);
    for (0..cnt) |index| _ = try requireCustom(context, baseId(version, children.uint64(@intCast(index))));
    for (0..cnt) |index| {
        const child = children.uint64(@intCast(index));
        const base = baseId(version, child);
        if (isBuiltin(base) or isComposite(base)) return context.revertWord(ERROR_INVALID_CHILD_POLICY, idWord(child));
    }
}

fn updateComposite(context: *Context, id: u64, children: Array) Error!void {
    const word = try requireCustom(context, id);
    if (!isComposite(id)) return context.revertSelector(ERROR_INCOMPATIBLE_POLICY_TYPE);
    if (!same(packedAdmin(word), context.caller)) return context.revertSelector(ERROR_UNAUTHORIZED);
    try validateChildren(context, versionOf(context), children);
    try writeChildren(context, id, children);
    try emitChildren(context, id, children);
}

fn emitChildren(context: *Context, id: u64, children: Array) Error!void {
    invariant.assert(children.count() <= CHILDREN_MAX, "PolicyRegistry.emitChildren: child count exceeds CHILDREN_MAX");
    const topics = [3][32]u8{ EVENT_COMPOSITE_POLICY_UPDATED, idWord(id), ctx_mod.addressWord(context.caller) };
    var data: [64 + 32 * CHILDREN_MAX]u8 = undefined;
    data[0..32].* = ctx_mod.u256Word(0x20);
    data[32..64].* = ctx_mod.u256Word(children.count());
    for (0..children.count()) |index| data[64 + 32 * index ..][0..32].* = idWord(children.uint64(@intCast(index)));
    try context.emit(&topics, data[0 .. 64 + 32 * children.count()]);
}

fn emitMembership(context: *Context, id: u64, policy_type: u8, flag: bool, accounts: Array) Error!void {
    invariant.assert(
        accounts.count() <= ACCOUNTS_PER_BATCH_MAX,
        "PolicyRegistry.emitMembership: account count exceeds batch max",
    );
    const sig = if (policy_type == TYPE_ALLOWLIST) EVENT_ALLOWLIST_UPDATED else EVENT_BLOCKLIST_UPDATED;
    const topics = [3][32]u8{ sig, idWord(id), ctx_mod.addressWord(context.caller) };
    var data: [96 + 32 * ACCOUNTS_PER_BATCH_MAX]u8 = undefined;
    data[0..32].* = ctx_mod.u256Word(@intFromBool(flag));
    data[32..64].* = ctx_mod.u256Word(0x40);
    data[64..96].* = ctx_mod.u256Word(accounts.count());
    @memcpy(data[96..][0..accounts.words.len], accounts.words);
    try context.emit(&topics, data[0 .. 96 + accounts.words.len]);
}

fn stageUpdateAdmin(context: *Context, id: u64, new_admin: [20]u8) Error!void {
    _ = try requireAdmin(context, id);
    try context.sstore(pendingSlot(id), std.mem.readInt(u160, &new_admin, .big));
    const topics = [4][32]u8{ EVENT_POLICY_ADMIN_STAGED, idWord(id), ctx_mod.addressWord(context.caller), ctx_mod.addressWord(new_admin) };
    try context.emit(&topics, &.{});
}

fn finalizeUpdateAdmin(context: *Context, id: u64) Error!void {
    const word = try requireCustom(context, id);
    const pending = toAddress(@truncate(try context.sloadAt(ADDRESS, pendingSlot(id))));
    if (same(pending, ZERO_ADDRESS)) return context.revertSelector(ERROR_NO_PENDING_ADMIN);
    if (!same(pending, context.caller)) return context.revertSelector(ERROR_UNAUTHORIZED);
    try context.sstore(policySlot(id), packPolicy(context.caller));
    try context.sstore(pendingSlot(id), 0);
    const topics = [4][32]u8{ EVENT_POLICY_ADMIN_UPDATED, idWord(id), ctx_mod.addressWord(packedAdmin(word)), ctx_mod.addressWord(context.caller) };
    try context.emit(&topics, &.{});
}

fn renounceAdmin(context: *Context, id: u64) Error!void {
    _ = try requireAdmin(context, id);
    try context.sstore(policySlot(id), packPolicy(ZERO_ADDRESS));
    try context.sstore(pendingSlot(id), 0);
    const topics = [4][32]u8{ EVENT_POLICY_ADMIN_UPDATED, idWord(id), ctx_mod.addressWord(context.caller), ctx_mod.addressWord(ZERO_ADDRESS) };
    try context.emit(&topics, &.{});
}

fn updateMembership(context: *Context, id: u64, expected_type: u8, args: *const Arguments) Error!void {
    const word = try requireCustom(context, id);
    if (idType(id) != expected_type) return context.revertSelector(ERROR_INCOMPATIBLE_POLICY_TYPE);
    if (!same(packedAdmin(word), context.caller)) return context.revertSelector(ERROR_UNAUTHORIZED);
    try requireBatch(context, args.array);
    const add = args.flag(1);
    for (0..args.array.count()) |index| {
        const account = args.array.word(@intCast(index))[12..32].*;
        try context.sstore(memberSlot(id, account), @intFromBool(add));
    }
    try emitMembership(context, id, expected_type, add, args.array);
}

pub fn isAuthorized(context: *Context, id: u64, account: [20]u8) Error!bool {
    const version = versionOf(context);
    if (version == .v1 and idType(id) > TYPE_ALLOWLIST) return false;
    if (id == ALWAYS_ALLOW_ID) return true;
    if (id == ALWAYS_BLOCK_ID) return false;
    if (version == .v3 and id & INVERTED_BIT != 0) {
        const base = baseId(version, id);
        if (!try policyExists(context, version, base)) return false;
        return !try authorizedPlain(context, version, base, account);
    }
    return authorizedPlain(context, version, id, account);
}

fn authorizedPlain(context: *Context, version: Version, id: u64, account: [20]u8) Error!bool {
    if (!isComposite(id) or !isWellFormed(version, id)) return authorizedLeaf(context, version, id, account);
    const children = try readChildren(context, id);
    if (children.count == 0) return false;
    const is_union = idType(id) == TYPE_UNION;
    for (children.ids[0..children.count]) |child| {
        const authorized = try authorizedLeaf(context, version, child, account);
        if (is_union and authorized) return true;
        if (!is_union and !authorized) return false;
    }
    return !is_union;
}

fn authorizedLeaf(context: *Context, version: Version, id: u64, account: [20]u8) Error!bool {
    if (id == ALWAYS_ALLOW_ID) return true;
    if (id == ALWAYS_BLOCK_ID) return false;
    var base = id;
    var inverted = false;
    if (version == .v3 and id & INVERTED_BIT != 0) {
        base = baseId(version, id);
        if (!try policyExists(context, version, base)) return false;
        if (base == ALWAYS_ALLOW_ID) return false;
        if (base == ALWAYS_BLOCK_ID) return true;
        inverted = true;
    }
    if (!isWellFormed(version, base) or isComposite(base)) return inverted;
    const member = try context.sloadAt(ADDRESS, memberSlot(base, account)) != 0;
    const authorized = if (idType(base) == TYPE_ALLOWLIST) member else !member;
    return authorized != inverted;
}

pub fn policyExists(context: *Context, version: Version, policy_id: u64) Error!bool {
    const id = baseId(version, policy_id);
    if (version == .v1 and idType(id) > TYPE_ALLOWLIST) return false;
    if (isBuiltin(id)) return true;
    if (!isWellFormed(version, id)) return false;
    return try context.sloadAt(ADDRESS, policySlot(id)) & EXISTS_BIT != 0;
}

fn policyAdmin(context: *Context, version: Version, policy_id: u64) Error![20]u8 {
    const id = baseId(version, policy_id);
    if (!isWellFormed(version, id)) return ZERO_ADDRESS;
    const word = try context.sloadAt(ADDRESS, policySlot(id));
    if (word & EXISTS_BIT == 0) return ZERO_ADDRESS;
    return packedAdmin(word);
}

fn pendingPolicyAdmin(context: *Context, version: Version, policy_id: u64) Error![20]u8 {
    const id = baseId(version, policy_id);
    if (!isWellFormed(version, id) or isBuiltin(id)) return ZERO_ADDRESS;
    return toAddress(@truncate(try context.sloadAt(ADDRESS, pendingSlot(id))));
}

fn compositePolicyChildIds(context: *Context, version: Version, policy_id: u64) Error![]const u8 {
    const id = baseId(version, policy_id);
    var children = Children{};
    if (isWellFormed(version, id) and isComposite(id)) children = try readChildren(context, id);
    const total_len = 64 + 32 * @as(usize, children.count);
    const out = try context.ensureOut(total_len);
    out[0..32].* = ctx_mod.u256Word(0x20);
    out[32..64].* = ctx_mod.u256Word(children.count);
    for (children.ids[0..children.count], 0..) |child, index| {
        out[64 + 32 * index ..][0..32].* = idWord(child);
    }
    return out[0..total_len];
}

const testing = std.testing;

test "policy: selectors, events, and ERC-7201 root match their definitions" {
    const names = [_][]const u8{
        "createPolicy(address,uint8)",
        "createPolicyWithAccounts(address,uint8,address[])",
        "stageUpdateAdmin(uint64,address)",
        "finalizeUpdateAdmin(uint64)",
        "renounceAdmin(uint64)",
        "updateAllowlist(uint64,bool,address[])",
        "updateBlocklist(uint64,bool,address[])",
        "isAuthorized(uint64,address)",
        "policyExists(uint64)",
        "policyAdmin(uint64)",
        "pendingPolicyAdmin(uint64)",
        "createCompositePolicy(address,uint8,uint64[])",
        "updateComposite(uint64,uint64[])",
        "MIN_COMPOSITE_CHILD_POLICIES()",
        "MAX_COMPOSITE_CHILD_POLICIES()",
        "compositePolicyChildIds(uint64)",
        "invertedPolicyId(uint64)",
    };
    for (names, FUNCTIONS) |name, function| {
        try testing.expectEqualSlices(u8, ctx_mod.keccak256(name)[0..4], &function.selector);
    }
    const id = std.mem.readInt(u256, &ctx_mod.keccak256("base.policy_registry"), .big);
    const outer = ctx_mod.keccak256(&ctx_mod.u256Word(id - 1));
    try testing.expectEqual(ROOT, std.mem.readInt(u256, &outer, .big) & ~@as(u256, 0xff));
}
