//! Command-line behavior shared by the example, fuzzer and state tests.
const std = @import("std");

pub fn help(argv: []const [:0]const u8) bool {
    return argv.len == 2 and (std.mem.eql(u8, argv[1], "--help") or std.mem.eql(u8, argv[1], "-h"));
}

/// A failed start must not unwind the stack or release shared data while a worker can still use it.
pub fn runWorkers(threads: []std.Thread, workers: anytype) !void {
    var active: usize = 0;
    defer {
        for (threads[0..active]) |thread| thread.join();
        for (workers[0..active]) |*worker| worker.close();
    }
    for (threads, workers) |*thread, *worker| {
        thread.* = try worker.start();
        active += 1;
    }
}

test {
    _ = @import("example.zig");
    _ = @import("bench.zig");
    _ = @import("mev_model.zig");
    _ = @import("eest.zig");
    _ = @import("fuzz.zig");
}

test "help must be the only argument" {
    try std.testing.expect(help(&.{ "example", "--help" }));
    try std.testing.expect(help(&.{ "fuzz", "-h" }));
    try std.testing.expect(!help(&.{"example"}));
    try std.testing.expect(!help(&.{ "fuzz", "--oops" }));
    try std.testing.expect(!help(&.{ "eest", "--filter", "--help" }));
}

test "partial startup joins and closes exactly the workers that started" {
    const Worker = struct {
        fail: bool = false,
        ran: bool = false,
        closed: usize = 0,

        pub fn start(self: *@This()) !std.Thread {
            if (self.fail) return error.SpawnFailed;
            return std.Thread.spawn(.{}, main, .{self});
        }

        fn main(self: *@This()) void {
            self.ran = true;
        }

        pub fn close(self: *@This()) void {
            self.closed += 1;
        }
    };
    var threads: [3]std.Thread = undefined;
    for (0..threads.len + 1) |active| {
        var workers: [3]Worker = @splat(.{});
        if (active < threads.len) {
            workers[active].fail = true;
            try std.testing.expectError(error.SpawnFailed, runWorkers(&threads, &workers));
        } else {
            try runWorkers(&threads, &workers);
        }
        for (workers, 0..) |worker, i| {
            try std.testing.expectEqual(i < active, worker.ran);
            try std.testing.expectEqual(@as(usize, @intFromBool(i < active)), worker.closed);
        }
    }
}
