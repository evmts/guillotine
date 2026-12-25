//! Avalanche C-Chain through Granite. Coreth params/config_extra.go maps
//! Apricot 2/3 to Berlin/London and Durango/Etna to Shanghai/Cancun.
const std = @import("std");
const spec = @import("../chain_spec.zig");
const native = @import("precompiles");
pub const hardforks = @import("hardforks.zig");
pub const acp176 = @import("acp176.zig");
pub const precompiles = @import("precompiles.zig");
pub const Network = hardforks.Network;
pub const Fork = hardforks.Fork;
pub const BLACKHOLE = spec.Address.fromU256(0x0100000000000000000000000000000000000000);
pub const MAINNET_SPEC = chainSpec(.mainnet, .Granite);
pub const FUJI_SPEC = chainSpec(.fuji, .Granite);

fn p256(allocator: std.mem.Allocator, input: []const u8, gas: u64) native.PrecompileError!native.PrecompileResult {
    return native.p256verify.execute(allocator, input, gas, 6900);
}

pub fn chainSpec(comptime network: Network, comptime fork: Fork) spec.ChainSpec {
    return .{
        .name = if (network == .mainnet) "avalanche" else "avalanche-fuji",
        .chain_id = network.id(),
        .native_symbol = "AVAX",
        .family = .custom_l1,
        .hardfork = switch (fork) {
            .genesis, .ApricotPhase1 => .ISTANBUL,
            .ApricotPhase2 => .BERLIN,
            .Durango => .SHANGHAI,
            .Etna, .Fortuna, .Granite => .CANCUN,
            else => .LONDON,
        },
        .base_fee_sink = .{ .collector = BLACKHOLE },
        .disable_refunds = fork.active(.ApricotPhase1),
        // Coreth `OverrideNewEVMArgs` sets Random to the header difficulty from Shanghai.
        .prevrandao_is_difficulty = true,
        .block_time_ms = if (fork.active(.Granite)) 1000 else 2000,
        .block_gas_limit = if (fork.active(.Cortina)) 15_000_000 else 8_000_000,
        .precompile_entries = if (fork.active(.Granite)) &.{.{
            .address = native.p256verify.P256VERIFY_ADDRESS,
            .execute = p256,
        }} else &.{},
    };
}

test "Avalanche Granite retains Cancun and adds P256" {
    try std.testing.expectEqual(spec.Hardfork.CANCUN, MAINNET_SPEC.hardfork);
    try std.testing.expectEqual(1, FUJI_SPEC.precompile_entries.len);
    try std.testing.expectEqual(0, chainSpec(.mainnet, .Fortuna).precompile_entries.len);
    _ = acp176;
    _ = precompiles;
}
