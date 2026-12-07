//! JSONL fixture CLI. Each row is an independent transaction frame, never an implicit shared state.
const std = @import("std");
const runner = @import("runner.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 2) return error.ExpectedJsonlFixturePath;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(bytes);
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try process(allocator, bytes, &stdout.interface);
    try stdout.interface.flush();
}

pub fn process(allocator: std.mem.Allocator, bytes: []const u8, writer: *std.Io.Writer) !void {
    var rows = std.mem.splitScalar(u8, bytes, '\n');
    var count: usize = 0;
    while (rows.next()) |row| {
        if (std.mem.trim(u8, row, " \r\t").len == 0) continue;
        count += 1;
        const parsed = try std.json.parseFromSlice(runner.Fixture, allocator, row, .{});
        defer parsed.deinit();
        runner.run(allocator, parsed.value, writer) catch |err| {
            try writer.print(
                "{{\"status\":\"rejected\",\"row\":{d},\"error\":\"{s}\"}}\n",
                .{ count, @errorName(err) },
            );
            try writer.flush();
            return err;
        };
    }
    if (count == 0) return error.EmptyFixture;
}

test "JSONL processes independent frames and rejects unsupported coverage" {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try process(std.testing.allocator, "{\"code\":[0]}\n{\"code\":[254]}\n", &writer);
    try std.testing.expectError(
        error.AccountWitnessRequired,
        process(std.testing.allocator, "{\"code\":[241]}", &writer),
    );
}

test {
    _ = runner;
}
