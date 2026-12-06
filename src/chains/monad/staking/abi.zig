//! Solidity ABI decoding and encoding used by the staking precompile.
//!
//! Mirrors `category/execution/ethereum/core/contract/abi_decode.hpp` and `abi_encode.hpp`.
//! Decoding is lax like upstream `abi_decode_fixed`: each value is the low `sizeof(T)`
//! bytes of its 32-byte word and dirty high bytes are ignored; fewer than 32 remaining
//! bytes is `InputTooShort`. `abi_decode_bytes_tail<N>` requires a length word equal to
//! `N` followed by `N` bytes padded to 32. `AbiEncoder` puts static words in the head and
//! dynamic values in the tail behind a head offset word.

const std = @import("std");
const errors = @import("errors.zig");
const storage = @import("storage.zig");

pub const Address = storage.Address;
const Revert = errors.Revert;

/// Consuming reader over calldata after the selector (`byte_string_view &enc`).
pub const Reader = struct {
    data: []const u8,

    fn word(self: *Reader) Revert!*const [32]u8 {
        if (self.data.len < 32) return error.AbiInputTooShort;
        const w = self.data[0..32];
        self.data = self.data[32..];
        return w;
    }

    pub fn u256Word(self: *Reader) Revert!u256 {
        return std.mem.readInt(u256, try self.word(), .big);
    }

    pub fn u64Word(self: *Reader) Revert!u64 {
        return std.mem.readInt(u64, (try self.word())[24..32], .big);
    }

    pub fn u32Word(self: *Reader) Revert!u32 {
        return std.mem.readInt(u32, (try self.word())[28..32], .big);
    }

    pub fn u8Word(self: *Reader) Revert!u8 {
        return (try self.word())[31];
    }

    pub fn address(self: *Reader) Revert!Address {
        return .{ .bytes = (try self.word())[12..32].* };
    }

    /// `abi_decode_bytes_tail<N>`.
    pub fn bytesTail(self: *Reader, comptime n: usize) Revert![n]u8 {
        const len = try self.u256Word();
        if (len != n) return error.AbiLengthMismatch;
        const padded = comptime std.mem.alignForward(usize, n, 32);
        if (self.data.len < padded) return error.AbiInputTooShort;
        const out = self.data[0..n].*;
        self.data = self.data[padded..];
        return out;
    }

    /// Upstream `if (!input.empty()) return StakingError::InvalidInput;`.
    pub fn expectEnd(self: Reader) Revert!void {
        if (self.data.len != 0) return error.StakingInvalidInput;
    }
};

/// `abi_encode_uint` of any unsigned value up to 256 bits.
pub fn uintWord(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

/// `abi_encode_address`.
pub fn addressWord(value: Address) [32]u8 {
    var out: [32]u8 = @splat(0);
    out[12..32].* = value.bytes;
    return out;
}

/// `byte_string{abi_encode_bool(true)}` etc.: a single owned 32-byte word.
pub fn encodeWord(allocator: std.mem.Allocator, w: [32]u8) std.mem.Allocator.Error![]u8 {
    const out = try allocator.alloc(u8, 32);
    @memcpy(out, &w);
    return out;
}

/// `AbiEncoder`. `deinit` frees the scratch buffers; `finish` returns an owned slice.
pub const Encoder = struct {
    allocator: std.mem.Allocator,
    head: std.ArrayList(u8) = .empty,
    tail: std.ArrayList(u8) = .empty,
    /// (head position, tail size at insertion) of every dynamic value.
    offsets: [max_dynamic][2]usize = undefined,
    dynamic_count: usize = 0,

    const max_dynamic = 4;

    pub fn init(allocator: std.mem.Allocator) Encoder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Encoder) void {
        self.head.deinit(self.allocator);
        self.tail.deinit(self.allocator);
    }

    pub fn addWord(self: *Encoder, w: [32]u8) std.mem.Allocator.Error!void {
        try self.head.appendSlice(self.allocator, &w);
    }

    pub fn addUint(self: *Encoder, value: u256) std.mem.Allocator.Error!void {
        try self.addWord(uintWord(value));
    }

    pub fn addAddress(self: *Encoder, value: Address) std.mem.Allocator.Error!void {
        try self.addWord(addressWord(value));
    }

    pub fn addBool(self: *Encoder, value: bool) std.mem.Allocator.Error!void {
        try self.addUint(@intFromBool(value));
    }

    fn beginDynamic(self: *Encoder) anyerror!void {
        if (self.dynamic_count == max_dynamic) return error.StakingInvariantViolated;
        self.offsets[self.dynamic_count] = .{ self.head.items.len, self.tail.items.len };
        self.dynamic_count += 1;
        try self.addWord(@splat(0));
    }

    /// `add_bytes`: length word, data, zero padding to 32.
    pub fn addBytes(self: *Encoder, data: []const u8) anyerror!void {
        try self.beginDynamic();
        try self.tail.appendSlice(self.allocator, &uintWord(data.len));
        try self.tail.appendSlice(self.allocator, data);
        const padding = std.mem.alignForward(usize, data.len, 32) - data.len;
        try self.tail.appendNTimes(self.allocator, 0, padding);
    }

    /// `add_uint_array`: length word then one word per element.
    pub fn addUintArray(self: *Encoder, values: []const u64) anyerror!void {
        try self.beginDynamic();
        try self.tail.appendSlice(self.allocator, &uintWord(values.len));
        for (values) |v| try self.tail.appendSlice(self.allocator, &uintWord(v));
    }

    /// `add_address_array`: length word then one word per element.
    pub fn addAddressArray(self: *Encoder, values: []const Address) anyerror!void {
        try self.beginDynamic();
        try self.tail.appendSlice(self.allocator, &uintWord(values.len));
        for (values) |v| try self.tail.appendSlice(self.allocator, &addressWord(v));
    }

    /// `encode_final`: patches every offset to `head.size() + tail_cumsum`, returns
    /// `head ++ tail`. The caller owns the returned slice.
    pub fn finish(self: *Encoder) std.mem.Allocator.Error![]u8 {
        const head_len = self.head.items.len;
        for (self.offsets[0..self.dynamic_count]) |entry| {
            const offset: u256 = @as(u256, head_len) + entry[1];
            self.head.items[entry[0]..][0..32].* = uintWord(offset);
        }
        const out = try self.allocator.alloc(u8, head_len + self.tail.items.len);
        @memcpy(out[0..head_len], self.head.items);
        @memcpy(out[head_len..], self.tail.items);
        return out;
    }
};

const testing = std.testing;

test "Monad staking: lax fixed decoding ignores dirty high bytes" {
    var input: [96]u8 = @splat(0xff);
    input[24..32].* = .{ 0, 0, 0, 0, 0, 0, 0, 7 };
    input[63] = 9;
    var r = Reader{ .data = &input };
    try testing.expectEqual(@as(u64, 7), try r.u64Word());
    try testing.expectEqual(@as(u8, 9), try r.u8Word());
    try testing.expectEqual(@as(u32, 0xffffffff), try r.u32Word());
    try testing.expectError(error.AbiInputTooShort, r.u64Word());
    try r.expectEnd();
    var short = Reader{ .data = input[0..31] };
    try testing.expectError(error.AbiInputTooShort, short.u256Word());
    var extra = Reader{ .data = input[0..33] };
    _ = try extra.u256Word();
    try testing.expectError(error.StakingInvalidInput, extra.expectEnd());
}

test "Monad staking: bytes tail requires exact length and padded payload" {
    var buf: [32 + 64]u8 = @splat(0);
    buf[31] = 33;
    buf[32] = 0xaa;
    var r = Reader{ .data = &buf };
    const got = try r.bytesTail(33);
    try testing.expectEqual(@as(u8, 0xaa), got[0]);
    try r.expectEnd();
    buf[31] = 34;
    r = Reader{ .data = &buf };
    try testing.expectError(error.AbiLengthMismatch, r.bytesTail(33));
    buf[31] = 33;
    r = Reader{ .data = buf[0..95] };
    try testing.expectError(error.AbiInputTooShort, r.bytesTail(33));
}

test "Monad staking: AbiEncoder head and tail layout" {
    var enc = Encoder.init(testing.allocator);
    defer enc.deinit();
    try enc.addBool(true);
    try enc.addBytes(&.{ 1, 2, 3 });
    try enc.addUintArray(&.{ 5, 6 });
    const out = try enc.finish();
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, 96 + 64 + 96), out.len);
    try testing.expectEqual(@as(u8, 1), out[31]);
    try testing.expectEqual(@as(u8, 96), out[63]);
    try testing.expectEqual(@as(u8, 160), out[95]);
    try testing.expectEqual(@as(u8, 3), out[127]);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 0 }, out[128..132]);
    try testing.expectEqual(@as(u8, 2), out[191]);
    try testing.expectEqual(@as(u8, 6), out[255]);
}
