//! Contract code in GPU-visible memory: records, bytes and jump destination bitmaps.
const std = @import("std");
const abi = @import("abi.zig");
const device = @import("device.zig");
const mem = @import("engine_mem.zig");

const Keccak = std.crypto.hash.sha3.Keccak256;

/// Zero bytes that follow every code (abi.h: at least 36).
pub const pad: usize = 36;
/// Bytes at offset 0 that stay zero: the empty code lives there.
const reserved_bytes: u32 = 64;
const max_codes: u32 = abi.code_mask;

/// Entries in use. Kernels extend them through GE_CT_CODES, GE_CT_CODE_BYTES and GE_CT_JUMP_WORDS.
pub const Used = struct { codes: u32 = 0, bytes: u32 = 0, words: u32 = 0 };

/// Sets bit pc for every JUMPDEST byte that is not push data.
pub fn markJumpdests(code: []const u8, bitmap: []u32) void {
    @memset(bitmap, 0);
    var pc: usize = 0;
    while (pc < code.len) : (pc += 1) {
        const op = code[pc];
        if (op == 0x5b) bitmap[pc / 32] |= @as(u32, 1) << @intCast(pc % 32);
        if (op >= 0x60 and op <= 0x7f) pc += op - 0x5f;
    }
}

/// True for an EIP-7702 designator: 0xef0100 followed by an address.
pub fn isDelegation(code: []const u8) bool {
    return code.len == 23 and std.mem.eql(u8, code[0..3], &.{ 0xef, 0x01, 0x00 });
}

pub fn hash(code: []const u8) abi.U256 {
    var digest: [32]u8 = undefined;
    Keccak.hash(code, &digest, .{});
    return abi.U256.from(std.mem.readInt(u256, &digest, .big));
}

pub const Arena = struct {
    allocator: std.mem.Allocator,
    dev: device.Device,
    records: device.Buffer,
    bytes: device.Buffer,
    words: device.Buffer,
    /// Code records, code bytes and bitmap words the buffers can hold.
    caps: Used,
    used: Used = .{},
    /// Codes added by the host, so that accounts with equal code share one record.
    known: std.hash_map.AutoHashMapUnmanaged([8]u32, u32) = .empty,
    /// Bumped whenever any backing GPU buffer is reallocated.
    layout_gen: u64 = 1,

    pub fn init(allocator: std.mem.Allocator, dev: device.Device, caps: Used) !Arena {
        var handle = dev;
        var records = try handle.buffer(@as(usize, caps.codes) * @sizeOf(abi.CodeRec));
        errdefer records.deinit();
        var bytes = try handle.buffer(caps.bytes);
        errdefer bytes.deinit();
        const words = try handle.buffer(@as(usize, caps.words) * 4);
        var self: Arena = .{
            .allocator = allocator,
            .dev = dev,
            .records = records,
            .bytes = bytes,
            .words = words,
            .caps = caps,
        };
        self.clear();
        return self;
    }

    pub fn deinit(self: *Arena) void {
        self.known.deinit(self.allocator);
        self.records.deinit();
        self.bytes.deinit();
        self.words.deinit();
        self.* = undefined;
    }

    /// Forgets every code except record 0, the empty code.
    pub fn clear(self: *Arena) void {
        self.known.clearRetainingCapacity();
        self.used = .{ .codes = 1, .bytes = reserved_bytes, .words = 1 };
        @memset(self.bytes.ptr[0..reserved_bytes], 0);
        self.words.slice(u32)[0] = 0;
        self.records.slice(abi.CodeRec)[0] = .{ .hash = hash("") };
    }

    /// Returns the record of `code`, adding it when no equal code was added before.
    pub fn add(self: *Arena, code: []const u8) !u32 {
        if (code.len == 0) return 0;
        const digest = hash(code);
        if (self.known.get(digest.l)) |id| return id;
        const span = std.mem.alignForward(usize, code.len + pad, 64);
        const bits = (code.len + 31) / 32;
        try self.reserve(1, span, bits);
        try self.known.put(self.allocator, digest.l, self.used.codes);
        const id = self.used.codes;
        const room = self.bytes.ptr[self.used.bytes..][0..span];
        @memcpy(room[0..code.len], code);
        @memset(room[code.len..], 0);
        markJumpdests(code, self.words.slice(u32)[self.used.words..][0..bits]);
        self.records.slice(abi.CodeRec)[id] = .{
            .off = self.used.bytes,
            .len = @intCast(code.len),
            .jumpdests = self.used.words,
            .hash = digest,
            .flags = if (isDelegation(code)) abi.code_delegation else 0,
        };
        self.used.codes += 1;
        self.used.bytes += @intCast(span);
        self.used.words += @intCast(bits);
        return id;
    }

    /// Makes room for more entries. Record ids and offsets stay the same.
    pub fn reserve(self: *Arena, codes: usize, bytes: usize, words: usize) !void {
        const need_codes = try mem.capacity(self.caps.codes, self.used.codes + codes, max_codes);
        const need_bytes = try mem.capacity(self.caps.bytes, self.used.bytes + bytes, 1 << 31);
        const need_words = try mem.capacity(self.caps.words, self.used.words + words, 1 << 27);
        const size = @sizeOf(abi.CodeRec);
        if (need_codes != self.caps.codes) {
            try mem.resize(&self.dev, &self.records, self.used.codes * size, @as(usize, need_codes) * size);
            self.caps.codes = need_codes;
            self.layout_gen += 1;
        }
        if (need_bytes != self.caps.bytes) {
            try mem.resize(&self.dev, &self.bytes, self.used.bytes, need_bytes);
            self.caps.bytes = need_bytes;
            self.layout_gen += 1;
        }
        if (need_words != self.caps.words) {
            try mem.resize(&self.dev, &self.words, @as(usize, self.used.words) * 4, @as(usize, need_words) * 4);
            self.caps.words = need_words;
            self.layout_gen += 1;
        }
    }

    pub fn record(self: *const Arena, id: u32) *abi.CodeRec {
        return &self.records.slice(abi.CodeRec)[id & abi.code_mask];
    }

    /// The bytes of a code. Valid until the arena grows.
    pub fn read(self: *const Arena, id: u32) []const u8 {
        const rec = self.record(id);
        return self.bytes.ptr[rec.off..][0..rec.len];
    }
};

test "jump destinations inside push data do not count" {
    var bitmap: [2]u32 = undefined;
    // JUMPDEST, PUSH1 0x5b, JUMPDEST, PUSH2 0x5b5b, JUMPDEST, PUSH32 (cut off)
    const code = [_]u8{ 0x5b, 0x60, 0x5b, 0x5b, 0x61, 0x5b, 0x5b, 0x5b, 0x7f, 0x5b };
    markJumpdests(&code, bitmap[0..1]);
    try std.testing.expectEqual(@as(u32, 0b1000_1001), bitmap[0]);
    var long: [40]u8 = @splat(0x5b);
    long[6] = 0x7f; // PUSH32 hides bytes 7..38
    markJumpdests(&long, &bitmap);
    try std.testing.expectEqual([2]u32{ 0b11_1111, 1 << 7 }, bitmap);
}

test "only a 23 byte designator is a delegation" {
    var designator: [23]u8 = @splat(7);
    designator[0..3].* = .{ 0xef, 0x01, 0x00 };
    try std.testing.expect(isDelegation(&designator));
    try std.testing.expect(!isDelegation(designator[0..22]));
    designator[2] = 1;
    try std.testing.expect(!isDelegation(&designator));
}
