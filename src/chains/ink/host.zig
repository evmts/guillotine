//! Real-EVM execution host for Ink (Kraken OP Stack Superchain L2).
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). The OP Stack
//! transaction boundary is `evm.layer2.executor.execute` (deposits, L1 data fee,
//! operator fee, fee vaults, failed deposits); this host supplies its host
//! contract over one persistent `Evm` specialized at comptime for an Ink
//! `(chain, spec, profile)`, so the dispatch cache and JIT state survive across
//! transactions. End-to-end tests live in `host_e2e.zig`.
//!
//! | Concern | Handling |
//! | --- | --- |
//! | Block | rejected unless chain ID, spec at the timestamp and coinbase are Ink's |
//! | L1 attributes | read from `L1Block` storage per transaction (`L1BlockInfo.tryFetch`) |
//! | Fees | settled by the executor into the four vaults; the frame moves no gas money |
//! | Frame | intrinsic gas, nonce, warm set, EIP-7702 list, refunds, EIP-7623 floor |
//! | `BLOBBASEFEE` | always 1: an L2 block carries no blob gas |

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const evm_profiles = @import("../evm_profiles.zig");
const tx_types = @import("../tx_types.zig");

const ink = evm.chains.ink;
const layer2 = evm.layer2;
const executor = layer2.executor;
const deposits = layer2.optimism.deposit;

pub const InkChain = ink.InkChain;
pub const OpSpecId = ink.OpSpecId;
pub const L1Attributes = ink.L1Attributes;
pub const L1BlockInfo = layer2.optimism.L1BlockInfo;
pub const EvmProfile = evm.chains.EvmProfile;
pub const Block = tx_types.Block;
pub const Transaction = executor.Transaction;
pub const DepositParts = layer2.optimism.DepositTransactionParts;
pub const Outcome = deposits.Outcome;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;

/// Outcome and exact fee breakdown of one Ink transaction.
pub const InkReceipt = struct {
    success: bool,
    outcome: Outcome,
    gas_used: u64,
    effective_gas_price: u256,
    /// Credited to `BaseFeeVault`.
    base_fee_paid: u256,
    /// Credited to `SequencerFeeVault`.
    priority_fee_paid: u256,
    /// Credited to `L1FeeVault`.
    l1_fee_paid: u256,
    /// Credited to `OperatorFeeVault`.
    operator_fee_paid: u256,
    created_address: ?Address = null,
    output: []u8 = &.{},

    pub fn deinit(self: *InkReceipt, allocator: std.mem.Allocator) void {
        if (self.output.len > 0) allocator.free(self.output);
        self.output = &.{};
    }
};

const op_host = @import("../op_host_common.zig");
const listIntrinsicGas = op_host.listIntrinsicGas;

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

/// Comptime-specialized Ink execution host over Guillotine's real `Evm`.
pub fn InkHost(comptime chain: InkChain, comptime spec: OpSpecId, comptime profile: EvmProfile) type {
    const chain_spec = comptime ink.chainSpec(chain, spec);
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
        /// Return data of the last frame, owned until `execute` moves it into the receipt.
        frame_output: []u8 = &.{},
        frame_created: ?Address = null,
        /// First snapshot rollback or commit that failed during the current transaction.
        checkpoint_failure: ?anyerror = null,

        /// Checkpoint handle of the executor host contract: a database snapshot ID.
        pub const Token = struct { id: u64 };

        /// Frame facts `finalize` needs after the executor credits the fee vaults.
        /// Destruction and touch records stay in the persistent `Evm` until then.
        pub const Finalization = struct {
            succeeded: bool = false,

            pub fn deinit(self: *Finalization, allocator: std.mem.Allocator) void {
                _ = allocator;
                self.succeeded = false;
            }
        };

        /// Validate `block` against Ink's rules and pin the L2 blob base fee to 1.
        fn resolveBlock(block: Block) !Block {
            if (block.chain_id != chain.chainId()) return error.ChainIdMismatch;
            const active = try chain.schedule().specAt(block.timestamp);
            if (active != spec) return error.SpecMismatch;
            if (!block.coinbase.equals(ink.system_contracts.SEQUENCER_FEE_VAULT)) return error.InvalidCoinbase;
            if (block.gas_limit == 0) return error.ZeroBlockGasLimit;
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
            self.vm.setBlockInfo(makeBlockInfo(resolved));
            self.vm.context.coinbase = resolved.coinbase;
        }

        pub fn clearFrame(self: *Self) void {
            if (self.frame_output.len > 0) self.allocator.free(self.frame_output);
            self.frame_output = &.{};
            self.frame_created = null;
        }

        /// Write `attrs` into `L1Block` storage, as the L1 attributes deposit that opens
        /// every block does. The predeploy's proxy bytecode is genesis state; an absent
        /// account is created with nonce 1 so EIP-161 never prunes it.
        pub fn applyL1Attributes(self: *Self, attrs: L1Attributes) !void {
            const l1_block = ink.system_contracts.L1_BLOCK;
            if ((try self.database.get_account(l1_block.bytes)) == null) {
                try self.database.set_account(l1_block.bytes, .{
                    .balance = 0,
                    .nonce = 1,
                    .code_hash = primitives.EMPTY_CODE_HASH,
                    .storage_root = @splat(0),
                });
            }
            for (attrs.slots()) |write| {
                try self.database.set_storage(l1_block.bytes, write.slot, write.value);
            }
        }

        /// L1 attributes of the current block, read from `L1Block` storage.
        pub fn l1BlockInfo(self: *Self) !L1BlockInfo {
            return L1BlockInfo.tryFetch(Database, self.database, self.block.number, spec);
        }

        /// Execute one user or deposit transaction with OP Stack fee settlement.
        /// `tx.envelope` is the EIP-2718 encoding; `tx.base_fee` must be the block's.
        pub fn execute(self: *Self, tx: Transaction) !InkReceipt {
            self.clearFrame();
            errdefer self.clearFrame();
            self.checkpoint_failure = null;
            const info = if (tx.deposit != null) L1BlockInfo.empty() else try self.l1BlockInfo();
            const depth = self.database.snapshot_depth();
            const result = try executor.execute(self, info, spec, tx, self.block.coinbase);
            if (self.checkpoint_failure) |err| return err;
            if (self.database.snapshot_depth() != depth) return error.SnapshotImbalance;

            const price = try executor.gasPrice(tx);
            const used = result.gas_used;
            const paid = try ink.fees.settle(info, spec, tx.envelope, tx.gas_limit, used, tx.base_fee, price);
            const succeeded = result.outcome == .success;
            const output = self.frame_output;
            self.frame_output = &.{};
            return .{
                .success = succeeded,
                .outcome = result.outcome,
                .gas_used = result.gas_used,
                .effective_gas_price = price,
                .base_fee_paid = paid.base_fee_vault,
                .priority_fee_paid = paid.sequencer_fee_vault,
                .l1_fee_paid = paid.l1_fee_vault,
                .operator_fee_paid = paid.operator_fee_vault,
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
            evm.log.err("ink host: " ++ action ++ " of snapshot {d} failed: {s}", .{ token.id, @errorName(err) });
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

        /// Add `amount` wei. A zero credit leaves no account behind.
        pub fn credit(self: *Self, address: Address, amount: u256) !void {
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

test "InkHost exposes the comptime chain, spec and profile it was built for" {
    const Host = InkHost(.mainnet, .JOVIAN, .optimized);
    try testing.expectEqual(InkChain.mainnet, Host.Chain);
    try testing.expectEqual(OpSpecId.JOVIAN, Host.OpSpec);
    try testing.expectEqual(@as(u64, 57_073), Host.Spec.chain_id);
    try testing.expectEqual(@as(u64, 30_000_000), Host.Config.block_gas_limit);
    try testing.expectEqual(@as(usize, 5), Host.Config.precompile_overrides.len);
    try testing.expect(!Host.Config.enable_beacon_roots);
    try testing.expectEqual(@as(u128, 2_400 + 2 * 1_900), listIntrinsicGas(.{
        .sender = Address.fromU256(1),
        .envelope = &.{0x01},
        .gas_limit = 0,
        .base_fee = 0,
        .access_list = &.{.{ .address = Address.fromU256(2), .storage_keys = &.{ 1, 2 } }},
    }));
}
