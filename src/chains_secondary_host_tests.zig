//! Secondary chain host test root split from host_root.zig to reduce peak
//! compile memory of `zig build test-chains`. See host_root.zig for the
//! primary shard and src/chains_package.zig for production re-exports.

test {
    _ = @import("chains/gnosis/host.zig");
    _ = @import("chains/cronos/host.zig");
    _ = @import("chains/mantle/host.zig");
    _ = @import("chains/polygon/host.zig");
    _ = @import("chains/avalanche/host.zig");
    _ = @import("chains/flare/host.zig");
    _ = @import("chains/monad/host.zig");
}
