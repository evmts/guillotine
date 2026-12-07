//! Solidity-compatible dynamic string/bytes storage for Base native precompiles.
//! Mirrors needlefish `src/execution/evm/native_storage.zig` and base/base `bytes_like.rs`.

const std = @import("std");
const invariant = @import("../../invariant.zig");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;
const Error = ctx_mod.Error;

pub const BYTES_LENGTH_MAX = 4096;
const PANIC_OVERFLOW: u256 = 0x11;

fn dataSlot(base_slot: u256) u256 {
    return std.mem.readInt(u256, &ctx_mod.keccak256(&ctx_mod.u256Word(base_slot)), .big);
}

fn isLong(value: u256) bool {
    return value & 1 != 0;
}

fn chunks(length: u64) u64 {
    return (length + 31) / 32;
}

fn storedLength(context: *Context, value: u256) Error!u64 {
    if (isLong(value)) {
        const length = (value - 1) >> 1;
        if (length > std.math.maxInt(u32)) {
            return context.revertWord(ctx_mod.ERROR_PANIC, ctx_mod.u256Word(PANIC_OVERFLOW));
        }
        return @intCast(length);
    }
    const length = @as(u8, @truncate(value)) / 2;
    if (length > 31) return context.revertWord(ctx_mod.ERROR_PANIC, ctx_mod.u256Word(PANIC_OVERFLOW));
    return length;
}

pub fn load(context: *Context, base_slot: u256) Error![]const u8 {
    const value = try context.sload(base_slot);
    const length = try storedLength(context, value);
    const len_usize = std.math.cast(usize, length) orelse return error.OutOfMemory;
    const buffer = try context.ensureScratch(len_usize);
    if (!isLong(value)) {
        invariant.assert(len_usize <= 31, "native storage.load: short string length exceeds 31");
        const word = ctx_mod.u256Word(value);
        @memcpy(buffer[0..len_usize], word[0..len_usize]);
        return buffer[0..len_usize];
    }
    const start = dataSlot(base_slot);
    var index: u64 = 0;
    while (index < chunks(length)) : (index += 1) {
        const word = ctx_mod.u256Word(try context.sload(start +% index));
        const offset: usize = @intCast(index * 32);
        const take: usize = @intCast(@min(32, length - index * 32));
        @memcpy(buffer[offset..][0..take], word[0..take]);
    }
    return buffer[0..len_usize];
}

pub fn store(context: *Context, base_slot: u256, bytes: []const u8) Error!void {
    if (bytes.len > BYTES_LENGTH_MAX) return context.revertWord(ctx_mod.ERROR_PANIC, ctx_mod.u256Word(PANIC_OVERFLOW));
    const new_chunks: u64 = if (bytes.len <= 31) 0 else chunks(bytes.len);
    invariant.assert(
        (bytes.len <= 31) == (new_chunks == 0),
        "native storage.store: chunk count inconsistent with short threshold",
    );
    if (context.isCobalt()) {
        if (context.is_static) return error.WriteProtection;
        try clearStaleTail(context, base_slot, new_chunks);
    }
    if (bytes.len <= 31) {
        var word: [32]u8 = @splat(0);
        @memcpy(word[0..bytes.len], bytes);
        word[31] = @intCast(bytes.len * 2);
        return context.sstore(base_slot, std.mem.readInt(u256, &word, .big));
    }
    try context.sstore(base_slot, @as(u256, bytes.len) * 2 + 1);
    const start = dataSlot(base_slot);
    var index: u64 = 0;
    while (index < new_chunks) : (index += 1) {
        const offset = index * 32;
        const take = @min(32, bytes.len - offset);
        var word: [32]u8 = @splat(0);
        @memcpy(word[0..take], bytes[offset..][0..take]);
        try context.sstore(start +% index, std.mem.readInt(u256, &word, .big));
    }
}

fn clearStaleTail(context: *Context, base_slot: u256, new_chunks: u64) Error!void {
    const previous = try context.sload(base_slot);
    if (!isLong(previous)) return;
    const old_chunks = chunks(try storedLength(context, previous));
    if (new_chunks >= old_chunks) return;
    const start = dataSlot(base_slot);
    var index = new_chunks;
    while (index < old_chunks) : (index += 1) try context.sstore(start +% index, 0);
}

pub fn delete(context: *Context, base_slot: u256) Error!void {
    const value = try context.sload(base_slot);
    if (isLong(value)) {
        const start = dataSlot(base_slot);
        const count = chunks(try storedLength(context, value));
        var index: u64 = 0;
        while (index < count) : (index += 1) try context.sstore(start +% index, 0);
    }
    try context.sstore(base_slot, 0);
}

const testing = std.testing;

test "native storage: chunk and short/long encoding math" {
    try testing.expectEqual(@as(u64, 0), chunks(0));
    try testing.expectEqual(@as(u64, 1), chunks(1));
    try testing.expectEqual(@as(u64, 1), chunks(32));
    try testing.expectEqual(@as(u64, 2), chunks(33));
    try testing.expect(!isLong(62)); // 31-byte short string
    try testing.expect(isLong(65)); // 32-byte long string
}
