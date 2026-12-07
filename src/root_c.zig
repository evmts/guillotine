//! Unified entry point for the maintained EVM C ABI.
const std = @import("std");
pub const api = @import("evm_c_api.zig");
pub const std_options = api.std_options;
comptime {
    _ = api;
}
test "maintained C ABI declarations" {
    std.testing.refAllDecls(api);
    std.testing.refAllDecls(api.chains_api);
    _ = @import("evm_c_api_chain_hosts.zig");
    _ = @import("evm_c_api_chain_execution.zig");
    _ = @import("evm_c_api_base_host.zig");
    _ = @import("evm_c_api_arb_host.zig");
}
