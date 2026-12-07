//! Read Robinhood's fee configuration from the canonical ArbOS account at the transaction pre-state.
const std = @import("std");
const evm = @import("evm");
const Address = @import("voltaire").Address;
const evm_profiles = @import("../evm_profiles.zig");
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

/// Full transaction-executing host for Robinhood Chain (`mainnet = 4663`, `testnet = 46630`).
/// Reads canonical ArbOS fee slots from `db`, computes Nitro Brotli poster units/gas,
/// dispatches `ReadOnlyContext` (`ArbSys` identity + `ArbGasInfo`/`ArbRetryableTx` views),
/// enforces Osaka + EIP-3607/2930/7702/7623 rules, settles L1 poster/infra/network vaults,
/// updates single-resource constraint backlogs, and rolls back atomically on error.
pub fn RobinhoodHost(comptime network: robinhood.Network, comptime profile: evm.chains.EvmProfile) type {
    const spec = comptime robinhood.config.chainSpec(network);
    const evm_cfg = comptime evm_profiles.buildEvmConfig(spec, profile);
    const Vm = evm.Evm(evm_cfg);
    const eips = comptime evm.Eips{ .hardfork = spec.hardfork };

    return struct {
        const Self = @This();

        pub const Spec = spec;
        pub const Config = evm_cfg;
        pub const Evm = Vm;

        pub const TxKind = enum { legacy, eip2930, eip1559, eip7702 };

        pub const Transaction = struct {
            kind: TxKind = .eip1559,
            sender: Address,
            to: ?Address = null,
            value: u256 = 0,
            input: []const u8 = &.{},
            gas_limit: u64,
            max_fee_per_gas: u256,
            max_priority_fee_per_gas: u256 = 0,
            nonce: u64 = 0,
            /// Signed transaction RLP/typed envelope for Nitro Brotli L1 poster pricing.
            envelope: []const u8,
            access_list: []const evm.AccessListEntry = &.{},
            authorization_list: []const evm.Authorization = &.{},
        };

        pub const TxResult = struct {
            success: bool,
            reverted: bool,
            gas_used: u64,
            poster_gas: u64,
            compute_gas: u64,
            credits: robinhood.fees.Credits,
            tip_paid: u256,
            output: []const u8,
        };

        allocator: std.mem.Allocator,
        database: *evm.Database,
        block: evm.BlockInfo,
        l2_block_number: u64,
        vm: Vm,

        pub fn init(
            allocator: std.mem.Allocator,
            database: *evm.Database,
            block: evm.BlockInfo,
            l2_block_number: u64,
        ) !Self {
            var block_copy = block;
            block_copy.chain_id = spec.chain_id;
            var vm: Vm = undefined;
            try vm.initInPlace(
                allocator,
                database,
                block_copy,
                .{
                    .gas_limit = spec.block_gas_limit,
                    .coinbase = block_copy.coinbase,
                    .chain_id = spec.chain_id,
                    .allow_gas_price_below_base_fee = true,
                },
                block_copy.base_fee,
                Address.fromU256(0),
            );
            return .{
                .allocator = allocator,
                .database = database,
                .block = block_copy,
                .l2_block_number = l2_block_number,
                .vm = vm,
            };
        }

        pub fn deinit(self: *Self) void {
            self.vm.deinit();
        }

        pub fn setBlock(self: *Self, block: evm.BlockInfo, l2_block_number: u64) void {
            var copy = block;
            copy.chain_id = spec.chain_id;
            self.block = copy;
            self.l2_block_number = l2_block_number;
            self.vm.setBlockInfo(copy);
        }

        fn dispatchReadOnly(ctx: ?*anyopaque, call: evm.StatefulPrecompileCall) anyerror!?evm.StatefulPrecompileOutput {
            const ptr = ctx orelse return error.MissingRobinhoodContext;
            const ro: *const ReadOnlyContext = @ptrCast(@alignCast(ptr));
            return ro.query(call);
        }

        fn creditAccount(db: *evm.Database, addr: Address, amount: u256) !void {
            if (amount == 0) return;
            var acc = (try db.get_account(addr.bytes)) orelse evm.Account.zero();
            acc.balance = std.math.add(u256, acc.balance, amount) catch return error.BalanceOverflow;
            try db.set_account(addr.bytes, acc);
        }

        fn listIntrinsicGas(tx: Transaction) u128 {
            var gas: u128 = 0;
            for (tx.access_list) |entry| {
                gas += 2_400;
                gas += @as(u128, entry.storage_keys.len) * 1_900;
            }
            gas += @as(u128, tx.authorization_list.len) * 25_000;
            return gas;
        }

        pub fn execute(self: *Self, tx: Transaction) !TxResult {
            if (tx.kind == .legacy and tx.access_list.len != 0) return error.AccessListUnsupported;
            if (tx.kind != .eip7702 and tx.authorization_list.len != 0) return error.AuthorizationListUnsupported;
            if (tx.kind == .eip7702 and (tx.to == null or tx.authorization_list.len == 0)) {
                return error.InvalidAuthorizationList;
            }
            if (tx.max_priority_fee_per_gas > tx.max_fee_per_gas) return error.PriorityFeeExceedsMaxFee;

            const fees = try FeeState.read(self.database, network);
            const paid_base: u256 = @max(@as(u256, self.block.base_fee), fees.minimum);
            if (tx.max_fee_per_gas < paid_base) return error.FeeCapBelowBaseFee;
            const tip_per_gas: u256 = if (fees.collect_tips)
                @min(tx.max_priority_fee_per_gas, tx.max_fee_per_gas - paid_base)
            else
                0;
            const effective_price = paid_base + tip_per_gas;

            const is_create = tx.to == null;
            if (is_create and tx.input.len > spec.max_initcode_size) return error.CreateInitCodeSizeLimit;
            const tokens = eips.tokens_in_calldata(tx.input);
            const intrinsic_wide = @as(u128, eips.intrinsic_gas_cost(is_create)) +
                eips.calldata_gas_cost(tokens, is_create, tx.input.len) +
                listIntrinsicGas(tx);
            if (intrinsic_wide > std.math.maxInt(u64)) return error.IntrinsicGasTooLow;
            const intrinsic: u64 = @intCast(intrinsic_wide);
            const floor_gas: u64 = if (fees.calldata_floor) eips.floor_gas_cost(tokens) else 0;

            const poster_units = try robinhood.fees.posterUnits(
                self.allocator,
                tx.envelope,
                fees.compression_level,
                false,
            );
            const poster_gas = robinhood.fees.gasForUnits(poster_units, fees.poster_price, effective_price);
            if (tx.gas_limit < intrinsic or tx.gas_limit - intrinsic < poster_gas) return error.IntrinsicGasTooLow;
            if (tx.gas_limit < floor_gas or tx.gas_limit - floor_gas < poster_gas) return error.IntrinsicGasTooLow;

            var sender_acc = (try self.database.get_account(tx.sender.bytes)) orelse evm.Account.zero();
            if (sender_acc.has_code() or sender_acc.delegated_address != null) {
                if (sender_acc.delegated_address == null) {
                    const code = try self.database.get_code(sender_acc.code_hash);
                    _ = evm.AuthorizationProcessor.parseDelegationDesignator(code) catch return error.SenderHasCode;
                }
            }
            if (sender_acc.nonce != tx.nonce) return error.NonceMismatch;
            if (sender_acc.nonce == std.math.maxInt(u64)) return error.NonceOverflow;

            const max_gas_cost = std.math.mul(u256, tx.gas_limit, tx.max_fee_per_gas) catch return error.FeeOverflow;
            const required = std.math.add(u256, max_gas_cost, tx.value) catch return error.FeeOverflow;
            if (sender_acc.balance < required) return error.InsufficientBalance;
            const upfront_gas = std.math.mul(u256, tx.gas_limit, effective_price) catch return error.FeeOverflow;

            const db_depth = self.database.snapshot_depth();
            const snap = try self.database.create_snapshot();
            errdefer self.database.revert_to_depth(db_depth);

            sender_acc.balance -= upfront_gas;
            sender_acc.nonce += 1;
            try self.database.set_account(tx.sender.bytes, sender_acc);
            try recordPosterUnits(self.database, poster_units);

            self.vm.resetForTx();
            self.vm.block_info = self.block;
            self.vm.context = .{
                .gas_limit = tx.gas_limit,
                .coinbase = self.block.coinbase,
                .chain_id = spec.chain_id,
                .allow_gas_price_below_base_fee = true,
            };
            self.vm.gas_price = effective_price;
            self.vm.origin = tx.sender;
            self.vm.tx_sender_nonce_incremented = is_create;
            defer self.database.clear_transient_storage();

            try self.vm.warmPrecompiles();
            try eips.pre_warm_transaction_addresses(&self.vm.access_list, tx.sender, tx.to, self.block.coinbase);
            try self.vm.access_list.pre_warm_addresses(&.{
                arb.chain_config.ARBSYS_ADDRESS,
                arb.chain_config.ARB_GAS_INFO_ADDRESS,
                arb.chain_config.ARB_RETRYABLE_TX_ADDRESS,
            });
            for (tx.access_list) |entry| {
                try self.vm.access_list.pre_warm_addresses(&[_]Address{entry.address});
                for (entry.storage_keys) |slot| _ = try self.vm.access_list.access_storage_slot(entry.address, slot);
            }

            var auth_refund: u64 = 0;
            if (tx.authorization_list.len != 0) {
                var unmetered: i64 = std.math.maxInt(i64);
                var processor = evm.AuthorizationProcessor{
                    .db = self.database,
                    .chain_id = spec.chain_id,
                    .gas_remaining = &unmetered,
                    .eips = eips,
                };
                var applied = try processor.processAuthorizationListWithResults(self.allocator, tx.authorization_list);
                defer applied.deinit(self.allocator);
                for (applied.results) |tuple| {
                    if (tuple.authority) |auth| {
                        try self.vm.access_list.pre_warm_addresses(&[_]Address{auth});
                    }
                }
                auth_refund = std.math.cast(u64, applied.refund) orelse return error.AuthorizationRefundOutOfRange;
            }

            const compute_budget = @min(tx.gas_limit - intrinsic - poster_gas, fees.per_tx_limit);
            var ro_ctx = ReadOnlyContext{
                .id = .{
                    .chain = spec.chain_id,
                    .block = self.l2_block_number,
                    .version = @backingInt(fees.version),
                },
                .views = .{
                    .db = self.database,
                    .block_base_fee = paid_base,
                    .current_poster_fee = effective_price *| poster_gas,
                    .current_redeemer = Address.fromU256(0),
                },
            };
            self.vm.setStatefulPrecompileDispatcher(.{ .context = &ro_ctx, .execute = dispatchReadOnly });
            defer self.vm.setStatefulPrecompileDispatcher(null);

            const params: evm.CallParams = if (tx.to) |to| .{ .call = .{
                .caller = tx.sender,
                .to = to,
                .value = tx.value,
                .input = tx.input,
                .gas = compute_budget,
            } } else .{ .create = .{
                .caller = tx.sender,
                .value = tx.value,
                .init_code = tx.input,
                .gas = compute_budget,
            } };
            self.database.failure = null;
            const call_depth = self.database.snapshot_depth();
            var result = self.vm.runInnerWithRoots(params);
            defer if (result.trace) |*trace| trace.deinit();
            if (self.vm.host_failure) |err| return err;
            if (self.database.snapshot_depth() != call_depth) return error.FrameSnapshotImbalance;
            if (result.gas_left > compute_budget) return error.GasAccountingMismatch;

            const exec_used = compute_budget - result.gas_left;
            const compute_before_refund = intrinsic + exec_used;
            const refund_counter = (if (result.success) self.vm.gas_refund_counter else 0) +| auth_refund;
            const refund = @min(refund_counter, compute_before_refund / 5);
            const compute_final = @max(compute_before_refund - refund, floor_gas);
            const total_gas = std.math.add(u64, poster_gas, compute_final) catch return error.GasAccountingMismatch;
            if (total_gas > tx.gas_limit) return error.GasAccountingMismatch;

            const has_infra = !fees.infra_account.equals(Address.fromU256(0));
            const fee_credits = try robinhood.fees.credits(total_gas, poster_gas, paid_base, fees.minimum, has_infra);
            const tip_paid = std.math.mul(u256, total_gas, tip_per_gas) catch return error.FeeOverflow;
            const refund_wei = std.math.mul(u256, tx.gas_limit - total_gas, effective_price) catch return error.FeeOverflow;

            if (result.success) {
                var destructions = self.vm.self_destruct.iterator();
                while (destructions.next()) |entry| try self.database.delete_account(entry.key_ptr.bytes);
            }
            try creditAccount(self.database, tx.sender, refund_wei);
            try creditAccount(self.database, arb.chain_config.L1_PRICER_FUNDS_POOL_ADDRESS, fee_credits.poster);
            if (has_infra) try creditAccount(self.database, fees.infra_account, fee_credits.infra);
            try creditAccount(self.database, fees.network_account, fee_credits.network);
            if (tip_paid > 0) try creditAccount(self.database, self.block.coinbase, tip_paid);
            try settleSingleResource(self.database, fee_credits.poster, compute_final);
            try self.vm.pruneTouchedEmptyAccounts();
            try self.database.commit_snapshot(snap);

            return .{
                .success = result.success,
                .reverted = result.reverted,
                .gas_used = total_gas,
                .poster_gas = poster_gas,
                .compute_gas = compute_final,
                .credits = fee_credits,
                .tip_paid = tip_paid,
                .output = result.output,
            };
        }
    };
}

test "RobinhoodHost executes full transaction with Brotli poster gas, ArbSys view, and vault/backlog settlement" {
    const alloc = std.testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();

    // Seed mainnet Nitro ArbOS fee state + single-resource constraint backlog.
    const infra = Address.fromU256(0x5a2b80a9b7effc06129bd5462d77bc20a8a59be7);
    const network = Address.fromU256(0xbc5c3a7adecf54d34169fd90dbd1b7d3142df067);
    try db.set_storage(account, layout.slot(.root, 0), 61);
    try db.set_storage(account, layout.slot(.root, 3), network.toU256());
    try db.set_storage(account, layout.slot(.root, 4), 4663);
    try db.set_storage(account, layout.slot(.root, 6), infra.toU256());
    try db.set_storage(account, layout.slot(.root, 7), 1);
    try db.set_storage(account, layout.slot(.l1_pricing, 7), 782_007);
    try db.set_storage(account, layout.slot(.l2_pricing, 3), 20_000_000);
    try db.set_storage(account, layout.slot(.l2_pricing, 7), 32_000_000);
    try db.set_storage(account, layout.constraintSlot(false, null, 0), 1);
    try db.set_storage(account, layout.constraintSlot(false, 0, 2), 100);

    const sender = Address.fromU256(0xA11CE);
    const target = Address.fromU256(0xFF01);
    var sender_acc = evm.Account.zero();
    sender_acc.balance = 1_000_000_000_000_000_000;
    try db.set_account(sender.bytes, sender_acc);

    // Contract that STATICCALLs ArbSys.arbOSVersion() (0x051038f2) and returns the 32-byte word.
    var code: [27]u8 = undefined;
    const bytes = try std.fmt.hexToBytes(&code, "63051038f25f5260205f6004601c60645afa505f515f5260205ff3");
    var contract = evm.Account.zero();
    contract.code_hash = try db.set_code(bytes);
    contract.nonce = 1;
    try db.set_account(target.bytes, contract);

    const Host = RobinhoodHost(.mainnet, .optimized);
    var host = try Host.init(alloc, &db, .{
        .chain_id = 4663,
        .number = 24_995_000,
        .timestamp = 1_796_000_000,
        .gas_limit = 1 << 50,
        .base_fee = 20_074_000,
        .difficulty = 0,
        .prev_randao = @splat(0),
        .coinbase = arb.chain_config.BATCH_POSTER_ADDRESS,
    }, 131_353_396);
    defer host.deinit();

    const hex = "02f8b1821237831dd9c080840263f040830493e09413e8fcc02af6a33c7f05759c21a48cf79c296c3a80b844" ++
        "b66218420000000000000000000000000000000000000000000000000000001fbfadeaaa000000000000000000000000" ++
        "0000000000000000000000000000000000000000c001a07afd767be793d1c7ea938379d21aa34efbaa7119479b46b" ++
        "5c76de046befbb348a03e5f67c7f7e2d847e1777903e6fcf0e26b2d93be50e802de23d448b3592597fa";
    var env_bytes: [hex.len / 2]u8 = undefined;
    const envelope = try std.fmt.hexToBytes(&env_bytes, hex);

    const res = try host.execute(.{
        .sender = sender,
        .to = target,
        .gas_limit = 100_000,
        .max_fee_per_gas = 30_000_000,
        .nonce = 0,
        .envelope = envelope,
    });
    try std.testing.expect(res.success);
    try std.testing.expectEqual(@as(u64, 114), res.poster_gas);
    try std.testing.expectEqual(@as(u256, 116), std.mem.readInt(u256, res.output[0..32], .big));
    // Exact wei conservation across caller, L1 pool, infra, and network vaults.
    const spent = 1_000_000_000_000_000_000 - try db.get_balance(sender.bytes);
    const vaults = (try db.get_balance(arb.chain_config.L1_PRICER_FUNDS_POOL_ADDRESS.bytes)) +
        (try db.get_balance(infra.bytes)) + (try db.get_balance(network.bytes));
    try std.testing.expectEqual(spent, vaults);
    try std.testing.expectEqual(@as(u256, 100 + res.compute_gas), try db.get_storage(account, layout.constraintSlot(false, 0, 2)));
    try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}
