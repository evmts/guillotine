//! Read Robinhood's fee configuration from the canonical ArbOS account at the transaction pre-state.
const std = @import("std");
const evm = @import("evm");
const Address = @import("voltaire").Address;
const robinhood = evm.chains.robinhood;
const arb = evm.layer2.arbitrum;
const layout = arb.storage_layout;
const account = arb.chain_config.ARBOS_ADDRESS.bytes;
pub const precompiles = @import("precompiles.zig");
pub const system_contracts = @import("system_contracts.zig");

pub const ReadOnlyContext = struct {
    id: arb.precompiles_sys.Identity,
    views: precompiles.Views,

    pub fn query(self: ReadOnlyContext, call: evm.StatefulPrecompileCall) !?evm.StatefulPrecompileOutput {
        if (try identityCall(self.id, call)) |result| return result;
        return self.views.call(call);
    }
};

test {
    _ = precompiles;
    _ = system_contracts;
}

/// Parameters for dispatching an EVM message. The transaction boundary owns ArbOS fees and system transitions.
pub fn messageSpec(network: robinhood.Network) evm.chains.ChainSpec {
    return .{
        .name = if (network == .mainnet) "robinhood" else "robinhood-testnet",
        .chain_id = @backingInt(network),
        .native_symbol = "ETH",
        .family = .arbitrum_orbit,
        .hardfork = .OSAKA,
        .gas_accounting = .arbitrum_2d,
        .block_gas_limit = 1 << 50,
        .max_bytecode_size = robinhood.config.MAX_CODE_SIZE,
        .max_initcode_size = robinhood.config.MAX_INIT_CODE_SIZE,
        .block_time_ms = robinhood.config.TARGET_BLOCK_TIME_MS,
    };
}

test "Robinhood Chain message parameters identify Osaka Orbit on both networks" {
    inline for (.{ robinhood.Network.mainnet, robinhood.Network.testnet }) |network| {
        const spec = comptime messageSpec(network);
        comptime spec.validate();
        try std.testing.expectEqual(@backingInt(network), spec.chain_id);
        try std.testing.expectEqual(evm.chains.ChainFamily.arbitrum_orbit, spec.family);
        try std.testing.expectEqual(evm.chains.GasAccountingModel.arbitrum_2d, spec.gas_accounting);
    }
}

pub const FeeState = struct {
    version: robinhood.hardforks.Version,
    network_account: Address,
    infra_account: Address,
    compression_level: u32,
    collect_tips: bool,
    calldata_floor: bool,
    poster_price: u256,
    minimum: u256,
    per_tx_limit: u64,

    pub fn read(db: *evm.Database, network: robinhood.Network) !FeeState {
        const id = try db.get_storage(account, layout.slot(.root, 4));
        if (id != @backingInt(network)) return error.WrongArbOSChain;
        const raw = try db.get_storage(account, layout.slot(.root, 0));
        const version = std.enums.fromInt(robinhood.hardforks.Version, raw) orelse return error.UnknownArbOSVersion;
        const level = try db.get_storage(account, layout.slot(.root, 7));
        if (level > 11) return error.InvalidBrotliLevel;
        const limit = try db.get_storage(account, layout.slot(.l2_pricing, 7));
        return .{
            .version = version,
            .network_account = Address.fromU256(try db.get_storage(account, layout.slot(.root, 3))),
            .infra_account = Address.fromU256(try db.get_storage(account, layout.slot(.root, 6))),
            .compression_level = @intCast(level),
            .collect_tips = version != .v51 and (try db.get_storage(account, layout.slot(.root, 11))) != 0,
            .calldata_floor = (try db.get_storage(account, layout.slot(.features, 0))) & 1 == 1,
            .poster_price = try db.get_storage(account, layout.slot(.l1_pricing, 7)),
            .minimum = try db.get_storage(account, layout.slot(.l2_pricing, 3)),
            .per_tx_limit = std.math.cast(u64, limit) orelse return error.InvalidComputeLimit,
        };
    }

    pub fn posterGas(self: FeeState, alloc: std.mem.Allocator, envelope: []const u8, paid_price: u256) !u64 {
        return robinhood.fees.signedPosterGas(alloc, envelope, self.compression_level, self.poster_price, paid_price);
    }
};

/// Nitro charges posting units before entering the EVM. Uint64 accumulation follows Go's wraparound.
pub fn recordPosterUnits(db: *evm.Database, units: u64) !void {
    if (units == 0) return;
    const key = layout.slot(.l1_pricing, 6);
    const old = try db.get_storage(account, key);
    const count = std.math.cast(u64, old) orelse return error.InvalidUnitCount;
    try db.set_storage(account, key, count +% units);
}

/// Finalize the L1 pool and the single-resource constraint backlogs after a message.
pub fn settleSingleResource(db: *evm.Database, poster_wei: u256, paid_compute: u64) !void {
    const key = layout.slot(.l1_pricing, 11);
    const available = try db.get_storage(account, key);
    const total = try std.math.add(u256, available, poster_wei);
    const depth = db.snapshot_depth();
    const mark = try db.create_snapshot();
    errdefer db.revert_to_depth(depth);
    try db.set_storage(account, key, total);
    if (paid_compute != 0) {
        if (try db.get_storage(account, layout.constraintSlot(true, null, 0)) != 0) return error.MultiGasPricing;
        const length = try db.get_storage(account, layout.constraintSlot(false, null, 0));
        const count = std.math.cast(usize, length) orelse return error.InvalidConstraintCount;
        if (count == 0) return error.MissingGasConstraints;
        const config = evm.EvmConfig{};
        var counter = config.createLoopSafetyCounter().init(config.loop_quota orelse 0);
        for (0..count) |i| {
            try counter.tick();
            const backlog = layout.constraintSlot(false, i, 2);
            const raw = try db.get_storage(account, backlog);
            const old = std.math.cast(u64, raw) orelse return error.InvalidBacklog;
            try db.set_storage(account, backlog, old +| paid_compute);
        }
    }
    try db.commit_snapshot(mark);
}

test "Robinhood Chain fee settlement rolls back both pool and backlogs on invalid state" {
    var db = evm.Database.init(std.testing.allocator);
    defer db.deinit();
    try recordPosterUnits(&db, std.math.maxInt(u64));
    try recordPosterUnits(&db, 2);
    try std.testing.expectEqual(@as(u256, 1), try db.get_storage(account, layout.slot(.l1_pricing, 6)));
    const length = layout.constraintSlot(false, null, 0);
    try db.set_storage(account, length, 2);
    try db.set_storage(account, layout.constraintSlot(false, 1, 2), @as(u256, 1) << 64);
    try std.testing.expectError(error.InvalidBacklog, settleSingleResource(&db, 10, 20));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(account, layout.slot(.l1_pricing, 11)));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(account, layout.constraintSlot(false, 0, 2)));
    try db.set_storage(account, layout.constraintSlot(false, 1, 2), 9);
    try settleSingleResource(&db, 10, 20);
    try std.testing.expectEqual(@as(u256, 10), try db.get_storage(account, layout.slot(.l1_pricing, 11)));
    try std.testing.expectEqual(@as(u256, 29), try db.get_storage(account, layout.constraintSlot(false, 1, 2)));
}

test "Robinhood Chain host reads Nitro fee slots at mainnet block 99999999 and observes reverts" {
    var db = evm.Database.init(std.testing.allocator);
    defer db.deinit();
    try std.testing.expectError(error.WrongArbOSChain, FeeState.read(&db, .mainnet));
    const root: u256 = 0x15fed0451499512d95f3ec5a41c878b9de55f21878b5b4e190d4667ec709b400;
    const l1: u256 = 0xa9f6f085d78d1d37c5819e5c16c9e03198bd14e08cd1f6f8191bc6207b9e9700;
    const l2: u256 = 0xe54de2a4cdacc0a0059d2b6e16348103df8c4aff409c31e40ec73d11926c8200;
    const feature: u256 = 0xefc8dd7022cc6868c21a903d9f02794bd02dbc621457d359f75e9f68bc7b1100;
    const infra = Address.fromU256(0x5a2b80a9b7effc06129bd5462d77bc20a8a59be7);
    const network = Address.fromU256(0xbc5c3a7adecf54d34169fd90dbd1b7d3142df067);
    try db.set_storage(account, root, 61);
    try db.set_storage(account, root + 3, network.toU256());
    try db.set_storage(account, root + 4, 4663);
    try db.set_storage(account, root + 6, infra.toU256());
    try db.set_storage(account, root + 7, 1);
    try db.set_storage(account, l1 + 7, 782_007);
    try db.set_storage(account, l2 + 3, 20_000_000);
    try db.set_storage(account, l2 + 7, 32_000_000);
    const fees = try FeeState.read(&db, .mainnet);
    try std.testing.expectEqual(robinhood.hardforks.Version.v61, fees.version);
    try std.testing.expectEqual(@as(u32, 1), fees.compression_level);
    try std.testing.expect(fees.network_account.equals(network) and fees.infra_account.equals(infra));
    try std.testing.expect(!fees.collect_tips and !fees.calldata_floor);
    try std.testing.expectEqual(@as(u64, 32_000_000), fees.per_tx_limit);
    try std.testing.expectEqual(@as(u256, 20_000_000), fees.minimum);
    try std.testing.expectEqual(@as(u256, 782_007), fees.poster_price);
    const mark = try db.create_snapshot();
    try db.set_storage(account, feature, 1);
    try std.testing.expect((try FeeState.read(&db, .mainnet)).calldata_floor);
    try db.revert_to_snapshot(mark);
    try std.testing.expect(!(try FeeState.read(&db, .mainnet)).calldata_floor);
}

/// The identity subset of ArbSys. A full router delegates other selectors to their individual methods.
pub fn identityCall(
    id: arb.precompiles_sys.Identity,
    call: evm.StatefulPrecompileCall,
) !?evm.StatefulPrecompileOutput {
    if (!call.address.equals(arb.chain_config.ARBSYS_ADDRESS)) return null;
    const sel = arb.abi.readSelector(call.input) orelse return null;
    const value = try id.valueFor(sel) orelse return null;
    if (call.value != 0 or call.kind == .delegatecall or call.kind == .callcode) {
        return .{ .status = .revert, .gas_used = call.gas_limit };
    }
    if (call.gas_limit < arb.precompiles_sys.STATE_OPEN_GAS) {
        return .{ .status = .halt, .gas_used = call.gas_limit };
    }
    const result = try arb.precompiles_sys.Identity.encode(call.allocator, value, call.input.len - 4, call.gas_limit);
    if (!result.success) return .{ .status = .revert, .gas_used = call.gas_limit };
    return .{ .status = .success, .gas_used = result.gas_used, .output = result.output };
}

test "Robinhood Chain E2E nested ArbSys staticcall matches the mainnet Nitro trace" {
    const alloc = std.testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const to = Address.fromU256(0xff01);
    const caller = Address.fromU256(0);
    var code: [27]u8 = undefined;
    const bytes = try std.fmt.hexToBytes(&code, "63051038f25f5260205f6004601c60645afa505f515f5260205ff3");
    var contract = evm.Account.zero();
    contract.code_hash = try db.set_code(bytes);
    try db.set_account(to.bytes, contract);
    const block = evm.BlockInfo{
        .chain_id = 4663,
        .number = 0x1956e51,
        .timestamp = 0x6b152da7,
        .gas_limit = 1 << 50,
        .base_fee = 0x1335f80,
        .difficulty = 0,
        .prev_randao = @splat(0),
        .coinbase = arb.chain_config.BATCH_POSTER_ADDRESS,
    };
    const Vm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .max_bytecode_size = robinhood.config.MAX_CODE_SIZE,
        .max_initcode_size = robinhood.config.MAX_INIT_CODE_SIZE,
    });
    var vm = try Vm.init(alloc, &db, block, .{
        .gas_limit = 100_000,
        .coinbase = block.coinbase,
        .chain_id = block.chain_id,
    }, 0, caller);
    defer vm.deinit();
    const main = robinhood.Network.mainnet;
    var id = arb.precompiles_sys.Identity{
        .chain = @backingInt(main),
        .block = 131_353_396,
        .version = @backingInt(main.versionAt(131_353_396)),
    };
    vm.setStatefulPrecompileDispatcher(.{ .context = &id, .execute = struct {
        fn dispatch(ctx: ?*anyopaque, call: evm.StatefulPrecompileCall) !?evm.StatefulPrecompileOutput {
            const ptr = ctx orelse return error.MissingId;
            const identity: *const arb.precompiles_sys.Identity = @ptrCast(@alignCast(ptr));
            return identityCall(identity.*, call);
        }
    }.dispatch });
    try vm.access_list.pre_warm_addresses(&.{arb.chain_config.ARBSYS_ADDRESS});
    var result = vm.runInnerWithRoots(.{ .call = .{
        .caller = caller,
        .to = to,
        .input = &.{},
        .value = 0,
        .gas = 79_000,
    } });
    defer if (result.trace) |*trace| trace.deinit();
    if (vm.host_failure) |err| return err;
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);
    try std.testing.expectEqual(@as(u256, 116), std.mem.readInt(u256, result.output[0..32], .big));
    try std.testing.expectEqual(@as(u64, 0x55bb), 100_000 - result.gas_left);
}
