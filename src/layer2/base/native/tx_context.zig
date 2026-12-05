//! Cobalt TxContext (0x8130..aa02) and NonceManager (0x8130..aa01) native precompiles.
//! Mirrors base/base `crates/common/precompiles` and needlefish `src/execution/evm/native.zig`.

const std = @import("std");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;
const Error = ctx_mod.Error;

fn hex20(comptime text: *const [40]u8) [20]u8 {
    var out: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch @compileError("invalid hex20");
    return out;
}

pub const TX_CONTEXT_ADDRESS = hex20("813000000000000000000000000000000000aa02");
pub const NONCE_MANAGER_ADDRESS = hex20("813000000000000000000000000000000000aa01");

pub const SELECTOR_GET_TRANSACTION_SENDER = [4]u8{ 0xbe, 0xad, 0x3f, 0x50 };
pub const SELECTOR_GET_TRANSACTION_PAYER = [4]u8{ 0x69, 0x0b, 0x3a, 0x9d };
pub const SELECTOR_GET_TRANSACTION_SENDER_ACTOR_ID = [4]u8{ 0xe1, 0x4f, 0xe3, 0xf3 };

/// ERC-7201 root of `base.nonce_manager`; field 0 is `nonces`.
pub const NONCE_MANAGER_ROOT: u256 = 0x9d3ea32ad25774a46482ebbae019e8da4242109d164d324a59aa787515b9fe00;
pub const SELECTOR_GET_NONCE = [4]u8{ 0x89, 0x53, 0x58, 0x03 };
pub const SELECTOR_PROTOCOL_NONCE_NOT_SUPPORTED = [4]u8{ 0x1b, 0xc8, 0x1c, 0xa9 };

pub fn dispatchTxContext(context: *Context, input: []const u8) Error![]const u8 {
    if (context.value != 0) return context.revertSelector(ctx_mod.SELECTOR_NON_PAYABLE);
    const selector = ctx_mod.selectorOf(input);
    const slot: u256 = if (std.mem.eql(u8, &selector, &SELECTOR_GET_TRANSACTION_SENDER))
        0
    else if (std.mem.eql(u8, &selector, &SELECTOR_GET_TRANSACTION_PAYER))
        1
    else if (std.mem.eql(u8, &selector, &SELECTOR_GET_TRANSACTION_SENDER_ACTOR_ID))
        2
    else
        return context.revertSelector(selector);
    const raw = try context.tloadUnmetered(slot);
    var word: [32]u8 = undefined;
    if (raw == 0) {
        word = ctx_mod.addressWord(context.origin);
    } else if (slot == 2) {
        std.mem.writeInt(u256, &word, raw, .big);
    } else {
        std.mem.writeInt(u256, &word, raw & std.math.maxInt(u160), .big);
    }
    try context.charge(3);
    return context.writeWord(word);
}

pub fn nonceSlot(account: [20]u8, key: u256) u256 {
    const inner = ctx_mod.mappingSlot(ctx_mod.addressWord(account), NONCE_MANAGER_ROOT);
    return ctx_mod.mappingSlot(ctx_mod.u256Word(key), inner);
}

pub fn dispatchNonceManager(context: *Context, input: []const u8) Error![]const u8 {
    if (context.value != 0) return context.revertSelector(ctx_mod.SELECTOR_NON_PAYABLE);
    try context.chargeCalldata(input);
    const selector = ctx_mod.selectorOf(input);
    if (!std.mem.eql(u8, &selector, &SELECTOR_GET_NONCE)) return context.revertSelector(selector);
    const account_word = ctx_mod.argument(input, 0) orelse return context.revertSelector(selector);
    const key_word = ctx_mod.argument(input, 1) orelse return context.revertSelector(selector);
    const account = ctx_mod.argumentAddress(account_word) orelse return context.revertSelector(selector);
    const key = std.mem.readInt(u256, key_word, .big);
    if (key == 0) return context.revertSelector(SELECTOR_PROTOCOL_NONCE_NOT_SUPPORTED);
    const stored = try context.sload(nonceSlot(account, key));
    var word: [32]u8 = @splat(0);
    std.mem.writeInt(u64, word[24..32], @truncate(stored), .big);
    return context.writeWord(word);
}

const testing = std.testing;

test "tx_context and nonce_manager: selectors and ERC-7201 root match definitions" {
    const checks = .{
        .{ "getTransactionSender()", &SELECTOR_GET_TRANSACTION_SENDER },
        .{ "getTransactionPayer()", &SELECTOR_GET_TRANSACTION_PAYER },
        .{ "getTransactionSenderActorId()", &SELECTOR_GET_TRANSACTION_SENDER_ACTOR_ID },
        .{ "getNonce(address,uint256)", &SELECTOR_GET_NONCE },
        .{ "ProtocolNonceNotSupported()", &SELECTOR_PROTOCOL_NONCE_NOT_SUPPORTED },
    };
    inline for (checks) |check| {
        try testing.expectEqualSlices(u8, ctx_mod.keccak256(check[0])[0..4], check[1]);
    }
    const id = std.mem.readInt(u256, &ctx_mod.keccak256("base.nonce_manager"), .big);
    const outer = ctx_mod.keccak256(&ctx_mod.u256Word(id - 1));
    try testing.expectEqual(NONCE_MANAGER_ROOT, std.mem.readInt(u256, &outer, .big) & ~@as(u256, 0xff));
}
