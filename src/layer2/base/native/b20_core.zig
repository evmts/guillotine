//! B-20 token core shared by Asset and Stablecoin variants: ERC-7201 `base.b20`
//! storage layout, roles, pause flags, policy guards, and ERC-20 balance movements.
//! Mirrors base/base `crates/common/precompiles/src/common` and needlefish `native_b20.zig`.

const std = @import("std");
const invariant = @import("../../invariant.zig");
const ctx_mod = @import("context.zig");
const policy = @import("policy.zig");
const Context = ctx_mod.Context;
const Error = ctx_mod.Error;

fn hex32(comptime text: *const [64]u8) [32]u8 {
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch @compileError("invalid hex32");
    return out;
}

pub const ROOT: u256 = 0xc78b71fee795ddd74aff64ea9b2474194c938c3196430e10bb5f01ed48434000;
pub const SLOT_NAME: u256 = ROOT;
pub const SLOT_SYMBOL: u256 = ROOT + 1;
pub const SLOT_CONTRACT_URI: u256 = ROOT + 2;
pub const SLOT_TOTAL_SUPPLY: u256 = ROOT + 3;
const BASE_BALANCES: u256 = ROOT + 4;
const BASE_ALLOWANCES: u256 = ROOT + 5;
const BASE_ROLES: u256 = ROOT + 6;
const BASE_ROLE_ADMINS: u256 = ROOT + 7;
const SLOT_ADMIN_COUNT: u256 = ROOT + 8;
const SLOT_TRANSFER_POLICIES: u256 = ROOT + 9;
const SLOT_MINT_POLICY: u256 = ROOT + 10;
const SLOT_PAUSED: u256 = ROOT + 11;
pub const SLOT_SUPPLY_CAP: u256 = ROOT + 12;
const BASE_NONCES: u256 = ROOT + 13;
const SLOT_SEIZE_POLICIES: u256 = ROOT + 14;
const ZERO_ADDRESS: [20]u8 = @splat(0);

pub const SUPPLY_CAP_MAX: u256 = std.math.maxInt(u128);

pub const ROLE_DEFAULT_ADMIN: u256 = 0;
pub const ROLE_MINT: u256 = 0x154c00819833dac601ee5ddded6fda79d9d8b506b911b3dbd54cdb95fe6c3686;
pub const ROLE_BURN: u256 = 0xe97b137254058bd94f28d2f3eb79e2d34074ffb488d042e3bc958e0a57d2fa22;
pub const ROLE_BURN_BLOCKED: u256 = 0x7408fdc0d31c7bcb349eab611f5d1168acd4303574993f8cdc98b1cd18c41cae;
pub const ROLE_SEIZE: u256 = 0x3469b8b0d89e9604f8510ed143f74a8336d22955d4f83e23bf53d9414e27f432;
pub const ROLE_PAUSE: u256 = 0x139c2898040ef16910dc9f44dc697df79363da767d8bc92f2e310312b816e46d;
pub const ROLE_UNPAUSE: u256 = 0x265b220c5a8891efdd9e1b1b7fa72f257bd5169f8d87e319cf3dad6ff52b94ae;
pub const ROLE_METADATA: u256 = 0x6bd6b5318a46e5fff572d5e4258a20774aab40cc35ac7680654b9081fcc82f80;

const SCOPE_TRANSFER_SENDER: u256 = 0xb81736c875ab819dd97f59f2a6542cfb731ad52b4ae15a6f24df2fb02b0327f5;
const SCOPE_TRANSFER_RECEIVER: u256 = 0x8a4b3fa2d8b921852bc0089c6ef0958aa6961897be36fd731330fe2cd23f8363;
const SCOPE_TRANSFER_EXECUTOR: u256 = 0x10be5173aff2a44e748bd9acd8b19fe34689581398a9db7ba2fb671e786ff7d8;
const SCOPE_MINT_RECEIVER: u256 = 0xa0d5ae037e66a09119acf080a1d807abb9b6d03b6b9130eb19f7c1e6bdb8ffc8;
const SCOPE_SEIZE_EXEMPT: u256 = 0xedb5da348cfb67af08746d3afd1be81034b50d5c8576f31aff688f39dfd540ed;
const SCOPE_SEIZE_RECEIVER: u256 = 0xbf15b19caf5c77422c038bc25f26b8b815c3a14f6d04c6616076b81bcfe07b3d;

pub const PolicyScope = enum {
    transfer_sender,
    transfer_receiver,
    transfer_executor,
    mint_receiver,
    seize_exempt,
    seize_receiver,

    pub fn id(scope: PolicyScope) u256 {
        return switch (scope) {
            .transfer_sender => SCOPE_TRANSFER_SENDER,
            .transfer_receiver => SCOPE_TRANSFER_RECEIVER,
            .transfer_executor => SCOPE_TRANSFER_EXECUTOR,
            .mint_receiver => SCOPE_MINT_RECEIVER,
            .seize_exempt => SCOPE_SEIZE_EXEMPT,
            .seize_receiver => SCOPE_SEIZE_RECEIVER,
        };
    }

    pub fn fromId(value: u256) ?PolicyScope {
        const scopes = [_]PolicyScope{
            .transfer_sender,
            .transfer_receiver,
            .transfer_executor,
            .mint_receiver,
            .seize_exempt,
            .seize_receiver,
        };
        for (scopes) |scope| {
            if (scope.id() == value) return scope;
        }
        return null;
    }

    fn lane(scope: PolicyScope) struct { slot: u256, shift: u8 } {
        return switch (scope) {
            .transfer_sender => .{ .slot = SLOT_TRANSFER_POLICIES, .shift = 0 },
            .transfer_receiver => .{ .slot = SLOT_TRANSFER_POLICIES, .shift = 64 },
            .transfer_executor => .{ .slot = SLOT_TRANSFER_POLICIES, .shift = 128 },
            .mint_receiver => .{ .slot = SLOT_MINT_POLICY, .shift = 0 },
            .seize_exempt => .{ .slot = SLOT_SEIZE_POLICIES, .shift = 0 },
            .seize_receiver => .{ .slot = SLOT_SEIZE_POLICIES, .shift = 64 },
        };
    }
};

pub const PausableFeature = enum(u8) { transfer = 0, mint = 1, burn = 2, seize = 3 };

pub const ERROR_UNAUTHORIZED_ACCOUNT = [4]u8{ 0xe2, 0x51, 0x7d, 0x3f };
pub const ERROR_CONTRACT_PAUSED = [4]u8{ 0xfd, 0x8c, 0x42, 0x45 };
pub const ERROR_INSUFFICIENT_ALLOWANCE = [4]u8{ 0x19, 0x2b, 0x9e, 0x4e };
pub const ERROR_INSUFFICIENT_BALANCE = [4]u8{ 0xdb, 0x42, 0x14, 0x4d };
pub const ERROR_INVALID_SENDER = [4]u8{ 0x4c, 0x14, 0xf6, 0x4c };
pub const ERROR_INVALID_RECEIVER = [4]u8{ 0x9c, 0xfe, 0xa5, 0x83 };
pub const ERROR_INVALID_APPROVER = [4]u8{ 0x8b, 0xc1, 0x46, 0xc4 };
pub const ERROR_INVALID_SPENDER = [4]u8{ 0x4e, 0x15, 0xef, 0xda };
pub const ERROR_POLICY_FORBIDS = [4]u8{ 0xa4, 0x3f, 0xec, 0x12 };
pub const ERROR_ACCOUNT_NOT_BLOCKED = [4]u8{ 0x64, 0xa5, 0xcb, 0x46 };
pub const ERROR_ACCOUNT_NOT_SEIZABLE = [4]u8{ 0x91, 0xdb, 0xbc, 0x8d };

pub const EVENT_TRANSFER = hex32("ddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef");
pub const EVENT_APPROVAL = hex32("8c5be1e5ebec7d5bd14f71427d1e84f3dd0314c0f7b2291e5b200ac8c7c3b925");
pub const EVENT_ROLE_GRANTED = hex32("2f8788117e7eff1d82e926ec794901d17c78024a50270940304540a733656f0d");
pub const EVENT_ROLE_REVOKED = hex32("f6391f5c32d9c69d2a47ea670b442974b53935d1edc7fd64eb21e047a839171b");

const word = ctx_mod.u256Word;
const addressWord = ctx_mod.addressWord;
const PANIC_OVERFLOW: u256 = 0x11;

pub fn overflow(context: *Context) error{Revert} {
    return context.revertWord(ctx_mod.ERROR_PANIC, word(PANIC_OVERFLOW));
}

pub fn same(a: [20]u8, b: [20]u8) bool {
    return std.mem.eql(u8, &a, &b);
}

pub fn isZero(account: [20]u8) bool {
    return same(account, ZERO_ADDRESS);
}

pub fn revertWords(context: *Context, selector: [4]u8, words: []const [32]u8) error{Revert} {
    invariant.assert(words.len <= 3, "b20_core.revertWords: words.len exceeds 3-word buffer");
    const count: usize = @min(words.len, 3);
    context.inline_out[0..4].* = selector;
    for (words[0..count], 0..) |item, index| context.inline_out[4 + 32 * index ..][0..32].* = item;
    context.revert_in_dyn = false;
    context.revert_len = 4 + 32 * count;
    context.revert_custom = true;
    return error.Revert;
}

pub fn balanceSlot(account: [20]u8) u256 {
    return ctx_mod.mappingSlot(addressWord(account), BASE_BALANCES);
}

pub fn allowanceSlot(owner: [20]u8, spender: [20]u8) u256 {
    return ctx_mod.mappingSlot(addressWord(spender), ctx_mod.mappingSlot(addressWord(owner), BASE_ALLOWANCES));
}

fn roleSlot(role: u256, account: [20]u8) u256 {
    return ctx_mod.mappingSlot(addressWord(account), ctx_mod.mappingSlot(word(role), BASE_ROLES));
}

fn roleAdminSlot(role: u256) u256 {
    return ctx_mod.mappingSlot(word(role), BASE_ROLE_ADMINS);
}

pub fn nonceSlot(owner: [20]u8) u256 {
    return ctx_mod.mappingSlot(addressWord(owner), BASE_NONCES);
}

pub fn balanceOf(context: *Context, account: [20]u8) Error!u256 {
    return context.sload(balanceSlot(account));
}

pub fn hasRole(context: *Context, role: u256, account: [20]u8) Error!bool {
    return try context.sload(roleSlot(role, account)) != 0;
}

pub fn roleAdmin(context: *Context, role: u256) Error!u256 {
    return context.sload(roleAdminSlot(role));
}

pub fn setRoleAdmin(context: *Context, role: u256, admin_role: u256) Error!void {
    try context.sstore(roleAdminSlot(role), admin_role);
}

pub fn roleMemberCount(context: *Context, role: u256) Error!u256 {
    if (role != ROLE_DEFAULT_ADMIN) return 0;
    return context.sload(SLOT_ADMIN_COUNT);
}

pub fn policyId(context: *Context, scope: PolicyScope) Error!u64 {
    const lane = scope.lane();
    invariant.assert(lane.shift <= 192, "b20_core.policyId: shift exceeds 192 bits");
    return @truncate(try context.sload(lane.slot) >> lane.shift);
}

pub fn setPolicyId(context: *Context, scope: PolicyScope, id: u64) Error!void {
    const lane = scope.lane();
    const current = try context.sload(lane.slot);
    const mask = @as(u256, std.math.maxInt(u64)) << lane.shift;
    try context.sstore(lane.slot, (current & ~mask) | (@as(u256, id) << lane.shift));
}

pub fn paused(context: *Context) Error!u256 {
    return context.sload(SLOT_PAUSED);
}

pub fn setPaused(context: *Context, flags: u256) Error!void {
    try context.sstore(SLOT_PAUSED, flags);
}

pub fn featureMask(feature: PausableFeature) u256 {
    return @as(u256, 1) << @backingInt(feature);
}

pub fn ensureRole(context: *Context, account: [20]u8, role: u256) Error!void {
    if (try hasRole(context, role, account)) return;
    return revertWords(context, ERROR_UNAUTHORIZED_ACCOUNT, &.{ addressWord(account), word(role) });
}

pub fn ensureNotPaused(context: *Context, feature: PausableFeature) Error!void {
    if (try paused(context) & featureMask(feature) == 0) return;
    return context.revertWord(ERROR_CONTRACT_PAUSED, word(@backingInt(feature)));
}

pub fn ensurePolicy(context: *Context, scope: PolicyScope, account: [20]u8) Error!void {
    const id = try policyId(context, scope);
    if (try policy.isAuthorized(context, id, account)) return;
    return revertWords(context, ERROR_POLICY_FORBIDS, &.{ word(scope.id()), word(id) });
}

pub fn ensureSeizable(context: *Context, account: [20]u8) Error!void {
    const id = try policyId(context, .seize_exempt);
    if (!try policy.isAuthorized(context, id, account)) return;
    return context.revertWord(ERROR_ACCOUNT_NOT_SEIZABLE, addressWord(account));
}

fn ensurePolicyId(context: *Context, scope: PolicyScope, id: u64, account: [20]u8) Error!void {
    if (try policy.isAuthorized(context, id, account)) return;
    return revertWords(context, ERROR_POLICY_FORBIDS, &.{ word(scope.id()), word(id) });
}

pub const TransferPolicies = struct { sender: u64, receiver: u64, executor: u64 };

pub fn receiverRejected(context: *const Context, to: [20]u8) bool {
    if (isZero(to)) return true;
    return context.isDenim() and same(to, context.address);
}

pub fn transferPolicies(context: *Context) Error!TransferPolicies {
    const packed_ids = try context.sload(SLOT_TRANSFER_POLICIES);
    return .{
        .sender = @truncate(packed_ids),
        .receiver = @truncate(packed_ids >> 64),
        .executor = @truncate(packed_ids >> 128),
    };
}

fn ensureTransferPolicies(context: *Context, from: [20]u8, to: [20]u8) Error!void {
    const policies = try transferPolicies(context);
    const caller = context.caller;
    const own = same(caller, from);
    if (context.isDenim()) {
        try ensurePolicyId(context, .transfer_executor, policies.executor, caller);
        if (!own or policies.executor != policies.sender) {
            try ensurePolicyId(context, .transfer_sender, policies.sender, from);
        }
    } else {
        if (!own) try ensurePolicyId(context, .transfer_executor, policies.executor, caller);
        try ensurePolicyId(context, .transfer_sender, policies.sender, from);
    }
    try ensurePolicyId(context, .transfer_receiver, policies.receiver, to);
}

pub fn ensureBlocked(context: *Context, account: [20]u8) Error!void {
    const id = try policyId(context, .transfer_sender);
    if (!try policy.isAuthorized(context, id, account)) return;
    return context.revertWord(ERROR_ACCOUNT_NOT_BLOCKED, addressWord(account));
}

pub fn emitTransfer(context: *Context, from: [20]u8, to: [20]u8, amount: u256) Error!void {
    const topics = [3][32]u8{ EVENT_TRANSFER, addressWord(from), addressWord(to) };
    try context.emit(&topics, &word(amount));
}

pub fn moveBalance(context: *Context, from: [20]u8, to: [20]u8, amount: u256) Error!void {
    const from_balance = try balanceOf(context, from);
    if (from_balance < amount) {
        return revertWords(context, ERROR_INSUFFICIENT_BALANCE, &.{ addressWord(from), word(from_balance), word(amount) });
    }
    try context.sstore(balanceSlot(from), from_balance - amount);
    const to_balance = try balanceOf(context, to);
    const sum = @addWithOverflow(to_balance, amount);
    if (sum[1] != 0) return overflow(context);
    try context.sstore(balanceSlot(to), sum[0]);
    try emitTransfer(context, from, to, amount);
}

pub fn transferInner(context: *Context, from: [20]u8, to: [20]u8, amount: u256, privileged: bool) Error!void {
    if (isZero(to)) return context.revertWord(ERROR_INVALID_RECEIVER, addressWord(to));
    if (isZero(from)) return context.revertWord(ERROR_INVALID_SENDER, addressWord(from));
    if (!privileged) {
        try ensurePolicy(context, .transfer_sender, from);
        try ensurePolicy(context, .transfer_receiver, to);
    }
    try moveBalance(context, from, to, amount);
}

pub fn transferV2(context: *Context, to: [20]u8, amount: u256, privileged: bool) Error!void {
    try ensureNotPaused(context, .transfer);
    const from = context.caller;
    if (receiverRejected(context, to)) return context.revertWord(ERROR_INVALID_RECEIVER, addressWord(to));
    if (isZero(from)) return context.revertWord(ERROR_INVALID_SENDER, addressWord(from));
    if (!privileged) try ensureTransferPolicies(context, from, to);
    try moveBalance(context, from, to, amount);
}

pub fn transferFromV2(context: *Context, from: [20]u8, to: [20]u8, amount: u256, privileged: bool) Error!void {
    try ensureNotPaused(context, .transfer);
    if (receiverRejected(context, to)) return context.revertWord(ERROR_INVALID_RECEIVER, addressWord(to));
    if (isZero(from)) return context.revertWord(ERROR_INVALID_SENDER, addressWord(from));
    const caller = context.caller;
    const allowance = try context.sload(allowanceSlot(from, caller));
    const is_infinite = allowance == std.math.maxInt(u256);
    if (!is_infinite and allowance < amount) {
        return revertWords(context, ERROR_INSUFFICIENT_ALLOWANCE, &.{ addressWord(caller), word(allowance), word(amount) });
    }
    if (!privileged) try ensureTransferPolicies(context, from, to);
    try moveBalance(context, from, to, amount);
    if (!is_infinite) try context.sstore(allowanceSlot(from, caller), allowance - amount);
}

pub fn transferFrom(context: *Context, from: [20]u8, to: [20]u8, amount: u256, privileged: bool) Error!void {
    try ensureNotPaused(context, .transfer);
    if (isZero(to)) return context.revertWord(ERROR_INVALID_RECEIVER, addressWord(to));
    if (isZero(from)) return context.revertWord(ERROR_INVALID_SENDER, addressWord(from));
    const caller = context.caller;
    const allowance = try context.sload(allowanceSlot(from, caller));
    const is_infinite = allowance == std.math.maxInt(u256);
    if (!is_infinite and allowance < amount) {
        return revertWords(context, ERROR_INSUFFICIENT_ALLOWANCE, &.{ addressWord(caller), word(allowance), word(amount) });
    }
    if (!privileged and !same(caller, from)) try ensurePolicy(context, .transfer_executor, caller);
    try transferInner(context, from, to, amount, privileged);
    if (!is_infinite) try context.sstore(allowanceSlot(from, caller), allowance - amount);
}

pub fn approve(context: *Context, owner: [20]u8, spender: [20]u8, amount: u256) Error!void {
    if (isZero(owner)) return context.revertWord(ERROR_INVALID_APPROVER, addressWord(owner));
    if (isZero(spender)) return context.revertWord(ERROR_INVALID_SPENDER, addressWord(spender));
    try context.sstore(allowanceSlot(owner, spender), amount);
    const topics = [3][32]u8{ EVENT_APPROVAL, addressWord(owner), addressWord(spender) };
    try context.emit(&topics, &word(amount));
}

pub fn burnInner(context: *Context, from: [20]u8, amount: u256) Error!void {
    const balance = try balanceOf(context, from);
    if (balance < amount) {
        return revertWords(context, ERROR_INSUFFICIENT_BALANCE, &.{ addressWord(from), word(balance), word(amount) });
    }
    try context.sstore(balanceSlot(from), balance - amount);
    const supply = try context.sload(SLOT_TOTAL_SUPPLY);
    if (supply < amount) return overflow(context);
    try context.sstore(SLOT_TOTAL_SUPPLY, supply - amount);
    try emitTransfer(context, from, ZERO_ADDRESS, amount);
}

pub fn grantRoleUnchecked(context: *Context, role: u256, account: [20]u8, sender: [20]u8) Error!void {
    if (try hasRole(context, role, account)) return;
    try context.sstore(roleSlot(role, account), 1);
    if (role == ROLE_DEFAULT_ADMIN) {
        const cnt = try context.sload(SLOT_ADMIN_COUNT);
        if (cnt == std.math.maxInt(u256)) return overflow(context);
        try context.sstore(SLOT_ADMIN_COUNT, cnt + 1);
    }
    const topics = [4][32]u8{ EVENT_ROLE_GRANTED, word(role), addressWord(account), addressWord(sender) };
    try context.emit(&topics, &.{});
}

pub fn revokeRoleUnchecked(context: *Context, role: u256, account: [20]u8, sender: [20]u8) Error!void {
    if (!try hasRole(context, role, account)) return;
    try context.sstore(roleSlot(role, account), 0);
    if (role == ROLE_DEFAULT_ADMIN) {
        const cnt = try context.sload(SLOT_ADMIN_COUNT);
        if (cnt == 0) return overflow(context);
        try context.sstore(SLOT_ADMIN_COUNT, cnt - 1);
    }
    const topics = [4][32]u8{ EVENT_ROLE_REVOKED, word(role), addressWord(account), addressWord(sender) };
    try context.emit(&topics, &.{});
}

const testing = std.testing;

test "b20_core: ERC-7201 root, roles, scopes, and selectors match definitions" {
    const id = std.mem.readInt(u256, &ctx_mod.keccak256("base.b20"), .big);
    const outer = ctx_mod.keccak256(&word(id - 1));
    try testing.expectEqual(ROOT, std.mem.readInt(u256, &outer, .big) & ~@as(u256, 0xff));
    try testing.expectEqual(ROLE_MINT, std.mem.readInt(u256, &ctx_mod.keccak256("MINT_ROLE"), .big));
    try testing.expectEqual(ROLE_SEIZE, std.mem.readInt(u256, &ctx_mod.keccak256("SEIZE_ROLE"), .big));
    try testing.expectEqual(PolicyScope.mint_receiver, PolicyScope.fromId(SCOPE_MINT_RECEIVER).?);
}
