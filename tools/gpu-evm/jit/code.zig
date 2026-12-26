//! Bytecode with its jump destinations.
const std = @import("std");
const op = @import("op.zig");

/// Bytecode of one contract. Bytes past the end read as zero, which is STOP.
pub const Code = struct {
    bytes: []const u8,
    dests: std.DynamicBitSetUnmanaged,

    /// Marks every JUMPDEST that is not push data. `bytes` must outlive the value.
    pub fn init(allocator: std.mem.Allocator, bytes: []const u8) !Code {
        var dests: std.DynamicBitSetUnmanaged = try .initEmpty(allocator, bytes.len);
        errdefer dests.deinit(allocator);
        var pc: usize = 0;
        while (pc < bytes.len) : (pc += 1 + op.immediate(bytes[pc])) {
            if (bytes[pc] == @backingInt(op.Op.jumpdest)) dests.set(pc);
        }
        return .{ .bytes = bytes, .dests = dests };
    }

    pub fn deinit(self: *Code, allocator: std.mem.Allocator) void {
        self.dests.deinit(allocator);
        self.* = undefined;
    }

    pub fn at(self: *const Code, pc: u32) u8 {
        return if (pc < self.bytes.len) self.bytes[pc] else 0;
    }

    /// True when a jump to `target` is valid.
    pub fn dest(self: *const Code, target: u256) bool {
        if (target >= self.bytes.len) return false;
        return self.dests.isSet(@intCast(target));
    }

    /// Operand of the PUSH at `pc`. Missing bytes are zero.
    pub fn push(self: *const Code, pc: u32) u256 {
        const n = op.immediate(self.at(pc));
        return self.word(pc + 1) >> @intCast(256 - 8 * n - @intFromBool(n == 0)) >> @intFromBool(n == 0);
    }

    /// The 32 bytes from `pc` as a number.
    pub fn word(self: *const Code, pc: u32) u256 {
        var data: [32]u8 = @splat(0);
        if (pc < self.bytes.len) {
            const rest = self.bytes[pc..];
            const n = @min(rest.len, 32);
            @memcpy(data[0..n], rest[0..n]);
        }
        return std.mem.readInt(u256, &data, .big);
    }
};

test "push data is not a jump destination and cut pushes are padded" {
    var code = try Code.init(std.testing.allocator, &.{ 0x60, 0x5b, 0x5b, 0x5f, 0x61, 0x12 });
    defer code.deinit(std.testing.allocator);
    try std.testing.expect(!code.dest(1));
    try std.testing.expect(code.dest(2));
    try std.testing.expect(!code.dest(1 << 200));
    try std.testing.expectEqual(@as(u256, 0x5b), code.push(0));
    try std.testing.expectEqual(@as(u256, 0), code.push(3));
    try std.testing.expectEqual(@as(u256, 0x1200), code.push(4));
    try std.testing.expectEqual(@as(u8, 0), code.at(99));
}
