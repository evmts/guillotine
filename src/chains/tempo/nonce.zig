//! Nonce manager precompile (`0x4E4F4E4345…`, ASCII "NONCE"): 2D nonces and the
//! expiring-nonce replay set.
//!
//! Mirrors `tempoxyz/tempo` `crates/precompiles/src/nonce/{mod,dispatch}.rs`.
//! The protocol nonce (`nonce_key == 0`) lives in account state, not here. A
//! transaction with `nonce_key != 0` consumes `nonces[account][nonce_key]`. From T1,
//! `nonce_key == U256::MAX` selects an expiring nonce instead: the transaction hash
//! is held in a ring buffer until `valid_before`, so no per-account state is kept.

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("abi.zig");
const storage = @import("storage.zig");
const system_contracts = @import("system_contracts.zig");

pub const Address = primitives.Address;
const Ctx = storage.Ctx;
const sel = abi.nonce;
pub const ADDRESS = system_contracts.NONCE_MANAGER;
/// `TEMPO_EXPIRING_NONCE_KEY`.
pub const EXPIRING_NONCE_KEY: u256 = std.math.maxInt(u256);

/// Storage slots (`NonceManager` struct order).
pub const slots = struct {
    pub const NONCES: u256 = 0;
    pub const EXPIRING_NONCE_SEEN: u256 = 1;
    pub const EXPIRING_NONCE_RING: u256 = 2;
    pub const EXPIRING_NONCE_RING_PTR: u256 = 3;

    /// `keccak256(pad(nonce_key) ++ keccak256(pad(account) ++ 0))`.
    pub fn nonce(account: Address, nonce_key: u256) u256 {
        return storage.mapSlot2(storage.addressWord(account), nonce_key, NONCES);
    }
    pub fn seen(hash: u256) u256 {
        return storage.mapSlot(hash, EXPIRING_NONCE_SEEN);
    }
    pub fn ring(index: u32) u256 {
        return storage.mapSlot(index, EXPIRING_NONCE_RING);
    }
};

/// `get_nonce`: the next nonce of `account` under a non-zero `nonce_key`.
pub fn getNonce(ctx: *Ctx, account: Address, nonce_key: u256) anyerror!u64 {
    if (nonce_key == 0) return ctx.revert(sel.ProtocolNonceNotSupported);
    return @truncate(try ctx.sload(ADDRESS, slots.nonce(account, nonce_key)));
}

/// `increment_nonce`: consume one nonce and emit `NonceIncremented`. Returns the new value.
pub fn incrementNonce(ctx: *Ctx, account: Address, nonce_key: u256) anyerror!u64 {
    if (nonce_key == 0) return ctx.revert(sel.InvalidNonceKey);
    const slot = slots.nonce(account, nonce_key);
    const current: u64 = @truncate(try ctx.sload(ADDRESS, slot));
    const next = std.math.add(u64, current, 1) catch return ctx.revert(sel.NonceOverflow);
    try ctx.sstore(ADDRESS, slot, next);
    var data: [32]u8 = undefined;
    std.mem.writeInt(u256, &data, next, .big);
    try ctx.emit(ADDRESS, &.{ sel.NonceIncremented, storage.addressWord(account), nonce_key }, &data);
    return next;
}

/// `check_and_mark_expiring_nonce` (T1+): reject a replayed hash, evict the expired
/// entry under the ring pointer, record `hash` until `valid_before`, advance the pointer.
pub fn checkAndMarkExpiringNonce(ctx: *Ctx, hash: u256, valid_before: u64) anyerror!void {
    const now = ctx.timestamp;
    const max_expiry = ctx.spec.expiringNonceMaxExpirySecs();
    const capacity = ctx.spec.expiringNonceSetCapacity();
    if (valid_before <= now or valid_before > now +| max_expiry) {
        return ctx.revert(sel.InvalidExpiringNonceExpiry);
    }
    const seen_expiry = try ctx.sload(ADDRESS, slots.seen(hash));
    if (seen_expiry != 0 and seen_expiry > now) return ctx.revert(sel.ExpiringNonceReplay);

    const ptr: u32 = @truncate(try ctx.sload(ADDRESS, slots.EXPIRING_NONCE_RING_PTR));
    const old_hash = try ctx.sload(ADDRESS, slots.ring(ptr));
    if (old_hash != 0) {
        const old_expiry = try ctx.sload(ADDRESS, slots.seen(old_hash));
        if (old_expiry != 0 and old_expiry > now) return ctx.revert(sel.ExpiringNonceSetFull);
        try ctx.sstore(ADDRESS, slots.seen(old_hash), 0);
    }
    try ctx.sstore(ADDRESS, slots.ring(ptr), hash);
    try ctx.sstore(ADDRESS, slots.seen(hash), valid_before);
    const next: u32 = if (ptr +| 1 >= capacity) 0 else ptr + 1;
    try ctx.sstore(ADDRESS, slots.EXPIRING_NONCE_RING_PTR, next);
}

/// `NonceManager::call`: `getNonce(address,uint256)` is the only ABI method.
pub fn call(ctx: *Ctx, input: []const u8) anyerror!void {
    ctx.out_len = 0;
    try ctx.chargeInput(input.len);
    const s = abi.selectorOf(input) orelse return error.Halt;
    if (!std.mem.eql(u8, &s, &sel.get_nonce)) return abi.unknownSelector(ctx, s);
    const args = abi.Args.init(ctx, input);
    const account = try args.address(0);
    ctx.ret(&.{try getNonce(ctx, account, try args.word(1))});
}

const testing = std.testing;
const MemState = @import("mem_state_test.zig").MemState;

test "2D nonces are per account and key, increment by one and emit NonceIncremented" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    var ctx = Ctx{ .state = mem.state(), .gas_left = 1_000_000 };
    const alice = Address.fromU256(0xA11CE);
    const bob = Address.fromU256(0xB0B);

    try testing.expectError(error.Revert, getNonce(&ctx, alice, 0));
    try testing.expectEqualSlices(u8, &sel.ProtocolNonceNotSupported, ctx.revertData());
    try testing.expectError(error.Revert, incrementNonce(&ctx, alice, 0));
    try testing.expectEqualSlices(u8, &sel.InvalidNonceKey, ctx.revertData());

    try testing.expectEqual(@as(u64, 0), try getNonce(&ctx, alice, 7));
    try testing.expectEqual(@as(u64, 1), try incrementNonce(&ctx, alice, 7));
    try testing.expectEqual(@as(u64, 2), try incrementNonce(&ctx, alice, 7));
    try testing.expectEqual(@as(u64, 2), try getNonce(&ctx, alice, 7));
    try testing.expectEqual(@as(u64, 0), try getNonce(&ctx, alice, 8));
    try testing.expectEqual(@as(u64, 0), try getNonce(&ctx, bob, 7));
    try testing.expectEqual(@as(usize, 2), mem.logs.items.len);
    try testing.expectEqual(sel.NonceIncremented, mem.logs.items[0].topic0);

    try mem.set(ADDRESS, slots.nonce(bob, 9), std.math.maxInt(u64));
    try testing.expectError(error.Revert, incrementNonce(&ctx, bob, 9));
    try testing.expectEqualSlices(u8, &sel.NonceOverflow, ctx.revertData());

    var input: [68]u8 = @splat(0);
    @memcpy(input[0..4], &sel.get_nonce);
    @memcpy(input[16..36], &alice.bytes);
    input[67] = 7;
    try call(&ctx, &input);
    try testing.expectEqual(@as(u8, 2), ctx.output()[31]);
    try testing.expectError(error.Revert, call(&ctx, &.{ 9, 9, 9, 9 }));
}

test "expiring nonces reject replays and bad windows, evict expired ring entries" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    var ctx = Ctx{ .state = mem.state(), .metered = false, .spec = .T1, .timestamp = 1_000 };

    try testing.expectError(error.Revert, checkAndMarkExpiringNonce(&ctx, 0xAA, 1_000));
    try testing.expectEqualSlices(u8, &sel.InvalidExpiringNonceExpiry, ctx.revertData());
    try testing.expectError(error.Revert, checkAndMarkExpiringNonce(&ctx, 0xAA, 1_031));
    try checkAndMarkExpiringNonce(&ctx, 0xAA, 1_030);
    try testing.expectEqual(@as(u256, 1_030), mem.get(ADDRESS, slots.seen(0xAA)));
    try testing.expectEqual(@as(u256, 0xAA), mem.get(ADDRESS, slots.ring(0)));
    try testing.expectEqual(@as(u256, 1), mem.get(ADDRESS, slots.EXPIRING_NONCE_RING_PTR));
    try testing.expectError(error.Revert, checkAndMarkExpiringNonce(&ctx, 0xAA, 1_010));
    try testing.expectEqualSlices(u8, &sel.ExpiringNonceReplay, ctx.revertData());

    // Wrap the pointer onto the live entry: the set is full until it expires.
    try mem.set(ADDRESS, slots.EXPIRING_NONCE_RING_PTR, 0);
    try testing.expectError(error.Revert, checkAndMarkExpiringNonce(&ctx, 0xBB, 1_020));
    try testing.expectEqualSlices(u8, &sel.ExpiringNonceSetFull, ctx.revertData());
    ctx.timestamp = 1_030;
    try checkAndMarkExpiringNonce(&ctx, 0xBB, 1_040);
    try testing.expectEqual(@as(u256, 0), mem.get(ADDRESS, slots.seen(0xAA)));
    try testing.expectEqual(@as(u256, 0xBB), mem.get(ADDRESS, slots.ring(0)));
    // The expired hash may be used again.
    try checkAndMarkExpiringNonce(&ctx, 0xAA, 1_050);

    try mem.set(ADDRESS, slots.EXPIRING_NONCE_RING_PTR, 299_999);
    try checkAndMarkExpiringNonce(&ctx, 0xCC, 1_050);
    try testing.expectEqual(@as(u256, 0), mem.get(ADDRESS, slots.EXPIRING_NONCE_RING_PTR));
    // T11 widens the window to 300 s; use a free ring slot.
    try mem.set(ADDRESS, slots.EXPIRING_NONCE_RING_PTR, 5);
    ctx.spec = .T11;
    try checkAndMarkExpiringNonce(&ctx, 0xDD, 1_330);
    try testing.expectError(error.Revert, checkAndMarkExpiringNonce(&ctx, 0xEE, 1_331));
}
