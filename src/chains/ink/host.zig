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

const FrameGas = struct {
    intrinsic: u64,
    floor: u64,
};

const FrameOutcome = struct {
    success: bool,
    reverted: bool,
    gas_left: u64,
};

fn hasNonEmptyCode(acc: Account) bool {
    return !std.mem.allEqual(u8, &acc.code_hash, 0) and
        !std.mem.eql(u8, &acc.code_hash, &primitives.EMPTY_CODE_HASH);
}

/// EIP-2930 and EIP-7702 intrinsic gas; duplicates are charged. Saturating: a list
/// whose cost does not fit is above every gas limit.
fn listIntrinsicGas(tx: Transaction) u128 {
    var gas: u128 = 0;
    for (tx.access_list) |entry| {
        gas +|= executor.ACCESS_LIST_ADDRESS_COST;
        gas +|= @as(u128, executor.ACCESS_LIST_STORAGE_KEY_COST) *| entry.storage_keys.len;
    }
    gas +|= @as(u128, executor.AUTHORIZATION_COST) *| tx.authorization_list.len;
    return gas;
}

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

        fn clearFrame(self: *Self) void {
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

        /// Intrinsic gas and EIP-7623 floor, or null for a deposit that fails validation
        /// (a failed deposit on every spec). An invalid user transaction is an error.
        fn validateFrame(tx: Transaction, origin: Account) !?FrameGas {
            const is_create = !tx.is_call;
            const eips = config.eips;
            const tokens = eips.tokens_in_calldata(tx.input);
            const calldata_gas = eips.calldata_gas_cost(tokens, is_create, tx.input.len);
            const intrinsic_wide = @as(u128, eips.intrinsic_gas_cost(is_create)) + calldata_gas +| listIntrinsicGas(tx);
            const floor = eips.floor_gas_cost(tokens);
            const below_intrinsic = tx.gas_limit < intrinsic_wide or tx.gas_limit < floor;
            // EIP-3860: every Ink spec is past Canyon (Shanghai).
            const initcode_too_large = is_create and tx.input.len > chain_spec.max_initcode_size;
            if (tx.deposit != null) {
                if (below_intrinsic or initcode_too_large or tx.value > origin.balance) return null;
            } else {
                if (below_intrinsic) return error.IntrinsicGasTooLow;
                if (initcode_too_large) return error.CreateInitCodeSizeLimit;
            }
            return .{ .intrinsic = @intCast(intrinsic_wide), .floor = floor };
        }

        /// EIP-3607: a sender with code cannot originate, except an EIP-7702 delegated EOA.
        fn checkSenderCode(self: *Self, origin: Account) !void {
            if (!hasNonEmptyCode(origin)) return;
            if (comptime !chain_spec.hardfork.isAtLeast(.PRAGUE)) return error.SenderHasCode;
            const code = try self.database.get_code(origin.code_hash);
            _ = evm.AuthorizationProcessor.parseDelegationDesignator(code) catch return error.SenderHasCode;
        }

        fn applyAuthorizations(self: *Self, list: []const executor.Authorization) !u64 {
            // The intrinsic gas check already paid for the list.
            var unmetered: i64 = std.math.maxInt(i64);
            var processor = evm.AuthorizationProcessor{
                .db = self.database,
                .chain_id = self.block.chain_id,
                .gas_remaining = &unmetered,
                .eips = config.eips,
            };
            var applied = try processor.processAuthorizationListWithResults(self.allocator, list);
            defer applied.deinit(self.allocator);
            for (applied.results) |tuple| {
                if (tuple.authority) |authority| {
                    try self.vm.access_list.pre_warm_addresses(&[_]Address{authority});
                }
            }
            return std.math.cast(u64, applied.refund) orelse error.AuthorizationRefundOutOfRange;
        }

        /// EIP-2929 warm set: sender, destination, coinbase, this spec's precompiles
        /// with the OP Stack overrides, then the EIP-2930 access list.
        fn warmAccess(self: *Self, tx: Transaction) !void {
            try config.eips.pre_warm_transaction_addresses(&self.vm.access_list, tx.sender, tx.to, self.block.coinbase);
            const last = comptime evm.precompiles.lastContiguousPrecompile(chain_spec.hardfork);
            var index: u16 = 0x01;
            while (index <= last) : (index += 1) {
                const addr = Address.fromU256(index);
                if (EvmType.isBuiltinPrecompileActive(addr)) {
                    try self.vm.access_list.pre_warm_addresses(&[_]Address{addr});
                }
            }
            inline for (config.precompile_overrides) |override| {
                try self.vm.access_list.pre_warm_addresses(&[_]Address{override.address});
            }
            for (tx.access_list) |entry| {
                try self.vm.access_list.pre_warm_addresses(&[_]Address{entry.address});
                for (entry.storage_keys) |key| _ = try self.vm.access_list.access_storage_slot(entry.address, key);
            }
        }

        fn runCall(self: *Self, tx: Transaction, gas: u64) !FrameOutcome {
            const params: evm.CallParams = if (tx.to) |to|
                .{ .call = .{ .caller = tx.sender, .to = to, .value = tx.value, .input = tx.input, .gas = gas } }
            else
                .{ .create = .{ .caller = tx.sender, .value = tx.value, .init_code = tx.input, .gas = gas } };
            // The creation transaction's nonce is already incremented.
            if (tx.to == null) self.vm.tx_sender_nonce_incremented = true;
            self.database.failure = null;
            const depth = self.database.snapshot_depth();
            var res = self.vm.runInnerWithRoots(params);
            defer if (res.trace) |*trace| trace.deinit();
            if (self.vm.host_failure) |err| {
                if (self.database.snapshot_depth() > depth) self.database.revert_to_depth(depth);
                return err;
            }
            if (self.database.snapshot_depth() != depth) {
                if (self.database.snapshot_depth() > depth) self.database.revert_to_depth(depth);
                return error.FrameSnapshotImbalance;
            }
            if (res.gas_left > gas) return error.GasAccountingMismatch;
            self.clearFrame();
            if (res.output.len > 0) self.frame_output = try self.allocator.dupe(u8, res.output);
            self.frame_created = res.created_address;
            return .{ .success = res.success, .reverted = res.reverted, .gas_left = res.gas_left };
        }

        /// One transaction's EVM execution in execution-specs `process_transaction`
        /// order. Moves no gas money: the executor debits and settles fees.
        pub fn executeFrameBeforeFees(self: *Self, tx: Transaction, effects: *Finalization) !executor.Result {
            const is_deposit = tx.deposit != null;
            const price = try executor.gasPrice(tx);
            if (tx.base_fee != self.block.base_fee) return error.BaseFeeMismatch;
            if (tx.gas_limit > self.block.gas_limit) return error.GasLimitExceedsBlockLimit;
            if (tx.is_call != (tx.to != null)) return error.CallTargetMismatch;
            if (tx.authorization_list.len != 0 and (comptime !chain_spec.hardfork.isAtLeast(.PRAGUE))) {
                return error.AuthorizationListUnsupported;
            }
            var origin = (try self.database.get_account(tx.sender.bytes)) orelse Account.zero();
            const gas = (try validateFrame(tx, origin)) orelse {
                return .{ .outcome = .halt, .gas_used = tx.gas_limit, .invalid = true };
            };
            if (!is_deposit) try self.checkSenderCode(origin);
            // Every executed transaction increments the sender nonce once, before the
            // authorization list. The executor already did so for a CALL deposit.
            if (!(is_deposit and tx.is_call)) {
                if (origin.nonce == std.math.maxInt(u64)) return error.NonceOverflow;
                origin.nonce += 1;
                try self.database.set_account(tx.sender.bytes, origin);
            }
            defer self.database.clear_transient_storage();
            self.vm.resetForTx();
            self.vm.origin = tx.sender;
            self.vm.gas_price = price;
            self.vm.context.gas_limit = tx.gas_limit;
            try self.warmAccess(tx);
            const auth_refund: u64 = if (tx.authorization_list.len != 0)
                try self.applyAuthorizations(tx.authorization_list)
            else
                0;
            try self.vm.warmDelegatedTarget(tx.to);

            const frame = try self.runCall(tx, tx.gas_limit - gas.intrinsic);
            effects.succeeded = frame.success;
            try self.vm.touchForPruning(self.block.coinbase);
            // EIP-3529 cap on the whole transaction's gas. The authorization refund counts
            // whatever the outcome; execution refunds only on success.
            const used_before_refund = tx.gas_limit - frame.gas_left;
            const refund_counter = auth_refund +| (if (frame.success) self.vm.gas_refund_counter else 0);
            const refund = config.eips.eip_3529_gas_refund_cap(used_before_refund, refund_counter);
            const outcome: Outcome = if (frame.success) .success else if (frame.reverted) .revert else .halt;
            return .{ .outcome = outcome, .gas_used = @max(used_before_refund - refund, gas.floor) };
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
