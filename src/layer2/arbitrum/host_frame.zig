//! One EVM message call for the Arbitrum host: intrinsic gas, EIP-3607/2930/7702 validation,
//! sender nonce, warm set, stateful ArbOS precompile dispatch (at every call depth) with
//! lockstep call-frame snapshot/rollback, and the frame itself.
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const op_host = @import("../evm_host.zig");
const Host = @import("host.zig").Host;

const arb = evm.layer2.arbitrum;
const chain_config = arb.chain_config;
const ArbOsVersion = arb.ArbOsVersion;
const Address = primitives.Address;
const Account = evm.Account;
const PrecompileOverride = @typeInfo(@FieldType(evm.EvmConfig, "precompile_overrides")).pointer.child;

/// Frame gas capacity: `block_gas_limit` sizes `Frame.GasType`.
const EVM_GAS_CAPACITY: u64 = std.math.maxInt(i64);
/// Nitro `l2pricing.GethBlockGasLimit`: the GASLIMIT opcode's value.
const GETH_BLOCK_GAS_LIMIT: u64 = 1 << 50;
/// EIP-3860 MAX_INITCODE_SIZE (every modeled ArbOS version is past Shanghai).
const MAX_INITCODE_SIZE: usize = 49_152;
const ACCESS_LIST_ADDRESS_GAS: u64 = 2_400;
const ACCESS_LIST_STORAGE_KEY_GAS: u64 = 1_900;
const PER_EMPTY_ACCOUNT_COST: u64 = 25_000;

pub const Outcome = enum { success, revert, halt };

pub const FrameCall = struct {
    sender: Address,
    to: ?Address,
    value: u256,
    input: []const u8,
    gas_limit: u64,
    poster_gas: u64 = 0,
    price: u256,
    check_sender_eoa: bool = false,
    is_eip2930: bool = false,
    is_eip7702: bool = false,
    access_list: []const evm.AccessListEntry = &.{},
    authorization_list: []const evm.Authorization = &.{},
};

pub const FrameResult = struct {
    outcome: Outcome,
    /// Intrinsic + execution gas BEFORE EIP-3529 refunds and EIP-7623 floor.
    gas_used: u64,
    refund_counter: u64,
    /// EIP-7623 calldata floor gas (applied AFTER EIP-3529 refunds).
    floor_gas: u64 = 0,
};

pub fn evmConfig(comptime version: ArbOsVersion) evm.EvmConfig {
    return .{
        .eips = .{ .hardfork = version.toEthHardfork() },
        .block_gas_limit = EVM_GAS_CAPACITY,
        .precompile_overrides = arb.precompiles.staticOverrides(PrecompileOverride, version),
        .stateful_precompile_addresses = &arb.precompiles.PRECOMPILE_ADDRESSES,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
    };
}

/// Stateful precompile bridge and lockstep ArbOS snapshot hooks for `instance`.
pub fn Bridge(comptime Evm: type) type {
    return struct {
        instance: *Evm,
        arbos: *arb.ArbOsState,

        const Self = @This();

        fn from(ptr: ?*anyopaque) !*Self {
            return @ptrCast(@alignCast(ptr orelse return error.MissingArbitrumBridge));
        }

        pub fn callbacks(self: *Self) arb.precompiles.HostCallbacks {
            return .{
                .ptr = self,
                .get_balance = getBalance,
                .get_code = getCode,
                .emit_log = emitLog,
                .burn_balance = burn,
                .credit_balance = credit,
            };
        }

        pub fn dispatcher(self: *Self) evm.StatefulPrecompileDispatcher {
            return .{
                .context = self,
                .execute = executeStateful,
                .on_snapshot = onSnapshot,
                .on_commit = onCommit,
                .on_revert = onRevert,
            };
        }

        fn executeStateful(
            raw: ?*anyopaque,
            call: evm.StatefulPrecompileCall,
        ) anyerror!?evm.StatefulPrecompileOutput {
            if (!arb.precompiles.isArbitrumPrecompile(call.address)) return null;
            if (call.kind == .delegatecall or call.kind == .callcode) {
                return .{ .status = .halt, .gas_used = call.gas_limit };
            }
            const self = try from(raw);
            const depth = self.instance.depth;
            var precompile_ctx = arb.PrecompileContext{
                .arbos = self.arbos,
                .host = self.callbacks(),
                .direct_frame = .{
                    .caller = call.caller,
                    .parent_caller = if (depth == 0) null else self.instance.get_caller(),
                    .origin = call.origin,
                    .value = call.value,
                    .depth = depth,
                    .is_static = call.is_static,
                    .caller_known = true,
                },
            };
            const res = try arb.precompiles.execute(
                call.address,
                &precompile_ctx,
                call.allocator,
                call.input,
                call.gas_limit,
            );
            return .{
                .status = if (res.success) .success else .halt,
                .gas_used = res.gas_used,
                .output = res.output,
            };
        }

        fn onSnapshot(raw: ?*anyopaque) anyerror!usize {
            const self = try from(raw);
            return self.arbos.snapshot();
        }

        fn onCommit(raw: ?*anyopaque, mark: usize) void {
            const ptr = raw orelse return;
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.arbos.commit(mark);
        }

        fn onRevert(raw: ?*anyopaque, mark: usize) void {
            const ptr = raw orelse return;
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.arbos.rollback(mark);
        }

        fn getBalance(ptr: ?*anyopaque, addr: Address) anyerror!u256 {
            const self = try from(ptr);
            const account = (try self.instance.database.get_account(addr.bytes)) orelse return 0;
            return account.balance;
        }

        fn getCode(ptr: ?*anyopaque, allocator: std.mem.Allocator, addr: Address) anyerror![]u8 {
            const self = try from(ptr);
            const account = (try self.instance.database.get_account(addr.bytes)) orelse return &.{};
            if (!account.has_code()) return &.{};
            return allocator.dupe(u8, try self.instance.database.get_code(account.code_hash));
        }

        fn emitLog(ptr: ?*anyopaque, addr: Address, topics: []const u256, data: []const u8) anyerror!void {
            const self = try from(ptr);
            try self.instance.emit_log(addr, topics, data);
        }

        fn burn(ptr: ?*anyopaque, addr: Address, amount: u256) anyerror!void {
            const self = try from(ptr);
            const db = self.instance.database;
            var account = (try db.get_account(addr.bytes)) orelse Account.zero();
            if (account.balance < amount) return error.InsufficientBalance;
            account.balance -= amount;
            try db.set_account(addr.bytes, account);
        }

        fn credit(ptr: ?*anyopaque, addr: Address, amount: u256) anyerror!void {
            const self = try from(ptr);
            const db = self.instance.database;
            var account = (try db.get_account(addr.bytes)) orelse Account.zero();
            account.balance = std.math.add(u256, account.balance, amount) catch return error.BalanceOverflow;
            try db.set_account(addr.bytes, account);
        }
    };
}

/// The host's `Evm`, kept between transactions so its dispatch cache, frame pools and
/// arenas are built once. One instance exists at a time, for one ArbOS version and one
/// database; a transaction under another version or database replaces it.
pub const VmSlot = struct {
    ptr: ?*anyopaque = null,
    version: ArbOsVersion = ArbOsVersion.ALL[0],

    pub fn deinit(self: *VmSlot, allocator: std.mem.Allocator) void {
        const ptr = self.ptr orelse return;
        self.ptr = null;
        switch (self.version) {
            inline else => |version| {
                const Evm = evm.Evm(evmConfig(version));
                const instance: *Evm = @ptrCast(@alignCast(ptr));
                instance.deinit();
                allocator.destroy(instance);
            },
        }
    }
};

/// Prune EIP-161 touched empty accounts on the host's active EVM after fee settlement.
pub fn pruneTouchedEmpty(host: *Host) !void {
    const ptr = host.vm.ptr orelse return;
    switch (host.vm.version) {
        inline else => |version| {
            const Evm = evm.Evm(evmConfig(version));
            const instance: *Evm = @ptrCast(@alignCast(ptr));
            try instance.pruneTouchedEmptyAccounts();
        },
    }
}

/// Addresses every transaction starts with warm: the fork's precompiles, the
/// configured overrides and the ArbOS precompiles.
fn warmSet(comptime version: ArbOsVersion) []const Address {
    comptime {
        var list: []const Address = &.{};
        var precompile: u16 = 0x01;
        while (precompile <= evm.precompiles.lastContiguousPrecompile(version.toEthHardfork())) : (precompile += 1) {
            list = list ++ [_]Address{Address.fromU256(precompile)};
        }
        for (evmConfig(version).precompile_overrides) |override| list = list ++ [_]Address{override.address};
        const final = list ++ arb.precompiles.PRECOMPILE_ADDRESSES;
        return final;
    }
}

fn listIntrinsicGas(access_list: []const evm.AccessListEntry, authorization_list: []const evm.Authorization) u128 {
    var gas: u128 = 0;
    for (access_list) |entry| {
        gas += ACCESS_LIST_ADDRESS_GAS;
        gas += @as(u128, entry.storage_keys.len) * ACCESS_LIST_STORAGE_KEY_GAS;
    }
    gas += @as(u128, authorization_list.len) * PER_EMPTY_ACCOUNT_COST;
    return gas;
}

/// The host's `Evm` for `version`, ready for `call`: block and transaction context
/// set, per-transaction state cleared. Creates it on first use.
fn acquire(host: *Host, comptime version: ArbOsVersion, call: FrameCall) !*evm.Evm(evmConfig(version)) {
    const Evm = evm.Evm(evmConfig(version));
    const arbos = host.arbos;
    const coinbase = chain_config.BATCH_POSTER_ADDRESS;
    const block_info = evm.BlockInfo{
        .chain_id = arbos.config.chainId(),
        // NUMBER reads the L1 block number on Arbitrum; ArbSys.arbBlockNumber the L2 one.
        .number = arbos.l1_block_number,
        .timestamp = arbos.timestamp,
        .difficulty = 0,
        .gas_limit = GETH_BLOCK_GAS_LIMIT,
        .coinbase = coinbase,
        .base_fee = std.math.cast(u64, call.price) orelse return error.BaseFeeOutOfRange,
        .prev_randao = @as([32]u8, @splat(0)),
        .blob_base_fee = 0,
    };
    const context = evm.TransactionContext{
        .gas_limit = call.gas_limit,
        .coinbase = coinbase,
        .chain_id = if (comptime std.math.maxInt(@FieldType(evm.TransactionContext, "chain_id")) >=
            std.math.maxInt(u64)) arbos.config.chainId() else 0,
        .allow_gas_price_below_base_fee = true,
    };
    if (host.vm.ptr) |ptr| reuse: {
        if (host.vm.version != version) break :reuse;
        const instance: *Evm = @ptrCast(@alignCast(ptr));
        if (instance.database != host.database) break :reuse;
        instance.resetForTx();
        instance.setPrecompileOverrides(&.{});
        instance.setStatefulPrecompileDispatcher(null);
        instance.block_info = block_info;
        instance.context = context;
        instance.gas_price = call.price;
        instance.origin = call.sender;
        return instance;
    }
    host.vm.deinit(host.allocator);
    const instance = try host.allocator.create(Evm);
    errdefer host.allocator.destroy(instance);
    try instance.initInPlace(host.allocator, host.database, block_info, context, call.price, call.sender);
    host.vm = .{ .ptr = instance, .version = version };
    return instance;
}

pub fn run(host: *Host, call: FrameCall) !FrameResult {
    switch (host.arbos.config.arbos_version) {
        inline else => |version| return runAt(host, version, call),
    }
}

/// Intrinsic gas, EIP-3607/2930/7702 validation, sender nonce, warm set, stateful
/// ArbOS precompile dispatcher, then the message call.
fn runAt(host: *Host, comptime version: ArbOsVersion, call: FrameCall) !FrameResult {
    const hardfork = comptime version.toEthHardfork();
    comptime if (hardfork.isAtLeast(.OSAKA)) @compileError("runAt does not apply Osaka transaction rules");
    const Evm = evm.Evm(comptime evmConfig(version));
    const eips = evm.Eips{ .hardfork = hardfork };
    if (call.is_eip2930 and comptime !hardfork.isAtLeast(.BERLIN)) return error.UnsupportedTransactionType;
    if (call.is_eip7702 and comptime !hardfork.isAtLeast(.PRAGUE)) return error.UnsupportedTransactionType;
    if (call.access_list.len != 0 and comptime !hardfork.isAtLeast(.BERLIN)) return error.AccessListUnsupported;
    if (call.authorization_list.len != 0 and comptime !hardfork.isAtLeast(.PRAGUE)) return error.AuthorizationListUnsupported;
    if (call.is_eip7702 and (call.to == null or call.authorization_list.len == 0)) return error.InvalidAuthorizationList;

    const is_create = call.to == null;
    const tokens = eips.tokens_in_calldata(call.input);
    const intrinsic_wide = @as(u128, eips.intrinsic_gas_cost(is_create)) +
        eips.calldata_gas_cost(tokens, is_create, call.input.len) +
        listIntrinsicGas(call.access_list, call.authorization_list);
    const floor_gas: u64 = eips.floor_gas_cost(tokens);
    if (intrinsic_wide > std.math.maxInt(u64)) return error.IntrinsicGasTooLow;
    if (call.gas_limit < @max(intrinsic_wide, floor_gas)) return error.IntrinsicGasTooLow;
    const intrinsic: u64 = @intCast(intrinsic_wide);
    // Nitro `GasChargingHook`: poster gas comes out of what intrinsic gas left.
    if (call.gas_limit - intrinsic < call.poster_gas) return error.IntrinsicGasTooLow;
    if (is_create and call.input.len > MAX_INITCODE_SIZE) return error.CreateInitCodeSizeLimit;

    var origin = try host.account(call.sender);
    if (call.check_sender_eoa and (origin.has_code() or origin.delegated_address != null)) {
        if (comptime !hardfork.isAtLeast(.PRAGUE)) return error.SenderHasCode;
        if (origin.delegated_address == null) {
            const code = try host.database.get_code(origin.code_hash);
            _ = evm.AuthorizationProcessor.parseDelegationDesignator(code) catch return error.SenderHasCode;
        }
    }
    if (origin.nonce == std.math.maxInt(u64)) return error.NonceOverflow;
    origin.nonce += 1;
    try host.database.set_account(call.sender.bytes, origin);

    // Compute gas above the per-transaction limit is held back and returned unused.
    const execution_gas = @min(
        call.gas_limit - intrinsic - call.poster_gas,
        host.arbos.max_tx_gas_limit,
        EVM_GAS_CAPACITY,
    );

    const instance = try acquire(host, version, call);
    defer host.database.clear_transient_storage();
    if (host.plain_transfers and call.access_list.len == 0 and call.authorization_list.len == 0 and
        try plainTransfer(Evm, instance, call, execution_gas))
    {
        return .{ .outcome = .success, .gas_used = intrinsic, .refund_counter = 0, .floor_gas = floor_gas };
    }

    try instance.access_list.pre_warm_addresses(comptime warmSet(version));
    try eips.pre_warm_transaction_addresses(
        &instance.access_list,
        call.sender,
        call.to,
        chain_config.BATCH_POSTER_ADDRESS,
    );
    for (call.access_list) |entry| {
        try instance.access_list.pre_warm_addresses(&[_]Address{entry.address});
        for (entry.storage_keys) |slot| _ = try instance.access_list.access_storage_slot(entry.address, slot);
    }
    var auth_refund: u64 = 0;
    if (comptime hardfork.isAtLeast(.PRAGUE)) {
        if (call.authorization_list.len != 0) {
            var unmetered: i64 = std.math.maxInt(i64);
            var processor = evm.AuthorizationProcessor{
                .db = host.database,
                .chain_id = host.arbos.config.chainId(),
                .gas_remaining = &unmetered,
                .eips = eips,
            };
            var applied = try processor.processAuthorizationListWithResults(host.allocator, call.authorization_list);
            defer applied.deinit(host.allocator);
            for (applied.results) |tuple| {
                if (tuple.authority) |auth| {
                    try instance.access_list.pre_warm_addresses(&[_]Address{auth});
                }
            }
            auth_refund = std.math.cast(u64, applied.refund) orelse return error.AuthorizationRefundOutOfRange;
        }
    }

    var bridge = Bridge(Evm){ .instance = instance, .arbos = host.arbos };
    instance.setStatefulPrecompileDispatcher(bridge.dispatcher());
    defer instance.setStatefulPrecompileDispatcher(null);
    const frame = try runFrame(host, Evm, instance, call, execution_gas);
    return .{
        .outcome = frame.outcome,
        .gas_used = intrinsic + frame.gas_used,
        .refund_counter = frame.refund_counter +| auth_refund,
        .floor_gas = floor_gas,
    };
}

/// A value transfer to a codeless account that is neither an Ethereum nor an ArbOS
/// precompile runs no code: the transfer and the EIP-161 touches are its whole effect
/// and all execution gas is left. True when `Evm.plainTransfer` made it. False, with
/// nothing changed, for every other transaction, which then runs as a frame.
///
/// Called before the ArbOS stateful dispatcher is installed: `Evm.plainTransfer`
/// declines while any stateful dispatcher is set, so this checks their addresses itself.
fn plainTransfer(comptime Evm: type, instance: *Evm, call: FrameCall, execution_gas: u64) !bool {
    const to = call.to orelse return false;
    if (arb.precompiles.isArbitrumPrecompile(to)) return false;
    const result = (try instance.plainTransfer(call.sender, to, call.value, execution_gas)) orelse return false;
    // A transfer the EVM refuses wrote nothing; the frame reports it.
    if (!result.success) return false;
    return true;
}

/// The message call or creation as an EVM frame. `gas_used` is execution gas only.
fn runFrame(host: *Host, comptime Evm: type, instance: *Evm, call: FrameCall, execution_gas: u64) !FrameResult {
    const arbos = host.arbos;
    const params: evm.CallParams = if (call.to) |to| .{ .call = .{
        .caller = call.sender,
        .to = to,
        .value = call.value,
        .input = call.input,
        .gas = execution_gas,
    } } else .{ .create = .{
        .caller = call.sender,
        .value = call.value,
        .init_code = call.input,
        .gas = execution_gas,
    } };
    if (call.to == null) instance.tx_sender_nonce_incremented = true;
    host.database.failure = null;
    const depth = host.database.snapshot_depth();
    const arbos_mark = try arbos.snapshot();
    var arbos_settled = false;
    errdefer if (!arbos_settled) arbos.rollback(arbos_mark);
    var result = try op_host.innerCallOnFrameStack(host.allocator, Evm, instance, params);
    defer if (result.trace) |*trace| trace.deinit();
    host.frame_output = result.output;
    host.frame_created = result.created_address;
    if (instance.host_failure) |err| return err;
    if (host.database.snapshot_depth() != depth) return error.FrameSnapshotImbalance;
    if (result.gas_left > execution_gas) return error.GasAccountingMismatch;

    const used = execution_gas - result.gas_left;
    if (!result.success) {
        arbos.rollback(arbos_mark);
        arbos_settled = true;
        const outcome: Outcome = if (result.reverted) .revert else .halt;
        return .{ .outcome = outcome, .gas_used = used, .refund_counter = 0 };
    }
    arbos.commit(arbos_mark);
    arbos_settled = true;
    for (0..instance.logs.items.len) |i| {
        const entry = instance.logAt(i);
        try host.appendLog(entry.address, entry.topics, entry.data);
    }
    var destructions = instance.self_destruct.iterator();
    while (destructions.next()) |entry| try host.database.delete_account(entry.key_ptr.bytes);
    return .{ .outcome = .success, .gas_used = used, .refund_counter = instance.gas_refund_counter };
}

test "evmConfig maps each ArbOS version to its Ethereum fork and P256VERIFY override" {
    inline for (ArbOsVersion.ALL) |version| {
        const config = comptime evmConfig(version);
        try std.testing.expectEqual(version.toEthHardfork(), config.eips.hardfork);
        const expected: usize = if (version.hasP256Verify()) 1 else 0;
        try std.testing.expectEqual(expected, config.precompile_overrides.len);
    }
}
