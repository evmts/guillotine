//! Persistent ArbOS execution state for C ABI Arbitrum handles.
const std = @import("std");
const evm = @import("evm");
const common = @import("chains/host_common.zig");
const arb = evm.layer2.arbitrum;
const native = @import("layer2/arbitrum/host.zig");
const frames = @import("layer2/arbitrum/host_frame.zig");

pub fn Host(comptime chain: evm.chains.registry.ChainId) type {
    return struct {
        const Self = @This();
        pub const Evm = evm.Evm(frames.evmConfig(.arbos_40_callisto));
        allocator: std.mem.Allocator,
        database: *evm.Database,
        block: common.Block,
        state: arb.ArbOsState,
        host: native.Host,
        vm: Evm,
        bridge: frames.Bridge(Evm) = undefined,
        context: arb.PrecompileContext = undefined,
        overrides: [arb.precompiles.PRECOMPILE_ADDRESSES.len]evm.RuntimePrecompileOverride = undefined,

        pub fn init(allocator: std.mem.Allocator, database: *evm.Database, block: common.Block) !Self {
            const state = arb.ArbOsState.init(allocator, .{
                .chain = if (chain == .arbitrum_one) .arbitrum_one else .arbitrum_nova,
            });
            const vm = try Evm.init(allocator, database, .{
                .chain_id = block.chain_id,
                .number = block.number,
                .timestamp = block.timestamp,
                .gas_limit = block.gas_limit,
                .coinbase = block.coinbase,
                .base_fee = block.base_fee,
                .difficulty = 0,
                .prev_randao = block.prev_randao,
            }, .{
                .gas_limit = block.gas_limit,
                .coinbase = block.coinbase,
                .chain_id = block.chain_id,
                .allow_gas_price_below_base_fee = true,
            }, 0, common.Address.ZERO_ADDRESS);
            return .{
                .allocator = allocator,
                .database = database,
                .block = block,
                .state = state,
                .host = undefined,
                .vm = vm,
            };
        }

        /// Called after the host has its final heap address; all borrowed pointers
        /// remain valid until the host is destroyed.
        pub fn bind(self: *Self) void {
            self.state.l2_block_number = self.block.number;
            self.state.timestamp = self.block.timestamp;
            self.state.l2_base_fee = self.block.base_fee;
            self.state.network_fee_account = self.block.coinbase;
            self.host = native.Host.init(self.allocator, self.database, &self.state);
            self.host.vm = .{ .ptr = &self.vm, .version = .arbos_40_callisto };
        }

        pub fn prepareCall(self: *Self, caller: common.Address, value: u256) void {
            self.bridge = .{ .instance = &self.vm, .origin = caller, .value = value };
            self.context = .{
                .arbos = &self.state,
                .host = self.bridge.callbacks(),
                .frame_provider = frames.Bridge(Evm).frame,
                .frame_provider_ptr = &self.bridge,
            };
            self.overrides = arb.precompiles.buildRuntimeOverrides(evm.RuntimePrecompileOverride, &self.context);
            self.vm.setPrecompileOverrides(&self.overrides);
        }

        pub fn setBlock(self: *Self, block: common.Block) void {
            self.block = block;
            self.state.l2_block_number = block.number;
            self.state.timestamp = block.timestamp;
            self.state.l2_base_fee = block.base_fee;
            self.state.network_fee_account = block.coinbase;
            self.vm.setBlockInfo(@import("chains/worldchain/host_support.zig").makeBlockInfo(block));
        }

        pub fn deinit(self: *Self) void {
            self.host.vm.ptr = null;
            self.host.deinit();
            self.vm.deinit();
            self.state.deinit();
        }
    };
}

test "Arbitrum adapter shares one EVM with ArbOS" {
    try std.testing.expect(@hasField(Host(.arbitrum_one), "state"));
}
