//! Real-EVM execution host for World Chain (OP Stack Superchain L2 with PBH).
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). The OP Stack
//! transaction boundary is `evm.layer2.executor.execute` (deposits, L1 data fee,
//! operator fee, fee vaults, failed deposits); this host supplies its host contract
//! over one persistent `Evm` specialized at comptime for a World Chain
//! `(chain, spec, profile)`, so the dispatch cache and JIT state survive across
//! transactions. End-to-end tests live in `host_e2e.zig`.
//!
//! | Concern | Handling |
//! | --- | --- |
//! | Block | rejected unless chain ID, spec at the timestamp and coinbase are World Chain's |
//! | L1 attributes | read from `L1Block` storage per transaction (`L1BlockInfo.tryFetch`) |
//! | Fees | settled by the executor into the four vaults; the frame moves no gas money |
//! | `execute` | consensus execution of one transaction, as a verifier replays it |
//! | `include` | builder path: PBH classification, verified blockspace, then `execute` |
//! | PBH limits | `numPbhPerMonth` and `pbhGasLimit` read from `PBHEntryPoint` storage |
//! | World ID roots | `_latestRoot` observed once per block, valid for seven days |
//! | PBH period | checked against the block timestamp, as the contract does |
//! | `BLOBBASEFEE` | always 1: an L2 block carries no blob gas |

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const evm_profiles = @import("../evm_profiles.zig");
const tx_types = @import("../tx_types.zig");

const wc = evm.chains.worldchain;
const layer2 = evm.layer2;
const executor = layer2.executor;
const deposits = layer2.optimism.deposit;
const pbh = wc.pbh;
const pbh_builder = wc.pbh_builder;
const support = @import("host_support.zig");

pub const WorldChain = wc.WorldChain;
pub const OpSpecId = wc.OpSpecId;
pub const L1Attributes = wc.L1Attributes;
pub const L1BlockInfo = layer2.optimism.L1BlockInfo;
pub const EvmProfile = evm.chains.EvmProfile;
pub const Block = tx_types.Block;
pub const Transaction = executor.Transaction;
pub const DepositParts = layer2.optimism.DepositTransactionParts;
pub const Outcome = deposits.Outcome;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;
pub const WorldChainReceipt = support.WorldChainReceipt;
pub const Inclusion = support.Inclusion;
pub const SpendCall = support.SpendCall;

/// Comptime-specialized World Chain execution host over Guillotine's real `Evm`.
pub fn WorldChainHost(comptime chain: WorldChain, comptime spec: OpSpecId, comptime profile: EvmProfile) type {
    const chain_spec = comptime wc.chainSpec(chain, spec);
    const config = comptime evm_profiles.buildEvmConfig(chain_spec, profile);
    const EvmType = evm.Evm(config);
    const contracts = comptime wc.system_contracts.pbhContracts(chain);

    return struct {
        const Self = @This();
        pub const Chain = chain;
        pub const OpSpec = spec;
        pub const Profile = profile;
        pub const Spec = chain_spec;
        pub const Config = config;
        pub const Evm = EvmType;
        pub const PbhContracts = contracts;
        const Frame = support.Frame(Self);

        allocator: std.mem.Allocator,
        database: *Database,
        block: Block,
        vm: EvmType,
        /// Return data of the last frame, owned until `execute` moves it into the receipt.
        frame_output: []u8 = &.{},
        frame_created: ?Address = null,
        /// First snapshot rollback or commit that failed during the current transaction.
        checkpoint_failure: ?anyerror = null,
        /// World ID roots observed in `_latestRoot` over the last seven days.
        roots: pbh_builder.RootCache = .{},
        /// Gas and nullifier accounting of the block under construction.
        space: pbh_builder.BlockSpace,
        /// Share of the block gas limit open to PBH transactions, in percent.
        verified_capacity: u8 = pbh_builder.DEFAULT_VERIFIED_BLOCKSPACE_CAPACITY,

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

        /// Validate `block` against World Chain's rules and pin the L2 blob base fee to 1.
        fn resolveBlock(block: Block) !Block {
            if (block.chain_id != chain.chainId()) return error.ChainIdMismatch;
            const active = try chain.schedule().specAt(block.timestamp);
            if (active != spec) return error.SpecMismatch;
            if (!block.coinbase.equals(wc.system_contracts.SEQUENCER_FEE_VAULT)) return error.InvalidCoinbase;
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
            const capacity = pbh_builder.DEFAULT_VERIFIED_BLOCKSPACE_CAPACITY;
            const space = try pbh_builder.BlockSpace.init(resolved.gas_limit, capacity);
            var vm = try EvmType.init(
                allocator,
                database,
                support.makeBlockInfo(resolved),
                context,
                0,
                primitives.ZERO_ADDRESS,
            );
            errdefer vm.deinit();
            var self = Self{
                .allocator = allocator,
                .database = database,
                .block = resolved,
                .vm = vm,
                .space = space,
            };
            try self.observeWorldIdRoot();
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.clearFrame();
            self.roots.deinit(self.allocator);
            self.space.deinit(self.allocator);
            self.vm.deinit();
        }

        /// Open the next block: new header fields, fresh blockspace accounting, and one
        /// World ID root observation.
        pub fn setBlock(self: *Self, block: Block) !void {
            const resolved = try resolveBlock(block);
            const space = try pbh_builder.BlockSpace.init(resolved.gas_limit, self.verified_capacity);
            self.block = resolved;
            self.vm.setBlockInfo(support.makeBlockInfo(resolved));
            self.vm.context.coinbase = resolved.coinbase;
            self.space.deinit(self.allocator);
            self.space = space;
            try self.observeWorldIdRoot();
        }

        /// Set `--pbh.verified-blockspace-capacity` and restart the current block's accounting.
        pub fn setVerifiedCapacity(self: *Self, percent: u8) !void {
            const space = try pbh_builder.BlockSpace.init(self.block.gas_limit, percent);
            self.space.deinit(self.allocator);
            self.space = space;
            self.verified_capacity = percent;
        }

        pub fn clearFrame(self: *Self) void {
            if (self.frame_output.len > 0) self.allocator.free(self.frame_output);
            self.frame_output = &.{};
            self.frame_created = null;
        }

        /// Record `WorldID._latestRoot` as the parent block left it. The root validator
        /// stamps a root with the head block's timestamp, one block time before this block.
        fn observeWorldIdRoot(self: *Self) !void {
            const root = try self.database.get_storage(contracts.world_id.bytes, pbh_builder.LATEST_ROOT_SLOT);
            const head_time = self.block.timestamp -| wc.hardforks.BLOCK_TIME_SECONDS;
            try self.roots.observe(self.allocator, if (root == 0) null else root, head_time);
        }

        /// Write `attrs` into `L1Block` storage, as the L1 attributes deposit that opens
        /// every block does. The predeploy's proxy bytecode is genesis state; an absent
        /// account is created with nonce 1 so EIP-161 never prunes it.
        pub fn applyL1Attributes(self: *Self, attrs: L1Attributes) !void {
            const l1_block = wc.system_contracts.L1_BLOCK;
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

        // ---- Priority Blockspace for Humans ----

        /// `numPbhPerMonth` and `pbhGasLimit` as `PBHEntryPoint` storage holds them now.
        pub fn pbhLimits(self: *Self) !pbh.Limits {
            return pbh.Limits.fetch(Database, self.database, contracts.entry_point);
        }

        /// Classify `tx` as the World Chain pool validator does, with the external
        /// nullifier period taken from the block timestamp.
        pub fn classify(self: *Self, tx: Transaction) !pbh.Classification {
            if (tx.deposit != null) return .ordinary;
            const ctx = pbh.Context(pbh_builder.RootCache){
                .entry_point = contracts.entry_point,
                .signature_aggregator = contracts.signature_aggregator,
                .limits = try self.pbhLimits(),
                .timestamp = self.block.timestamp,
                .roots = &self.roots,
            };
            return pbh.classify(tx.to, tx.gas_limit, tx.input, ctx);
        }

        /// Block number at which `nullifier_hash` was spent, or 0 when it is unspent.
        pub fn nullifierSpentAt(self: *Self, nullifier_hash: u256) !u256 {
            return self.database.get_storage(contracts.entry_point.bytes, pbh.nullifierSlot(nullifier_hash));
        }

        /// True when `PBHEntryPoint.authorizedBuilder[builder]` is set.
        pub fn isAuthorizedBuilder(self: *Self, builder: Address) !bool {
            const slot = pbh.authorizedBuilderSlot(builder);
            return (try self.database.get_storage(contracts.entry_point.bytes, slot)) != 0;
        }

        /// Reserve verified blockspace for a PBH transaction and record its nullifier hashes.
        /// Also rejects any nullifier hash already spent on-chain in `PBHEntryPoint`.
        fn admitPbh(self: *Self, tx: Transaction, bundle: pbh.PbhTransaction) !void {
            const hashes = try self.allocator.alloc(u256, bundle.payload_count);
            defer self.allocator.free(hashes);
            try bundle.nullifierHashes(hashes);
            for (hashes) |hash| {
                if ((try self.nullifierSpentAt(hash)) != 0) return error.NullifierAlreadySpent;
            }
            const prev_spent = self.space.spent.count();
            switch (try self.space.admitPbh(self.allocator, tx.gas_limit, hashes)) {
                .admitted => {},
                .rejected => |reason| {
                    self.space.rollbackSpentTo(prev_spent);
                    return switch (reason) {
                        .verified_gas_limit => error.VerifiedGasLimitExceeded,
                        .duplicate_nullifier => error.DuplicateNullifierInBlock,
                    };
                },
            }
        }

        /// Builder path (`execute_best_transactions`): skip a transaction that does not
        /// fit the block, give a valid PBH bundle verified blockspace, execute, then
        /// reserve the gas its nullifier hashes cost to spend. A rejection or execution
        /// error rolls back `space` and nullifiers so state and blockspace stay untouched.
        pub fn include(self: *Self, tx: Transaction) !Inclusion {
            const is_deposit = tx.deposit != null;
            if (!is_deposit and !self.space.fits(tx.gas_limit)) return error.BlockGasLimitExceeded;
            const prev_spent = self.space.spent.count();
            const prev_eff_limit = self.space.effective_gas_limit;
            var space_committed = false;
            errdefer if (!space_committed) {
                self.space.rollbackSpentTo(prev_spent);
                self.space.effective_gas_limit = prev_eff_limit;
            };
            var payload_count: usize = 0;
            switch (try self.classify(tx)) {
                .ordinary => {},
                .pbh => |bundle| {
                    try self.admitPbh(tx, bundle);
                    payload_count = bundle.payload_count;
                },
            }
            var receipt = try self.execute(tx);
            errdefer receipt.deinit(self.allocator);
            if (payload_count != 0) try self.space.reserveSpendGas(payload_count);
            try self.space.commit(receipt.gas_used);
            space_committed = true;
            return .{ .receipt = receipt, .is_pbh = payload_count != 0, .payload_count = payload_count };
        }

        /// The `spendNullifierHashes` call that must close this block, encoded into `out`,
        /// or null when the block included no PBH transaction.
        pub fn spendNullifiersCall(self: *Self, out: []u8) !?SpendCall {
            const gas_limit = self.space.spendGasLimit() orelse return null;
            return .{
                .to = contracts.entry_point,
                .gas_limit = gas_limit,
                .max_fee_per_gas = self.block.base_fee,
                .max_priority_fee_per_gas = self.block.base_fee,
                .input = try wc.pbh_encode.encodeSpendNullifierHashes(out, self.space.spentHashes()),
            };
        }

        // ---- Consensus execution ----

        /// Execute one user or deposit transaction with OP Stack fee settlement.
        /// `tx.envelope` is the EIP-2718 encoding; `tx.base_fee` must be the block's.
        pub fn execute(self: *Self, tx: Transaction) !WorldChainReceipt {
            self.clearFrame();
            errdefer self.clearFrame();
            self.checkpoint_failure = null;
            const info = if (tx.deposit != null) L1BlockInfo.empty() else try self.l1BlockInfo();
            const depth = self.database.snapshot_depth();
            const result = try executor.execute(self, info, spec, tx, self.block.coinbase);
            if (self.checkpoint_failure) |err| return err;
            if (self.database.snapshot_depth() != depth) return error.SnapshotImbalance;

            const price = try executor.gasPrice(tx);
            const paid = try wc.fees.settle(info, spec, tx.envelope, tx.gas_limit, result.gas_used, tx.base_fee, price);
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
            const message = "worldchain host: " ++ action ++ " of snapshot {d} failed: {s}";
            evm.log.err(message, .{ token.id, @errorName(err) });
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
            if (effects.succeeded) {
                var destroyed = self.vm.self_destruct.iterator();
                while (destroyed.next()) |entry| {
                    try self.database.delete_account(entry.key_ptr.bytes);
                }
            }
            for (self.vm.consensus_touched.items) |addr| {
                if (try self.database.get_account(addr.bytes)) |account| {
                    if (account.is_empty()) try self.database.delete_account(addr.bytes);
                }
            }
        }

        pub fn executeFrame(self: *Self, tx: Transaction) !executor.Result {
            var effects = Finalization{};
            const result = try self.executeFrameBeforeFees(tx, &effects);
            try self.finalize(&effects);
            return result;
        }

        /// One transaction's EVM execution in execution-specs `process_transaction`
        /// order. Moves no gas money: the executor debits and settles fees.
        pub fn executeFrameBeforeFees(self: *Self, tx: Transaction, effects: *Finalization) !executor.Result {
            return Frame.execute(self, tx, effects);
        }
    };
}

const testing = std.testing;

test "WorldChainHost exposes the comptime chain, spec, profile and PBH contracts" {
    const Host = WorldChainHost(.mainnet, .JOVIAN, .optimized);
    try testing.expectEqual(WorldChain.mainnet, Host.Chain);
    try testing.expectEqual(OpSpecId.JOVIAN, Host.OpSpec);
    try testing.expectEqual(@as(u64, 480), Host.Spec.chain_id);
    try testing.expectEqual(@as(u64, 100_000_000), Host.Config.block_gas_limit);
    try testing.expectEqual(@as(usize, 5), Host.Config.precompile_overrides.len);
    try testing.expect(!Host.Config.enable_beacon_roots);
    try testing.expect(Host.PbhContracts.entry_point.equals(wc.system_contracts.PBH_ENTRY_POINT));
    try testing.expect(Host.PbhContracts.world_id.equals(wc.system_contracts.MAINNET_WORLD_ID));
    try testing.expectEqual(@as(u128, 2_400 + 2 * 1_900), support.listIntrinsicGas(.{
        .sender = Address.fromU256(1),
        .envelope = &.{0x01},
        .gas_limit = 0,
        .base_fee = 0,
        .access_list = &.{.{ .address = Address.fromU256(2), .storage_keys = &.{ 1, 2 } }},
    }));
}
