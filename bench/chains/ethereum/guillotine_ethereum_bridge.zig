//! In-process C ABI for the ethereum cross-EVM benchmark.
const std = @import("std");
const bridge = @import("bench_builtins").Bridge(.ethereum);

pub const std_options: std.Options = .{ .log_level = .err };

comptime {
    @export(&bridge.fixture, .{ .name = "gbuiltin_fixture" });
    @export(&bridge.envelope, .{ .name = "gbuiltin_envelope" });
    @export(&bridge.bench, .{ .name = "gbuiltin_bench" });
}
