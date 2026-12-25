//! Transaction envelope of a Block-STM worker.
//!
//! `tx_runner.executeTx` pays the coinbase in every transaction, which would make all transactions of a block
//! conflict. This follows the repository's parallel C API (src/evm_c_api_block.zig) instead: the checks and the
//! settlement of `executeTx` in the same order, with the tip deferred to the installation. One thing differs:
//! a transaction that validation refuses ends with a status and changes nothing.

const std = @import("std");
const evm = @import("evm");
const api = @import("api.zig");
const convert = @import("convert.zig");

const Allocator = std.mem.Allocator;
const Account = evm.Account;
const SpeculativeDb = evm.block.SpeculativeDb;
const Transaction = convert.Transaction;
const tx_runner = evm.tx_runner;

/// Runs one transaction on the worker's view. Output and logs are copied into `arena`.
pub fn run(
    comptime Vm: type,
    vm: *Vm,
    db: *SpeculativeDb,
    item: *const convert.Item,
    arena: Allocator,
    flags: u32,
) !convert.Ending {
    if (!item.supported) return .{ .status = .unsupported_tx };
    const tx = &item.tx;
    const price = admit(Vm, vm, tx) catch |err| {
        return .{ .status = convert.rejection(err) orelse return err };
    };
    vm.resetForTx();
    var sender = (try db.get_account(tx.from.bytes)) orelse Account.zero();
    checkSender(Vm, sender, tx, price) catch |err| {
        return .{ .status = convert.rejection(err) orelse return err };
    };

    const depth = db.snapshot_depth();
    _ = try db.create_snapshot();
    errdefer db.revert_to_depth(depth);
    sender.balance -= @as(u256, tx.gas_limit) * price;
    sender.nonce += 1;
    try db.set_account(tx.from.bytes, sender);

    vm.origin = tx.from;
    vm.gas_price = price;
    vm.context.gas_limit = tx.gas_limit;
    vm.context.max_fee_per_gas = tx.max_fee_per_gas;
    vm.context.max_priority_fee_per_gas = tx.max_priority_fee_per_gas;

    const result = try message(Vm, vm, tx);
    if (vm.host_failure) |err| return err;
    const paid = try settle(Vm, vm, db, tx, price, result.success, result.gas_left);
    const ending = convert.Ending{
        .status = if (result.success) .success else convert.failure(result),
        .gas_used = paid.gas_used,
        .gas_refund = paid.refund,
        .output = if (flags & api.flag_outputs != 0) try arena.dupe(u8, result.output) else &.{},
        .logs = if (result.success and flags & api.flag_logs != 0) try vm.cloneLogsTo(arena) else &.{},
        .created = if (result.success) if (result.created_address) |address| address.bytes else null else null,
    };
    db.commit_to_depth(depth);
    return ending;
}

/// The checks that read no state. Returns the price of one gas.
fn admit(comptime Vm: type, vm: *const Vm, tx: *const Transaction) tx_runner.TxError!u256 {
    const eips = Vm.eips_config;
    const base_fee: u256 = vm.block_info.base_fee;
    try tx_runner.validateTxEnvelope(eips, Vm.Frame.config.hardfork, tx.*, vm.block_info.blob_base_fee);
    if (tx.gas_limit > vm.block_info.gas_limit) return error.GasLimitExceedsBlock;
    if (tx.max_fee_per_gas == null and tx.gas_price < base_fee) return error.MaxFeeBelowBaseFee;
    const price = try tx_runner.computeEffectiveGasPrice(tx.*, base_fee);
    const schedule = tx_runner.computeGasSchedule(eips, tx.*);
    if (tx.gas_limit < @max(schedule.intrinsic, schedule.floor)) return error.GasBelowIntrinsic;
    return price;
}

/// The checks against the sender's account.
fn checkSender(comptime Vm: type, sender: Account, tx: *const Transaction, price: u256) tx_runner.TxError!void {
    if (Vm.senderHasCode(sender)) return error.SenderHasCode;
    if (tx.nonce) |expected| if (sender.nonce != expected) return error.NonceMismatch;
    if (sender.nonce == std.math.maxInt(u64)) return error.NonceOverflow;
    const max_price = tx.max_fee_per_gas orelse price;
    const max_gas = std.math.mul(u256, tx.gas_limit, max_price) catch return error.InsufficientBalance;
    const total = std.math.add(u256, max_gas, tx.value) catch return error.InsufficientBalance;
    if (sender.balance < total) return error.InsufficientBalance;
}

/// Warms what the transaction declares, then calls or creates.
fn message(comptime Vm: type, vm: *Vm, tx: *const Transaction) !Vm.CallResult {
    const eips = Vm.eips_config;
    const gas = tx.gas_limit - tx_runner.computeGasSchedule(eips, tx.*).intrinsic;
    if (tx.to) |to| {
        if (tx.input.len == 0 and tx.access_list.len == 0) {
            if (try vm.plainTransfer(tx.from, to, tx.value, gas)) |result| return result;
        }
    }
    try vm.warmPrecompiles();
    try eips.pre_warm_transaction_addresses(&vm.access_list, tx.from, tx.to, vm.block_info.coinbase);
    for (tx.access_list) |entry| {
        try vm.access_list.pre_warm_addresses(&.{entry.address});
        for (entry.storage_keys) |key| _ = try vm.access_list.access_storage_slot(entry.address, key);
    }
    const to = tx.to orelse {
        vm.tx_sender_nonce_incremented = true;
        return vm.runInnerWithRoots(.{ .create = .{
            .caller = tx.from,
            .value = tx.value,
            .init_code = tx.input,
            .gas = gas,
        } });
    };
    try vm.warmDelegatedTarget(to);
    return vm.runInnerWithRoots(.{ .call = .{
        .caller = tx.from,
        .to = to,
        .value = tx.value,
        .input = tx.input,
        .gas = gas,
    } });
}

const Paid = struct { gas_used: u64, refund: u64 };

/// Returns the unused gas, defers the tip, deletes what the transaction destroyed and prunes empty accounts.
fn settle(
    comptime Vm: type,
    vm: *Vm,
    db: *SpeculativeDb,
    tx: *const Transaction,
    price: u256,
    success: bool,
    gas_left: u64,
) !Paid {
    const eips = Vm.eips_config;
    const raw_used = tx.gas_limit - gas_left;
    const refund = eips.eip_3529_gas_refund_cap(raw_used, if (success) vm.gas_refund_counter else 0);
    const floor = tx_runner.computeGasSchedule(eips, tx.*).floor;
    const gas_used = @max(raw_used - refund, floor);

    if (tx.gas_limit > gas_used and price > 0) {
        var sender = (try db.get_account(tx.from.bytes)) orelse Account.zero();
        const unused = @as(u256, tx.gas_limit - gas_used) * price;
        sender.balance = std.math.add(u256, sender.balance, unused) catch return error.BalanceOverflow;
        try db.set_account(tx.from.bytes, sender);
    }
    const tip = price - vm.block_info.base_fee;
    if (tip > 0 and gas_used > 0) try db.deferReward(@as(u256, gas_used) * tip);
    if (success and vm.self_destruct.count() > 0) {
        var destroyed = vm.self_destruct.iterator();
        while (destroyed.next()) |entry| try db.delete_account(entry.key_ptr.bytes);
    }
    // A coinbase that holds state or a deferred tip cannot be pruned (EIP-161).
    if (!try db.beneficiaryNonEmpty()) try vm.touchForPruning(vm.block_info.coinbase);
    try vm.pruneTouchedEmptyAccounts();
    return .{ .gas_used = gas_used, .refund = refund };
}
