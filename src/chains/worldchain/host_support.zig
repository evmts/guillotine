//! Receipt types and frame execution shared by `WorldChainHost` (`host.zig`).
//!
//! `Frame(Host)` is one transaction's EVM execution over the host's persistent `Evm`:
//! intrinsic gas, EIP-3607 sender check, nonce, EIP-2929 warm set, EIP-7702
//! authorizations, the call or create frame, EIP-3529 refunds and the EIP-7623 floor.
//! It moves no gas money; `evm.layer2.executor.execute` debits and settles fees.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const tx_types = @import("../tx_types.zig");

const executor = evm.layer2.executor;
const deposits = evm.layer2.optimism.deposit;

pub const Block = tx_types.Block;
pub const Transaction = executor.Transaction;
pub const Outcome = deposits.Outcome;
pub const Address = primitives.Address;
pub const Account = evm.Account;

/// Outcome and exact fee breakdown of one World Chain transaction.
pub const WorldChainReceipt = struct {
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

    pub fn deinit(self: *WorldChainReceipt, allocator: std.mem.Allocator) void {
        if (self.output.len > 0) allocator.free(self.output);
        self.output = &.{};
    }
};

/// A transaction the builder included, with its PBH standing.
pub const Inclusion = struct {
    receipt: WorldChainReceipt,
    /// True when the transaction was a valid PBH bundle and used verified blockspace.
    is_pbh: bool,
    /// PBH payloads (one per UserOp) whose nullifier hashes the block must spend.
    payload_count: usize,
};

/// Fields of the `spendNullifierHashes` transaction that closes a block with PBH
/// transactions (`spend_nullifiers_tx`): type 2, both fee fields at the base fee.
pub const SpendCall = struct {
    to: Address,
    gas_limit: u64,
    max_fee_per_gas: u256,
    max_priority_fee_per_gas: u256,
    input: []const u8,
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
pub fn listIntrinsicGas(tx: Transaction) u128 {
    var gas: u128 = 0;
    for (tx.access_list) |entry| {
        gas +|= executor.ACCESS_LIST_ADDRESS_COST;
        gas +|= @as(u128, executor.ACCESS_LIST_STORAGE_KEY_COST) *| entry.storage_keys.len;
    }
    gas +|= @as(u128, executor.AUTHORIZATION_COST) *| tx.authorization_list.len;
    return gas;
}

pub fn makeBlockInfo(block: Block) evm.BlockInfo {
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

/// Frame execution for a host type exposing `Config`, `Spec`, `Evm`, `Finalization`,
/// and the fields `allocator`, `database`, `block`, `vm`, `frame_output`, `frame_created`.
pub fn Frame(comptime Host: type) type {
    return struct {
        /// Intrinsic gas and EIP-7623 floor, or null for a deposit that fails validation
        /// (a failed deposit on every spec). An invalid user transaction is an error.
        fn validateFrame(tx: Transaction, origin: Account) !?FrameGas {
            const is_create = !tx.is_call;
            const eips = Host.Config.eips;
            const tokens = eips.tokens_in_calldata(tx.input);
            const calldata_gas = eips.calldata_gas_cost(tokens, is_create, tx.input.len);
            const intrinsic_wide = @as(u128, eips.intrinsic_gas_cost(is_create)) + calldata_gas +| listIntrinsicGas(tx);
            const floor = eips.floor_gas_cost(tokens);
            const below_intrinsic = tx.gas_limit < intrinsic_wide or tx.gas_limit < floor;
            // EIP-3860: every World Chain spec is past Canyon (Shanghai).
            const initcode_too_large = is_create and tx.input.len > Host.Spec.max_initcode_size;
            if (tx.deposit != null) {
                if (below_intrinsic or initcode_too_large or tx.value > origin.balance) return null;
            } else {
                if (below_intrinsic) return error.IntrinsicGasTooLow;
                if (initcode_too_large) return error.CreateInitCodeSizeLimit;
            }
            return .{ .intrinsic = @intCast(intrinsic_wide), .floor = floor };
        }

        /// EIP-3607: a sender with code cannot originate, except an EIP-7702 delegated EOA.
        fn checkSenderCode(self: *Host, origin: Account) !void {
            if (!hasNonEmptyCode(origin)) return;
            if (comptime !Host.Spec.hardfork.isAtLeast(.PRAGUE)) return error.SenderHasCode;
            const code = try self.database.get_code(origin.code_hash);
            _ = evm.AuthorizationProcessor.parseDelegationDesignator(code) catch return error.SenderHasCode;
        }

        fn applyAuthorizations(self: *Host, list: []const executor.Authorization) !u64 {
            // The intrinsic gas check already paid for the list.
            var unmetered: i64 = std.math.maxInt(i64);
            var processor = evm.AuthorizationProcessor{
                .db = self.database,
                .chain_id = self.block.chain_id,
                .gas_remaining = &unmetered,
                .eips = Host.Config.eips,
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
        fn warmAccess(self: *Host, tx: Transaction) !void {
            const coinbase = self.block.coinbase;
            try Host.Config.eips.pre_warm_transaction_addresses(&self.vm.access_list, tx.sender, tx.to, coinbase);
            const last = comptime evm.precompiles.lastContiguousPrecompile(Host.Spec.hardfork);
            var index: u16 = 0x01;
            while (index <= last) : (index += 1) {
                const addr = Address.fromU256(index);
                if (Host.Evm.isBuiltinPrecompileActive(addr)) {
                    try self.vm.access_list.pre_warm_addresses(&[_]Address{addr});
                }
            }
            inline for (Host.Config.precompile_overrides) |override| {
                try self.vm.access_list.pre_warm_addresses(&[_]Address{override.address});
            }
            for (tx.access_list) |entry| {
                try self.vm.access_list.pre_warm_addresses(&[_]Address{entry.address});
                for (entry.storage_keys) |key| _ = try self.vm.access_list.access_storage_slot(entry.address, key);
            }
        }

        fn runCall(self: *Host, tx: Transaction, gas: u64) !FrameOutcome {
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
        pub fn execute(self: *Host, tx: Transaction, effects: *Host.Finalization) !executor.Result {
            const is_deposit = tx.deposit != null;
            const price = try executor.gasPrice(tx);
            if (tx.base_fee != self.block.base_fee) return error.BaseFeeMismatch;
            if (tx.gas_limit > self.block.gas_limit) return error.GasLimitExceedsBlockLimit;
            if (tx.is_call != (tx.to != null)) return error.CallTargetMismatch;
            if (tx.authorization_list.len != 0 and (comptime !Host.Spec.hardfork.isAtLeast(.PRAGUE))) {
                return error.AuthorizationListUnsupported;
            }
            var origin = (try self.database.get_account(tx.sender.bytes)) orelse Account.zero();
            const gas = (try validateFrame(tx, origin)) orelse {
                return .{ .outcome = .halt, .gas_used = tx.gas_limit, .invalid = true };
            };
            if (!is_deposit) try checkSenderCode(self, origin);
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
            try warmAccess(self, tx);
            const auth_refund: u64 = if (tx.authorization_list.len != 0)
                try applyAuthorizations(self, tx.authorization_list)
            else
                0;
            try self.vm.warmDelegatedTarget(tx.to);

            const frame = try runCall(self, tx, tx.gas_limit - gas.intrinsic);
            effects.succeeded = frame.success;
            try self.vm.touchForPruning(self.block.coinbase);
            // EIP-3529 cap on the whole transaction's gas. The authorization refund counts
            // whatever the outcome; execution refunds only on success.
            const used_before_refund = tx.gas_limit - frame.gas_left;
            const refund_counter = auth_refund +| (if (frame.success) self.vm.gas_refund_counter else 0);
            const refund = Host.Config.eips.eip_3529_gas_refund_cap(used_before_refund, refund_counter);
            const outcome: Outcome = if (frame.success) .success else if (frame.reverted) .revert else .halt;
            return .{ .outcome = outcome, .gas_used = @max(used_before_refund - refund, gas.floor) };
        }
    };
}

const testing = std.testing;

test "listIntrinsicGas charges every access list entry and authorization" {
    try testing.expectEqual(@as(u128, 0), listIntrinsicGas(.{
        .sender = Address.fromU256(1),
        .envelope = &.{0x02},
        .gas_limit = 0,
        .base_fee = 0,
    }));
    try testing.expectEqual(@as(u128, 2 * 2_400 + 3 * 1_900), listIntrinsicGas(.{
        .sender = Address.fromU256(1),
        .envelope = &.{0x01},
        .gas_limit = 0,
        .base_fee = 0,
        .access_list = &.{
            .{ .address = Address.fromU256(2), .storage_keys = &.{ 1, 2 } },
            .{ .address = Address.fromU256(2), .storage_keys = &.{1} },
        },
    }));
}

test "WorldChainReceipt.deinit frees the output once" {
    var receipt = WorldChainReceipt{
        .success = true,
        .outcome = .success,
        .gas_used = 21_000,
        .effective_gas_price = 1,
        .base_fee_paid = 0,
        .priority_fee_paid = 0,
        .l1_fee_paid = 0,
        .operator_fee_paid = 0,
        .output = try testing.allocator.dupe(u8, "ok"),
    };
    receipt.deinit(testing.allocator);
    receipt.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), receipt.output.len);
    const info = makeBlockInfo(.{
        .chain_id = 480,
        .number = 9,
        .timestamp = 1_777_593_601,
        .gas_limit = 100_000_000,
        .coinbase = Address.fromU256(0x4200000000000000000000000000000000000011),
        .base_fee = 500_000,
        .blob_base_fee = 1,
    });
    try testing.expectEqual(@as(u64, 480), info.chain_id);
    try testing.expectEqual(@as(u256, 1), info.blob_base_fee);
    try testing.expect(!hasNonEmptyCode(Account.zero()));
}
