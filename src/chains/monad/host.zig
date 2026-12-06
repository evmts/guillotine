//! Real-EVM execution host for Monad.
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). Wraps
//! `host_common.ChainHostWith` with the Monad rules `ChainSpec` cannot state:
//! the staking precompile at `0x1000`, the reserve balance rule, validation by gas
//! fee only, and staking system transactions. End-to-end tests are in
//! `host_test.zig`.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");

const monad = evm.chains.monad;
const staking = monad.staking;
pub const MonadChain = monad.MonadChain;
pub const MonadRevision = monad.MonadRevision;
pub const ReserveContext = monad.reserve.Context;
pub const EvmProfile = host_common.EvmProfile;
pub const Block = host_common.Block;
pub const Transaction = host_common.Transaction;
pub const ExecutionReceipt = host_common.ExecutionReceipt;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;

pub const STAKING_ADDRESS = monad.precompiles.STAKING_ADDRESS;
pub const SYSTEM_SENDER = monad.system.SYSTEM_SENDER;

/// A staking system transaction as consensus places it at the start of a block.
pub const SystemTransaction = struct {
    /// Nonce of `SYSTEM_SENDER`.
    nonce: u64,
    /// `syscallReward(address)`, `syscallSnapshot()` or `syscallOnEpochChange(uint64)`.
    input: []const u8,
    /// Block reward minted by `syscallReward`; zero for the other two.
    value: u256 = 0,
};

fn creditBalance(db: *Database, address: Address, amount: u256) !void {
    var account = (try db.get_account(address.bytes)) orelse Account.zero();
    account.balance = std.math.add(u256, account.balance, amount) catch return error.BalanceOverflow;
    try db.set_account(address.bytes, account);
}

fn debitBalance(db: *Database, address: Address, amount: u256) !void {
    var account = (try db.get_account(address.bytes)) orelse Account.zero();
    if (account.balance < amount) return error.InsufficientBalance;
    account.balance -= amount;
    try db.set_account(address.bytes, account);
}

fn balanceOf(db: *Database, address: Address) !u256 {
    return if (try db.get_account(address.bytes)) |account| account.balance else 0;
}

/// Staking state seen from inside an EVM call: storage and logs go through the
/// EVM's journal, balances through the database snapshot of the call.
const CallState = struct {
    db: *Database,
    host: evm.StatefulHost,

    fn of(ctx: *anyopaque) *CallState {
        return @ptrCast(@alignCast(ctx));
    }
    fn sload(ctx: *anyopaque, slot: u256) anyerror!u256 {
        const self = of(ctx);
        return (try self.host.sload(self.host.context, STAKING_ADDRESS, slot)).value;
    }
    fn sstore(ctx: *anyopaque, slot: u256, value: u256) anyerror!void {
        const self = of(ctx);
        try self.host.sstore(self.host.context, STAKING_ADDRESS, slot, value);
    }
    fn balance(ctx: *anyopaque, address: Address) anyerror!u256 {
        return balanceOf(of(ctx).db, address);
    }
    fn addBalance(ctx: *anyopaque, address: Address, amount: u256) anyerror!void {
        try creditBalance(of(ctx).db, address, amount);
    }
    fn subBalance(ctx: *anyopaque, address: Address, amount: u256) anyerror!void {
        try debitBalance(of(ctx).db, address, amount);
    }
    fn emitLog(ctx: *anyopaque, topics: []const u256, data: []const u8) anyerror!void {
        const self = of(ctx);
        try self.host.emit_log(self.host.context, STAKING_ADDRESS, topics, data);
    }
    const vtable = staking.State.VTable{
        .sload = sload,
        .sstore = sstore,
        .balance = balance,
        .add_balance = addBalance,
        .sub_balance = subBalance,
        .emit_log = emitLog,
    };
    fn state(self: *CallState) staking.State {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

/// Comptime-specialized Monad execution host over Guillotine's real `Evm`.
pub fn MonadHost(
    comptime chain: MonadChain,
    comptime rev: MonadRevision,
    comptime profile: EvmProfile,
) type {
    const spec = comptime monad.chainSpec(chain, rev);

    const Hooks = struct {
        pub const sender_must_fund_value = !rev.reserveBalanceActive();
        pub const State = struct { reserve: ReserveContext = .{} };

        /// `revert_transaction`: true when the frame left a reserve-bound account
        /// below its reserve.
        pub fn revertAfterFrame(host: anytype, tx: Transaction, v: host_common.ValidatedTx) !bool {
            if (comptime !rev.reserveBalanceActive()) return false;
            const recent = comptime monad.reserve.usesRecentCodeHash(rev);
            const db = host.database;
            const sender_now = (try db.get_account(tx.sender.bytes)) orelse Account.zero();
            const sender_code = if (recent) sender_now else v.sender_acc;
            const delegated = sender_code.delegated_address != null;
            const can_dip = monad.reserve.canSenderDip(tx.sender, delegated, host.hook_state.reserve);
            const sender_subject = monad.reserve.Subject{
                .is_sender = true,
                .original_balance = v.sender_acc.balance,
                .current_balance = sender_now.balance,
            };
            if (monad.reserve.violates(sender_subject, v.upfront_fee, can_dip)) return true;

            for (host.vm.journal.entries.items) |entry| {
                const address = switch (entry.data) {
                    .balance_change => |change| change.address,
                    else => continue,
                };
                if (address.equals(tx.sender) or address.equals(STAKING_ADDRESS)) continue;
                const account = (try db.get_account(address.bytes)) orelse Account.zero();
                const is_contract = account.has_code() and account.delegated_address == null;
                // Before MONAD_EIGHT the rule reads the code from before the
                // transaction: a contract it created still counts as codeless.
                const exempt = is_contract and (recent or !host.vm.created_contracts.was_created_in_tx(address));
                if (exempt) continue;
                const original = host.vm.journal.get_original_balance(address) orelse account.balance;
                const subject = monad.reserve.Subject{
                    .is_sender = false,
                    .original_balance = original,
                    .current_balance = account.balance,
                };
                if (monad.reserve.violates(subject, 0, false)) return true;
            }
            return false;
        }
    };
    const BaseHost = host_common.ChainHostWith(spec, profile, Hooks);

    return struct {
        const Self = @This();
        pub const Chain = chain;
        pub const Revision = rev;
        pub const Profile = profile;
        pub const Spec = spec;
        pub const Inner = BaseHost;

        inner: BaseHost,

        pub fn init(allocator: std.mem.Allocator, database: *Database, block: Block) !Self {
            var inner = try BaseHost.init(allocator, database, block);
            if (comptime rev.stakingActive()) {
                inner.setStatefulPrecompileDispatcher(.{
                    .context = @ptrCast(database),
                    .handles_delegated = true,
                    .execute = dispatchStaking,
                });
            }
            return .{ .inner = inner };
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn setBlock(self: *Self, block: Block) void {
            self.inner.setBlock(block);
        }

        /// Senders and authorities of the blocks consensus ordered ahead of execution.
        /// The slices must outlive the transactions executed under them.
        pub fn setReserveContext(self: *Self, context: ReserveContext) void {
            self.inner.hook_state.reserve = context;
        }

        /// Execute a user transaction. The sender pays `gas_limit * effective price`
        /// (`receipt.gas_billed`, the gas a Monad receipt reports); `receipt.gas_used`
        /// is the gas execution consumed.
        pub fn execute(self: *Self, tx: Transaction) !ExecutionReceipt {
            return self.inner.execute(tx);
        }

        /// `check_call_monad_precompile` for the staking contract.
        fn dispatchStaking(
            ctx: ?*anyopaque,
            call: evm.StatefulPrecompileCall,
        ) anyerror!?evm.StatefulPrecompileOutput {
            if (!call.address.equals(STAKING_ADDRESS)) return null;
            // Only a plain CALL reaches the contract; STATICCALL, DELEGATECALL,
            // CALLCODE and a call through an EIP-7702 delegation are rejected.
            if (call.kind != .call or call.is_static or call.delegated) {
                return .{ .status = .halt, .gas_used = call.gas_limit };
            }
            const route = staking.dispatch(rev, call.input);
            if (call.gas_limit < route.gas_cost) return .{ .status = .halt, .gas_used = call.gas_limit };

            const db: *Database = @ptrCast(@alignCast(ctx orelse return error.MissingStakingContext));
            var call_state = CallState{ .db = db, .host = call.host };
            const outcome = try staking.execute(
                call.allocator,
                call_state.state(),
                rev,
                call.input,
                call.caller,
                call.value,
            );
            return switch (outcome) {
                .success => |output| .{ .status = .success, .gas_used = route.gas_cost, .output = output },
                // A revert returns the error message and keeps none of the gas.
                .revert => |message| .{ .status = .revert, .gas_used = call.gas_limit, .output = message },
            };
        }

        /// Execute a staking system transaction (`ExecuteSystemTransaction`): no EVM
        /// frame, no gas, and a failure is an error because it makes the block invalid.
        pub fn executeSystemTransaction(self: *Self, tx: SystemTransaction) !ExecutionReceipt {
            try monad.system.validate(rev.stakingActive(), .{ .sender = SYSTEM_SENDER, .to = STAKING_ADDRESS });
            if (tx.value > monad.system.MAXIMUM_BLOCK_REWARD) return error.BlockRewardTooLarge;
            const db = self.inner.database;
            var sender = (try db.get_account(SYSTEM_SENDER.bytes)) orelse Account.zero();
            if (sender.nonce != tx.nonce) return error.NonceMismatch;
            if (sender.nonce == std.math.maxInt(u64)) return error.NonceOverflow;

            const snap = try db.create_snapshot();
            var committed = false;
            errdefer if (!committed) rollback(db, snap);

            self.inner.vm.resetForTx();
            sender.nonce += 1;
            try db.set_account(SYSTEM_SENDER.bytes, sender);

            var system_state = SystemState(BaseHost){ .host = &self.inner };
            if (try staking.syscall(system_state.state(), rev, tx.input, tx.value)) |failure| {
                evm.log.warn("monad host: system transaction failed: {s}", .{failure.message()});
                return error.SystemTransactionFailed;
            }
            try db.commit_snapshot(snap);
            committed = true;
            return .{
                .success = true,
                .gas_used = 0,
                .gas_billed = 0,
                .effective_gas_price = 0,
                .base_fee_paid = 0,
                .priority_fee_paid = 0,
            };
        }
    };
}

fn rollback(db: *Database, snap: u64) void {
    db.revert_to_snapshot(snap) catch |err| {
        evm.log.err("monad host: rollback of snapshot {d} failed: {s}", .{ snap, @errorName(err) });
    };
}

/// Staking state of a system transaction: it runs outside the EVM, so storage and
/// balances go straight to the database and logs to the host EVM's log list.
fn SystemState(comptime BaseHost: type) type {
    return struct {
        const Self = @This();
        host: *BaseHost,

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }
        fn sload(ctx: *anyopaque, slot: u256) anyerror!u256 {
            return of(ctx).host.database.get_storage(STAKING_ADDRESS.bytes, slot);
        }
        fn sstore(ctx: *anyopaque, slot: u256, value: u256) anyerror!void {
            try of(ctx).host.database.set_storage(STAKING_ADDRESS.bytes, slot, value);
        }
        fn balance(ctx: *anyopaque, address: Address) anyerror!u256 {
            return balanceOf(of(ctx).host.database, address);
        }
        fn addBalance(ctx: *anyopaque, address: Address, amount: u256) anyerror!void {
            try creditBalance(of(ctx).host.database, address, amount);
        }
        fn subBalance(ctx: *anyopaque, address: Address, amount: u256) anyerror!void {
            try debitBalance(of(ctx).host.database, address, amount);
        }
        fn emitLog(ctx: *anyopaque, topics: []const u256, data: []const u8) anyerror!void {
            try of(ctx).host.vm.emit_log(STAKING_ADDRESS, topics, data);
        }
        const vtable = staking.State.VTable{
            .sload = sload,
            .sstore = sstore,
            .balance = balance,
            .add_balance = addBalance,
            .sub_balance = subBalance,
            .emit_log = emitLog,
        };
        fn state(self: *Self) staking.State {
            return .{ .ctx = self, .vtable = &vtable };
        }
    };
}

test {
    _ = @import("host_test.zig");
}
