//! Deterministic parallel block execution behind `guillotine_execute_block_parallel`.
//!
//! The transactions of one block run speculatively on Block-STM workers
//! (`src/block/parallel_executor.zig`). Every worker count yields the receipts and the
//! post-state of executing the block in order: a transaction is installed only after
//! it was validated against every lower transaction.
//!
//! Each transaction follows `tx_runner.executeTx`: the same admission checks in the
//! same order, the same fee settlement. Two steps differ because the database is a
//! `SpeculativeDb`: the coinbase tip is deferred (`deferReward`) so tipped
//! transactions do not conflict on the coinbase account, and EIP-7702 signers are
//! recovered once for the whole block before the workers start.
//!
//! A transaction that fails admission (nonce, balance, intrinsic gas, EIP-7825 gas cap, fee caps) makes
//! the block invalid: the call fails and the database is left untouched.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const api = @import("evm_c_api.zig");

const Address = primitives.Address;
const Account = evm.Account;
const Database = evm.Database;
const SpeculativeDb = evm.block.SpeculativeDb;
const Executor = evm.block.ParallelExecutor;
const Receipt = Executor.Receipt;
const tx_runner = evm.tx_runner;
const Transaction = tx_runner.Transaction;

/// The EVM of one Block-STM worker: Osaka with the default interpreter tiers
/// (Tier 0 for cold code, Tier 1 fused dispatch), over the worker's speculative view.
pub const WorkerEvm = evm.Evm(.{ .DatabaseType = SpeculativeDb, .track_state_dump = false });
pub const hardfork = WorkerEvm.Frame.config.hardfork;

/// Every allocation here is shared between worker threads or returned to the host.
const allocator = std.heap.c_allocator;

/// True on a worker thread while it runs a speculative incarnation. The library's
/// log function reads it to drop the warnings of incarnations that are retried.
pub threadlocal var speculating: bool = false;

/// Most worker threads one block may ask for.
pub const max_threads: u32 = 256;

/// One transaction of a block: the frozen `TxParamsFFI` and the lists it carries.
pub const BlockTxFFI = extern struct {
    params: api.TxParamsFFI,
    /// EIP-2930 access list; needs `tx_type` 1 or higher.
    access_list: ?[*]const api.AccessListEntryFFI,
    access_list_len: usize,
    /// EIP-4844 blob versioned hashes; needs `tx_type` 3.
    blob_hashes: ?[*]const [32]u8,
    blob_hashes_len: usize,
    /// EIP-4844 fee cap per unit of blob gas, big-endian; NULL for no cap.
    max_fee_per_blob_gas: ?*const [32]u8,
    /// EIP-7702 authorization list; needs `tx_type` 4.
    authorizations: ?[*]const api.AuthorizationFFI,
    authorizations_len: usize,
};

/// Outcome of one transaction, at the transaction's index in the block.
pub const BlockTxResultFFI = extern struct {
    success: bool,
    /// Gas the sender paid for, after refunds and the EIP-7623 floor.
    gas_used: u64,
    /// `gas_limit - gas_used`.
    gas_left: u64,
    /// Return data, or the revert data of a reverted transaction.
    output: [*]const u8,
    output_len: usize,
    /// Logs of a successful transaction.
    logs: [*]const api.LogEntry,
    logs_len: usize,
    created_address: [20]u8,
    has_created_address: bool,
};

/// Result of one block. Free with `guillotine_free_block_result`.
pub const BlockResultFFI = extern struct {
    results: [*]const BlockTxResultFFI,
    results_len: usize,
    /// Sum of `gas_used` over the block.
    gas_used: u64,
    /// Worker threads that ran: `min(threads, tx_count)`.
    threads: u32,
    /// Speculative executions, counting repeats. Scheduling statistics: they vary
    /// from run to run, the results never do.
    executions: u64,
    reexecutions: u64,
    validations: u64,
};

comptime {
    if (@sizeOf(usize) == 8) {
        const pins = .{
            .{ BlockTxFFI, 288, "authorizations_len", 280 },
            .{ BlockTxResultFFI, 80, "has_created_address", 76 },
            .{ BlockResultFFI, 56, "validations", 48 },
        };
        for (pins) |pin| {
            if (@sizeOf(pin[0]) != pin[1] or @offsetOf(pin[0], pin[2]) != pin[3]) {
                @compileError("C ABI layout changed: " ++ @typeName(pin[0]));
            }
        }
    }
}

const empty_storage: [64]u8 align(64) = @splat(0);

fn emptyPtr(comptime T: type) [*]const T {
    comptime if (@alignOf(T) > 64) @compileError("empty_storage alignment too small for " ++ @typeName(T));
    return @ptrCast(&empty_storage);
}

pub const DecodeError = error{
    OutOfMemory,
    InvalidTransactionType,
    NullInput,
    NullAccessList,
    NullStorageKeys,
    NullBlobHashes,
    NullAuthorizations,
    AccessListNotAllowed,
    BlobFieldsNotAllowed,
    AuthorizationsNotAllowed,
    MissingMaxFeePerGas,
    BlobContractCreation,
    EmptyBlobList,
    EmptyAuthorizationList,
    AuthorizationContractCreation,
    BlockBlobGasLimitExceeded,
    BalanceCheckBypassNotAllowed,
};

pub const TouchedSink = struct {
    ctx: *anyopaque,
    touch_address: *const fn (*anyopaque, Address) anyerror!void,
    touch_storage: *const fn (*anyopaque, Address, u256) anyerror!void,
};

/// What the last incarnation of one transaction left for its result. Written only
/// by the worker that executes the transaction; the scheduler runs one incarnation
/// of an index at a time, and the last one to run is the one that is installed.
const Extra = struct {
    output: []const u8 = &.{},
    created: ?Address = null,
    gas_left: u64 = 0,
    failure: ?anyerror = null,

    fn clear(self: *Extra) void {
        allocator.free(self.output);
        self.* = .{};
    }
};

/// The block as the workers see it. `authorities` holds the recovered signer of
/// every authorization tuple of the block; `offsets[i]` is where transaction `i`'s
/// tuples start.
const Context = struct {
    txs: []const Transaction,
    info: evm.BlockInfo,
    context: evm.TransactionContext,
    authorities: []const ?Address,
    offsets: []const usize,
    hints: []const ?u32,
    extras: []Extra,
    threads: u32,
    touched: ?TouchedSink = null,
    failed_tx: ?usize = null,
    built: ?*BlockResultFFI = null,

    const Worker = struct {
        vm: *WorkerEvm,

        pub fn deinit(self: *Worker) void {
            self.vm.deinit();
            allocator.destroy(self.vm);
        }
    };

    pub fn onFailure(self: *Context, index: ?u32) void {
        if (index) |idx| self.failed_tx = idx;
    }

    /// Validate cumulative block gas and build the C result BEFORE `install()`
    /// mutates `base`, keeping `execute()` atomic on any validation or allocation error.
    pub fn beforeInstall(self: *Context, rows: anytype, stats: Executor.Stats) !void {
        var cumulative_gas: u64 = 0;
        for (self.txs, rows, 0..) |tx, *row, index| {
            const limit_sum = std.math.add(u64, cumulative_gas, tx.gas_limit) catch {
                self.failed_tx = index;
                return error.GasLimitExceedsBlock;
            };
            if (limit_sum > self.info.gas_limit) {
                self.failed_tx = index;
                return error.GasLimitExceedsBlock;
            }
            cumulative_gas = std.math.add(u64, cumulative_gas, row.result.gas_used) catch {
                self.failed_tx = index;
                return error.GasOverflow;
            };
        }
        const built = try buildResultFromRows(rows, self.extras, stats, @intCast(@min(self.threads, self.txs.len)));
        errdefer free(built);
        if (self.touched) |sink| {
            for (rows) |*row| {
                for (row.db.overlay.writes.items) |w| switch (w.key) {
                    .account => |addr| {
                        if (w.stale) continue;
                        try sink.touch_address(sink.ctx, .{ .bytes = addr });
                    },
                    .storage => |slot| {
                        if (w.stale) continue;
                        try sink.touch_storage(sink.ctx, .{ .bytes = slot.addr }, slot.slot);
                    },
                    else => {},
                };
                if (row.db.coinbase_reward != 0) {
                    try sink.touch_address(sink.ctx, .{ .bytes = row.db.coinbase });
                }
            }
        }
        self.built = built;
    }

    pub fn initWorker(self: *Context, _: std.mem.Allocator, db: *SpeculativeDb, _: usize) !Worker {
        const vm = try allocator.create(WorkerEvm);
        errdefer allocator.destroy(vm);
        vm.* = try WorkerEvm.init(allocator, db, self.info, self.context, 0, Address.ZERO_ADDRESS);
        // `init` returns by value: point the arena at the tracer of the heap copy.
        vm.call_arena.tracer = @ptrCast(&vm.tracer);
        vm.tracer.embedded = true;
        return .{ .vm = vm };
    }

    /// The latest lower transaction that writes an account this one reads.
    pub fn hint(self: *const Context, index: u32) ?u32 {
        return self.hints[index];
    }

    pub fn execute(self: *Context, worker: *Worker, db: *SpeculativeDb, index: u32) !Receipt {
        const vm = worker.vm;
        vm.database = db;
        vm.block_info = self.info;
        vm.context = self.context;
        const tx = self.txs[index];
        const extra = &self.extras[index];
        extra.clear();
        speculating = true;
        defer speculating = false;
        const authorities = self.authorities[self.offsets[index]..][0..tx.authorizations.len];
        return runTx(vm, db, tx, authorities, extra) catch |err| {
            extra.failure = err;
            return err;
        };
    }
};

/// Admission checks that read no state, in the order of `tx_runner.executeTx`.
/// Returns the effective gas price.
fn admit(eips: evm.Eips, tx: Transaction, base_fee: u256, blob_base_fee: u256, schedule: anytype) !u256 {
    if (tx.disable_balance_check) return error.BalanceCheckBypassNotAllowed;
    try tx_runner.validateTxEnvelope(eips, hardfork, tx, blob_base_fee);
    if (tx.max_fee_per_gas == null and tx.gas_price < base_fee) return error.MaxFeeBelowBaseFee;
    const price = try tx_runner.computeEffectiveGasPrice(tx, base_fee);
    if (tx.gas_limit < @max(schedule.intrinsic, schedule.floor)) return error.GasBelowIntrinsic;
    return price;
}

/// The most the sender may have to pay, and what is taken before execution.
const Upfront = struct { max: u256, actual: u256 };

fn upfrontCost(vm: *const WorkerEvm, tx: Transaction, price: u256) !Upfront {
    const overflow = error.InsufficientBalance;
    const blob_gas: u256 = @as(u256, tx.blob_hashes.len) * 131_072;
    const blob_fee = std.math.mul(u256, blob_gas, @as(u256, vm.block_info.blob_base_fee)) catch return overflow;
    if (tx.max_fee_per_blob_gas) |cap| {
        if (cap < vm.block_info.blob_base_fee) return error.MaxFeePerBlobGasBelowBlobBaseFee;
    }
    // The sender must cover the blobs at the cap, and is charged at the base fee.
    const max_blob_fee = if (tx.max_fee_per_blob_gas) |cap|
        (std.math.mul(u256, blob_gas, cap) catch return overflow)
    else
        blob_fee;
    const max_price = tx.max_fee_per_gas orelse price;
    const max_gas = std.math.mul(u256, @as(u256, tx.gas_limit), max_price) catch return overflow;
    const max_gas_and_blob = std.math.add(u256, max_gas, max_blob_fee) catch return overflow;
    const actual_gas = std.math.mul(u256, @as(u256, tx.gas_limit), price) catch return overflow;
    return .{
        .max = std.math.add(u256, max_gas_and_blob, tx.value) catch return overflow,
        .actual = std.math.add(u256, actual_gas, blob_fee) catch return overflow,
    };
}

/// Run the transaction's message: warm the accesses the transaction declares, apply
/// its authorizations, then call or create. `auth_refund` receives the EIP-7702 refund.
fn runMessage(
    vm: *WorkerEvm,
    db: *SpeculativeDb,
    eips: evm.Eips,
    tx: Transaction,
    authorities: []const ?Address,
    gas: u64,
    auth_refund: *u64,
) !WorkerEvm.CallResult {
    if (tx.to) |to| {
        if (tx.input.len == 0 and tx.access_list.len == 0 and tx.authorizations.len == 0) {
            if (try vm.plainTransfer(tx.from, to, tx.value, gas)) |result| return result;
        }
    }
    try vm.warmPrecompiles();
    try eips.pre_warm_transaction_addresses(&vm.access_list, tx.from, tx.to, vm.block_info.coinbase);
    for (tx.access_list) |entry| {
        try vm.access_list.pre_warm_addresses(&[_]Address{entry.address});
        for (entry.storage_keys) |slot| _ = try vm.access_list.access_storage_slot(entry.address, slot);
    }
    if (tx.authorizations.len > 0) {
        const chain_id = vm.block_info.chain_id;
        auth_refund.* = try Executor.applyAuthorizations(vm, db, eips, chain_id, tx.authorizations, authorities);
    }
    const to = tx.to orelse {
        vm.tx_sender_nonce_incremented = true;
        return vm.inner_call(.{ .create = .{
            .caller = tx.from,
            .value = tx.value,
            .init_code = tx.input,
            .gas = gas,
        } });
    };
    try vm.warmDelegatedTarget(to);
    return vm.inner_call(.{ .call = .{
        .caller = tx.from,
        .to = to,
        .value = tx.value,
        .input = tx.input,
        .gas = gas,
    } });
}

/// Refund the unused gas, pay the tip and prune. Returns the gas the sender paid for.
fn settle(
    vm: *WorkerEvm,
    db: *SpeculativeDb,
    eips: evm.Eips,
    tx: Transaction,
    price: u256,
    floor: u64,
    auth_refund: u64,
    success: bool,
    gas_left: u64,
) !u64 {
    vm.tracer.assert(gas_left <= tx.gas_limit, "evm_c_api_block.settle: gas_left exceeds tx.gas_limit");
    const raw_used = tx.gas_limit -| gas_left;
    const raw_refund = auth_refund + if (success) vm.gas_refund_counter else 0;
    const gas_used = @max(raw_used - eips.eip_3529_gas_refund_cap(raw_used, raw_refund), floor);
    vm.tracer.assert(gas_used <= tx.gas_limit, "evm_c_api_block.settle: gas_used exceeds tx.gas_limit");
    const coinbase = vm.block_info.coinbase;

    if (!tx.disable_balance_check) {
        var sender = (try db.get_account(tx.from.bytes)) orelse Account.zero();
        const unused: u256 = @as(u256, tx.gas_limit - gas_used) * price;
        sender.balance = std.math.add(u256, sender.balance, unused) catch return error.BalanceOverflow;
        try db.set_account(tx.from.bytes, sender);

        const base_fee: u256 = vm.block_info.base_fee;
        const tip: u256 = if (eips.eip_1559_is_enabled()) price -| base_fee else price;
        // Deferred: a write of the coinbase account would make every transaction
        // of the block conflict with the one before it.
        if (tip > 0 and gas_used > 0) try db.deferReward(@as(u256, gas_used) * tip);
    }
    if (success and vm.self_destruct.count() > 0) {
        var it = vm.self_destruct.iterator();
        while (it.next()) |entry| try db.delete_account(entry.key_ptr.bytes);
    }
    // A beneficiary that holds state or a deferred tip cannot be pruned (EIP-161).
    if (!try db.beneficiaryNonEmpty()) try vm.touchForPruning(coinbase);
    try vm.pruneTouchedEmptyAccounts();
    return gas_used;
}

/// Validate and execute one transaction on the worker's speculative view.
fn runTx(vm: *WorkerEvm, db: *SpeculativeDb, tx: Transaction, authorities: []const ?Address, extra: *Extra) !Receipt {
    const eips = evm.Eips{ .hardfork = hardfork };
    const base_fee: u256 = if (eips.eip_1559_is_enabled()) vm.block_info.base_fee else 0;
    const schedule = tx_runner.computeGasSchedule(eips, tx);
    const price = try admit(eips, tx, base_fee, vm.block_info.blob_base_fee, schedule);

    vm.resetForTx();
    var sender = (try db.get_account(tx.from.bytes)) orelse Account.zero();
    // EIP-3607: reject transactions from senders with deployed non-delegated bytecode.
    if (Account.is_code_hash_present(sender.code_hash) and sender.delegated_address == null) {
        return error.SenderHasCode;
    }
    if (tx.nonce) |expected| {
        if (sender.nonce != expected) return error.NonceMismatch;
    }
    const next_nonce = std.math.add(u64, sender.nonce, 1) catch return error.NonceOverflow;
    const upfront = try upfrontCost(vm, tx, price);
    if (!tx.disable_balance_check and sender.balance < upfront.max) return error.InsufficientBalance;

    const depth = db.snapshot_depth();
    _ = try db.create_snapshot();
    errdefer db.revert_to_depth(depth);
    if (!tx.disable_balance_check) sender.balance -= upfront.actual;
    sender.nonce = next_nonce;
    try db.set_account(tx.from.bytes, sender);

    vm.origin = tx.from;
    vm.gas_price = price;
    vm.context.gas_limit = tx.gas_limit;
    vm.context.blob_versioned_hashes = tx.blob_hashes;
    vm.context.is_blob_transaction = tx.tx_type == 3;
    vm.context.max_fee_per_blob_gas = tx.max_fee_per_blob_gas orelse 0;
    vm.context.max_fee_per_gas = tx.max_fee_per_gas;
    vm.context.max_priority_fee_per_gas = tx.max_priority_fee_per_gas;

    var auth_refund: u64 = 0;
    const result = try runMessage(vm, db, eips, tx, authorities, tx.gas_limit - schedule.intrinsic, &auth_refund);
    if (vm.host_failure) |err| return err;

    const gas_used = try settle(vm, db, eips, tx, price, schedule.floor, auth_refund, result.success, result.gas_left);
    extra.output = try allocator.dupe(u8, result.output);
    extra.created = if (result.success) result.created_address else null;
    extra.gas_left = tx.gas_limit - gas_used;
    const logs: @FieldType(Receipt, "logs") = if (result.success) try vm.materializeLogsInCallArena() else &.{};
    const receipt = try Receipt.withLogs(allocator, result.success, gas_used, logs);
    db.commit_to_depth(depth);
    return receipt;
}

fn decodeAccessList(arena: std.mem.Allocator, tx: *const BlockTxFFI) DecodeError![]const tx_runner.AccessListEntry {
    if (tx.access_list_len == 0) return &.{};
    if (tx.params.tx_type < 1) return error.AccessListNotAllowed;
    const source = (tx.access_list orelse return error.NullAccessList)[0..tx.access_list_len];
    const list = try arena.alloc(tx_runner.AccessListEntry, source.len);
    for (list, source) |*entry, raw| {
        const raw_keys: []const [32]u8 = if (raw.storage_keys_len == 0)
            &.{}
        else
            (raw.storage_keys orelse return error.NullStorageKeys)[0..raw.storage_keys_len];
        const keys = try arena.alloc(u256, raw_keys.len);
        for (keys, raw_keys) |*key, *bytes| key.* = std.mem.readInt(u256, bytes, .big);
        entry.* = .{ .address = Address{ .bytes = raw.address }, .storage_keys = keys };
    }
    return list;
}

fn decodeAuthorizations(arena: std.mem.Allocator, tx: *const BlockTxFFI) DecodeError![]const evm.Authorization {
    if (tx.authorizations_len == 0) return &.{};
    if (tx.params.tx_type != 4) return error.AuthorizationsNotAllowed;
    const source = (tx.authorizations orelse return error.NullAuthorizations)[0..tx.authorizations_len];
    const list = try arena.alloc(evm.Authorization, source.len);
    for (list, source) |*dst, src| dst.* = .{
        .chain_id = src.chain_id,
        .address = Address{ .bytes = src.address },
        .nonce = src.nonce,
        .v = src.y_parity,
        .r = src.r,
        .s = src.s,
    };
    return list;
}

/// Read one FFI transaction. Slices of the result point into the caller's buffers
/// and into `arena`; both outlive the block.
fn decodeTx(arena: std.mem.Allocator, tx: *const BlockTxFFI) DecodeError!Transaction {
    const p = &tx.params;
    if (p.disable_balance_check) return error.BalanceCheckBypassNotAllowed;
    if (p.tx_type > 4) return error.InvalidTransactionType;
    if (p.tx_type >= 2 and !p.has_max_fee) return error.MissingMaxFeePerGas;
    const input: []const u8 = if (p.input_len == 0) &.{} else (p.input orelse return error.NullInput)[0..p.input_len];
    const is_blob = p.tx_type == 3;
    if (!is_blob and (tx.blob_hashes_len != 0 or tx.max_fee_per_blob_gas != null)) return error.BlobFieldsNotAllowed;
    if (is_blob) {
        if (!p.has_to) return error.BlobContractCreation;
        if (tx.blob_hashes_len == 0) return error.EmptyBlobList;
    }
    if (p.tx_type == 4) {
        if (!p.has_to) return error.AuthorizationContractCreation;
        if (tx.authorizations_len == 0) return error.EmptyAuthorizationList;
    }
    const blob_hashes: []const [32]u8 = if (tx.blob_hashes_len == 0)
        &.{}
    else
        (tx.blob_hashes orelse return error.NullBlobHashes)[0..tx.blob_hashes_len];
    return .{
        .tx_type = p.tx_type,
        .from = Address{ .bytes = p.from },
        .to = if (p.has_to) Address{ .bytes = p.to } else null,
        .nonce = if (p.has_nonce) p.nonce else null,
        .gas_limit = p.gas_limit,
        .value = std.mem.readInt(u256, &p.value, .big),
        .gas_price = std.mem.readInt(u256, &p.gas_price, .big),
        .max_fee_per_gas = if (p.has_max_fee) std.mem.readInt(u256, &p.max_fee_per_gas, .big) else null,
        .max_priority_fee_per_gas = std.mem.readInt(u256, &p.max_priority_fee_per_gas, .big),
        .input = input,
        .access_list = try decodeAccessList(arena, tx),
        .blob_hashes = blob_hashes,
        .max_fee_per_blob_gas = if (tx.max_fee_per_blob_gas) |cap| std.mem.readInt(u256, cap, .big) else null,
        .authorizations = try decodeAuthorizations(arena, tx),
        .disable_balance_check = p.disable_balance_check,
    };
}

/// For each transaction, the latest lower one that writes an account it reads: the
/// previous transaction of its sender, or a transfer to its sender or recipient.
/// The scheduler runs a hinted transaction after the one it names. A wrong hint
/// costs time, never correctness.
fn dependencyHints(arena: std.mem.Allocator, txs: []const Transaction) ![]const ?u32 {
    const hints = try arena.alloc(?u32, txs.len);
    var writers: std.AutoHashMapUnmanaged([20]u8, u32) = .empty;
    try writers.ensureTotalCapacity(arena, std.math.cast(u32, 2 * txs.len) orelse return error.TooManyTransactions);
    for (txs, hints, 0..) |tx, *hint, index| {
        hint.* = writers.get(tx.from.bytes);
        if (tx.to) |to| {
            if (writers.get(to.bytes)) |writer| hint.* = @max(hint.* orelse writer, writer);
            if (tx.value != 0) writers.putAssumeCapacity(to.bytes, @intCast(index));
        }
        writers.putAssumeCapacity(tx.from.bytes, @intCast(index));
    }
    return hints;
}

fn fillTxResult(out: *BlockTxResultFFI, receipt: *const Receipt, extra: *Extra) !void {
    out.success = receipt.success;
    out.gas_used = receipt.gas_used;
    out.gas_left = extra.gas_left;
    if (extra.output.len > 0) {
        // The result takes the buffer the worker allocated.
        out.output = extra.output.ptr;
        out.output_len = extra.output.len;
        extra.output = &.{};
    }
    if (extra.created) |address| {
        out.created_address = address.bytes;
        out.has_created_address = true;
    }
    if (receipt.logs.len == 0) return;
    const logs = try allocator.alloc(api.LogEntry, receipt.logs.len);
    for (logs, receipt.logs) |*entry, item| entry.* = .{
        .address = item.address.bytes,
        .topics = emptyPtr([32]u8),
        .topics_len = 0,
        .data = emptyPtr(u8),
        .data_len = 0,
    };
    out.logs = logs.ptr;
    out.logs_len = logs.len;
    for (logs, receipt.logs) |*entry, item| {
        if (item.topics.len > 0) {
            const topics = try allocator.alloc([32]u8, item.topics.len);
            for (topics, item.topics) |*dst, topic| std.mem.writeInt(u256, dst, topic, .big);
            entry.topics = topics.ptr;
            entry.topics_len = topics.len;
        }
        if (item.data.len > 0) {
            entry.data = (try allocator.dupe(u8, item.data)).ptr;
            entry.data_len = item.data.len;
        }
    }
}

/// Copy the validated rows' receipts into a C result before `install()`.
fn buildResultFromRows(rows: anytype, extras: []Extra, stats: Executor.Stats, threads: u32) !*BlockResultFFI {
    const out = try allocator.create(BlockResultFFI);
    out.* = .{
        .results = emptyPtr(BlockTxResultFFI),
        .results_len = 0,
        .gas_used = 0,
        .threads = threads,
        .executions = stats.executions,
        .reexecutions = stats.reexecutions,
        .validations = stats.validations,
    };
    errdefer free(out);
    if (rows.len == 0) return out;
    const results = try allocator.alloc(BlockTxResultFFI, rows.len);
    for (results) |*result| result.* = .{
        .success = false,
        .gas_used = 0,
        .gas_left = 0,
        .output = emptyPtr(u8),
        .output_len = 0,
        .logs = emptyPtr(api.LogEntry),
        .logs_len = 0,
        .created_address = @splat(0),
        .has_created_address = false,
    };
    out.results = results.ptr;
    out.results_len = results.len;
    for (results, rows, extras) |*result, *row, *extra| {
        try fillTxResult(result, &row.result, extra);
        out.gas_used = std.math.add(u64, out.gas_used, row.result.gas_used) catch return error.GasOverflow;
    }
    return out;
}

/// Build an empty C result for a 0-tx block.
fn buildEmptyResult() !*BlockResultFFI {
    const out = try allocator.create(BlockResultFFI);
    out.* = .{
        .results = emptyPtr(BlockTxResultFFI),
        .results_len = 0,
        .gas_used = 0,
        .threads = 0,
        .executions = 0,
        .reexecutions = 0,
        .validations = 0,
    };
    return out;
}

/// Free a result of `execute`.
pub fn free(result: *BlockResultFFI) void {
    for (result.results[0..result.results_len]) |tx| {
        if (tx.output_len > 0) allocator.free(tx.output[0..tx.output_len]);
        if (tx.logs_len == 0) continue;
        for (tx.logs[0..tx.logs_len]) |entry| {
            if (entry.topics_len > 0) allocator.free(entry.topics[0..entry.topics_len]);
            if (entry.data_len > 0) allocator.free(entry.data[0..entry.data_len]);
        }
        allocator.free(tx.logs[0..tx.logs_len]);
    }
    if (result.results_len > 0) allocator.free(result.results[0..result.results_len]);
    allocator.destroy(result);
}

/// The transaction whose last incarnation failed with `err`, when one did.
fn failedIndex(extras: []const Extra, err: anyerror) ?usize {
    for (extras, 0..) |extra, index| {
        const failure = extra.failure orelse continue;
        if (failure == err) return index;
    }
    return null;
}

/// Execute `txs` in order on `threads` Block-STM workers and install the post-state
/// in `base`. On error `base` is unchanged, and `failed_tx` names the transaction
/// that made the block invalid when the error belongs to one.
pub fn execute(
    base: *Database,
    info: evm.BlockInfo,
    context: evm.TransactionContext,
    raw: []const BlockTxFFI,
    threads: u32,
    failed_tx: *?usize,
) !*BlockResultFFI {
    return executeWithSink(base, info, context, raw, threads, null, failed_tx);
}

pub fn executeWithSink(
    base: *Database,
    info: evm.BlockInfo,
    context: evm.TransactionContext,
    raw: []const BlockTxFFI,
    threads: u32,
    touched: ?TouchedSink,
    failed_tx: *?usize,
) !*BlockResultFFI {
    failed_tx.* = null;
    if (threads == 0 or threads > max_threads) return error.InvalidThreadCount;
    if (raw.len == 0) return buildEmptyResult();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const eips = evm.Eips{ .hardfork = hardfork };
    const max_blob_gas = eips.max_blob_gas();
    var block_blob_gas: u64 = 0;

    const txs = try arena.alloc(Transaction, raw.len);
    const offsets = try arena.alloc(usize, raw.len);
    var tuples: std.ArrayList(evm.Authorization) = .empty;
    for (txs, offsets, raw, 0..) |*tx, *offset, *source, index| {
        tx.* = decodeTx(arena, source) catch |err| {
            failed_tx.* = index;
            return err;
        };
        if (tx.tx_type == 3) {
            const tx_blob_gas = std.math.mul(
                u64,
                @intCast(tx.blob_hashes.len),
                primitives.Blob.BLOB_GAS_PER_BLOB,
            ) catch {
                failed_tx.* = index;
                return error.BlockBlobGasLimitExceeded;
            };
            block_blob_gas = std.math.add(u64, block_blob_gas, tx_blob_gas) catch {
                failed_tx.* = index;
                return error.BlockBlobGasLimitExceeded;
            };
            if (block_blob_gas > max_blob_gas) {
                failed_tx.* = index;
                return error.BlockBlobGasLimitExceeded;
            }
        }
        offset.* = tuples.items.len;
        try tuples.appendSlice(arena, tx.authorizations);
    }
    const authorities = try arena.alloc(?Address, tuples.items.len);
    try Executor.recover(allocator, threads, info.chain_id, tuples.items, authorities);

    const extras = try allocator.alloc(Extra, raw.len);
    defer {
        for (extras) |*extra| extra.clear();
        allocator.free(extras);
    }
    @memset(extras, .{});
    const receipts = try allocator.alloc(Receipt, raw.len);
    defer {
        for (receipts) |*receipt| receipt.deinit(allocator);
        allocator.free(receipts);
    }
    @memset(receipts, .{});

    var ctx: Context = .{
        .txs = txs,
        .info = info,
        .context = context,
        .authorities = authorities,
        .offsets = offsets,
        .hints = try dependencyHints(arena, txs),
        .extras = extras,
        .threads = threads,
        .touched = touched,
    };
    errdefer if (ctx.built) |built| free(built);

    const io = std.Io.Threaded.global_single_threaded.io();
    _ = Executor.run(allocator, io, threads, base, info.coinbase.bytes, receipts, &ctx) catch |err| {
        failed_tx.* = ctx.failed_tx orelse failedIndex(extras, err);
        return err;
    };
    const built = ctx.built orelse return error.MissingExecution;
    ctx.built = null;
    return built;
}

test "block execution equals serial tx_runner execution with access list and EIP-7702 transactions" {
    const testing = std.testing;
    try evm.kzg_setup.init();
    const alice = Address{ .bytes = @splat(0xa1) };
    const carol = Address{ .bytes = @splat(0xc3) };
    const bob = Address{ .bytes = @splat(0xb2) };
    const counter = Address{ .bytes = @splat(0xc1) };
    const reader = Address{ .bytes = @splat(0xc2) };
    // Return two consecutive BALANCE(COINBASE) results. The block API defers tips,
    // while the serial oracle credits them directly after each transaction.
    const reads = [_]u8{ 0x41, 0x31, 0x5f, 0x52, 0x41, 0x31, 0x60, 32, 0x52, 0x60, 64, 0x5f, 0xf3 };
    const delegate = Address{ .bytes = @splat(0xd7) };
    const coinbase = Address{ .bytes = @splat(0xcb) };
    // PUSH1 0 SLOAD PUSH1 1 ADD DUP1 PUSH1 0 SSTORE PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN
    const counter_code = [_]u8{ 0x60, 0, 0x54, 0x60, 1, 0x01, 0x80, 0x60, 0, 0x55, 0x60, 0, 0x52, 0x60, 0x20, 0x60, 0, 0xf3 };
    // PUSH1 42 PUSH0 SSTORE STOP: the code an authority delegates to.
    const delegate_code = [_]u8{ 0x60, 0x2a, 0x5f, 0x55, 0x00 };

    var signed = try primitives.Authorization.createAuthorization(testing.allocator, 1, delegate, 0, @splat(0x42));
    signed.v -= 27;
    const authority = try signed.authority();
    const tuple = [_]api.AuthorizationFFI{.{
        .chain_id = signed.chain_id,
        .address = signed.address.bytes,
        .nonce = signed.nonce,
        .y_parity = @intCast(signed.v),
        .r = signed.r,
        .s = signed.s,
    }};
    const slot_zero = [_][32]u8{@splat(0)};
    const warmed = [_]api.AccessListEntryFFI{.{
        .address = counter.bytes,
        .storage_keys = &slot_zero,
        .storage_keys_len = 1,
    }};

    const Build = struct {
        fn word(value: u64) [32]u8 {
            var out: [32]u8 = @splat(0);
            std.mem.writeInt(u64, out[24..32], value, .big);
            return out;
        }
        fn tx(tx_type: u8, from: Address, nonce: u64, to: Address, value: u64) BlockTxFFI {
            return .{
                .params = .{
                    .tx_type = tx_type,
                    .from = from.bytes,
                    .to = to.bytes,
                    .has_to = true,
                    .nonce = nonce,
                    .has_nonce = true,
                    .gas_limit = 300_000,
                    .value = word(value),
                    .gas_price = word(if (tx_type < 2) 12 else 0),
                    .max_fee_per_gas = word(20),
                    .has_max_fee = tx_type >= 2,
                    .max_priority_fee_per_gas = word(if (tx_type >= 2) 2 else 0),
                    .input = null,
                    .input_len = 0,
                    .disable_balance_check = false,
                },
                .access_list = null,
                .access_list_len = 0,
                .blob_hashes = null,
                .blob_hashes_len = 0,
                .max_fee_per_blob_gas = null,
                .authorizations = null,
                .authorizations_len = 0,
            };
        }
    };
    var raw = [_]BlockTxFFI{
        Build.tx(2, alice, 0, bob, 1000),
        Build.tx(4, carol, 0, bob, 0),
        Build.tx(2, alice, 1, authority, 0),
        Build.tx(1, carol, 1, counter, 0),
        Build.tx(2, alice, 2, counter, 0),
        Build.tx(0, carol, 2, counter, 0),
        Build.tx(2, alice, 3, reader, 0),
    };
    raw[1].authorizations = &tuple;
    raw[1].authorizations_len = tuple.len;
    raw[3].access_list = &warmed;
    raw[3].access_list_len = warmed.len;

    const info: evm.BlockInfo = .{
        .number = 1,
        .timestamp = 0,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .base_fee = 10,
        .prev_randao = @splat(0),
        .chain_id = 1,
    };
    const context: evm.TransactionContext = .{ .gas_limit = 30_000_000, .coinbase = coinbase, .chain_id = 1 };
    const Seed = struct {
        fn state(db: *Database, senders: []const Address, contracts: []const struct { Address, []const u8 }) !void {
            for (senders) |sender| try db.set_balance(sender.bytes, 1_000_000_000_000);
            for (contracts) |contract| {
                var account = Account.zero();
                account.nonce = 1;
                account.code_hash = try db.set_code(contract[1]);
                try db.set_account(contract[0].bytes, account);
            }
        }
    };
    const senders = [_]Address{ alice, carol };
    const contracts = [_]struct { Address, []const u8 }{
        .{ counter, &counter_code },
        .{ delegate, &delegate_code },
        .{ reader, &reads },
    };

    // The oracle: the same transactions through `tx_runner.executeTx`, in order.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var oracle = Database.init(testing.allocator);
    defer oracle.deinit();
    try Seed.state(&oracle, &senders, &contracts);
    const serial = try testing.allocator.create(evm.MainnetEvm);
    defer testing.allocator.destroy(serial);
    serial.* = try evm.MainnetEvm.init(testing.allocator, &oracle, info, context, 0, Address.ZERO_ADDRESS);
    defer serial.deinit();
    serial.call_arena.tracer = @ptrCast(&serial.tracer);
    var expected: [raw.len]tx_runner.TxResult = undefined;
    var filled: usize = 0;
    defer for (expected[0..filled]) |*result| result.deinit(testing.allocator);
    for (&raw, &expected) |*source, *result| {
        const decoded = try decodeTx(arena_state.allocator(), source);
        result.* = try tx_runner.executeTx(evm.MainnetEvm, testing.allocator, serial, decoded);
        filled += 1;
    }
    const balances = expected[raw.len - 1].output;
    try testing.expectEqual(@as(usize, 64), balances.len);
    try testing.expectEqualSlices(u8, balances[0..32], balances[32..64]);
    var tips: u256 = 0;
    for (expected[0 .. raw.len - 1]) |prior| tips += @as(u256, prior.gas_used) * 2;
    try testing.expectEqual(tips, std.mem.readInt(u256, balances[0..32], .big));
    // The authority now delegates, and the call to it stored 42 in its own storage.
    try testing.expectEqual(delegate, (try oracle.get_account(authority.bytes)).?.delegated_address.?);
    try testing.expectEqual(@as(u256, 42), try oracle.get_storage(authority.bytes, 0));
    try testing.expectEqual(@as(u256, 3), try oracle.get_storage(counter.bytes, 0));

    for ([_]u32{ 1, 2, 4, 8 }) |threads| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try Seed.state(&db, &senders, &contracts);
        var failed: ?usize = null;
        const result = try execute(&db, info, context, &raw, threads, &failed);
        defer free(result);
        try testing.expectEqual(@as(usize, raw.len), result.results_len);
        for (result.results[0..result.results_len], &expected) |got, want| {
            try testing.expectEqual(want.success, got.success);
            try testing.expectEqual(want.gas_used, got.gas_used);
            try testing.expectEqual(want.gas_left, got.gas_left);
            try testing.expectEqualSlices(u8, want.output, got.output[0..got.output_len]);
            try testing.expectEqual(want.logs.len, got.logs_len);
        }
        try testing.expectEqual(try oracle.get_state_root(), try db.get_state_root());
    }

    // An invalid transaction rejects the block and leaves the database as it was.
    var rejected = Database.init(testing.allocator);
    defer rejected.deinit();
    try Seed.state(&rejected, &senders, &contracts);
    const root_before = try rejected.get_state_root();
    raw[4].params.nonce = 9;
    var failed: ?usize = null;
    try testing.expectError(error.NonceMismatch, execute(&rejected, info, context, &raw, 4, &failed));
    try testing.expectEqual(@as(?usize, 4), failed);
    try testing.expectEqual(root_before, try rejected.get_state_root());
    raw[4].params.nonce = 2;

    // Exceeding the block gas limit rejects the block at the offending tx and leaves base untouched.
    var tight_info = info;
    tight_info.gas_limit = 310_000;
    failed = null;
    try testing.expectError(error.GasLimitExceedsBlock, execute(&rejected, tight_info, context, &raw, 4, &failed));
    try testing.expectEqual(@as(?usize, 1), failed);
    try testing.expectEqual(root_before, try rejected.get_state_root());

    // EIP-3607: a sender with deployed non-delegated contract code is rejected.
    var code_sender_tx = [_]BlockTxFFI{Build.tx(2, counter, 1, bob, 0)};
    failed = null;
    try testing.expectError(error.SenderHasCode, execute(&rejected, info, context, &code_sender_tx, 1, &failed));
    try testing.expectEqual(@as(?usize, 0), failed);
    try testing.expectEqual(root_before, try rejected.get_state_root());

    // EIP-7702 type-4 transactions must have a recipient and non-empty authorization list.
    var bad_auth_tx = [_]BlockTxFFI{Build.tx(4, alice, 0, bob, 0)};
    failed = null;
    try testing.expectError(error.EmptyAuthorizationList, execute(&rejected, info, context, &bad_auth_tx, 1, &failed));
    try testing.expectEqual(@as(?usize, 0), failed);
}

test "decodeTx rejects every malformed BlockTxFFI with its exact DecodeError" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base_tx = BlockTxFFI{
        .params = .{
            .from = @splat(0x11),
            .to = @splat(0x22),
            .has_to = true,
            .value = @splat(0),
            .input = null,
            .input_len = 0,
            .gas_limit = 21_000,
            .gas_price = @splat(0),
            .max_fee_per_gas = @splat(0),
            .max_priority_fee_per_gas = @splat(0),
            .has_max_fee = true,
            .nonce = 0,
            .has_nonce = true,
            .tx_type = 2,
            .disable_balance_check = false,
        },
        .access_list = null,
        .access_list_len = 0,
        .blob_hashes = null,
        .blob_hashes_len = 0,
        .max_fee_per_blob_gas = null,
        .authorizations = null,
        .authorizations_len = 0,
    };

    // 1. InvalidTransactionType (> 4)
    var tx = base_tx;
    tx.params.tx_type = 5;
    try testing.expectError(error.InvalidTransactionType, decodeTx(arena, &tx));

    // 2. MissingMaxFeePerGas (type >= 2 with has_max_fee = false)
    tx = base_tx;
    tx.params.has_max_fee = false;
    try testing.expectError(error.MissingMaxFeePerGas, decodeTx(arena, &tx));

    // 3. NullInput (input_len > 0 with null ptr)
    tx = base_tx;
    tx.params.input_len = 4;
    try testing.expectError(error.NullInput, decodeTx(arena, &tx));

    // 4. AccessListNotAllowed (type 0 with access_list_len > 0)
    tx = base_tx;
    tx.params.tx_type = 0;
    tx.access_list_len = 1;
    try testing.expectError(error.AccessListNotAllowed, decodeTx(arena, &tx));

    // 5. NullAccessList (type 1 with access_list_len > 0 and null ptr)
    tx = base_tx;
    tx.params.tx_type = 1;
    tx.access_list_len = 1;
    try testing.expectError(error.NullAccessList, decodeTx(arena, &tx));

    // 6. NullStorageKeys (access list entry has storage_keys_len > 0 and null ptr)
    const bad_al = [_]api.AccessListEntryFFI{.{
        .address = @splat(0x33),
        .storage_keys = null,
        .storage_keys_len = 1,
    }};
    tx = base_tx;
    tx.access_list = &bad_al;
    tx.access_list_len = 1;
    try testing.expectError(error.NullStorageKeys, decodeTx(arena, &tx));

    // 7. BlobFieldsNotAllowed (type 2 with blob_hashes_len > 0 or non-null max_fee_per_blob_gas)
    const cap_bytes: [32]u8 = @splat(0);
    tx = base_tx;
    tx.max_fee_per_blob_gas = &cap_bytes;
    try testing.expectError(error.BlobFieldsNotAllowed, decodeTx(arena, &tx));

    // 8. BlobContractCreation (type 3 with has_to = false)
    tx = base_tx;
    tx.params.tx_type = 3;
    tx.params.has_to = false;
    tx.blob_hashes_len = 1;
    try testing.expectError(error.BlobContractCreation, decodeTx(arena, &tx));

    // 9. EmptyBlobList (type 3 with blob_hashes_len == 0)
    tx = base_tx;
    tx.params.tx_type = 3;
    try testing.expectError(error.EmptyBlobList, decodeTx(arena, &tx));

    // 10. NullBlobHashes (type 3 with blob_hashes_len > 0 and null ptr)
    tx = base_tx;
    tx.params.tx_type = 3;
    tx.blob_hashes_len = 1;
    try testing.expectError(error.NullBlobHashes, decodeTx(arena, &tx));

    // 11. AuthorizationContractCreation (type 4 with has_to = false)
    tx = base_tx;
    tx.params.tx_type = 4;
    tx.params.has_to = false;
    tx.authorizations_len = 1;
    try testing.expectError(error.AuthorizationContractCreation, decodeTx(arena, &tx));

    // 12. EmptyAuthorizationList (type 4 with authorizations_len == 0)
    tx = base_tx;
    tx.params.tx_type = 4;
    try testing.expectError(error.EmptyAuthorizationList, decodeTx(arena, &tx));

    // 13. AuthorizationsNotAllowed (type 2 with authorizations_len > 0)
    tx = base_tx;
    tx.authorizations_len = 1;
    try testing.expectError(error.AuthorizationsNotAllowed, decodeTx(arena, &tx));

    // 14. NullAuthorizations (type 4 with authorizations_len > 0 and null ptr)
    tx = base_tx;
    tx.params.tx_type = 4;
    tx.authorizations_len = 1;
    try testing.expectError(error.NullAuthorizations, decodeTx(arena, &tx));

    // 15. BlockBlobGasLimitExceeded: execute() rejects a block with > max blobs and leaves DB untouched.
    var db = Database.init(testing.allocator);
    defer db.deinit();
    var hashes: [16][32]u8 = @splat([_]u8{0x01} ++ @as([31]u8, @splat(0xaa)));
    var blob_tx = base_tx;
    blob_tx.params.tx_type = 3;
    blob_tx.blob_hashes = &hashes;
    blob_tx.blob_hashes_len = hashes.len;
    const blob_block = [_]BlockTxFFI{blob_tx};
    var failed: ?usize = null;
    try testing.expectError(error.BlockBlobGasLimitExceeded, execute(&db, .{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = Address.ZERO_ADDRESS,
        .base_fee = 1,
        .prev_randao = @splat(0),
        .blob_base_fee = 1,
    }, .{
        .gas_limit = 30_000_000,
        .coinbase = Address.ZERO_ADDRESS,
        .chain_id = 1,
    }, &blob_block, 1, &failed));
    try testing.expectEqual(@as(?usize, 0), failed);
}
