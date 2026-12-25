//! Ethereum JSON-RPC clients over HTTP.
//!
//! - `Provider` returns typed values. It sends each request once, without a time limit.
//! - `transport.HttpTransport` returns the raw JSON result. It has timeouts, retries with
//!   exponential backoff and an optional rate limit.
//!
//! `ProviderConfig` validates settings and `ConnectionPool` lends out HTTP clients. Neither
//! client reads them on its own.
//!
//! ## Example
//!
//! ```zig
//! const provider = @import("provider");
//!
//! var p = try provider.Provider.init(allocator, "http://localhost:8545");
//! defer p.deinit();
//!
//! const number = try p.getBlockNumber();
//! const block = try p.getBlockByNumber(number, false);
//! defer block.deinit(allocator);
//! ```
//!
//! `README.md` lists every method. `example_mainnet.zig` is a complete program.

// Simple provider implementation
pub const Provider = @import("provider.zig").Provider;
pub const Block = @import("provider.zig").Block;

// Export transport layer for testing
pub const transport = struct {
    pub const json_rpc = @import("transport/json_rpc.zig");
    pub const HttpTransport = @import("transport/http_simple.zig").HttpTransport;
    pub const BoundedAllocatingWriter = @import("transport/http_simple.zig").BoundedAllocatingWriter;
    pub const computeBackoffMs = @import("transport/http_simple.zig").computeBackoffMs;
};

// Export utilities for testing
pub const ProviderConfig = @import("config.zig").ProviderConfig;
pub const CustomHeader = @import("config.zig").CustomHeader;
pub const ConnectionPool = @import("connection_pool.zig").ConnectionPool;
pub const RateLimiter = @import("rate_limiter.zig").RateLimiter;

test "provider root exposes Provider, transport, and rate limiter" {
    const std = @import("std");
    try std.testing.expect(@sizeOf(Provider) > 0);
    try std.testing.expect(@sizeOf(RateLimiter) > 0);
}

test {
    _ = @import("clock.zig");
    _ = @import("config.zig");
    _ = @import("connection_pool.zig");
    _ = @import("connection_pool_integration_test.zig");
    _ = @import("connection_pool_leak_test.zig");
    _ = @import("documentation_test.zig");
    _ = @import("example_mainnet.zig");
    _ = @import("http_roundtrip_test.zig");
    _ = @import("http_timeout_test.zig");
    _ = @import("provider.zig");
    _ = @import("rate_limiter.zig");
    _ = @import("simple_provider.zig");
    _ = @import("test_provider.zig");
    _ = @import("transport/http_simple.zig");
    _ = @import("transport/json_rpc.zig");
    _ = @import("validation.zig");
    _ = @import("validation_tests.zig");
}
