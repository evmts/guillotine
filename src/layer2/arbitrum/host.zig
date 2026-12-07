//! Arbitrum execution host backed by Guillotine's EVM, `Database` and `ArbOsState`.
//!
//! Module layout: this file belongs to the `layer2-evm-host-tests` artifact (imported
//! only by ../evm_host.zig). It reaches the Arbitrum library through `evm.layer2`,
//! never by importing sibling files, because the `evm` module owns them.
//!
//! | Transaction                | Handling (Nitro `TxProcessor`)                              |
//! |----------------------------|-------------------------------------------------------------|
//! | signed user (`arb_type`    | pays `base_fee * gas`; the tip is dropped; poster gas is    |
//! | null)                      | taken from the gas limit; fees go to the network fee        |
//! |                            | account and the L1 pricer funds pool                        |
//! | deposit 0x64               | mint to the sender, transfer to `to`; no EVM, no gas        |
//! | unsigned 0x65, contract    | EVM call from an aliased L1 sender; no poster fee           |
//! | 0x66                       |                                                             |
//! | submit retryable 0x69      | mint, submission fee, escrow, ticket, optional auto-redeem  |
//! | retry 0x68                 | escrow to sender, EVM call, ticket deleted on success       |
//! | internal 0x6a              | `startBlock`: block numbers, time, L2 pricing model         |
//!
//! ArbOS precompiles are installed via `Evm.setStatefulPrecompileDispatcher` with
//! call-frame snapshot/commit/revert hooks (`on_snapshot`, `on_commit`, `on_revert`),
//! giving every ArbOS precompile exact caller, value, static flag, and atomic subcall
//! rollback at every EVM call depth.
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const frames = @import("host_frame.zig");

const arb = evm.layer2.arbitrum;
const chain_config = arb.chain_config;
const gas_model = arb.gas_model;
const ops = arb.precompiles_ops;
const ArbOsState = arb.ArbOsState;
const ScheduledRedeem = arb.arbos_state.ScheduledRedeem;
const Address = primitives.Address;
const Database = evm.Database;
const Account = evm.Account;

/// Bound on retries run after one transaction.
const MAX_SCHEDULED_REDEEMS: usize = 1024;
const START_BLOCK = arb.abi.selector("startBlock(uint256,uint64,uint64,uint64)");

pub const Outcome = frames.Outcome;

pub const Transaction = struct {
    /// Null for a signed user transaction (legacy, EIP-2930, EIP-1559).
    arb_type: ?arb.ArbTxType = null,
    sender: Address,
    /// Call target, deposit recipient or retryable destination; null creates.
    to: ?Address = null,
    value: u256 = 0,
    input: []const u8 = &.{},
    gas_limit: u64 = 0,
    max_fee_per_gas: u256 = 0,
    nonce: u64 = 0,
    /// Signed transaction bytes, priced for the L1 poster. User transactions only.
    envelope: []const u8 = &.{},
    /// Retryable ticket (0x69 submission, 0x68 retry).
    ticket_id: [32]u8 = @as([32]u8, @splat(0)),
    /// 0x69: wei minted to the sender on L2.
    deposit_value: u256 = 0,
    /// 0x69: most the sender pays for the submission.
    max_submission_fee: u256 = 0,
    /// 0x69: may cancel the ticket; defaults to the sender.
    beneficiary: ?Address = null,
    /// 0x69 and 0x68: receives fee refunds; defaults to the sender.
    refund_to: ?Address = null,
    /// Optional EIP-2930 access list and EIP-7702 authorization list (user transactions).
    is_eip2930: bool = false,
    is_eip7702: bool = false,
    access_list: []const evm.AccessListEntry = &.{},
    authorization_list: []const evm.Authorization = &.{},
};

pub const Result = struct {
    outcome: Outcome,
    /// Total gas charged, poster gas included.
    gas_used: u64 = 0,
    poster_gas: u64 = 0,
    /// Retries run after this transaction, and how many succeeded.
    retries: u32 = 0,
    retries_succeeded: u32 = 0,
};

pub const Log = struct { address: Address, topics: []const u256, data: []const u8 };

pub const Host = struct {
    allocator: std.mem.Allocator,
    database: *Database,
    arbos: *ArbOsState,
    /// Logs of the last `execute` call (its retries included), owned by the host.
    logs: std.ArrayList(Log) = .empty,
    /// The EVM, created by the first message call and reused by later ones.
    vm: frames.VmSlot = .{},
    /// Borrowed from the EVM until the next execution.
    frame_output: []const u8 = &.{},
    frame_created: ?Address = null,
    /// Run a plain value transfer to a codeless account without an EVM frame. Both
    /// settings give the same state and gas; tests turn it off to prove that.
    plain_transfers: bool = true,

    const Job = union(enum) { tx: Transaction, redeem: ScheduledRedeem };

    pub fn init(allocator: std.mem.Allocator, database: *Database, arbos: *ArbOsState) Host {
        return .{ .allocator = allocator, .database = database, .arbos = arbos };
    }

    pub fn deinit(self: *Host) void {
        self.clearLogs();
        self.logs.deinit(self.allocator);
        self.vm.deinit(self.allocator);
    }

    fn clearLogs(self: *Host) void {
        for (self.logs.items) |log| {
            self.allocator.free(log.topics);
            self.allocator.free(log.data);
        }
        self.logs.clearRetainingCapacity();
    }

    pub fn appendLog(self: *Host, address: Address, topics: []const u256, data: []const u8) !void {
        const topics_copy = try self.allocator.dupe(u256, topics);
        errdefer self.allocator.free(topics_copy);
        const data_copy = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(data_copy);
        try self.logs.append(self.allocator, .{ .address = address, .topics = topics_copy, .data = data_copy });
    }

    /// Execute one transaction, then every retry it scheduled, as one atomic unit.
    /// Any fatal error rolls back `database`, `arbos`, and `logs` to pre-transaction state.
    pub fn execute(self: *Host, tx: Transaction) !Result {
        self.frame_output = &.{};
        self.frame_created = null;
        self.clearLogs();
        const outer_depth = self.database.snapshot_depth();
        const outer_arbos = try self.arbos.snapshot();
        errdefer self.arbos.rollback(outer_arbos);
        const outer_db = try self.database.create_snapshot();
        errdefer self.database.revert_to_depth(outer_depth);
        errdefer self.clearLogs();

        var result = try self.atomic(.{ .tx = tx });
        while (try self.arbos.popScheduledRedeem()) |redeem| {
            if (result.retries >= MAX_SCHEDULED_REDEEMS) {
                return error.TooManyScheduledRedeems;
            }
            const retried = self.atomic(.{ .redeem = redeem }) catch |err| switch (err) {
                // A ticket redeemed or cancelled by an earlier retry is a no-op.
                error.NoTicketWithID => continue,
                else => return err,
            };
            result.retries += 1;
            if (retried.outcome == .success) result.retries_succeeded += 1;
        }
        try self.database.commit_snapshot(outer_db);
        self.arbos.commit(outer_arbos);
        evm.invariant.assert(
            self.arbos.scheduled_redeems.items.len == 0,
            "Arbitrum Host.execute: scheduled_redeems not drained",
        );
        evm.invariant.assert(
            result.retries_succeeded <= result.retries,
            "Arbitrum Host.execute: retries_succeeded exceeds retries",
        );
        return result;
    }

    fn atomic(self: *Host, job: Job) !Result {
        const depth = self.database.snapshot_depth();
        const arbos_mark = try self.arbos.snapshot();
        errdefer self.arbos.rollback(arbos_mark);
        const snapshot = try self.database.create_snapshot();
        errdefer self.database.revert_to_depth(depth);
        const logs = self.logs.items.len;
        errdefer self.dropLogsFrom(logs);
        const result = switch (job) {
            .tx => |tx| try self.dispatch(tx),
            .redeem => |redeem| try self.retry(redeem.ticket_id, redeem.gas, redeem.refund_to),
        };
        try self.arbos.recordScalarUndo();
        self.arbos.stats.num_transactions +|= 1;
        self.arbos.stats.total_gas_spent +|= result.gas_used;
        try self.database.commit_snapshot(snapshot);
        self.arbos.commit(arbos_mark);
        evm.invariant.assert(
            self.database.snapshot_depth() == depth,
            "Arbitrum Host.atomic: database snapshot depth imbalanced after commit",
        );
        evm.invariant.assert(
            self.arbos.snapshot_marks.items.len == arbos_mark,
            "Arbitrum Host.atomic: arbos snapshot marks imbalanced after commit",
        );
        return result;
    }

    fn dropLogsFrom(self: *Host, len: usize) void {
        evm.invariant.assert(len <= self.logs.items.len, "Arbitrum Host.dropLogsFrom: len exceeds logs.items.len");
        for (self.logs.items[len..]) |log| {
            self.allocator.free(log.topics);
            self.allocator.free(log.data);
        }
        self.logs.shrinkRetainingCapacity(len);
    }

    fn dispatch(self: *Host, tx: Transaction) !Result {
        const kind = tx.arb_type orelse return self.message(tx, true, true, false);
        return switch (kind) {
            .deposit => self.deposit(tx),
            .unsigned => self.message(tx, false, true, true),
            .contract => self.message(tx, false, false, true),
            .submit_retryable => self.submitRetryable(tx),
            .retry => self.retry(tx.ticket_id, tx.gas_limit, tx.refund_to orelse tx.sender),
            .internal => self.internal(tx),
        };
    }

    pub fn account(self: *Host, address: Address) !Account {
        return (try self.database.get_account(address.bytes)) orelse Account.zero();
    }

    fn mint(self: *Host, address: Address, amount: u256) !void {
        if (amount == 0) return;
        var target = try self.account(address);
        target.balance = std.math.add(u256, target.balance, amount) catch return error.BalanceOverflow;
        try self.database.set_account(address.bytes, target);
    }

    /// Move `amount` wei. False, with nothing moved, when `from` cannot pay.
    fn transfer(self: *Host, from: Address, to: Address, amount: u256) !bool {
        var source = try self.account(from);
        if (source.balance < amount) return false;
        if (amount == 0 or from.equals(to)) return true;
        source.balance -= amount;
        try self.database.set_account(from.bytes, source);
        try self.mint(to, amount);
        return true;
    }

    /// A message call or creation that buys gas at the L2 base fee (Nitro drops the tip).
    fn message(self: *Host, tx: Transaction, poster: bool, check_nonce: bool, aliased: bool) !Result {
        const arbos = self.arbos;
        const price = @max(arbos.l2_base_fee, arbos.min_l2_base_fee);
        if (tx.max_fee_per_gas < price) return error.GasPriceBelowBaseFee;
        var sender = try self.account(tx.sender);
        if (check_nonce) {
            if (tx.nonce > sender.nonce) return error.NonceTooHigh;
            if (tx.nonce < sender.nonce) return error.NonceTooLow;
        }
        const reserved = @as(u512, tx.gas_limit) * tx.max_fee_per_gas + tx.value;
        if (reserved > sender.balance) return error.InsufficientBalance;
        // Fits: price <= max_fee_per_gas, so the product is at most `reserved`.
        sender.balance -= @intCast(@as(u512, tx.gas_limit) * price);
        try self.database.set_account(tx.sender.bytes, sender);

        const poster_cost = if (poster) try gas_model.calculateL1PosterFeeWei(arbos, tx.envelope) else 0;
        const poster_gas = gas_model.l1PosterGas(poster_cost, price);
        arbos.current_tx_l1_gas_fees = price *| poster_gas;
        arbos.tx_caller_aliased = aliased;
        arbos.current_tx_donated_retry_gas = 0;
        defer {
            arbos.current_tx_l1_gas_fees = 0;
            arbos.tx_caller_aliased = false;
            arbos.current_tx_donated_retry_gas = 0;
        }
        const frame = try frames.run(self, .{
            .sender = tx.sender,
            .to = tx.to,
            .value = tx.value,
            .input = tx.input,
            .gas_limit = tx.gas_limit,
            .poster_gas = poster_gas,
            .price = price,
            .check_sender_eoa = tx.arb_type == null,
            .is_eip2930 = tx.is_eip2930,
            .is_eip7702 = tx.is_eip7702,
            .access_list = tx.access_list,
            .authorization_list = tx.authorization_list,
        });
        // Poster gas is not refundable (Nitro `NonrefundableGas`); EIP-7623 floor
        // applies AFTER EIP-3529 refunds.
        const settled = try gas_model.settleWithFloor(
            tx.gas_limit,
            poster_gas,
            frame.gas_used,
            frame.refund_counter,
            frame.floor_gas,
            price,
            price,
        );
        try self.mint(tx.sender, settled.caller_refund);
        try self.mint(arbos.network_fee_account, settled.l2_base_fee_paid + settled.l2_surplus_fee_paid);
        try self.mint(chain_config.L1_PRICER_FUNDS_POOL_ADDRESS, settled.l1_poster_fee);
        // Defer EIP-161 empty-account pruning until after all fee refunds/credits settle.
        try frames.pruneTouchedEmpty(self);
        // Donated retry gas is counted in the retry itself, not double-counted in gas_backlog.
        try arbos.recordScalarUndo();
        const donated = if (frame.outcome == .success) arbos.current_tx_donated_retry_gas else 0;
        gas_model.addGasUsed(arbos, settled.l2_execution_gas -| donated);
        evm.invariant.assert(
            settled.total_gas_used <= tx.gas_limit,
            "Arbitrum Host.message: total_gas_used exceeds gas_limit",
        );
        return .{ .outcome = frame.outcome, .gas_used = settled.total_gas_used, .poster_gas = poster_gas };
    }

    /// 0x64: mint `value` to the sender and transfer it to `to`.
    fn deposit(self: *Host, tx: Transaction) !Result {
        const to = tx.to orelse return error.DepositWithoutRecipient;
        try self.mint(tx.sender, tx.value);
        if (!try self.transfer(tx.sender, to, tx.value)) return error.DepositTransferFailed;
        return .{ .outcome = .success };
    }

    /// 0x69: create a retryable ticket. A submission the sender cannot fund halts and
    /// keeps the minted deposit, like Nitro.
    fn submitRetryable(self: *Host, tx: Transaction) !Result {
        const arbos = self.arbos;
        const refund_to = tx.refund_to orelse tx.sender;
        try self.mint(tx.sender, tx.deposit_value);
        const fee = try arb.transactions.retryableSubmissionFee(tx.input.len, arbos.l1_base_fee_estimate);
        if (tx.max_submission_fee < fee) return .{ .outcome = .halt };
        const needed = std.math.add(u256, tx.max_submission_fee, tx.value) catch return .{ .outcome = .halt };
        if ((try self.account(tx.sender)).balance < needed) return .{ .outcome = .halt };

        const escrow = chain_config.retryableEscrowAddress(tx.ticket_id);
        const paid = try self.transfer(tx.sender, arbos.network_fee_account, fee) and
            try self.transfer(tx.sender, refund_to, tx.max_submission_fee - fee) and
            try self.transfer(tx.sender, escrow, tx.value);
        if (!paid) return error.RetryableFundingFailed;
        _ = try arbos.submitRetryable(
            tx.ticket_id,
            tx.sender,
            tx.to,
            tx.value,
            tx.input,
            tx.beneficiary orelse tx.sender,
        );
        const id_word = arb.abi.bytes32ToU256(tx.ticket_id);
        try self.appendLog(chain_config.ARB_RETRYABLE_TX_ADDRESS, &.{ ops.TOPIC_TICKET_CREATED, id_word }, &.{});

        // Auto-redeem when the sender can prepay the retry's gas at the effective base fee floor.
        const price = @max(arbos.l2_base_fee, arbos.min_l2_base_fee);
        const gas_cost = @as(u512, tx.gas_limit) * price;
        const affordable = gas_cost <= (try self.account(tx.sender)).balance;
        if (tx.gas_limit < gas_model.TX_BASE_GAS or tx.max_fee_per_gas < price or !affordable) {
            return .{ .outcome = .success };
        }
        if (!try self.transfer(tx.sender, arbos.network_fee_account, @intCast(gas_cost))) {
            return error.RetryableFundingFailed;
        }
        const sequence = arbos.redeem_nonce;
        const retry_hash = try arbos.redeemRetryable(tx.ticket_id, tx.gas_limit, refund_to);
        var data: [128]u8 = undefined;
        const words = [_]u256{ tx.gas_limit, refund_to.toU256(), @intCast(gas_cost), tx.max_submission_fee - fee };
        for (words, 0..) |word, i| {
            arb.abi.writeWord(data[i * 32 ..][0..32], word);
        }
        const topics = [_]u256{ ops.TOPIC_REDEEM_SCHEDULED, id_word, arb.abi.bytes32ToU256(retry_hash), sequence };
        try self.appendLog(chain_config.ARB_RETRYABLE_TX_ADDRESS, &topics, &data);
        return .{ .outcome = .success, .gas_used = tx.gas_limit };
    }

    /// 0x68: run a ticket's call with prepaid gas. Success deletes the ticket; failure
    /// returns the call value to escrow. Unused gas is refunded from the network fee account.
    fn retry(self: *Host, ticket_id: [32]u8, gas: u64, refund_to: Address) !Result {
        const arbos = self.arbos;
        const ticket = arbos.getActiveTicket(ticket_id) orelse return error.NoTicketWithID;
        const from = ticket.from;
        const value = ticket.call_value;
        const escrow = chain_config.retryableEscrowAddress(ticket_id);
        if (!try self.transfer(escrow, from, value)) return error.RetryableEscrowUnderfunded;

        const price = @max(arbos.l2_base_fee, arbos.min_l2_base_fee);
        arbos.current_redeemer = refund_to;
        defer arbos.current_redeemer = Address.fromU256(0);
        arbos.active_retry_ticket = ticket_id;
        defer arbos.active_retry_ticket = null;
        arbos.current_tx_l1_gas_fees = 0;
        arbos.tx_caller_aliased = true;
        defer arbos.tx_caller_aliased = false;
        const call = frames.FrameCall{
            .sender = from,
            .to = ticket.to,
            .value = value,
            .input = ticket.call_data,
            .gas_limit = gas,
            .price = price,
        };
        // A retry donated less than intrinsic gas cannot start: it fails and uses its gas.
        const frame = frames.run(self, call) catch |err| switch (err) {
            error.IntrinsicGasTooLow => frames.FrameResult{ .outcome = .halt, .gas_used = gas, .refund_counter = 0 },
            else => return err,
        };
        if (frame.outcome == .success) {
            try arbos.completeRetryable(ticket_id);
        } else if (!try self.transfer(from, escrow, value)) {
            return error.RetryableEscrowRestoreFailed;
        }
        const settled = try gas_model.settleWithFloor(gas, 0, frame.gas_used, frame.refund_counter, frame.floor_gas, price, price);
        const available = (try self.account(arbos.network_fee_account)).balance;
        if (!try self.transfer(arbos.network_fee_account, refund_to, @min(settled.caller_refund, available))) {
            return error.RetryableRefundFailed;
        }
        try frames.pruneTouchedEmpty(self);
        try arbos.recordScalarUndo();
        gas_model.addGasUsed(arbos, settled.l2_execution_gas);
        return .{ .outcome = frame.outcome, .gas_used = settled.total_gas_used };
    }

    /// 0x6a: ArbOS `startBlock(l1BaseFee, l1BlockNumber, l2BlockNumber, timePassed)`.
    fn internal(self: *Host, tx: Transaction) !Result {
        if (!tx.sender.equals(chain_config.ARBOS_ADDRESS)) return error.InternalTxNotFromArbOs;
        const selector = arb.abi.readSelector(tx.input) orelse return error.MalformedInternalTx;
        if (!std.mem.eql(u8, &selector, &START_BLOCK)) return error.UnsupportedInternalTx;
        const args = tx.input[4..];
        const l1_base_fee = arb.abi.readWord(args, 0) orelse return error.MalformedInternalTx;
        const l1_block = arb.abi.readU64(args, 1) orelse return error.MalformedInternalTx;
        const l2_block = arb.abi.readU64(args, 2) orelse return error.MalformedInternalTx;
        const time_passed = arb.abi.readU64(args, 3) orelse return error.MalformedInternalTx;
        const arbos = self.arbos;
        try arbos.recordScalarUndo();
        if (l1_base_fee > 0) arbos.l1_base_fee_estimate = l1_base_fee;
        if (l1_block > arbos.l1_block_number) arbos.l1_block_number = l1_block;
        arbos.l2_block_number = l2_block;
        arbos.timestamp +|= time_passed;
        gas_model.updatePricingModel(arbos, time_passed);
        return .{ .outcome = .success };
    }
};

comptime {
    _ = @import("host_test.zig");
}

const testing = std.testing;

test "Arbitrum user transfer pays base fee times gas, split between network and L1 pricer pool" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    var arbos = ArbOsState.init(testing.allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    arbos.network_fee_account = Address.fromU256(0xFEE);
    arbos.l1_base_fee_estimate = 30_000_000_000;
    var host = Host.init(testing.allocator, &db, &arbos);
    defer host.deinit();

    const sender = Address.fromU256(0xA11CE);
    const receiver = Address.fromU256(0xB0B);
    const funded: u256 = 1_000_000_000_000_000_000;
    try db.set_account(sender.bytes, .{
        .balance = funded,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
        .nonce = 4,
    });
    const envelope = [_]u8{0x02} ++ @as([100]u8, @splat(0x5a));
    const price = arbos.l2_base_fee;
    try testing.expectEqual(@as(u256, 100_000_000), price);
    const units = try gas_model.posterDataUnits(testing.allocator, &envelope, arbos.brotli_compression_level);
    const poster_gas: u64 = @intCast(@as(u256, units) * 30_000_000_000 / price);
    try testing.expect(poster_gas > 0);

    const tx = Transaction{
        .sender = sender,
        .to = receiver,
        .value = 12_345,
        .gas_limit = 21_000 + poster_gas + 5_000,
        // The tip above the base fee is dropped.
        .max_fee_per_gas = price * 3,
        .nonce = 4,
        .envelope = &envelope,
    };
    const result = try host.execute(tx);
    try testing.expectEqual(Outcome.success, result.outcome);
    try testing.expectEqual(poster_gas, result.poster_gas);
    try testing.expectEqual(21_000 + poster_gas, result.gas_used);
    try testing.expectEqual(funded - 12_345 - price * result.gas_used, try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(u256, 12_345), try db.get_balance(receiver.bytes));
    try testing.expectEqual(price * 21_000, try db.get_balance(arbos.network_fee_account.bytes));
    try testing.expectEqual(price * poster_gas, try db.get_balance(chain_config.L1_PRICER_FUNDS_POOL_ADDRESS.bytes));
    try testing.expectEqual(@as(u64, 5), try db.get_nonce(sender.bytes));
    try testing.expectEqual(@as(u64, 21_000), arbos.gas_backlog);
    try testing.expectEqual(@as(u64, 1), arbos.stats.num_transactions);

    // Rejections change nothing: wrong nonce, fee cap under the base fee, gas under poster gas.
    var bad = tx;
    try testing.expectError(error.NonceTooLow, host.execute(bad));
    bad.nonce = 5;
    bad.max_fee_per_gas = price - 1;
    try testing.expectError(error.GasPriceBelowBaseFee, host.execute(bad));
    bad.max_fee_per_gas = price;
    bad.gas_limit = 21_000 + poster_gas - 1;
    try testing.expectError(error.IntrinsicGasTooLow, host.execute(bad));
    try testing.expectEqual(funded - 12_345 - price * result.gas_used, try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(u64, 5), try db.get_nonce(sender.bytes));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "Arbitrum reused EVM and frameless transfers match a fresh EVM frame per transaction" {
    const Vm = evm.Evm(frames.evmConfig(arb.ArbitrumConfig.ARBITRUM_ONE.arbos_version));
    const sender = Address.fromU256(0xA11CE);
    const fresh = Address.fromU256(0xF4E5);
    const absent = Address.fromU256(0xAB5E);
    const empty = Address.fromU256(0xE0);
    const counter = Address.fromU256(0xC0DE);
    const reverter = Address.fromU256(0xDEAD);
    const fee_account = Address.fromU256(0xFEE);
    const arbsys = chain_config.ARBSYS_ADDRESS;
    const p256 = Address.fromU256(0x100);
    const identity = Address.fromU256(4);
    const pool = chain_config.L1_PRICER_FUNDS_POOL_ADDRESS;
    const watched = [_]Address{ sender, fresh, absent, empty, counter, reverter, fee_account, arbsys, p256, identity, pool };
    const envelope = [_]u8{0x02} ++ @as([100]u8, @splat(0x5a));
    const calldata: [100]u8 = @splat(0xff);
    const block_number = arb.precompiles_sys.SEL_ARB_BLOCK_NUMBER;
    const Step = struct { to: ?Address, value: u256 = 0, input: []const u8 = &.{}, frameless: bool = false };
    const steps = [_]Step{
        .{ .to = fresh, .value = 12_345, .frameless = true },
        .{ .to = counter },
        .{ .to = absent, .frameless = true },
        // A second call pays for cold storage again: no warm slot survives a transaction.
        .{ .to = counter },
        .{ .to = arbsys, .input = &block_number },
        .{ .to = arbsys, .value = 5 },
        .{ .to = reverter },
        .{ .to = sender, .value = 9, .frameless = true },
        .{ .to = sender, .frameless = true },
        .{ .to = empty, .frameless = true },
        .{ .to = fresh, .value = 1, .input = &calldata, .frameless = true },
        .{ .to = null, .input = &.{0x00} },
        .{ .to = counter, .value = 3 },
        .{ .to = p256, .value = 2 },
        .{ .to = identity, .value = 2 },
        .{ .to = fresh, .value = 7, .frameless = true },
    };

    // World 0 reuses one EVM and takes frameless transfers. World 1 reuses one EVM and
    // always runs a frame. World 2 builds a new host, so a new EVM, for every transaction.
    var dbs: [3]Database = undefined;
    for (&dbs) |*db| db.* = Database.init(testing.allocator);
    defer for (&dbs) |*db| db.deinit();
    var states: [3]ArbOsState = undefined;
    for (&states) |*state| state.* = ArbOsState.init(testing.allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer for (&states) |*state| state.deinit();
    for (&dbs, &states) |*db, *state| {
        state.network_fee_account = fee_account;
        state.l1_base_fee_estimate = 30_000_000_000;
        state.l2_block_number = 4_242;
        try db.set_account(sender.bytes, .{
            .balance = 1_000_000_000_000_000_000,
            .code_hash = @as([32]u8, @splat(0)),
            .storage_root = @as([32]u8, @splat(0)),
            .nonce = 0,
        });
        try db.set_account(empty.bytes, Account.zero());
        // SSTORE(0, SLOAD(0) + 1); LOG0(0, 0); STOP
        const counter_code = [_]u8{ 0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x60, 0x00, 0x55, 0x5f, 0x5f, 0xa0, 0x00 };
        try db.set_account(counter.bytes, .{
            .balance = 0,
            .code_hash = try db.set_code(&counter_code),
            .storage_root = @as([32]u8, @splat(0)),
            .nonce = 1,
        });
        // REVERT(0, 0)
        try db.set_account(reverter.bytes, .{
            .balance = 0,
            .code_hash = try db.set_code(&.{ 0x5f, 0x5f, 0xfd }),
            .storage_root = @as([32]u8, @splat(0)),
            .nonce = 1,
        });
    }
    var reused = Host.init(testing.allocator, &dbs[0], &states[0]);
    defer reused.deinit();
    var framed = Host.init(testing.allocator, &dbs[1], &states[1]);
    defer framed.deinit();
    framed.plain_transfers = false;

    var first_vm: ?*anyopaque = null;
    for (steps, 0..) |step, nonce| {
        const tx = Transaction{
            .sender = sender,
            .to = step.to,
            .value = step.value,
            .input = step.input,
            .gas_limit = 2_000_000,
            .max_fee_per_gas = states[0].l2_base_fee * 3,
            .nonce = nonce,
            .envelope = &envelope,
        };
        var once = Host.init(testing.allocator, &dbs[2], &states[2]);
        defer once.deinit();
        once.plain_transfers = false;
        const expected = try once.execute(tx);
        const actual = try reused.execute(tx);
        try testing.expectEqualDeep(expected, actual);
        try testing.expectEqualDeep(expected, try framed.execute(tx));

        // One EVM serves every transaction, and only a frame warms the sender.
        if (first_vm == null) first_vm = reused.vm.ptr;
        try testing.expect(first_vm != null);
        try testing.expectEqual(first_vm, reused.vm.ptr);
        const vm: *Vm = @ptrCast(@alignCast(reused.vm.ptr));
        try testing.expectEqual(!step.frameless, vm.access_list.is_address_warm(sender));
        try testing.expectEqual(@as(usize, 0), vm.runtime_precompile_overrides.len);
        try testing.expect(vm.stateful_precompile_dispatcher == null);

        try testing.expectEqual(once.logs.items.len, reused.logs.items.len);
        try testing.expectEqual(once.logs.items.len, framed.logs.items.len);
        for (dbs[0..2], states[0..2]) |*db, *state| {
            for (watched) |address| {
                try testing.expectEqualDeep(try dbs[2].get_account(address.bytes), try db.get_account(address.bytes));
            }
            try testing.expectEqual(try dbs[2].get_storage(counter.bytes, 0), try db.get_storage(counter.bytes, 0));
            try testing.expectEqual(states[2].gas_backlog, state.gas_backlog);
            try testing.expectEqual(states[2].l2_base_fee, state.l2_base_fee);
            try testing.expectEqualDeep(states[2].stats, state.stats);
            try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
        }
    }
    // EIP-161: zero-value transfers created no account and deleted the touched empty one.
    try testing.expectEqual(@as(?Account, null), try dbs[0].get_account(absent.bytes));
    try testing.expectEqual(@as(?Account, null), try dbs[0].get_account(empty.bytes));
    try testing.expectEqual(@as(u256, 12_345 + 1 + 7), try dbs[0].get_balance(fresh.bytes));
    try testing.expectEqual(@as(u256, 3), try dbs[0].get_storage(counter.bytes, 0));
    try testing.expectEqual(@as(u64, steps.len), try dbs[0].get_nonce(sender.bytes));
}

test "Arbitrum host replaces its EVM when the ArbOS version changes" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    var arbos = ArbOsState.init(testing.allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    arbos.network_fee_account = Address.fromU256(0xFEE);
    var host = Host.init(testing.allocator, &db, &arbos);
    defer host.deinit();
    const sender = Address.fromU256(0xA11CE);
    const target = Address.fromU256(0xC0DE);
    try db.set_account(sender.bytes, .{
        .balance = 1_000_000_000_000_000_000,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
        .nonce = 0,
    });
    // PUSH0 STOP: valid from Shanghai, so every modeled ArbOS version runs it.
    try db.set_account(target.bytes, .{
        .balance = 0,
        .code_hash = try db.set_code(&.{ 0x5f, 0x00 }),
        .storage_root = @as([32]u8, @splat(0)),
        .nonce = 1,
    });
    for (arb.ArbOsVersion.ALL, 0..) |version, nonce| {
        arbos.config.arbos_version = version;
        const result = try host.execute(.{
            .sender = sender,
            .to = target,
            .gas_limit = 100_000,
            .max_fee_per_gas = arbos.l2_base_fee,
            .nonce = nonce,
        });
        try testing.expectEqual(Outcome.success, result.outcome);
        try testing.expectEqual(@as(u64, 21_002), result.gas_used);
        try testing.expectEqual(version, host.vm.version);
        try testing.expect(host.vm.ptr != null);
    }
}
