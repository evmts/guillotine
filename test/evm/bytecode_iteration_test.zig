//! Count instructions directly, keeping embedded opcodes inside PUSH data.
const std = @import("std");
const testing = std.testing;
const Code = @import("evm").Bytecode(.{});

pub fn exercise(allocator: std.mem.Allocator) !void {
    var empty = try Code.init(allocator, &.{});
    defer empty.deinit();
    var start = empty.createIterator();
    try testing.expect((try start.next()) == null);
    var prng = std.Random.DefaultPrng.init(0x435772fb);
    var bytes: [68]u8 = undefined;
    for (1..33) |width| {
        for (0..width + 1) |available| {
            bytes[0] = 0x58;
            bytes[1] = @intCast(0x5f + width);
            @memset(bytes[2..][0..width], 0x5b);
            const dest = 2 + width;
            bytes[dest] = 0x5b;
            bytes[dest + 1] = bytes[1];
            prng.random().bytes(bytes[dest + 2 ..][0..available]);
            const len = dest + 2 + available;
            var expected: [32]u8 = @splat(0);
            @memcpy(expected[32 - width ..][0..available], bytes[dest + 2 .. len]);
            var code = try Code.init(allocator, bytes[0..len]);
            defer code.deinit();
            try testing.expectEqual(@as(usize, 4), code.opcode_count);
            try testing.expectEqual(@as(usize, 1), code.jumpdest_count);
            for (0..len) |pc| try testing.expectEqual(pc == dest, code.isValidJumpDest(@intCast(pc)));
            var iter = code.createIterator();
            iter.enable_fusion = false;
            for ([_]usize{ 0, 1, dest, dest + 1 }, 0..) |pc, i| {
                try testing.expectEqual(pc, iter.pc);
                const op = (try iter.next()) orelse return error.MissingInstruction;
                switch (i) {
                    0 => try testing.expect(op == .pc and op.pc.value == 0),
                    1 => try testing.expect(op == .push and op.push.size == width),
                    2 => try testing.expect(op == .jumpdest),
                    else => try testing.expect(op == .push and op.push.value == std.mem.readInt(u256, &expected, .big)),
                }
                const next = code.getNextPc(@intCast(pc));
                if (i == 3) try testing.expect(next == null) else try testing.expectEqual(iter.pc, next.?);
            }
            try testing.expectEqual(len, iter.pc);
            try testing.expect((try iter.next()) == null);
            try testing.expect((try iter.next()) == null);
        }
    }
}

test "iteration and jump analysis agree with PUSH data and the end of code" {
    try exercise(testing.allocator);
}
