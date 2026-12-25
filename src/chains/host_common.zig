//! Shared consensus-grade transaction execution host for EVM chains.
//!
//! Drives a persistent comptime-specialized `evm.Evm(config)` against an
//! in-memory `evm.Database`, handling Legacy/EIP-2930/EIP-1559/EIP-7702 txs,
//! custom code limits, configurable `BaseFeeSink`, `GasAccountingModel`,
//! snapshot/rollback hygiene, and exact wei conservation.
//!
//! Owned by the `chains` package module (`src/chains_package.zig`).

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const evm_profiles = @import("evm_profiles.zig");
pub const tx_types = @import("tx_types.zig");

const chain_spec = evm.chains.chain_spec;
pub const ChainSpec = chain_spec.ChainSpec;
pub const BaseFeeSink = chain_spec.BaseFeeSink;
pub const GasAccountingModel = chain_spec.GasAccountingModel;
pub const EvmProfile = chain_spec.EvmProfile;

pub const Address = tx_types.Address;
pub const Authorization = tx_types.Authorization;
pub const AccessListEntry = tx_types.AccessListEntry;
pub const Block = tx_types.Block;
pub const Fee = tx_types.Fee;
pub const TxKind = tx_types.TxKind;
pub const Transaction = tx_types.Transaction;
pub const ExecutionReceipt = tx_types.ExecutionReceipt;
pub const FeeSettlement = tx_types.FeeSettlement;
pub const computeFeeSettlement = tx_types.computeFeeSettlement;

pub const Database = evm.Database;
pub const Account = evm.Account;
pub const Hardfork = evm.Hardfork;

pub const ValidatedTx = struct {
    effective_price: u256,
    intrinsic_gas: u64,
    floor_gas: u64,
    upfront_fee: u256,
    blob_fee: u256,
    sender_acc: Account,
};

fn hasNonEmptyCode(acc: Account) bool {
    return !std.mem.allEqual(u8, &acc.code_hash, 0) and
        !std.mem.eql(u8, &acc.code_hash, &primitives.EMPTY_CODE_HASH);
}

pub fn creditAccount(db: *Database, addr: Address, amount: u256) !void {
    if (amount == 0) return;
    var acc = (try db.get_account(addr.bytes)) orelse Account.zero();
    const before = acc.balance;
    acc.balance = std.math.add(u256, acc.balance, amount) catch return error.BalanceOverflow;
    evm.invariant.assert(acc.balance > before, "ChainHost.creditAccount: balance did not increase");
    try db.set_account(addr.bytes, acc);
}

fn rollbackSnapshot(db: *Database, snap_id: u64) void {
    db.revert_to_snapshot(snap_id) catch |err| {
        evm.log.err("chains host: rollback of snapshot {d} failed: {s}", .{ snap_id, @errorName(err) });
    };
}

fn makeBlockInfo(comptime spec: ChainSpec, block: Block) evm.BlockInfo {
    var randao = block.prev_randao;
    // Post-Merge forks read `prev_randao` for opcode 0x44 in every execution tier.
    if (comptime spec.prevrandao_is_difficulty) std.mem.writeInt(u256, &randao, block.difficulty, .big);
    return .{
        .chain_id = block.chain_id,
        .number = block.number,
        .timestamp = block.timestamp,
        .difficulty = block.difficulty,
        .gas_limit = block.gas_limit,
        .coinbase = block.coinbase,
        .base_fee = block.base_fee,
        .prev_randao = randao,
        .blob_base_fee = block.blob_base_fee,
        .excess_blob_gas = block.excess_blob_gas,
        .block_hashes = block.block_hashes,
    };
}

fn validateTxKind(comptime spec: ChainSpec, tx: Transaction) !void {
    const hardfork = spec.hardfork;
    if (tx.kind != .eip4844 and (tx.blob_hashes.len != 0 or tx.max_fee_per_blob_gas != null)) {
        return error.BlobFieldsNotAllowed;
    }
    switch (tx.kind) {
        .legacy => {
            if (tx.fee != .legacy) return error.FeeTypeMismatch;
            if (tx.access_list.len != 0) return error.AccessListUnsupported;
            if (tx.authorization_list.len != 0) return error.AuthorizationListUnsupported;
        },
        .eip2930 => {
            if (comptime !hardfork.isAtLeast(.BERLIN)) return error.TxTypeNotSupported;
            if (tx.fee != .legacy) return error.FeeTypeMismatch;
            if (tx.authorization_list.len != 0) return error.AuthorizationListUnsupported;
        },
        .eip1559 => {
            if (comptime !hardfork.isAtLeast(.LONDON)) return error.TxTypeNotSupported;
            if (tx.fee != .dynamic) return error.FeeTypeMismatch;
            if (tx.authorization_list.len != 0) return error.AuthorizationListUnsupported;
        },
        .eip4844 => {
            if (comptime !hardfork.isAtLeast(.CANCUN)) return error.TxTypeNotSupported;
            if (tx.fee != .dynamic) return error.FeeTypeMismatch;
            if (tx.authorization_list.len != 0) return error.AuthorizationListUnsupported;
        },
        .eip7702 => {
            if (comptime !hardfork.isAtLeast(.PRAGUE)) return error.TxTypeNotSupported;
            if (tx.fee != .dynamic) return error.FeeTypeMismatch;
            if (tx.authorization_list.len == 0) return error.EmptyAuthorizationList;
            if (tx.to == null) return error.AuthorizationListCreate;
        },
    }
}

/// Hooks of a chain with no rules beyond `ChainSpec`.
pub const NoHooks = struct {};

/// Comptime-specialized host executing user and system transactions for `spec` + `profile`.
/// Rejects L2 specs (`op_stack_l1_da`, `arbitrum_2d`) at comptime so callers cannot
/// silently run L1 rules on an L2 chain; L2 wrappers use dedicated L2 hosts or `ChainHostWith`.
pub fn ChainHost(comptime spec: ChainSpec, comptime profile: EvmProfile) type {
    if (comptime spec.gas_accounting == .op_stack_l1_da or spec.gas_accounting == .arbitrum_2d) {
        @compileError("ChainHost cannot execute L2 spec '" ++ spec.name ++
            "' without L2 deposit/DA rules; use its dedicated L2 host or ChainHostWith");
    }
    return ChainHostWith(spec, profile, NoHooks);
}

/// `ChainHost` with chain rules that `ChainSpec` cannot state. `Hooks` may declare:
/// - `sender_must_fund_value: bool` (default true): when false, a transaction is
///   valid if the sender can pay `gas_limit * effective_gas_price`; a value the
///   sender cannot fund fails the top-level call instead of the transaction.
/// - `settle(block, tx, price, used, success, output)`: customize billing before any credits.
/// - `State: type`: per-host hook state, held in the `hook_state` field.
/// - `revertAfterFrame(host, tx, validated) !bool`: runs after the top-level frame.
///   True reverts the frame's state changes and fails the transaction; the fee
///   charge, nonce increment and authorizations stay.
/// - `beforeSettlement(host, tx, output)` / `afterSettlement(host)`: run around fee credits.
///
/// A chain without `revertAfterFrame`, `beforeSettlement` and `afterSettlement` executes a
/// plain transfer to a codeless account without a frame (`plainTransferFrame`). Its other
/// hooks must not read the warm set or the journal of `vm`.
pub fn ChainHostWith(comptime spec: ChainSpec, comptime profile: EvmProfile, comptime Hooks: type) type {
    const config = comptime evm_profiles.buildEvmConfig(spec, profile);
    const EvmType = evm.Evm(config);
    const HookState = if (@hasDecl(Hooks, "State")) Hooks.State else void;
    const has_frame_hook = @hasDecl(Hooks, "revertAfterFrame");
    const sender_must_fund_value = !@hasDecl(Hooks, "sender_must_fund_value") or Hooks.sender_must_fund_value;
    // Hooks that run after the frame may read what the frame left in the EVM (journal,
    // warm set) or call into it, so a chain that declares one always runs the full path.
    const plain_transfer_fast_path = !has_frame_hook and
        !@hasDecl(Hooks, "beforeSettlement") and !@hasDecl(Hooks, "afterSettlement");

    return struct {
        const Self = @This();
        pub const Spec = spec;
        pub const Profile = profile;
        pub const Config = config;
        pub const Evm = EvmType;

        allocator: std.mem.Allocator,
        database: *Database,
        block: Block,
        vm: EvmType,
        /// Chains with predicate access tuples replace the EIP-2930 list charge.
        list_gas: ?u128 = null,
        hook_state: HookState = if (HookState == void) {} else .{},

        pub fn init(allocator: std.mem.Allocator, database: *Database, block: Block) !Self {
            const context = evm.TransactionContext{
                .gas_limit = block.gas_limit,
                .coinbase = block.coinbase,
                .chain_id = if (comptime std.math.maxInt(@FieldType(evm.TransactionContext, "chain_id")) >=
                    std.math.maxInt(u64)) block.chain_id else 0,
                .allow_gas_price_below_base_fee = true,
            };
            const vm = try EvmType.init(
                allocator,
                database,
                makeBlockInfo(spec, block),
                context,
                0,
                primitives.ZERO_ADDRESS,
            );
            return .{
                .allocator = allocator,
                .database = database,
                .block = block,
                .vm = vm,
            };
        }

        pub fn deinit(self: *Self) void {
            self.vm.deinit();
        }

        pub fn setBlock(self: *Self, block: Block) void {
            self.block = block;
            self.vm.setBlockInfo(makeBlockInfo(spec, block));
            self.vm.context.coinbase = block.coinbase;
        }

        pub fn setStatefulPrecompileDispatcher(
            self: *Self,
            dispatcher: ?evm.StatefulPrecompileDispatcher,
        ) void {
            self.vm.setStatefulPrecompileDispatcher(dispatcher);
        }

        fn validateTx(self: *const Self, tx: Transaction) !ValidatedTx {
            try spec.validateTxGasLimit(tx.gas_limit);
            if (tx.gas_limit > self.block.gas_limit) return error.GasLimitExceedsBlockLimit;
            try validateTxKind(spec, tx);
            if (comptime spec.gas_accounting == .cosmos_ethermint) {
                if (self.block.min_gas_multiplier > tx_types.fee_market_decimal_scale) return error.InvalidGasMultiplier;
            }
            const effective_price = try tx.fee.effectiveGasPrice(self.block.base_fee);
            const is_create = tx.to == null;
            const eips = config.eips;
            const data = if (@hasDecl(Hooks, "intrinsicInput")) Hooks.intrinsicInput(self, tx) else tx.input;
            const tokens = eips.tokens_in_calldata(data);
            const calldata_gas = eips.calldata_gas_cost(tokens, is_create, data.len);
            const intrinsic_wide = @as(u128, eips.intrinsic_gas_cost(is_create)) +
                calldata_gas +| (self.list_gas orelse tx_types.listIntrinsicGas(tx));
            const floor = eips.floor_gas_cost(tokens);
            if (intrinsic_wide > std.math.maxInt(u64)) return error.IntrinsicGasTooLow;
            if (comptime @hasDecl(Hooks, "gasBudget")) {
                _ = try Hooks.gasBudget(self, tx.gas_limit, @intCast(intrinsic_wide), floor);
            } else if (tx.gas_limit < intrinsic_wide or tx.gas_limit < floor) return error.IntrinsicGasTooLow;
            if (comptime spec.hardfork.isAtLeast(.SHANGHAI)) {
                if (is_create and tx.input.len > spec.max_initcode_size) return error.CreateInitCodeSizeLimit;
            }
            const sender_acc = (try self.database.get_account(tx.sender.bytes)) orelse Account.zero();
            if (hasNonEmptyCode(sender_acc) or sender_acc.delegated_address != null) {
                if (comptime !spec.hardfork.isAtLeast(.PRAGUE)) return error.SenderHasCode;
                if (sender_acc.delegated_address == null) {
                    const code = try self.database.get_code(sender_acc.code_hash);
                    _ = evm.AuthorizationProcessor.parseDelegationDesignator(code) catch return error.SenderHasCode;
                }
            }
            if (sender_acc.nonce != tx.nonce) return error.NonceMismatch;
            if (sender_acc.nonce == std.math.maxInt(u64)) return error.NonceOverflow;
            const max_gas_cost = std.math.mul(u256, @as(u256, tx.gas_limit), tx.fee.cap()) catch {
                return error.FeeOverflow;
            };
            // The block extension setter can update the VM in place between block changes.
            // Validate and charge at exactly the price visible to BLOBBASEFEE.
            const blob_base_fee = self.vm.block_info.blob_base_fee;
            const blob_cap = tx.max_fee_per_blob_gas orelse 0;
            if (tx.kind == .eip4844) {
                try eips.validate_blob_gas(true, tx.blob_hashes, blob_cap, blob_base_fee, tx.to);
            }
            const blobs = tx.blob_hashes.len;
            const blob_limit = eips.max_blob_gas_cost(blob_cap, blobs) orelse return error.FeeOverflow;
            const blob_fee = eips.blob_gas_cost(blob_base_fee, blobs) orelse return error.FeeOverflow;
            const max_fee = std.math.add(u256, max_gas_cost, blob_limit) catch return error.FeeOverflow;
            const max_total = std.math.add(u256, max_fee, tx.value) catch return error.FeeOverflow;
            const upfront_gas = std.math.mul(u256, @as(u256, tx.gas_limit), effective_price) catch {
                return error.FeeOverflow;
            };
            const upfront_fee = std.math.add(u256, upfront_gas, blob_fee) catch return error.FeeOverflow;
            const required = if (comptime sender_must_fund_value) max_total else upfront_fee;
            if (sender_acc.balance < required) return error.InsufficientBalance;
            return .{
                .effective_price = effective_price,
                .intrinsic_gas = @intCast(intrinsic_wide),
                .floor_gas = floor,
                .upfront_fee = upfront_fee,
                .blob_fee = blob_fee,
                .sender_acc = sender_acc,
            };
        }

        fn applyAuthorizations(self: *Self, list: []const Authorization) !u64 {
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
                if (tuple.authority) |auth| {
                    try self.vm.access_list.pre_warm_addresses(&[_]Address{auth});
                }
            }
            return std.math.cast(u64, applied.refund) orelse error.AuthorizationRefundOutOfRange;
        }

        pub fn warmTransactionAccess(self: *Self, tx: Transaction) !void {
            // Delegate precompile warming (0x01..last, OSAKA P256VERIFY, and
            // precompile_overrides) to Evm.warmPrecompiles(), which is O(1) zero-spill
            // under fast_access_list (inline cap 8) and bulk-warmed when tracing/dumping.
            try self.vm.warmPrecompiles();
            try config.eips.pre_warm_transaction_addresses(
                &self.vm.access_list,
                tx.sender,
                tx.to,
                self.block.coinbase,
            );
            inline for (spec.warm_addresses) |warm| {
                try self.vm.access_list.pre_warm_addresses(&[_]Address{warm});
            }
            for (tx.access_list) |entry| {
                try self.vm.access_list.pre_warm_addresses(&[_]Address{entry.address});
                for (entry.storage_keys) |slot| _ = try self.vm.access_list.access_storage_slot(entry.address, slot);
            }
        }

        pub fn runFrameChecked(self: *Self, params: evm.CallParams, gas_budget: u64) !evm.CallResult {
            self.database.failure = null;
            const depth = self.database.snapshot_depth();
            const res = self.vm.runInnerWithRoots(params);
            if (self.vm.host_failure) |err| {
                if (self.database.snapshot_depth() > depth) self.database.revert_to_depth(depth);
                return err;
            }
            if (self.database.snapshot_depth() != depth) {
                if (self.database.snapshot_depth() > depth) self.database.revert_to_depth(depth);
                return error.FrameSnapshotImbalance;
            }
            if (res.gas_left > gas_budget) return error.GasAccountingMismatch;
            evm.invariant.assert(
                self.database.snapshot_depth() == depth and res.gas_left <= gas_budget,
                "ChainHost.runFrameChecked: post-frame depth or gas invariant violated",
            );
            return res;
        }

        fn settleFeesAndPrune(
            self: *Self,
            tx: Transaction,
            effective_price: u256,
            blob_fee: u256,
            gas_used: u64,
            succeeded: bool,
            output: []const u8,
        ) !FeeSettlement {
            const settlement = if (comptime @hasDecl(Hooks, "settle"))
                try Hooks.settle(self.block, tx, effective_price, gas_used, succeeded, output)
            else
                try computeFeeSettlement(
                    tx.gas_limit,
                    gas_used,
                    self.block.base_fee,
                    effective_price,
                    spec.gas_accounting,
                );
            if (comptime @hasDecl(Hooks, "beforeSettlement")) {
                if (succeeded) try Hooks.beforeSettlement(self, tx, output);
            }
            evm.invariant.assert(
                settlement.gas_billed <= tx.gas_limit,
                "ChainHost.settleFeesAndPrune: gas_billed exceeds tx.gas_limit",
            );
            try creditAccount(self.database, tx.sender, settlement.sender_refund);
            const fee_recipient = self.block.fee_recipient_override orelse
                spec.priority_fee_collector orelse
                self.block.coinbase;
            try creditAccount(self.database, fee_recipient, settlement.priority_fee_paid);
            const sink = self.block.base_fee_sink_override orelse spec.base_fee_sink;
            switch (sink) {
                .burn, .sponsored_zero => {},
                .collector => |collector_addr| {
                    try creditAccount(self.database, collector_addr, settlement.base_fee_paid);
                },
            }
            if (comptime spec.collect_blob_fee) {
                const blob_sink = switch (sink) {
                    .collector => |collector_addr| collector_addr,
                    else => fee_recipient,
                };
                try creditAccount(self.database, blob_sink, blob_fee);
            }
            if (comptime spec.hardfork.isAtLeast(.SPURIOUS_DRAGON)) {
                try self.vm.touchForPruning(self.block.coinbase);
            }
            try self.prune(succeeded);
            return settlement;
        }

        pub fn prune(self: *Self, succeeded: bool) !void {
            if (succeeded) {
                if (comptime @hasDecl(Hooks, "afterSettlement")) try Hooks.afterSettlement(self);
                var iter = self.vm.self_destruct.iterator();
                while (iter.next()) |entry| {
                    try self.database.delete_account(entry.key_ptr.bytes);
                }
            }
            for (self.vm.consensus_touched.items) |addr| {
                if (try self.database.get_account(addr.bytes)) |acc| {
                    if (acc.is_empty()) try self.database.delete_account(addr.bytes);
                }
            }
        }

        /// The message of a plain value transfer to a codeless, non-precompile account,
        /// without the warm set and without a frame. Null when the transaction is not
        /// one, or when its transfer cannot complete; nothing has changed then and
        /// `runMessage` runs the transaction in full.
        ///
        /// A codeless target runs no code, so the warm set, the access list, calldata
        /// and the blob context cannot change the result: gas left is the whole
        /// execution budget and the only state changes are the value transfer and the
        /// EIP-161 touches of sender and recipient, which `Evm.plainTransfer` makes
        /// exactly as the frame's CALL would. `Evm.plainTransfer` itself declines
        /// precompiles, precompile overrides, stateful dispatchers, targets with code
        /// (EIP-7702 delegations included), forks before EIP-161, tracers and inspectors.
        fn plainTransferFrame(self: *Self, tx: Transaction, execution_gas: u64) !?evm.CallResult {
            if (comptime !plain_transfer_fast_path) return null;
            const to = tx.to orelse return null;
            if (tx.authorization_list.len != 0) return null;
            const res = (try self.vm.plainTransfer(tx.sender, to, tx.value, execution_gas)) orelse return null;
            // A transfer the EVM refuses (unfunded value, recipient balance overflow)
            // wrote nothing. The full path reports it.
            if (!res.success) return null;
            return res;
        }

        /// The transaction's message in full: warm set, authorization list, top-level
        /// frame and the chain's frame hook. Adds the authorization refund to `auth_refund`.
        fn runMessage(
            self: *Self,
            tx: Transaction,
            v: ValidatedTx,
            execution_gas: u64,
            auth_refund: *u64,
        ) !evm.CallResult {
            try self.warmTransactionAccess(tx);
            if (tx.authorization_list.len != 0) {
                auth_refund.* = try self.applyAuthorizations(tx.authorization_list);
            }
            try self.vm.warmDelegatedTarget(tx.to);
            const params: evm.CallParams = if (tx.to) |to|
                .{ .call = .{
                    .caller = tx.sender,
                    .to = to,
                    .value = tx.value,
                    .input = tx.input,
                    .gas = execution_gas,
                } }
            else
                .{ .create = .{
                    .caller = tx.sender,
                    .value = tx.value,
                    .init_code = tx.input,
                    .gas = execution_gas,
                } };
            if (tx.to == null) self.vm.tx_sender_nonce_incremented = true;

            const frame_snap = if (comptime has_frame_hook) try self.database.create_snapshot() else {};
            const touched_len = if (comptime has_frame_hook) self.vm.consensus_touched.items.len else {};
            const logs_len = if (comptime has_frame_hook) self.vm.logs.items.len else {};
            const sd_mark = if (comptime has_frame_hook) self.vm.self_destruct.checkpoint() else {};
            var res = try self.runFrameChecked(params, execution_gas);
            errdefer if (res.trace) |*t| t.deinit();
            if (comptime has_frame_hook) {
                if (try Hooks.revertAfterFrame(self, tx, v)) {
                    try self.database.revert_to_snapshot(frame_snap);
                    self.vm.consensus_touched.shrinkRetainingCapacity(touched_len);
                    self.vm.logs.shrinkRetainingCapacity(logs_len);
                    self.vm.self_destruct.revert(sd_mark);
                    res.success = false;
                    res.gas_left = 0;
                    res.output = &.{};
                    res.created_address = null;
                } else {
                    try self.database.commit_snapshot(frame_snap);
                }
            }
            return res;
        }

        /// Execute one validated user transaction with exact fee settlement and snapshot hygiene.
        pub fn execute(self: *Self, tx: Transaction) !ExecutionReceipt {
            const v = try self.validateTx(tx);
            const tx_snap = try self.database.create_snapshot();
            var committed = false;
            errdefer if (!committed) rollbackSnapshot(self.database, tx_snap);
            defer self.database.clear_transient_storage();

            var sender = v.sender_acc;
            sender.balance -= v.upfront_fee;
            sender.nonce += 1;
            try self.database.set_account(tx.sender.bytes, sender);

            self.vm.resetForTx();
            self.vm.context.blob_versioned_hashes = tx.blob_hashes;
            defer self.vm.context.blob_versioned_hashes = &.{};
            self.vm.context.is_blob_transaction = tx.kind == .eip4844;
            defer self.vm.context.is_blob_transaction = false;
            self.vm.context.max_fee_per_blob_gas = tx.max_fee_per_blob_gas orelse 0;
            self.vm.origin = tx.sender;
            self.vm.gas_price = v.effective_price;
            self.vm.context.gas_limit = tx.gas_limit;

            const execution_gas = if (comptime @hasDecl(Hooks, "gasBudget"))
                try Hooks.gasBudget(self, tx.gas_limit, v.intrinsic_gas, v.floor_gas)
            else
                tx.gas_limit - v.intrinsic_gas;
            var auth_refund: u64 = 0;
            var res = (try self.plainTransferFrame(tx, execution_gas)) orelse
                try self.runMessage(tx, v, execution_gas, &auth_refund);
            defer if (res.trace) |*t| t.deinit();

            const raw_used = tx.gas_limit - res.gas_left;
            const exec_refund: u64 = if (res.success) self.vm.gas_refund_counter else 0;
            const capped_refund = if (spec.disable_refunds) 0 else config.eips.eip_3529_gas_refund_cap(
                raw_used,
                exec_refund +| auth_refund,
            );
            const gas_used = if (comptime @hasDecl(Hooks, "gasUsed"))
                Hooks.gasUsed(self, tx.gas_limit, res.gas_left, exec_refund +| auth_refund, v.floor_gas)
            else if (comptime spec.gas_accounting == .cosmos_ethermint) blk: {
                const minimum: u64 = @intCast(@as(u128, tx.gas_limit) * self.block.min_gas_multiplier /
                    tx_types.fee_market_decimal_scale);
                const measured = if (self.block.bill_pre_refund_gas) raw_used else raw_used - capped_refund;
                break :blk @max(minimum, measured);
            } else @max(raw_used - capped_refund, v.floor_gas);
            const owned_out: []u8 = if (res.output.len > 0) try self.allocator.dupe(u8, res.output) else &.{};
            errdefer if (owned_out.len > 0) self.allocator.free(owned_out);
            const settlement = try self.settleFeesAndPrune(
                tx,
                v.effective_price,
                v.blob_fee,
                gas_used,
                res.success,
                owned_out,
            );

            try self.database.commit_snapshot(tx_snap);
            committed = true;
            return .{
                .success = res.success,
                .gas_used = if (comptime @hasDecl(Hooks, "settle")) settlement.gas_billed else gas_used,
                .gas_billed = settlement.gas_billed,
                .effective_gas_price = v.effective_price,
                .base_fee_paid = settlement.base_fee_paid,
                .priority_fee_paid = settlement.priority_fee_paid,
                .blob_fee_paid = v.blob_fee,
                .created_address = res.created_address,
                .output = owned_out,
            };
        }

        /// Execute a zero-gas protocol system call (e.g. Bor StateSync, EIP-4788).
        pub fn executeSystemCall(
            self: *Self,
            system_caller: Address,
            target: Address,
            input: []const u8,
            gas_limit: u64,
        ) !ExecutionReceipt {
            return self.executeSystemCallWithValue(system_caller, target, input, gas_limit, 0);
        }

        /// Execute a zero-gas-price protocol system call that transfers `value` wei from
        /// `system_caller` to `target` (e.g. Parlia `BSCValidatorSet.deposit`).
        pub fn executeSystemCallWithValue(
            self: *Self,
            system_caller: Address,
            target: Address,
            input: []const u8,
            gas_limit: u64,
            value: u256,
        ) !ExecutionReceipt {
            const tx_snap = try self.database.create_snapshot();
            var committed = false;
            errdefer if (!committed) rollbackSnapshot(self.database, tx_snap);
            defer self.database.clear_transient_storage();

            self.vm.resetForTx();
            self.vm.origin = system_caller;
            self.vm.gas_price = 0;
            self.vm.context.gas_limit = gas_limit;
            try self.warmTransactionAccess(.{
                .sender = system_caller,
                .to = target,
                .gas_limit = gas_limit,
                .input = input,
            });
            var res = try self.runFrameChecked(.{ .call = .{
                .caller = system_caller,
                .to = target,
                .value = value,
                .input = input,
                .gas = gas_limit,
            } }, gas_limit);
            defer if (res.trace) |*t| t.deinit();

            const owned_out: []u8 = if (res.output.len > 0) try self.allocator.dupe(u8, res.output) else &.{};
            errdefer if (owned_out.len > 0) self.allocator.free(owned_out);
            try self.database.commit_snapshot(tx_snap);
            committed = true;
            return .{
                .success = res.success,
                .gas_used = gas_limit -| res.gas_left,
                .gas_billed = 0,
                .effective_gas_price = 0,
                .base_fee_paid = 0,
                .priority_fee_paid = 0,
                .output = owned_out,
            };
        }
    };
}

const testing = std.testing;

test "ChainHost rejects fee below base_fee and enforces nonce" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const sender = Address.fromU256(0x1111);
    try db.set_account(sender.bytes, .{
        .balance = 1_000_000_000_000_000,
        .nonce = 3,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    const Host = ChainHost(evm.chains.registry.ETHEREUM_SPEC, .optimized);
    var host = try Host.init(testing.allocator, &db, .{
        .chain_id = 1,
        .number = 26_500_000,
        .timestamp = 1_765_000_000,
        .gas_limit = 36_000_000,
        .coinbase = Address.fromU256(0x9999),
        .base_fee = 100,
    });
    defer host.deinit();

    try testing.expectError(error.GasPriceBelowBaseFee, host.execute(.{
        .kind = .eip1559,
        .sender = sender,
        .to = Address.fromU256(0x2222),
        .nonce = 3,
        .gas_limit = 21_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 50, .max_priority_fee_per_gas = 1 } },
    }));
    try testing.expectError(error.NonceMismatch, host.execute(.{
        .kind = .eip1559,
        .sender = sender,
        .to = Address.fromU256(0x2222),
        .nonce = 2,
        .gas_limit = 21_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 200, .max_priority_fee_per_gas = 1 } },
    }));
}
test "ChainHost warmTransactionAccess stays inline zero-spill while precompiles remain warm" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const sender = Address.fromU256(0x1111);
    const to = Address.fromU256(0x2222);
    const Host = ChainHost(evm.chains.registry.ETHEREUM_SPEC, .optimized);
    var host = try Host.init(testing.allocator, &db, .{
        .chain_id = 1,
        .number = 26_500_000,
        .timestamp = 1_765_000_000,
        .gas_limit = 36_000_000,
        .coinbase = Address.fromU256(0x9999),
        .base_fee = 100,
    });
    defer host.deinit();

    try host.warmTransactionAccess(.{
        .kind = .eip1559,
        .sender = sender,
        .to = to,
        .nonce = 0,
        .gas_limit = 21_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 200, .max_priority_fee_per_gas = 1 } },
    });
    // Inline fast access list (cap 8) must NOT spill to heap on a standard transfer.
    try testing.expect(!host.vm.access_list.inline_state.spilled);
    try testing.expectEqual(@as(usize, 0), host.vm.access_list.addresses.count());
    try testing.expect(host.vm.access_list.inline_state.len <= 3);

    // Every active precompile (0x01..last + Osaka P256VERIFY) still charges warm cost (100 gas).
    const warm_cost = Host.Evm.AccessList.WARM_ACCOUNT_ACCESS_COST;
    const cold_cost = Host.Evm.AccessList.COLD_ACCOUNT_ACCESS_COST;
    try testing.expectEqual(warm_cost, try host.vm.access_address(Address.fromU256(0x01)));
    try testing.expectEqual(warm_cost, try host.vm.access_address(Address.fromU256(0x0a)));
    try testing.expectEqual(warm_cost, try host.vm.access_address(evm.precompiles.P256VERIFY_ADDRESS));
    try testing.expectEqual(warm_cost, try host.vm.access_address(sender));
    try testing.expectEqual(warm_cost, try host.vm.access_address(to));
    // Cold non-precompile address still charges cold cost (2600 gas) on first touch.
    try testing.expectEqual(cold_cost, try host.vm.access_address(Address.fromU256(0xBEEF)));
}

test "ChainHost plain transfer fast path matches full execution bit for bit" {
    const spec = evm.chains.registry.ETHEREUM_SPEC;
    const Fast = ChainHost(spec, .optimized);
    // A no-op settlement hook changes no rule and turns the fast path off.
    const Full = ChainHostWith(spec, .optimized, struct {
        pub fn afterSettlement(_: anytype) !void {}
    });
    const sender = Address.fromU256(0x1111);
    const coinbase = Address.fromU256(0x9999);
    const contract = Address.fromU256(0xC0DE);
    const delegated = Address.fromU256(0xDE1E);
    const empty = Address.fromU256(0xE0);
    const funded = Address.fromU256(0xB0B);
    const fresh = Address.fromU256(0xF4E5);
    const identity = Address.fromU256(4);
    const watched = [_]Address{ sender, coinbase, contract, delegated, empty, funded, fresh, identity };
    const calldata: [100]u8 = @splat(0xff);
    const keys = [_]u256{7};
    const list = [_]AccessListEntry{.{ .address = funded, .storage_keys = &keys }};
    const dynamic = Fee{ .dynamic = .{ .max_fee_per_gas = 200, .max_priority_fee_per_gas = 3 } };
    const base_only = Fee{ .dynamic = .{ .max_fee_per_gas = 100, .max_priority_fee_per_gas = 0 } };
    const Case = struct {
        to: Address,
        value: u256 = 0,
        input: []const u8 = &.{},
        kind: TxKind = .eip1559,
        fee: Fee = dynamic,
        access_list: []const AccessListEntry = &.{},
        gas_limit: u64 = 60_000,
        fast: bool = true,
        gas_used: u64 = 21_000,
        to_exists: bool = true,
    };
    const cases = [_]Case{
        .{ .to = fresh, .value = 12_345 },
        .{ .to = funded, .value = 1 },
        .{ .to = sender, .value = 777 },
        .{ .to = sender },
        // EIP-161: a zero-value transfer creates no account and deletes a touched empty one.
        .{ .to = fresh, .to_exists = false },
        .{ .to = empty, .to_exists = false },
        .{ .to = empty, .value = 1 },
        .{ .to = coinbase, .value = 5 },
        .{ .to = coinbase, .to_exists = true },
        .{ .to = coinbase, .fee = base_only, .to_exists = false },
        // EIP-7623: 400 tokens cost 22,600 intrinsic gas and have a 25,000 floor.
        .{ .to = fresh, .value = 9, .input = &calldata, .gas_used = 25_000 },
        .{ .to = fresh, .value = 9, .input = &calldata, .gas_limit = 25_000, .gas_used = 25_000 },
        .{ .to = funded, .value = 2, .kind = .legacy, .fee = .{ .legacy = 150 } },
        .{
            .to = funded,
            .value = 2,
            .kind = .eip2930,
            .fee = .{ .legacy = 150 },
            .access_list = &list,
            .gas_used = 25_300,
        },
        .{ .to = fresh, .gas_limit = 21_000, .value = 3 },
        // Targets that run code or a precompile take the full path.
        .{ .to = contract, .value = 4, .fast = false, .gas_used = 43_106 },
        .{ .to = delegated, .value = 4, .fast = false, .gas_used = 43_106 },
        .{ .to = identity, .value = 4, .fast = false, .gas_used = 21_015 },
    };
    for (cases) |case| {
        var dbs: [2]Database = .{ Database.init(testing.allocator), Database.init(testing.allocator) };
        defer for (&dbs) |*db| db.deinit();
        for (&dbs) |*db| {
            try db.set_account(sender.bytes, .{
                .balance = 10_000_000_000_000_000_000,
                .nonce = 7,
                .code_hash = primitives.EMPTY_CODE_HASH,
                .storage_root = @splat(0),
            });
            // PUSH1 1 PUSH1 0 SSTORE STOP
            const code_hash = try db.set_code(&.{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 });
            try db.set_account(contract.bytes, .{
                .balance = 0,
                .nonce = 1,
                .code_hash = code_hash,
                .storage_root = @splat(0),
            });
            try db.set_delegation(delegated.bytes, contract.bytes);
            try db.set_account(empty.bytes, Account.zero());
            try db.set_account(funded.bytes, .{
                .balance = 5,
                .nonce = 0,
                .code_hash = primitives.EMPTY_CODE_HASH,
                .storage_root = @splat(0),
            });
        }
        const block = Block{
            .chain_id = 1,
            .number = 26_500_000,
            .timestamp = 1_765_000_000,
            .gas_limit = 36_000_000,
            .coinbase = coinbase,
            .base_fee = 100,
        };
        const tx = Transaction{
            .kind = case.kind,
            .sender = sender,
            .to = case.to,
            .nonce = 7,
            .gas_limit = case.gas_limit,
            .fee = case.fee,
            .value = case.value,
            .input = case.input,
            .access_list = case.access_list,
        };
        var fast = try Fast.init(testing.allocator, &dbs[0], block);
        defer fast.deinit();
        var full = try Full.init(testing.allocator, &dbs[1], block);
        defer full.deinit();
        var fast_receipt = try fast.execute(tx);
        defer fast_receipt.deinit(testing.allocator);
        var full_receipt = try full.execute(tx);
        defer full_receipt.deinit(testing.allocator);

        // Only the full path warms the sender.
        try testing.expectEqual(!case.fast, fast.vm.access_list.is_address_warm(sender));
        try testing.expect(full.vm.access_list.is_address_warm(sender));
        try testing.expect(fast_receipt.success);
        try testing.expectEqual(case.gas_used, fast_receipt.gas_used);
        try testing.expectEqualDeep(full_receipt, fast_receipt);
        for (watched) |address| {
            try testing.expectEqualDeep(try dbs[1].get_account(address.bytes), try dbs[0].get_account(address.bytes));
            try testing.expectEqual(
                try dbs[1].get_storage(address.bytes, 0),
                try dbs[0].get_storage(address.bytes, 0),
            );
        }
        try testing.expectEqual(case.to_exists, (try dbs[0].get_account(case.to.bytes)) != null);
        try testing.expectEqual(@as(u64, 8), try dbs[0].get_nonce(sender.bytes));
        try testing.expectEqual(@as(usize, 0), dbs[0].snapshot_depth());
    }
}

test "ChainHost plain transfer settles exact wei and keeps later transactions isolated" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const sender = Address.fromU256(0x1111);
    const receiver = Address.fromU256(0x2222);
    const coinbase = Address.fromU256(0x9999);
    const funded: u256 = 1_000_000_000_000_000;
    try db.set_account(sender.bytes, .{
        .balance = funded,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    // PUSH0 PUSH0 LOG0 STOP
    const code_hash = try db.set_code(&.{ 0x5f, 0x5f, 0xa0, 0x00 });
    const logger = Address.fromU256(0x1066);
    try db.set_account(logger.bytes, .{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @splat(0) });
    const Host = ChainHost(evm.chains.registry.ETHEREUM_SPEC, .optimized);
    var host = try Host.init(testing.allocator, &db, .{
        .chain_id = 1,
        .number = 26_500_000,
        .timestamp = 1_765_000_000,
        .gas_limit = 36_000_000,
        .coinbase = coinbase,
        .base_fee = 100,
    });
    defer host.deinit();
    const fee = Fee{ .dynamic = .{ .max_fee_per_gas = 200, .max_priority_fee_per_gas = 3 } };

    var logged = try host.execute(.{ .sender = sender, .to = logger, .nonce = 0, .gas_limit = 60_000, .fee = fee });
    defer logged.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), host.vm.logs.items.len);

    var receipt = try host.execute(.{
        .sender = sender,
        .to = receiver,
        .nonce = 1,
        .gas_limit = 50_000,
        .fee = fee,
        .value = 1_000,
    });
    defer receipt.deinit(testing.allocator);
    // The transfer leaves none of the earlier transaction's logs behind.
    try testing.expectEqual(@as(usize, 0), host.vm.logs.items.len);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    try testing.expectEqual(@as(u256, 103), receipt.effective_gas_price);
    try testing.expectEqual(@as(u256, 2_100_000), receipt.base_fee_paid);
    try testing.expectEqual(@as(u256, 63_000), receipt.priority_fee_paid);
    try testing.expectEqual(@as(u256, 1_000), try db.get_balance(receiver.bytes));
    const spent = @as(u256, logged.gas_used + 21_000) * 103 + 1_000;
    try testing.expectEqual(funded - spent, try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(u256, logged.gas_used + 21_000) * 3, try db.get_balance(coinbase.bytes));

    // A rejected transfer changes nothing.
    try testing.expectError(error.InsufficientBalance, host.execute(.{
        .sender = sender,
        .to = receiver,
        .nonce = 2,
        .gas_limit = 21_000,
        .fee = fee,
        .value = funded,
    }));
    try testing.expectEqual(funded - spent, try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(u64, 2), try db.get_nonce(sender.bytes));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "ChainHost prunes pre-existing empty coinbase on zero-tip tx and clears vm state on revertAfterFrame" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const sender = Address.fromU256(0x1111);
    const receiver = Address.fromU256(0x2222);
    const coinbase = Address.fromU256(0x9999);
    const empty_victim = Address.fromU256(0xEE01);
    try db.set_account(sender.bytes, .{
        .balance = 1_000_000_000_000,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    // Pre-existing empty coinbase must be pruned by EIP-161 on a 0-tip tx.
    try db.set_account(coinbase.bytes, Account.zero());
    const Host = ChainHost(evm.chains.registry.ETHEREUM_SPEC, .optimized);
    var host = try Host.init(testing.allocator, &db, .{
        .chain_id = 1,
        .number = 26_500_000,
        .timestamp = 1_765_000_000,
        .gas_limit = 36_000_000,
        .coinbase = coinbase,
        .base_fee = 100,
    });
    defer host.deinit();
    var r = try host.execute(.{
        .kind = .eip1559,
        .sender = sender,
        .to = receiver,
        .nonce = 0,
        .gas_limit = 21_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 100, .max_priority_fee_per_gas = 0 } },
        .value = 1,
    });
    defer r.deinit(testing.allocator);
    try testing.expect(r.success);
    try testing.expect((try db.get_account(coinbase.bytes)) == null);

    // revertAfterFrame must roll back vm.consensus_touched and vm.logs so reverted touches do not prune empty accounts.
    try db.set_account(empty_victim.bytes, Account.zero());
    // Call empty_victim with 0 value (touches it), emit LOG0, STOP.
    const logger = Address.fromU256(0x1067);
    const code = [_]u8{
        0x5f, 0x5f, 0x5f, 0x5f, 0x5f, // ret/arg/value = 0
        0x61, 0xEE, 0x01, // addr = empty_victim
        0x5a, 0xf1, 0x50, // GAS CALL POP
        0x5f, 0x5f, 0xa0, // LOG0
        0x00,
    };
    try db.set_account(logger.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(&code),
        .storage_root = @splat(0),
    });
    const RevertHook = struct {
        pub fn revertAfterFrame(_: anytype, _: Transaction, _: ValidatedTx) !bool {
            return true;
        }
    };
    const HookHost = ChainHostWith(evm.chains.registry.ETHEREUM_SPEC, .optimized, RevertHook);
    var hook_host = try HookHost.init(testing.allocator, &db, .{
        .chain_id = 1,
        .number = 26_500_000,
        .timestamp = 1_765_000_000,
        .gas_limit = 36_000_000,
        .coinbase = coinbase,
        .base_fee = 100,
    });
    defer hook_host.deinit();
    var r2 = try hook_host.execute(.{
        .kind = .eip1559,
        .sender = sender,
        .to = logger,
        .nonce = 1,
        .gas_limit = 100_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 100, .max_priority_fee_per_gas = 0 } },
    });
    defer r2.deinit(testing.allocator);
    try testing.expect(!r2.success);
    try testing.expectEqual(@as(usize, 0), hook_host.vm.logs.items.len);
    // empty_victim was only touched inside the reverted frame so it must survive pruning!
    try testing.expect((try db.get_account(empty_victim.bytes)) != null);
}

test "ChainHost validates and bills blobs at the current VM block extension price" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const sender = Address.fromU256(0x1111);
    var funded = Account.zero();
    funded.balance = std.math.maxInt(u256);
    try db.set_account(sender.bytes, funded);
    const Host = ChainHost(evm.chains.registry.ETHEREUM_SPEC, .portable);
    // Validation only reads the VM's block info. The C ABI test runs both full transaction paths.
    var host: Host = undefined;
    host.database = &db;
    host.list_gas = null;
    host.block = .{
        .chain_id = 1,
        .number = 26_500_000,
        .timestamp = 1_765_000_000,
        .gas_limit = 36_000_000,
        .coinbase = Address.fromU256(0x9999),
        .base_fee = 1,
    };
    var hashes: [1][32]u8 = @splat(@splat(0));
    hashes[0][0] = 1;
    var tx = Transaction{
        .kind = .eip4844,
        .sender = sender,
        .to = Address.fromU256(0x2222),
        .gas_limit = 50_000,
        .nonce = 0,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 1, .max_priority_fee_per_gas = 0 } },
        .blob_hashes = &hashes,
    };
    var random = std.Random.DefaultPrng.init(4844);
    for (0..32) |_| {
        var info = makeBlockInfo(Host.Spec, host.block);
        const price: u256 = @as(u256, random.random().int(u32)) + 1;
        info.blob_base_fee = price;
        host.vm.setBlockInfo(info);
        tx.max_fee_per_blob_gas = price - 1;
        try testing.expectError(error.MaxFeePerBlobGasTooLow, host.validateTx(tx));
        tx.max_fee_per_blob_gas = price;
        const valid = try host.validateTx(tx);
        try testing.expectEqual(price * 131_072, valid.blob_fee);
        try testing.expectEqual(price * 131_072 + 50_000, valid.upfront_fee);
    }
}

test "Opcode 0x44 block context keeps randomness on Ethereum and difficulty on BSC" {
    const eth = comptime evm.chains.registry.specFor(.ethereum);
    const bsc = comptime evm.chains.registry.specFor(.bsc);
    var prng = std.Random.DefaultPrng.init(0x44);
    for (0..256) |_| {
        var block = Block{
            .chain_id = 1,
            .number = 1,
            .timestamp = 1,
            .gas_limit = 30_000_000,
            .coinbase = Address.fromU256(0x9999),
            .base_fee = 0,
            .difficulty = prng.random().int(u256),
        };
        prng.random().bytes(&block.prev_randao);
        const beacon = makeBlockInfo(eth, block);
        try testing.expectEqual(block.difficulty, beacon.difficulty);
        try testing.expectEqualSlices(u8, &block.prev_randao, &beacon.prev_randao);
        const parlia = makeBlockInfo(bsc, block);
        try testing.expectEqual(block.difficulty, parlia.difficulty);
        try testing.expectEqual(block.difficulty, std.mem.readInt(u256, &parlia.prev_randao, .big));
    }
}
