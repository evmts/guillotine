//! Real-EVM execution host for X Layer (OKX OP Stack L2, native OKB gas).
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). The OP Stack
//! transaction boundary is `evm.layer2.executor.execute` (deposits, L1 data fee,
//! operator fee, fee vaults, failed deposits). This host implements its host contract
//! over one persistent `Evm` specialized at comptime for an X Layer
//! `(chain, spec, profile)`, so the dispatch cache and JIT state survive across
//! transactions. End-to-end tests live in `host_e2e.zig`.
//!
//! | Concern | Handling |
//! | --- | --- |
//! | Block | rejected unless chain ID, re-genesis height, spec at the timestamp and coinbase are X Layer's |
//! | L1 attributes | read from `L1Block` storage once per block, as `op-revm` caches them |
//! | Fees | settled in OKB by the executor into the four vaults; the frame moves no gas money |
//! | Frame | intrinsic gas, nonce, warm set, EIP-7702 list, refunds, EIP-7623 floor |
//! | `BLOBBASEFEE` | always 1: an L2 block has no excess blob gas |

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const evm_profiles = @import("../evm_profiles.zig");
const tx_types = @import("../tx_types.zig");

const xl = evm.chains.xlayer;
const layer2 = evm.layer2;
const executor = layer2.executor;
const deposits = layer2.optimism.deposit;
const predeploys = xl.system_contracts;

pub const XLayerChain = xl.XLayerChain;
pub const OpSpecId = xl.OpSpecId;
pub const L1FeeParams = xl.L1FeeParams;
pub const L1BlockInfo = layer2.optimism.L1BlockInfo;
pub const EvmProfile = evm.chains.EvmProfile;
pub const Block = tx_types.Block;
pub const Transaction = executor.Transaction;
pub const DepositParts = layer2.optimism.DepositTransactionParts;
pub const Outcome = deposits.Outcome;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;

/// Outcome and exact OKB fee breakdown of one X Layer transaction.
pub const XLayerReceipt = struct {
    success: bool,
    outcome: Outcome,
    gas_used: u64,
    effective_gas_price: u256,
    /// Credited to `BaseFeeVault`.
    base_fee_paid: u256 = 0,
    /// Credited to `SequencerFeeVault`.
    priority_fee_paid: u256 = 0,
    /// Credited to `L1FeeVault`.
    l1_fee_paid: u256 = 0,
    /// Credited to `OperatorFeeVault`.
    operator_fee_paid: u256 = 0,
    created_address: ?Address = null,
    output: []u8 = &.{},

    pub fn deinit(self: *XLayerReceipt, allocator: std.mem.Allocator) void {
        if (self.output.len > 0) allocator.free(self.output);
        self.output = &.{};
    }
};

/// Vault credits of the transaction in flight, in the executor's credit order.
const Credits = struct {
    count: u8 = 0,
    amounts: [5]u256 = @splat(0),
};

const op_host = @import("../op_host_common.zig");

fn makeBlockInfo(block: Block) evm.BlockInfo {
    return .{
        .chain_id = block.chain_id,
        .number = block.number,
        .timestamp = block.timestamp,
        .difficulty = 0,
        .gas_limit = block.gas_limit,
        .coinbase = block.coinbase,
        .base_fee = block.base_fee,
        .prev_randao = block.prev_randao,
        .blob_base_fee = block.blob_base_fee,
        .excess_blob_gas = block.excess_blob_gas,
        .block_hashes = block.block_hashes,
    };
}

/// Comptime-specialized X Layer execution host over Guillotine's real `Evm`.
pub fn XLayerHost(comptime chain: XLayerChain, comptime spec: OpSpecId, comptime profile: EvmProfile) type {
    const chain_spec = comptime xl.chainSpec(chain, spec);
    const config = comptime evm_profiles.buildEvmConfig(chain_spec, profile);
    const EvmType = evm.Evm(config);

    return struct {
        const Self = @This();
        pub const Chain = chain;
        pub const OpSpec = spec;
        pub const Profile = profile;
        pub const Spec = chain_spec;
        pub const Config = config;
        pub const Evm = EvmType;

        allocator: std.mem.Allocator,
        database: *Database,
        block: Block,
        vm: EvmType,
        /// `L1Block` attributes of `block`, loaded by the first user transaction.
        l1_info: ?L1BlockInfo = null,
        credits: Credits = .{},
        /// Return data of the last frame, owned until `execute` moves it into the receipt.
        frame_output: []u8 = &.{},
        frame_created: ?Address = null,
        /// First snapshot rollback or commit that failed during the current transaction.
        checkpoint_failure: ?anyerror = null,

        /// Checkpoint handle of the executor host contract: a database snapshot ID.
        pub const Token = struct { id: u64 };

        /// Frame fact `finalize` needs after the executor credits the fee predeploys.
        /// Destruction and touch records stay in the persistent `Evm` until then.
        pub const Finalization = struct {
            succeeded: bool = false,

            pub fn deinit(self: *Finalization, allocator: std.mem.Allocator) void {
                _ = allocator;
                self.succeeded = false;
            }
        };

        /// Validate `block` against X Layer's rules and pin the L2 blob base fee to 1.
        fn resolveBlock(block: Block) !Block {
            const schedule = chain.schedule();
            if (block.chain_id != chain.chainId()) return error.ChainIdMismatch;
            if (schedule.isLegacyBlock(block.number)) return error.LegacyBlock;
            if (try schedule.specAt(block.timestamp) != spec) return error.SpecMismatch;
            if (!block.coinbase.equals(predeploys.SEQUENCER_FEE_VAULT)) return error.InvalidCoinbase;
            if (block.gas_limit == 0) return error.ZeroBlockGasLimit;
            // `Evm` sizes its gas counter for `Spec.block_gas_limit`.
            if (block.gas_limit > chain_spec.block_gas_limit) return error.BlockGasLimitExceedsConfig;
            var resolved = block;
            resolved.blob_base_fee = 1;
            resolved.excess_blob_gas = 0;
            return resolved;
        }

        pub fn init(allocator: std.mem.Allocator, database: *Database, block: Block) !Self {
            const resolved = try resolveBlock(block);
            const context = evm.TransactionContext{
                .gas_limit = resolved.gas_limit,
                .coinbase = resolved.coinbase,
                .chain_id = if (comptime std.math.maxInt(@FieldType(evm.TransactionContext, "chain_id")) >=
                    std.math.maxInt(u64)) resolved.chain_id else 0,
                .allow_gas_price_below_base_fee = true,
            };
            const vm = try EvmType.init(
                allocator,
                database,
                makeBlockInfo(resolved),
                context,
                0,
                primitives.ZERO_ADDRESS,
            );
            return .{ .allocator = allocator, .database = database, .block = resolved, .vm = vm };
        }

        pub fn deinit(self: *Self) void {
            self.clearFrame();
            self.vm.deinit();
        }

        pub fn setBlock(self: *Self, block: Block) !void {
            const resolved = try resolveBlock(block);
            self.block = resolved;
            self.l1_info = null;
            self.vm.setBlockInfo(makeBlockInfo(resolved));
            self.vm.context.coinbase = resolved.coinbase;
        }

        pub fn clearFrame(self: *Self) void {
            if (self.frame_output.len > 0) self.allocator.free(self.frame_output);
            self.frame_output = &.{};
            self.frame_created = null;
        }

        /// Write `params` into `L1Block` storage, as the L1 attributes deposit that opens
        /// every block does. The predeploy's proxy bytecode is genesis state; an absent
        /// account is created with nonce 1 so EIP-161 never prunes it.
        pub fn applyL1Attributes(self: *Self, params: L1FeeParams) !void {
            if ((try self.database.get_account(predeploys.L1_BLOCK.bytes)) == null) {
                try self.database.set_account(predeploys.L1_BLOCK.bytes, .{
                    .balance = 0,
                    .nonce = 1,
                    .code_hash = primitives.EMPTY_CODE_HASH,
                    .storage_root = @splat(0),
                });
            }
            for (params.slots()) |write| {
                try self.database.set_storage(predeploys.L1_BLOCK.bytes, write.slot, write.value);
            }
            self.l1_info = null;
        }

        /// L1 attributes of the current block: read from `L1Block` storage on first use
        /// and kept until `setBlock` or `applyL1Attributes`.
        pub fn l1BlockInfo(self: *Self) !L1BlockInfo {
            if (self.l1_info) |info| return info;
            const info = try L1BlockInfo.tryFetch(Database, self.database, self.block.number, spec);
            self.l1_info = info;
            return info;
        }

        /// Jovian DA footprint `tx` adds to the block's `blobGasUsed`; zero on Isthmus.
        pub fn daFootprint(self: *Self, tx: Transaction) !u64 {
            if (tx.deposit != null) return 0;
            return xl.fees.daFootprint(try self.l1BlockInfo(), spec, tx.envelope);
        }

        /// Execute one user or deposit transaction with OP Stack fee settlement in OKB.
        /// `tx.envelope` is the EIP-2718 encoding; `tx.base_fee` must be the block's.
        pub fn execute(self: *Self, tx: Transaction) !XLayerReceipt {
            self.clearFrame();
            errdefer self.clearFrame();
            self.checkpoint_failure = null;
            self.credits = .{};
            const price = try executor.gasPrice(tx);
            const info = if (tx.deposit != null) L1BlockInfo.empty() else try self.l1BlockInfo();
            const depth = self.database.snapshot_depth();
            const result = try executor.execute(self, info, spec, tx, self.block.coinbase);
            if (self.checkpoint_failure) |err| return err;
            if (self.database.snapshot_depth() != depth) return error.SnapshotImbalance;
            if (self.credits.count != 0 and self.credits.count != 5) return error.UnexpectedCreditOrder;

            const succeeded = result.outcome == .success;
            const output = self.frame_output;
            self.frame_output = &.{};
            return .{
                .success = succeeded,
                .outcome = result.outcome,
                .gas_used = result.gas_used,
                .effective_gas_price = price,
                .priority_fee_paid = self.credits.amounts[1],
                .base_fee_paid = self.credits.amounts[2],
                .l1_fee_paid = self.credits.amounts[3],
                .operator_fee_paid = self.credits.amounts[4],
                .created_address = if (succeeded) self.frame_created else null,
                .output = output,
            };
        }

        // ---- Executor host contract (`evm.layer2.executor.execute`) ----

        pub fn configure(self: *Self, requested: OpSpecId) !void {
            _ = self;
            if (requested != spec) return error.SpecMismatch;
        }

        pub fn checkpoint(self: *Self) !Token {
            return .{ .id = try self.database.create_snapshot() };
        }

        fn failCheckpoint(self: *Self, comptime action: []const u8, token: Token, err: anyerror) void {
            evm.log.err("xlayer host: " ++ action ++ " of snapshot {d} failed: {s}", .{ token.id, @errorName(err) });
            if (self.checkpoint_failure == null) self.checkpoint_failure = err;
        }

        pub fn rollback(self: *Self, token: Token) void {
            self.database.revert_to_snapshot(token.id) catch |err| self.failCheckpoint("rollback", token, err);
        }

        pub fn commit(self: *Self, token: Token) void {
            self.database.commit_snapshot(token.id) catch |err| self.failCheckpoint("commit", token, err);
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

        /// Add `amount` wei of OKB. The executor credits, in order: sender refund,
        /// block coinbase, `BaseFeeVault`, `L1FeeVault`, `OperatorFeeVault`; each call is
        /// checked against that order and recorded for the receipt. A zero credit
        /// leaves no account behind.
        pub fn credit(self: *Self, address: Address, amount: u256) !void {
            const expected = [_]?Address{
                null,
                self.block.coinbase,
                predeploys.BASE_FEE_VAULT,
                predeploys.L1_FEE_VAULT,
                predeploys.OPERATOR_FEE_VAULT,
            };
            const index = self.credits.count;
            if (index >= expected.len) return error.UnexpectedCreditOrder;
            if (expected[index]) |vault| {
                if (!vault.equals(address)) return error.UnexpectedCreditOrder;
            }
            self.credits.amounts[index] = amount;
            self.credits.count = index + 1;
            if (amount == 0) return;
            var account = (try self.database.get_account(address.bytes)) orelse Account.zero();
            account.balance = std.math.add(u256, account.balance, amount) catch return error.BalanceOverflow;
            try self.database.set_account(address.bytes, account);
        }

        /// Apply SELFDESTRUCT and EIP-161 pruning after fee settlement, so a touched
        /// fee vault is judged on its credited balance.
        pub fn finalize(self: *Self, effects: *const Finalization) !void {
            try op_host.finalize(self.database, &self.vm, effects.succeeded);
        }

        pub fn executeFrame(self: *Self, tx: Transaction) !executor.Result {
            var effects = Finalization{};
            const result = try self.executeFrameBeforeFees(tx, &effects);
            try self.finalize(&effects);
            return result;
        }

        /// One transaction's EVM execution in execution-specs `process_transaction`
        /// order, delegated to `op_host_common`. Moves no gas money.
        pub fn executeFrameBeforeFees(self: *Self, tx: Transaction, effects: *Finalization) !executor.Result {
            return op_host.executeFrameBeforeFees(Self, .{}, self, tx, effects, self.block.chain_id);
        }
    };
}

const testing = std.testing;

test "XLayerHost exposes the comptime chain, spec and profile it was built for" {
    const Host = XLayerHost(.mainnet, .JOVIAN, .optimized);
    try testing.expectEqual(XLayerChain.mainnet, Host.Chain);
    try testing.expectEqual(OpSpecId.JOVIAN, Host.OpSpec);
    try testing.expectEqual(@as(u64, 196), Host.Spec.chain_id);
    try testing.expectEqual(@as(u64, 210_000_000), Host.Config.block_gas_limit);
    try testing.expectEqual(@as(usize, 5), Host.Config.precompile_overrides.len);
    try testing.expectEqual(@as(u64, 1_952), XLayerHost(.testnet, .ISTHMUS, .portable).Spec.chain_id);
}
