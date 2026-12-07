//! Concrete hosts retained by C ABI chain handles. All instances use the same
//! database and EVM for state access, message calls and transaction settlement.
const std = @import("std");
const evm = @import("evm");
const hosts = @import("chains/host_root.zig");
pub const registry = evm.chains.registry;

pub fn Host(comptime chain: registry.ChainId) type {
    @setEvalBranchQuota(100_000);
    return switch (chain) {
        .ethereum => hosts.host_common.ChainHost(registry.specFor(chain), .portable),
        .polygon => hosts.polygon.PolygonHost(.mainnet, .LISOVO_PRO, .portable),
        .polygon_amoy => hosts.polygon.PolygonHost(.amoy, .LISOVO_PRO, .portable),
        .monad => hosts.monad.MonadHost(.mainnet, .MONAD_EIGHT, .portable),
        .monad_testnet => hosts.monad.MonadHost(.testnet, .MONAD_EIGHT, .portable),
        .hyperevm => hosts.hyperevm.HyperEvmHost(.mainnet, .V2, .portable),
        .hyperevm_testnet => hosts.hyperevm.HyperEvmHost(.testnet, .V2, .portable),
        .avalanche => hosts.avalanche.AvalancheHost(.mainnet, .Granite, .portable),
        .avalanche_fuji => hosts.avalanche.AvalancheHost(.fuji, .Granite, .portable),
        .flare => hosts.flare.FlareHost(.Helicon, .portable),
        .bsc => hosts.bsc.BscHost(.mainnet, .PASTEUR, .portable),
        .bsc_chapel => hosts.bsc.BscHost(.chapel, .PASTEUR, .portable),
        .gnosis => hosts.gnosis.GnosisHost(.mainnet, registry.specFor(chain).hardfork, .portable),
        .gnosis_chiado => hosts.gnosis.GnosisHost(.chiado, registry.specFor(chain).hardfork, .portable),
        .cronos => hosts.cronos.CronosHost(.mainnet, registry.specFor(chain).hardfork, .portable),
        .cronos_testnet => hosts.cronos.CronosHost(.testnet, registry.specFor(chain).hardfork, .portable),
        .plasma => hosts.plasma.PlasmaHost(.mainnet, .portable),
        .plasma_testnet => hosts.plasma.PlasmaHost(.testnet, .portable),
        .arc => hosts.arc.ArcHost(.mainnet, .ZERO8, .portable),
        .arc_testnet => hosts.arc.ArcHost(.testnet, .ZERO8, .portable),
        .tempo => hosts.tempo.TempoHost(.mainnet, .T0, .portable),
        .tempo_moderato => hosts.tempo.TempoHost(.moderato, .T0, .portable),
        .op_mainnet => hosts.op_mainnet.OpMainnetHost(.mainnet, .JOVIAN, .portable),
        .op_sepolia => hosts.op_mainnet.OpMainnetHost(.sepolia, .JOVIAN, .portable),
        .ink => hosts.ink.InkHost(.mainnet, .JOVIAN, .portable),
        .ink_sepolia => hosts.ink.InkHost(.sepolia, .JOVIAN, .portable),
        .worldchain => hosts.worldchain.WorldChainHost(.mainnet, .JOVIAN, .portable),
        .worldchain_sepolia => hosts.worldchain.WorldChainHost(.sepolia, .JOVIAN, .portable),
        .xlayer => hosts.xlayer.XLayerHost(.mainnet, .JOVIAN, .portable),
        .xlayer_testnet => hosts.xlayer.XLayerHost(.testnet, .JOVIAN, .portable),
        .mantle => hosts.mantle.MantleHost(.mainnet, .arsia, .portable),
        .mantle_sepolia => hosts.mantle.MantleHost(.sepolia, .arsia, .portable),
        .base => @import("evm_c_api_base_host.zig").Host,
        .arbitrum_one, .arbitrum_nova => @import("evm_c_api_arb_host.zig").Host(chain),
        .robinhood => hosts.robinhood.RobinhoodHost(.mainnet, .portable),
        .robinhood_testnet => hosts.robinhood.RobinhoodHost(.testnet, .portable),
    };
}

pub fn Vm(comptime H: type) type {
    if (@hasField(H, "inner")) return Vm(@FieldType(H, "inner"));
    return @FieldType(H, "vm");
}

pub fn vm(host: anytype) *Vm(std.meta.Child(@TypeOf(host))) {
    if (comptime @hasField(std.meta.Child(@TypeOf(host)), "inner")) return vm(&host.inner);
    return &host.vm;
}

test "chain host selection covers the registry" {
    inline for (registry.ChainId.ALL) |chain| {
        try std.testing.expect(@hasDecl(Host(chain), "init"));
    }
}
