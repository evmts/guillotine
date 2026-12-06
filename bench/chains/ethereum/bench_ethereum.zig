const std = @import("std");
const builtins = @import("bench_builtins");

pub const std_options: std.Options = .{ .log_level = .err };

pub fn main(init: std.process.Init) !void {
    try builtins.main(.ethereum, init);
}
