const std = @import("std");
const common = @import("common.zig");

test "opcode 0x8f differential test" {
    _ = try common.expectOpcodeDifferential(std.testing.allocator, 0x8f, .{
        .expected_success = true,
        .expected_word = 1,
    });
}

test "DUP and SWAP exact depths return every slot across four engines" {
    // Push 1..n for DUPn and 1..n+1 for SWAPn. At the minimum legal depth
    // both expose 1 at the top, but the bottom word distinguishes the two.
    for (1..17) |depth| {
        for ([_]bool{ false, true }) |swap| {
            const count = depth + @intFromBool(swap);
            var code: [17 * 2 + 1 + 17 * 3 + 5]u8 = undefined;
            for (0..count) |i| {
                code[i * 2] = 0x60; // PUSH1
                code[i * 2 + 1] = @intCast(i + 1);
            }
            const op = count * 2;
            code[op] = @intCast((if (swap) @as(usize, 0x8f) else 0x7f) + depth);
            const short = try common.expectDifferential(std.testing.allocator, code[2 .. op + 1], .{
                .expected_success = false,
            });
            try std.testing.expectEqual(@as(u64, 0), short.gas_left);
            try std.testing.expectEqual(@as(usize, 0), short.output_len);
            try std.testing.expectEqual(@as(usize, 0), short.logs_len);

            // Drain top first into consecutive bytes in one word of memory.
            var expected: [32]u8 = @splat(0);
            var end = op + 1;
            for (0..depth + 1) |i| {
                code[end..][0..3].* = .{ 0x60, @intCast(i), 0x53 }; // PUSH1 i; MSTORE8
                end += 3;
                expected[i] = if (i == 0) 1 else @intCast(depth + 1 - i);
            }
            if (swap) expected[depth] = @intCast(count);
            code[end..][0..5].* = .{ 0x60, 32, 0x60, 0, 0xf3 }; // RETURN(0, 32)
            const result = try common.expectDifferential(std.testing.allocator, code[0 .. end + 5], .{
                .expected_success = true,
                .expected_word = std.mem.readInt(u256, &expected, .big),
            });
            // Intrinsic, input pushes, opcode, drain, memory expansion and return arguments.
            const gas = 21_000 + 3 * count + 3 + 6 * (depth + 1) + 3 + 6;
            try std.testing.expectEqual(@as(u64, 1_000_000 - gas), result.gas_left);
            try std.testing.expectEqual(@as(usize, 0), result.logs_len);
        }
    }
}
