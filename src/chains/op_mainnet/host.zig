//! Real-EVM execution host for OP Mainnet (`10`) and OP Sepolia (`11155420`).
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). The transaction
//! boundary (deposit rules, nonce and balance checks, L1 data fee, operator fee,
//! vault credits) is `src/layer2/executor.zig`, the op-revm port Base runs on. This
//! host implements that executor's host contract over one persistent,
//! profile-specialized `Evm`, so the dispatch cache, Keccak cache, and JIT survive
//! across transactions, and adds the block rules the executor does not carry:
//! the fork/timestamp binding, the block gas pool, and the Jovian DA footprint limit.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const op = evm.chains.op_mainnet;
const optimism = evm.layer2.optimism;
const executor = evm.layer2.executor;
const deposits = optimism.deposit;

pub const eip1559 = @import("eip1559.zig");
pub const fees = @import("fees.zig");
pub const precompiles = @import("precompiles.zig");
pub const l1_attributes = @import("l1_attributes.zig");
pub const gas_price_oracle = @import("gas_price_oracle.zig");
const host_e2e = @import("host_e2e.zig");

pub const OpChain = op.OpChain;
pub const OpFork = op.OpFork;
pub const EvmProfile = precompiles.EvmProfile;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;
pub const Transaction = executor.Transaction;
pub const Fee = executor.Fee;
pub const AccessListEntry = executor.AccessListEntry;
pub const Authorization = executor.Authorization;
pub const DepositTransactionParts = optimism.DepositTransactionParts;
pub const L1BlockInfo = optimism.L1BlockInfo;
pub const Outcome = deposits.Outcome;

/// Block header fields the EVM and the block rules read.
pub const Block = struct {
    number: u64,
    timestamp: u64,
    gas_limit: u64 = op.config.BLOCK_GAS_LIMIT,
    base_fee: u64,
    /// Block coinbase. Every OP Mainnet block names the SequencerFeeVault.
    coinbase: Address = op.system_contracts.SEQUENCER_FEE_VAULT,
    prev_randao: [32]u8 = @splat(0),
    /// BLOBBASEFEE. Null selects the fork default: 1 from Ecotone on, else 0.
    blob_base_fee: ?u64 = null,
    /// Hashes of recent ancestors, newest first.
    block_hashes: []const [32]u8 = &.{},
};

/// Gas and DA footprint consumed by the transactions executed in the current block.
pub const BlockUsage = struct {
    gas_used: u64 = 0,
    /// Jovian: the header `blobGasUsed`. Zero before Jovian.
    da_footprint: u64 = 0,

    /// Gas the EIP-1559 update meters for this block (`max(gasUsed, blobGasUsed)` from Jovian).
    pub fn gasMetered(self: BlockUsage) u64 {
        return optimism.da_footprint.gasMetered(self.gas_used, self.da_footprint);
    }
};

/// Outcome and exact fee distribution of one executed transaction.
pub const Receipt = struct {
    success: bool,
    outcome: Outcome,
    gas_used: u64,
    /// `Settlement.ZERO` for a deposit.
    settlement: fees.Settlement,
    /// Borrowed from the EVM until its next execution.
    output: []const u8 = &.{},
    created_address: ?Address = null,
};

const Validated = struct {
    price: u256,
    intrinsic: u64,
    floor: u64,
    origin: Account,
};

/// EIP-3860 limit, enforced from Canyon (Shanghai) on.
const MAX_INITCODE_SIZE: usize = 49_152;

fn listIntrinsicGas(tx: Transaction) u128 {
    var gas: u128 = 0;
    for (tx.access_list) |entry| {
        gas +|= executor.ACCESS_LIST_ADDRESS_COST;
        gas +|= @as(u128, executor.ACCESS_LIST_STORAGE_KEY_COST) *| entry.storage_keys.len;
    }
    gas +|= @as(u128, executor.AUTHORIZATION_COST) *| tx.authorization_list.len;
    return gas;
}

fn hasNonEmptyCode(account: Account) bool {
    return !std.mem.allEqual(u8, &account.code_hash, 0) and
        !std.mem.eql(u8, &account.code_hash, &primitives.EMPTY_CODE_HASH);
}

/// Comptime-specialized host of `chain` at `fork` running `profile`.
pub fn OpMainnetHost(comptime chain: OpChain, comptime fork: OpFork, comptime profile: EvmProfile) type {
    const config = comptime precompiles.evmConfig(chain, fork, profile);
    const EvmType = evm.Evm(config);
    const op_spec = comptime precompiles.opSpecId(fork);
    const hardfork = comptime fork.ethHardfork();

    return struct {
        const Self = @This();
        pub const Chain = chain;
        pub const Fork = fork;
        pub const Profile = profile;
        pub const Spec = op.chainSpec(chain, fork);
        pub const Config = config;
        pub const Evm = EvmType;

        allocator: std.mem.Allocator,
        database: *Database,
        block: Block,
        vm: EvmType,
        usage: BlockUsage = .{},
        frame_output: []const u8 = &.{},
        frame_created: ?Address = null,
        /// Run a plain transfer or ETH deposit to a codeless account without an EVM
        /// frame. Both settings give the same state and gas; tests turn it off to prove that.
        plain_transfers: bool = true,

        /// Checkpoint handle of the `executor` host contract: the snapshot depth to return to.
        pub const Token = struct { depth: usize };

        /// Post-fee effects of the last frame, applied by `finalize`.
        pub const Finalization = struct {
            succeeded: bool = false,

            pub fn deinit(self: *Finalization, allocator: std.mem.Allocator) void {
                _ = allocator;
                self.succeeded = false;
            }
        };

        /// Fails unless `fork` is the spec the schedule assigns to `block.timestamp`.
        pub fn init(allocator: std.mem.Allocator, database: *Database, block: Block) !Self {
            try checkFork(block);
            const context = evm.TransactionContext{
                .gas_limit = block.gas_limit,
                .coinbase = block.coinbase,
                .chain_id = if (comptime std.math.maxInt(@FieldType(evm.TransactionContext, "chain_id")) >=
                    std.math.maxInt(u64)) chain.chainId() else 0,
                .allow_gas_price_below_base_fee = true,
            };
            const vm = try EvmType.init(allocator, database, blockInfo(block), context, 0, primitives.ZERO_ADDRESS);
            return .{ .allocator = allocator, .database = database, .block = block, .vm = vm };
        }

        pub fn deinit(self: *Self) void {
            self.vm.deinit();
        }

        /// Start a new block: replaces the block context and clears `usage`.
        pub fn setBlock(self: *Self, block: Block) !void {
            try checkFork(block);
            self.block = block;
            self.usage = .{};
            self.vm.setBlockInfo(blockInfo(block));
            self.vm.context.coinbase = block.coinbase;
        }

        fn checkFork(block: Block) !void {
            const active = try chain.schedule().specAt(block.timestamp);
            if (active != fork) return error.ForkMismatch;
        }

        fn blockInfo(block: Block) evm.BlockInfo {
            return .{
                .chain_id = chain.chainId(),
                .number = block.number,
                .timestamp = block.timestamp,
                .difficulty = 0,
                .gas_limit = block.gas_limit,
                .coinbase = block.coinbase,
                .base_fee = block.base_fee,
                .prev_randao = block.prev_randao,
                .blob_base_fee = block.blob_base_fee orelse if (comptime fork.isAtLeast(.ECOTONE)) 1 else 0,
                .block_hashes = block.block_hashes,
            };
        }

        /// L1 attributes as `L1Block` storage holds them now.
        pub fn l1BlockInfo(self: *Self) !L1BlockInfo {
            return L1BlockInfo.tryFetch(Database, self.database, self.block.number, op_spec);
        }

        /// Write L1 attributes calldata into `L1Block` storage without running bytecode.
        pub fn applyL1Attributes(self: *Self, calldata: []const u8) !void {
            try l1_attributes.apply(self.database, try l1_attributes.decode(calldata));
        }

        /// Execute `tx` with L1 attributes read from `L1Block` storage (deposits read none).
        pub fn executeFromState(self: *Self, tx: Transaction) !Receipt {
            const info = if (tx.deposit != null) L1BlockInfo.empty() else try self.l1BlockInfo();
            return self.execute(info, tx);
        }

        /// Execute one deposit or user transaction under `info`.
        pub fn execute(self: *Self, info: L1BlockInfo, tx: Transaction) !Receipt {
            self.frame_output = &.{};
            self.frame_created = null;
            const footprint = try self.reserveBlockSpace(info, tx);
            const result = try executor.execute(self, info, op_spec, tx, self.block.coinbase);
            self.usage.gas_used += result.gas_used;
            self.usage.da_footprint += footprint;
            const settlement = if (tx.deposit != null)
                fees.Settlement.ZERO
            else
                try fees.settle(
                    info,
                    fork,
                    tx.envelope,
                    tx.gas_limit,
                    result.gas_used,
                    tx.base_fee,
                    try executor.gasPrice(tx),
                );
            return .{
                .success = result.outcome == .success,
                .outcome = result.outcome,
                .gas_used = result.gas_used,
                .settlement = settlement,
                .output = self.frame_output,
                .created_address = self.frame_created,
            };
        }

        /// Block gas pool (op-geth `buyGas`) and Jovian DA footprint limit. Returns the
        /// DA footprint of `tx`. A Bedrock system transaction does not draw on the pool.
        fn reserveBlockSpace(self: *Self, info: L1BlockInfo, tx: Transaction) !u64 {
            const system = if (tx.deposit) |parts| parts.is_system_transaction and fork.isBefore(.REGOLITH) else false;
            const available = self.block.gas_limit -| self.usage.gas_used;
            if (!system and tx.gas_limit > available) return error.BlockGasLimitReached;
            const footprint = fees.daFootprint(info, fork, tx.envelope);
            const total = std.math.add(u64, self.usage.da_footprint, footprint) catch {
                return error.DaFootprintExceedsGasLimit;
            };
            try optimism.da_footprint.validateBlockDaFootprint(total, self.block.gas_limit);
            return footprint;
        }

        // --- `executor.execute` host contract -----------------------------------

        pub fn configure(self: *Self, spec: optimism.OpSpecId) !void {
            _ = self;
            if (spec != op_spec) return error.ForkMismatch;
        }

        pub fn checkpoint(self: *Self) !Token {
            const depth = self.database.snapshot_depth();
            _ = try self.database.create_snapshot();
            return .{ .depth = depth };
        }

        pub fn rollback(self: *Self, token: Token) void {
            self.database.revert_to_depth(token.depth);
        }

        pub fn commit(self: *Self, token: Token) void {
            self.database.commit_to_depth(token.depth);
        }

        pub fn caller(self: *Self, address: Address) !deposits.CallerState {
            const account = (try self.database.get_account(address.bytes)) orelse Account.zero();
            return .{ .balance = account.balance, .nonce = account.nonce };
        }

        pub fn setCaller(self: *Self, address: Address, state: deposits.CallerState) !void {
            var account = (try self.database.get_account(address.bytes)) orelse Account.zero();
            account.balance = state.balance;
            account.nonce = state.nonce;
            try self.database.set_account(address.bytes, account);
        }

        pub fn credit(self: *Self, address: Address, amount: u256) !void {
            if (amount == 0) return;
            var account = (try self.database.get_account(address.bytes)) orelse Account.zero();
            account.balance = std.math.add(u256, account.balance, amount) catch return error.BalanceOverflow;
            try self.database.set_account(address.bytes, account);
        }

        /// SELFDESTRUCT removal and EIP-161 pruning, after the vaults were credited.
        pub fn finalize(self: *Self, effects: *const Finalization) !void {
            if (effects.succeeded) {
                var destroyed = self.vm.self_destruct.iterator();
                while (destroyed.next()) |entry| try self.database.delete_account(entry.key_ptr.bytes);
            }
            for (self.vm.consensus_touched.items) |address| {
                if (try self.database.get_account(address.bytes)) |account| {
                    if (account.is_empty()) try self.database.delete_account(address.bytes);
                }
            }
        }

        pub fn executeFrame(self: *Self, tx: Transaction) !executor.Result {
            var effects = Finalization{};
            const result = try self.executeFrameBeforeFees(tx, &effects);
            try self.finalize(&effects);
            return result;
        }

        /// Transaction validity (revm `validate_env` and `validate_initial_tx_gas`). Null
        /// is an invalid deposit, which the executor includes as a failed deposit.
        fn validateFrame(self: *Self, tx: Transaction) !?Validated {
            const eips = config.eips;
            const is_deposit = tx.deposit != null;
            const is_create = !tx.is_call;
            const price = try executor.gasPrice(tx);
            if (tx.base_fee != self.block.base_fee) return error.BaseFeeMismatch;
            if (tx.gas_limit > precompiles.EVM_GAS_CAPACITY) return error.GasLimitExceedsEvmCapacity;
            if (!is_deposit) try eips.validate_transaction_gas_limit(tx.gas_limit);
            if (tx.is_call != (tx.to != null)) return error.CallTargetMismatch;
            if (tx.authorization_list.len != 0 and (comptime !hardfork.isAtLeast(.PRAGUE))) {
                return error.AuthorizationListUnsupported;
            }
            const origin = (try self.database.get_account(tx.sender.bytes)) orelse Account.zero();
            const tokens = eips.tokens_in_calldata(tx.input);
            const calldata_gas = eips.calldata_gas_cost(tokens, is_create, tx.input.len);
            const intrinsic = @as(u128, eips.intrinsic_gas_cost(is_create)) + calldata_gas +| listIntrinsicGas(tx);
            const floor = eips.floor_gas_cost(tokens);
            const below_intrinsic = tx.gas_limit < intrinsic or tx.gas_limit < floor;
            const has_shanghai = comptime hardfork.isAtLeast(.SHANGHAI);
            const initcode_too_large = has_shanghai and is_create and tx.input.len > MAX_INITCODE_SIZE;
            if (is_deposit) {
                if (below_intrinsic or initcode_too_large or tx.value > origin.balance) return null;
            } else {
                if (below_intrinsic) return error.IntrinsicGasTooLow;
                if (initcode_too_large) return error.CreateInitCodeSizeLimit;
                if (hasNonEmptyCode(origin)) return error.SenderHasCode;
            }
            return .{ .price = price, .intrinsic = @intCast(intrinsic), .floor = floor, .origin = origin };
        }

        fn applyAuthorizations(self: *Self, list: []const Authorization) !u64 {
            var unmetered: i64 = std.math.maxInt(i64);
            var processor = evm.AuthorizationProcessor{
                .db = self.database,
                .chain_id = chain.chainId(),
                .gas_remaining = &unmetered,
                .eips = config.eips,
            };
            var applied = try processor.processAuthorizationListWithResults(self.allocator, list);
            defer applied.deinit(self.allocator);
            for (applied.results) |tuple| {
                if (tuple.authority) |authority| try self.vm.access_list.pre_warm_addresses(&[_]Address{authority});
            }
            return std.math.cast(u64, applied.refund) orelse error.AuthorizationRefundOutOfRange;
        }

        /// EIP-2929 warm set: fork precompiles + OP overrides (via zero-spill
        /// `vm.warmPrecompiles()`), sender, destination, coinbase (EIP-3651),
        /// then the EIP-2930 access list.
        fn warmTransactionAccess(self: *Self, tx: Transaction) !void {
            const list = &self.vm.access_list;
            try self.vm.warmPrecompiles();
            try config.eips.pre_warm_transaction_addresses(list, tx.sender, tx.to, self.block.coinbase);
            for (tx.access_list) |entry| {
                try list.pre_warm_addresses(&[_]Address{entry.address});
                for (entry.storage_keys) |key| _ = try list.access_storage_slot(entry.address, key);
            }
        }

        fn runFrameChecked(self: *Self, params: evm.CallParams, gas_budget: u64) !evm.CallResult {
            self.database.failure = null;
            const depth = self.database.snapshot_depth();
            const result = self.vm.runInnerWithRoots(params);
            if (self.vm.host_failure) |err| {
                if (self.database.snapshot_depth() > depth) self.database.revert_to_depth(depth);
                return err;
            }
            if (self.database.snapshot_depth() != depth) {
                if (self.database.snapshot_depth() > depth) self.database.revert_to_depth(depth);
                return error.FrameSnapshotImbalance;
            }
            if (result.gas_left > gas_budget) return error.GasAccountingMismatch;
            return result;
        }

        /// The message of a plain value transfer or ETH deposit to a codeless account that
        /// is no precompile, without the warm set and without a frame. Such a target runs
        /// no code, so all of `gas` is left and the only state changes are the transfer
        /// and its EIP-161 touches, which `Evm.plainTransfer` makes exactly as the
        /// frame's CALL would. Null, with nothing changed, for every other transaction
        /// and for a transfer the EVM refuses; `runMessage` then runs it in full.
        fn plainTransferFrame(self: *Self, tx: Transaction, gas: u64) !?evm.CallResult {
            if (!self.plain_transfers) return null;
            const to = tx.to orelse return null;
            if (tx.authorization_list.len != 0) return null;
            const result = (try self.vm.plainTransfer(tx.sender, to, tx.value, gas)) orelse return null;
            if (!result.success) return null;
            return result;
        }

        /// The transaction's message in full: warm set, authorization list and the
        /// top-level frame. Adds the authorization refund to `authorization_refund`.
        fn runMessage(self: *Self, tx: Transaction, gas: u64, authorization_refund: *u64) !evm.CallResult {
            try self.warmTransactionAccess(tx);
            if (tx.authorization_list.len != 0) {
                authorization_refund.* = try self.applyAuthorizations(tx.authorization_list);
            }
            try self.vm.warmDelegatedTarget(tx.to);
            const params: evm.CallParams = if (tx.to) |to|
                .{ .call = .{ .caller = tx.sender, .to = to, .value = tx.value, .input = tx.input, .gas = gas } }
            else
                .{ .create = .{ .caller = tx.sender, .value = tx.value, .init_code = tx.input, .gas = gas } };
            if (!tx.is_call) self.vm.tx_sender_nonce_incremented = true;
            return self.runFrameChecked(params, gas);
        }

        /// One transaction's EVM execution in the order of execution-specs
        /// `process_transaction`: validity, sender nonce, warm set, authorization list,
        /// message call, refunds, EIP-7623 floor. Moves no gas money.
        pub fn executeFrameBeforeFees(self: *Self, tx: Transaction, effects: *Finalization) !executor.Result {
            self.vm.resetForTx();
            const valid = (try self.validateFrame(tx)) orelse {
                return .{ .outcome = .halt, .gas_used = tx.gas_limit, .invalid = true };
            };
            // The executor already incremented the nonce of a CALL deposit.
            if (!(tx.deposit != null and tx.is_call)) {
                var origin = valid.origin;
                if (origin.nonce == std.math.maxInt(u64)) return error.NonceOverflow;
                origin.nonce += 1;
                try self.database.set_account(tx.sender.bytes, origin);
            }
            defer self.database.clear_transient_storage();
            self.vm.origin = tx.sender;
            self.vm.gas_price = valid.price;
            self.vm.context.gas_limit = tx.gas_limit;
            const gas = tx.gas_limit - valid.intrinsic;
            var authorization_refund: u64 = 0;
            var result = (try self.plainTransferFrame(tx, gas)) orelse
                try self.runMessage(tx, gas, &authorization_refund);
            defer if (result.trace) |*trace| trace.deinit();
            self.frame_output = result.output;
            self.frame_created = result.created_address;
            effects.succeeded = result.success;
            try self.vm.touchForPruning(self.block.coinbase);

            const used_before_refund = tx.gas_limit - result.gas_left;
            const refund_counter = authorization_refund +| (if (result.success) self.vm.gas_refund_counter else 0);
            const refund = config.eips.eip_3529_gas_refund_cap(used_before_refund, refund_counter);
            const outcome: Outcome = if (result.success) .success else if (result.reverted) .revert else .halt;
            return .{ .outcome = outcome, .gas_used = @max(used_before_refund - refund, valid.floor) };
        }
    };
}

test {
    _ = eip1559;
    _ = fees;
    _ = precompiles;
    _ = l1_attributes;
    _ = gas_price_oracle;
    _ = host_e2e;
}

test "OpMainnetHost binds chain, fork, and profile at comptime" {
    const Host = OpMainnetHost(.mainnet, .JOVIAN, .optimized);
    try std.testing.expectEqual(@as(u64, 10), Host.Spec.chain_id);
    try std.testing.expectEqual(OpFork.JOVIAN, Host.Fork);
    try std.testing.expectEqual(@as(usize, 5), Host.Config.precompile_overrides.len);
    const Sepolia = OpMainnetHost(.sepolia, .FJORD, .portable);
    try std.testing.expectEqual(@as(u64, 11_155_420), Sepolia.Spec.chain_id);
    try std.testing.expectEqual(@as(usize, 1), Sepolia.Config.precompile_overrides.len);
    try std.testing.expectEqual(@as(u64, 7), (BlockUsage{ .gas_used = 3, .da_footprint = 7 }).gasMetered());
}

const testing = std.testing;

test "OpMainnetHost frameless transfers and deposits match full frames bit for bit" {
    const Host = OpMainnetHost(.mainnet, .JOVIAN, .optimized);
    const block = Block{ .number = 147_200_612, .timestamp = 1_770_000_001, .base_fee = 20_141 };
    const ether: u256 = 1_000_000_000_000_000_000;
    const sender = Address.fromU256(0xA11CE);
    const depositor = Address.fromU256(0xD0);
    const fresh = Address.fromU256(0xF4E5);
    const absent = Address.fromU256(0xAB5E);
    const empty = Address.fromU256(0xE0);
    const contract = Address.fromU256(0xC0DE);
    const p256 = Address.fromU256(0x100);
    const identity = Address.fromU256(4);
    const vaults = op.system_contracts.FEE_VAULTS;
    const watched = [_]Address{ sender, depositor, fresh, absent, empty, contract, p256, identity } ++ vaults;
    const envelope = [_]u8{0x02} ++ @as([40]u8, @splat(0x5a));
    const calldata: [100]u8 = @splat(0xff);
    const fee = Fee{ .dynamic = .{ .max_fee_per_gas = 60_000_000, .max_priority_fee_per_gas = 100_000 } };
    const Step = struct {
        to: Address,
        value: u256 = 0,
        input: []const u8 = &.{},
        mint: ?u128 = null,
        frameless: bool = true,
        gas_used: u64 = 21_000,
    };
    const steps = [_]Step{
        .{ .to = fresh, .value = 12_345 },
        .{ .to = absent },
        .{ .to = empty },
        .{ .to = sender, .value = 9 },
        .{ .to = vaults[0], .value = 3 },
        // EIP-7623: 400 tokens cost 22,600 intrinsic gas and have a 25,000 floor.
        .{ .to = fresh, .value = 1, .input = &calldata, .gas_used = 25_000 },
        .{ .to = fresh, .value = ether / 2, .mint = ether },
        .{ .to = depositor, .mint = 7 },
        .{ .to = absent, .mint = 0 },
        .{ .to = contract, .value = 4, .frameless = false, .gas_used = 43_106 },
        // The slot already holds 1: the second SSTORE costs 2,200, not 22,100.
        .{ .to = contract, .value = 4, .mint = 4, .frameless = false, .gas_used = 23_206 },
        .{ .to = p256, .value = 2, .frameless = false, .gas_used = 24_450 },
        .{ .to = identity, .value = 2, .frameless = false, .gas_used = 21_015 },
    };
    var dbs: [2]Database = .{ Database.init(testing.allocator), Database.init(testing.allocator) };
    defer for (&dbs) |*db| db.deinit();
    for (&dbs) |*db| {
        try db.set_account(sender.bytes, .{
            .balance = 10 * ether,
            .nonce = 0,
            .code_hash = primitives.EMPTY_CODE_HASH,
            .storage_root = @splat(0),
        });
        try db.set_account(empty.bytes, Account.zero());
        // PUSH1 1 PUSH1 0 SSTORE STOP
        try db.set_account(contract.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = try db.set_code(&.{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 }),
            .storage_root = @splat(0),
        });
    }
    var frameless = try Host.init(testing.allocator, &dbs[0], block);
    defer frameless.deinit();
    var framed = try Host.init(testing.allocator, &dbs[1], block);
    defer framed.deinit();
    framed.plain_transfers = false;
    var info = fees.realJovianInfo();
    info.operator_fee_scalar = 3;
    info.operator_fee_constant = 1_000;

    for (steps) |step| {
        const from = if (step.mint == null) sender else depositor;
        const tx = Transaction{
            .sender = from,
            .envelope = if (step.mint == null) &envelope else &l1_attributes.DEPOSIT_ENVELOPE,
            .gas_limit = 60_000,
            .fee = if (step.mint == null) fee else .{ .legacy = 0 },
            .base_fee = block.base_fee,
            .value = step.value,
            .input = step.input,
            .to = step.to,
            .nonce = if (step.mint == null) (try dbs[0].get_account(sender.bytes)).?.nonce else 0,
            .deposit = if (step.mint) |mint| DepositTransactionParts.deposit(@splat(0x11), mint, false) else null,
        };
        const actual = try frameless.execute(info, tx);
        const expected = try framed.execute(info, tx);
        try testing.expectEqualDeep(expected, actual);
        try testing.expect(actual.success);
        try testing.expectEqual(step.gas_used, actual.gas_used);
        // Only a frame warms the sender.
        try testing.expectEqual(!step.frameless, frameless.vm.access_list.is_address_warm(from));
        try testing.expect(framed.vm.access_list.is_address_warm(from));
        try testing.expectEqualDeep(framed.usage, frameless.usage);
        for (watched) |address| {
            try testing.expectEqualDeep(try dbs[1].get_account(address.bytes), try dbs[0].get_account(address.bytes));
        }
        try testing.expectEqual(try dbs[1].get_storage(contract.bytes, 0), try dbs[0].get_storage(contract.bytes, 0));
        try testing.expectEqual(@as(usize, 0), dbs[0].snapshot_depth());
    }
    // EIP-161: zero-value transfers and deposits create no account and delete a touched empty one.
    try testing.expectEqual(@as(?Account, null), try dbs[0].get_account(absent.bytes));
    try testing.expectEqual(@as(?Account, null), try dbs[0].get_account(empty.bytes));
    try testing.expectEqual(@as(u256, 12_345 + 1) + ether / 2, (try dbs[0].get_account(fresh.bytes)).?.balance);
    try testing.expectEqual(ether / 2 + 7, (try dbs[0].get_account(depositor.bytes)).?.balance);
}
