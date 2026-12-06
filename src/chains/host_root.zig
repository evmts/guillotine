//! Aggregator for real-EVM chain hosts owned by `src/chains_package.zig`.

pub const evm_profiles = @import("evm_profiles.zig");
pub const tx_types = @import("tx_types.zig");
pub const host_common = @import("host_common.zig");
pub const polygon = @import("polygon/host.zig");

test {
    _ = evm_profiles;
    _ = tx_types;
    _ = host_common;
    _ = polygon;
}
