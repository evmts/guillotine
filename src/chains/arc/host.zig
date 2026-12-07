//! Real-EVM execution host for Arc (Circle).
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). Wraps
//! `host_common.ChainHostWith` with the Arc rules `ChainSpec` cannot state:
//! - transaction-level blocklist checks that warm the NativeCoinControl slots they read
//!   (`ArcEvmHandler::validate_against_state_and_deduct_caller`),
//! - the stateful `0x1800...` precompiles behind native USDC and the fee market,
//! - the whole fee credited to each block's beneficiary,
//! - blob transaction rejection, and
//! - end-of-block gas accounting (`compute_gas_values` + `storeGasValues`).
//!
//! Arc also checks every value-moving CALL, CREATE and SELFDESTRUCT frame (zero address,
//! blocklist, selfdestructed target) and logs an EIP-7708 `Transfer` for it. Guillotine's
//! EVM has no hook for that, so `execute` returns `error.ArcValueTransferRuleNotModeled`
//! when a transaction commits a transfer those checks would have stopped, instead of
//! producing a state Arc would not. End-to-end tests are in `host_test.zig`.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");

const arc = evm.chains.arc;
const contracts = arc.system_contracts;
pub const ArcChain = arc.ArcChain;
pub const ArcSpecId = arc.ArcSpecId;
pub const FeeParams = arc.FeeParams;
pub const GasValues = arc.GasValues;
pub const EvmProfile = host_common.EvmProfile;
pub const Block = host_common.Block;
pub const Transaction = host_common.Transaction;
pub const AccessListEntry = host_common.AccessListEntry;
pub const ExecutionReceipt = host_common.ExecutionReceipt;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;

/// Gas given to the read-only `feeParams()` and `getGasValues` system calls.
pub const SYSTEM_CALL_GAS: u64 = 30_000_000;
pub const FEE_PARAMS_SELECTOR = arc.abi.selector("feeParams()");

pub const BlockError = error{
    ChainIdMismatch,
    ZeroBeneficiary,
    BlockGasLimitOutOfBounds,
    BaseFeeOutOfBounds,
};

/// Header checks that need no state: chain ID, nonzero beneficiary
/// (`arc_validate_beneficiary_nonzero`), and the chainspec gas limit and base fee bounds.
pub fn checkBlock(chain: ArcChain, block: Block) BlockError!void {
    if (block.chain_id != chain.chainId()) return error.ChainIdMismatch;
    if (block.coinbase.isZero()) return error.ZeroBeneficiary;
    if (block.gas_limit < arc.hardforks.BLOCK_GAS_LIMIT_MIN or
        block.gas_limit > arc.hardforks.BLOCK_GAS_LIMIT_MAX) return error.BlockGasLimitOutOfBounds;
    if (block.base_fee < arc.eip1559.ABSOLUTE_MIN_BASE_FEE or
        block.base_fee > arc.eip1559.ABSOLUTE_MAX_BASE_FEE) return error.BaseFeeOutOfBounds;
}

/// Arc pays base fee and priority fee to the beneficiary and never has blob gas.
fn applyBlockDefaults(block: *Block) void {
    if (block.base_fee_sink_override == null) {
        block.base_fee_sink_override = .{ .collector = block.coinbase };
    }
    if (block.blob_base_fee == 0) block.blob_base_fee = 1;
}

/// True when NativeCoinControl storage marks `account` as blocklisted.
pub fn isBlocklisted(database: *Database, account: Address) !bool {
    const slot = contracts.blocklistSlot(account);
    return (try database.get_storage(contracts.NATIVE_COIN_CONTROL.bytes, slot)) != 0;
}

fn installAccount(database: *Database, address: Address, code: []const u8) !void {
    var account = (try database.get_account(address.bytes)) orelse Account.zero();
    account.code_hash = try database.set_code(code);
    account.nonce = arc.genesis.GENESIS_NONCE;
    try database.set_account(address.bytes, account);
}

/// Install the Arc Mainnet genesis system contracts: the USDC proxy and implementation,
/// ProtocolConfig, the `0x1800...00`..`ff` placeholder accounts, the native total supply
/// and the genesis blocklist entry. Balances are left as they are.
pub fn installMainnetGenesis(database: *Database) !void {
    for (arc.genesis.MAINNET_CONTRACTS) |contract| {
        try installAccount(database, contract.address, contract.code);
        for (contract.storage) |entry| {
            try database.set_storage(contract.address.bytes, entry.slot, entry.value);
        }
    }
    var index: u16 = 0;
    while (index < arc.genesis.PRECOMPILE_PLACEHOLDER_COUNT) : (index += 1) {
        const address = Address.fromU256(contracts.NATIVE_COIN_AUTHORITY.toU256() + index);
        try installAccount(database, address, &arc.genesis.PRECOMPILE_PLACEHOLDER_CODE);
    }
    for (arc.genesis.MAINNET_PRECOMPILE_STORAGE) |seed| {
        try database.set_storage(seed.address.bytes, seed.entry.slot, seed.entry.value);
    }
}

/// Precompile state seen from inside an EVM call: storage and logs go through the EVM's
/// journal, balances through the database snapshot of the call, which a failed frame
/// reverts together with the access list.
fn CallState(comptime BaseHost: type) type {
    return struct {
        const Self = @This();
        inner: *BaseHost,
        host: evm.StatefulHost,

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }
        fn sload(ctx: *anyopaque, address: Address, slot: u256) anyerror!arc.precompile_state.SlotRead {
            const self = of(ctx);
            const read = try self.host.sload(self.host.context, address, slot);
            return .{ .value = read.value, .original = read.original, .is_cold = read.is_cold };
        }
        fn sstore(ctx: *anyopaque, address: Address, slot: u256, value: u256) anyerror!void {
            const self = of(ctx);
            try self.host.sstore(self.host.context, address, slot, value);
        }
        fn loadAccount(ctx: *anyopaque, address: Address) anyerror!arc.precompile_state.AccountRead {
            const self = of(ctx);
            const access = try self.host.account_has_code(self.host.context, address);
            const account = (try self.inner.database.get_account(address.bytes)) orelse Account.zero();
            return .{
                .balance = account.balance,
                .nonce = account.nonce,
                .has_code = account.has_code(),
                .is_cold = access.is_cold,
                .selfdestructed = self.inner.vm.self_destruct.is_marked_for_destruction(address),
            };
        }
        fn setBalance(ctx: *anyopaque, address: Address, balance: u256) anyerror!void {
            const self = of(ctx);
            var account = (try self.inner.database.get_account(address.bytes)) orelse Account.zero();
            account.balance = balance;
            try self.inner.database.set_account(address.bytes, account);
            // EIP-161: an account a Zero8 debit leaves empty is cleared at the end of the tx.
            try self.inner.vm.touchForPruning(address);
        }
        fn emitLog(ctx: *anyopaque, address: Address, topics: []const u256, data: []const u8) anyerror!void {
            const self = of(ctx);
            try self.host.emit_log(self.host.context, address, topics, data);
        }
        const vtable = arc.precompile_state.State.VTable{
            .sload = sload,
            .sstore = sstore,
            .load_account = loadAccount,
            .set_balance = setBalance,
            .emit_log = emitLog,
        };
        fn state(self: *Self) arc.precompile_state.State {
            return .{ .ctx = self, .vtable = &vtable };
        }
    };
}

/// Comptime-specialized Arc execution host over Guillotine's real `Evm`.
pub fn ArcHost(
    comptime chain: ArcChain,
    comptime arc_spec: ArcSpecId,
    comptime profile: EvmProfile,
) type {
    const spec = comptime arc.chainSpec(chain, arc_spec);

    const Hooks = struct {
        pub const State = struct {
            /// Set when the frame called an Arc precompile this package does not execute.
            unmodeled_precompile: bool = false,
        };

        /// Never reverts the frame. Fails the transaction when it committed a native
        /// transfer that Arc's frame-level checks reject: one touching the zero address,
        /// a blocklisted account, or an account destroyed in this transaction.
        pub fn revertAfterFrame(host: anytype, tx: Transaction, _: host_common.ValidatedTx) !bool {
            _ = tx;
            if (host.hook_state.unmodeled_precompile) return error.ArcPrecompileNotModeled;
            for (host.vm.journal.entries.items) |entry| {
                const address = switch (entry.data) {
                    .balance_change => |change| change.address,
                    else => continue,
                };
                if (address.isZero()) return error.ArcValueTransferRuleNotModeled;
                if (try isBlocklisted(host.database, address)) return error.ArcValueTransferRuleNotModeled;
                if (!host.vm.self_destruct.is_marked_for_destruction(address)) continue;
                if ((try host.database.get_balance(address.bytes)) != 0) return error.ArcValueTransferRuleNotModeled;
            }
            return false;
        }
    };
    const BaseHost = host_common.ChainHostWith(spec, profile, Hooks);

    return struct {
        const Self = @This();
        pub const Chain = chain;
        pub const ArcSpec = arc_spec;
        pub const Profile = profile;
        pub const Spec = spec;
        pub const Inner = BaseHost;

        inner: BaseHost,

        pub fn init(allocator: std.mem.Allocator, database: *Database, block: Block) !Self {
            try checkBlock(chain, block);
            var resolved = block;
            applyBlockDefaults(&resolved);
            return .{ .inner = try BaseHost.init(allocator, database, resolved) };
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn setBlock(self: *Self, block: Block) BlockError!void {
            try checkBlock(chain, block);
            var resolved = block;
            applyBlockDefaults(&resolved);
            self.inner.setBlock(resolved);
        }

        pub fn attachPrecompiles(self: *Self) void {
            self.inner.setStatefulPrecompileDispatcher(.{ .context = &self.inner, .execute = dispatch });
        }

        /// `ArcPrecompileProvider` lookup for the `0x1800...` family.
        fn dispatch(ctx: ?*anyopaque, call: evm.StatefulPrecompileCall) anyerror!?evm.StatefulPrecompileOutput {
            if (!contracts.isArcPrecompileRange(call.address)) return null;
            const inner: *BaseHost = @ptrCast(@alignCast(ctx orelse return error.MissingArcHostContext));
            var call_state = CallState(BaseHost){ .inner = inner, .host = call.host };
            const result = arc.precompiles.execute(arc_spec, call_state.state(), call.address, .{
                .caller = call.caller,
                .is_static = call.is_static or call.kind == .staticcall,
                .is_delegate = call.kind == .delegatecall or call.kind == .callcode,
                .gas_limit = call.gas_limit,
                .input = call.input,
            }) catch |err| switch (err) {
                // The EVM turns a precompile error into a frame halt, which a contract
                // could catch. Record it so the host fails the whole transaction.
                error.ArcPrecompileNotModeled => {
                    inner.hook_state.unmodeled_precompile = true;
                    return .{ .status = .halt, .gas_used = call.gas_limit };
                },
                else => return err,
            };
            const outcome = result orelse return null;
            return .{
                .status = switch (outcome.status) {
                    .success => .success,
                    .revert => .revert,
                    .halt => .halt,
                },
                .gas_used = outcome.gas_used,
                .output = try call.allocator.dupe(u8, outcome.output()),
            };
        }

        /// `check_blocklist`: the recipient the transaction-level check reads, if any.
        fn checkedRecipient(tx: Transaction) ?Address {
            if (tx.value == 0) return null;
            if (tx.to) |to| return to;
            if (comptime !arc_spec.checksCreateAddressBlocklist()) return null;
            return contracts.createAddress(tx.sender, tx.nonce);
        }

        fn validate(self: *Self, tx: Transaction) !?Address {
            if (tx.kind == .eip4844) return error.BlobTransactionsNotSupported;
            if (tx.kind == .legacy and tx.access_list.len != 0) return error.AccessListUnsupported;
            const database = self.inner.database;
            if (try isBlocklisted(database, self.inner.block.coinbase)) return error.BlockedBeneficiary;
            if (try isBlocklisted(database, tx.sender)) return error.BlockedAddress;
            const recipient = checkedRecipient(tx);
            if (recipient) |address| {
                if (try isBlocklisted(database, address)) return error.BlockedAddress;
            }
            // A value-bearing top-level call to the zero address is a valid Arc transaction
            // whose frame reverts for free; that outcome is not modeled.
            if (tx.value != 0 and tx.to != null and tx.to.?.isZero()) return error.ArcValueTransferRuleNotModeled;
            return recipient;
        }

        /// Execute a user transaction under Arc rules. An invalid transaction (blocklisted
        /// sender, blocklisted recipient of value, blob transaction) is an error and
        /// leaves the state untouched.
        pub fn execute(self: *Self, tx: Transaction) !ExecutionReceipt {
            const recipient = try self.validate(tx);
            // The blocklist check reads these slots through the journal, so they are warm
            // for the rest of the transaction. Warm them as an access-list entry that
            // costs no intrinsic gas.
            var slots: [2]u256 = undefined;
            slots[0] = contracts.blocklistSlot(tx.sender);
            var slot_count: usize = 1;
            if (recipient) |address| {
                slots[1] = contracts.blocklistSlot(address);
                slot_count = 2;
            }
            const allocator = self.inner.allocator;
            const access_list = try allocator.alloc(AccessListEntry, tx.access_list.len + 1);
            defer allocator.free(access_list);
            @memcpy(access_list[0..tx.access_list.len], tx.access_list);
            access_list[tx.access_list.len] = .{
                .address = contracts.NATIVE_COIN_CONTROL,
                .storage_keys = slots[0..slot_count],
            };

            var warmed = tx;
            warmed.access_list = access_list;
            // `ChainHost` refuses an access list on a legacy envelope. The envelope type
            // only gates validation there, and the list gas is pinned below, so a legacy
            // transaction carries the warm entry as an EIP-2930 one with identical billing.
            if (tx.kind == .legacy) warmed.kind = .eip2930;
            self.inner.list_gas = host_common.tx_types.listIntrinsicGas(tx);
            defer self.inner.list_gas = null;
            self.inner.hook_state.unmodeled_precompile = false;
            self.attachPrecompiles();
            defer self.inner.setStatefulPrecompileDispatcher(null);
            return self.inner.execute(warmed);
        }

        /// Execute a zero-gas-price call from `SYSTEM_ADDRESS`, as the block executor does.
        pub fn executeSystemCall(self: *Self, target: Address, input: []const u8, gas_limit: u64) !ExecutionReceipt {
            self.inner.hook_state.unmodeled_precompile = false;
            self.attachPrecompiles();
            defer self.inner.setStatefulPrecompileDispatcher(null);
            var receipt = try self.inner.executeSystemCall(contracts.SYSTEM_ADDRESS, target, input, gas_limit);
            if (self.inner.hook_state.unmodeled_precompile) {
                receipt.deinit(self.inner.allocator);
                return error.ArcPrecompileNotModeled;
            }
            return receipt;
        }

        /// `retrieve_fee_params`: `ProtocolConfig.feeParams()`. Null when the call fails
        /// or its result does not decode; the fee market then uses chainspec defaults.
        pub fn feeParams(self: *Self) !?FeeParams {
            var receipt = try self.executeSystemCall(contracts.PROTOCOL_CONFIG, &FEE_PARAMS_SELECTOR, SYSTEM_CALL_GAS);
            defer receipt.deinit(self.inner.allocator);
            if (!receipt.success) return null;
            const out = receipt.output;
            return .{
                .alpha = arc.abi.u64Arg(out, 0) catch return null,
                .k_rate = arc.abi.u64Arg(out, 1) catch return null,
                .inverse_elasticity_multiplier = arc.abi.u64Arg(out, 2) catch return null,
                .min_base_fee = arc.abi.word(out, 3) catch return null,
                .max_base_fee = arc.abi.word(out, 4) catch return null,
                .block_gas_limit = arc.abi.word(out, 5) catch return null,
            };
        }

        /// `retrieve_gas_values`: `SystemAccounting.getGasValues(block_number)`.
        pub fn gasValues(self: *Self, block_number: u64) !GasValues {
            const input = arc.system_accounting.encodeGet(block_number);
            var receipt = try self.executeSystemCall(contracts.SYSTEM_ACCOUNTING, &input, SYSTEM_CALL_GAS);
            defer receipt.deinit(self.inner.allocator);
            if (!receipt.success) return error.SystemAccountingReverted;
            return arc.system_accounting.decodeGasValues(receipt.output);
        }

        /// End-of-block accounting (`finish`): compute this block's gas values from the
        /// parent's smoothed gas used and `feeParams()`, store them in SystemAccounting,
        /// and return them. `next_base_fee` is the block's header `extra_data` and the
        /// base fee the next block must carry.
        pub fn finishBlock(self: *Self, block_gas_used: u64) !GasValues {
            const block = self.inner.block;
            if (block_gas_used > block.gas_limit) return error.BlockGasUsedExceedsLimit;
            const base_fee = std.math.cast(u64, block.base_fee) orelse return error.BaseFeeOutOfBounds;
            const params = try self.feeParams();
            const parent = try self.gasValues(block.number -| 1);
            const values = arc.eip1559.computeGasValues(
                .{ .gas_used = block_gas_used, .gas_limit = block.gas_limit, .base_fee = base_fee },
                parent.gas_used_smoothed,
                params,
            );
            const input = arc.system_accounting.encodeStore(block.number, values);
            var receipt = try self.executeSystemCall(contracts.SYSTEM_ACCOUNTING, &input, SYSTEM_CALL_GAS);
            defer receipt.deinit(self.inner.allocator);
            if (!receipt.success) return error.SystemAccountingReverted;
            return values;
        }
    };
}

const testing = std.testing;

test "Arc checkBlock enforces chain ID, beneficiary, gas limit and base fee bounds" {
    const good = Block{
        .chain_id = 5_042,
        .number = 1,
        .timestamp = arc.hardforks.MAINNET.zero8,
        .gas_limit = 30_000_000,
        .coinbase = Address.fromU256(0xFEE),
        .base_fee = arc.eip1559.LIVE_MIN_BASE_FEE,
    };
    try checkBlock(.mainnet, good);
    try testing.expectError(error.ChainIdMismatch, checkBlock(.testnet, good));
    var bad = good;
    bad.coinbase = primitives.ZERO_ADDRESS;
    try testing.expectError(error.ZeroBeneficiary, checkBlock(.mainnet, bad));
    bad = good;
    bad.gas_limit = 9_999_999;
    try testing.expectError(error.BlockGasLimitOutOfBounds, checkBlock(.mainnet, bad));
    bad.gas_limit = 200_000_001;
    try testing.expectError(error.BlockGasLimitOutOfBounds, checkBlock(.mainnet, bad));
    bad = good;
    bad.base_fee = 0;
    try testing.expectError(error.BaseFeeOutOfBounds, checkBlock(.mainnet, bad));
    bad.base_fee = arc.eip1559.ABSOLUTE_MAX_BASE_FEE + 1;
    try testing.expectError(error.BaseFeeOutOfBounds, checkBlock(.mainnet, bad));

    var resolved = good;
    applyBlockDefaults(&resolved);
    try testing.expect(resolved.base_fee_sink_override.?.collector.equals(good.coinbase));
    try testing.expectEqual(@as(u256, 1), resolved.blob_base_fee);
}

test {
    _ = @import("host_test.zig");
}
