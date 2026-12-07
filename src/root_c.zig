//! Unified entry point for the maintained EVM C ABI.
const std = @import("std");
pub const api = @import("evm_c_api.zig");
pub const std_options = api.std_options;
comptime {
    _ = api;
}
test "maintained C ABI declarations" {
    std.testing.refAllDecls(api);
}
