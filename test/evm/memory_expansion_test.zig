//! Compare each marginal charge with an independent total-cost ledger.
const std = @import("std");
const testing = std.testing;
const evm = @import("evm");

fn total(bytes: usize) u64 {
    const words: u64 = bytes / 32 + @intFromBool(bytes % 32 != 0);
    return words * 3 + words * words / 512;
}

pub fn exercise(allocator: std.mem.Allocator) !void {
    inline for (.{ false, true }) |flat| {
        var memory = try evm.Memory(.{ .flat = flat, .memory_limit = 65536 }).init(allocator);
        defer memory.deinit(allocator);
        var prng = std.Random.DefaultPrng.init(0x070fd3fa);
        for (0..128) |_| {
            memory.clear();
            var high: usize = 0;
            var charged: u64 = 0;
            for (0..32) |i| {
                const end: usize = switch (i) {
                    0 => 0,
                    1 => 31,
                    2 => 32,
                    3 => 33,
                    4 => 704,
                    5 => 705,
                    else => prng.random().uintLessThan(usize, 65537),
                };
                const next = @max(high, end);
                const cost = memory.get_expansion_cost(end);
                try testing.expectEqual(total(next) - charged, cost);
                try testing.expectEqual(high, memory.size());
                try memory.ensure_capacity(allocator, end);
                high = (next + 31) / 32 * 32;
                charged += cost;
                try testing.expectEqual(high, memory.size());
                try testing.expectEqual(@as(u64, 0), memory.get_expansion_cost(end));
            }
            try testing.expectError(error.MemoryOverflow, memory.ensure_capacity(allocator, 65537));
            try testing.expectEqual(high, memory.size());
            try testing.expectEqual(total(65536) - charged, memory.get_expansion_cost(65536));
        }
    }
}

test "marginal memory costs through word rounding, clear and failed growth" {
    try exercise(testing.allocator);
}
