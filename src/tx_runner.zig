//! First-class Ethereum transaction and block-envelope runner for Guillotine.
//!
//! Encapsulates full transaction execution semantics (Legacy, EIP-2930, EIP-1559,
//! EIP-4844, EIP-7702) over any `Evm(config)` specialization — including custom
//! `EvmConfig.DatabaseType` implementations — so downstream clients, RPC nodes,
//! FFI consumers, and block runners share one verified implementation.

const std = @import("std");
const primitives = @import("voltaire");
const Account = @import("storage/database_interface_account.zig").Account;
const eips_mod = @import("eips_and_hardforks/eips.zig");
const AuthorizationProcessorFor = @import("eips_and_hardforks/authorization_processor.zig").AuthorizationProcessorFor;
const call_result_mod = @import("frame/call_result.zig");
const frame_tx_state_mod = @import("frame/frame_tx_state.zig");
const fork_gas = @import("frame/fork_gas.zig");

const Address = primitives.Address;
const Authorization = primitives.Authorization.Authorization;

pub const FrameMode = frame_tx_state_mod.FrameMode;
pub const TxFrame = frame_tx_state_mod.TxFrame;
pub const Eip8288Claim = frame_tx_state_mod.Eip8288Claim;
pub const FrameTxState = frame_tx_state_mod.FrameTxState;
pub const MAX_FRAMES = frame_tx_state_mod.MAX_FRAMES;
pub const MAX_VERIFY_GAS = frame_tx_state_mod.MAX_VERIFY_GAS;
pub const ENTRY_POINT_ADDRESS = frame_tx_state_mod.ENTRY_POINT_ADDRESS;
pub const EIP8250_NONCE_MANAGER = frame_tx_state_mod.EIP8250_NONCE_MANAGER;
pub const keyedNonceSlot = frame_tx_state_mod.keyedNonceSlot;

/// Pluggable EIP-8288 block-level recursive STARK / leanPCS proof verifier hook.
pub const ProofVerifier = struct {
    context: ?*anyopaque = null,
    verify: *const fn (
        context: ?*anyopaque,
        claims: []const Eip8288Claim,
        proof: []const u8,
    ) bool,
};

pub const SYSTEM_ADDRESS = Address{
    .bytes = .{
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe,
    },
};

pub const AccessListEntry = struct {
    address: Address,
    storage_keys: []const u256 = &.{},
};

pub const Withdrawal = struct {
    address: Address,
    amount_wei: u256,
};

pub const Transaction = struct {
    tx_type: u8 = 0,
    from: Address,
    to: ?Address = null,
    nonce: ?u64 = null,
    /// EIP-8250 parallel 192-bit nonce lane (Bogotá / EIP-8141 Frame Transactions).
    nonce_key: u192 = 0,
    gas_limit: u64,
    gas_price: u256 = 0,
    max_fee_per_gas: ?u256 = null,
    max_priority_fee_per_gas: u256 = 0,
    value: u256 = 0,
    input: []const u8 = &.{},
    access_list: []const AccessListEntry = &.{},
    blob_hashes: []const [32]u8 = &.{},
    /// EIP-4844 fee cap per unit of blob gas. When set, the transaction is rejected
    /// if the cap is below the block's blob base fee, and the sender must be able
    /// to afford every blob at the cap. Null skips both checks.
    max_fee_per_blob_gas: ?u256 = null,
    authorizations: []const Authorization = &.{},
    /// EIP-8141 ordered execution frames (required when `tx_type == 6`, 1..64 frames).
    frames: []const TxFrame = &.{},
    /// EIP-8288 dependency claims verified against `eip8288_proof` via `ExecuteOptions.proof_verifier`.
    eip8288_claims: []const Eip8288Claim = &.{},
    /// EIP-8288 block-level aggregated recursive proof bytes.
    eip8288_proof: []const u8 = &.{},
    /// When true, skips sender balance deduction inside reverting `simulateTx` calls
    /// (eth_call / estimation). Rejected on committing `executeTx` calls to prevent
    /// unbacked ETH minting.
    disable_balance_check: bool = false,
};

pub const TxResult = struct {
    success: bool,
    gas_used: u64,
    gas_left: u64,
    effective_gas_price: u256,
    refund: u64,
    output: []const u8,
    created_address: ?Address = null,
    logs: []const call_result_mod.Log = &.{},
    trace: ?call_result_mod.ExecutionTrace = null,

    pub fn deinit(self: *TxResult, allocator: std.mem.Allocator) void {
        if (self.output.len > 0) allocator.free(self.output);
        if (self.logs.len > 0) call_result_mod.freeLogs(allocator, self.logs);
        if (self.trace) |*t| t.deinit();
        self.* = undefined;
    }
};

pub const TxError = error{
    GasLimitExceedsCap,
    GasBelowIntrinsic,
    GasLimitExceedsBlock,
    MaxFeeBelowBaseFee,
    MaxFeePerBlobGasBelowBlobBaseFee,
    PriorityFeeExceedsMaxFee,
    InsufficientBalance,
    BalanceCheckBypassNotAllowed,
    NonceMismatch,
    NonceOverflow,
    SenderHasCode,
    InvalidTransactionType,
    AccessListNotAllowed,
    InvalidBlobTransaction,
    InvalidAuthorizationTransaction,
    InvalidFrameTransaction,
    NotApproved,
    InvalidProof,
    InitcodeTooLarge,
    SystemContractMissing,
    SystemCallFailed,
    HostFailure,
    OutOfMemory,
};

/// Validate fork-aware transaction envelope invariants (Types 0..4) shared by
/// serial `tx_runner` and parallel `evm_c_api_block`.
pub fn validateTxEnvelope(
    eips: eips_mod.Eips,
    hardfork: @TypeOf(eips.hardfork),
    tx: Transaction,
    block_blob_base_fee: u256,
) TxError!void {
    if (tx.tx_type > 4) return error.InvalidTransactionType;
    switch (tx.tx_type) {
        0 => {
            if (tx.access_list.len > 0) return error.AccessListNotAllowed;
            if (tx.max_fee_per_gas != null) return error.InvalidTransactionType;
            if (tx.blob_hashes.len > 0 or tx.max_fee_per_blob_gas != null) return error.InvalidBlobTransaction;
            if (tx.authorizations.len > 0) return error.InvalidAuthorizationTransaction;
        },
        1 => {
            if (!eips.is_eip_active(2930)) return error.InvalidTransactionType;
            if (tx.max_fee_per_gas != null) return error.InvalidTransactionType;
            if (tx.blob_hashes.len > 0 or tx.max_fee_per_blob_gas != null) return error.InvalidBlobTransaction;
            if (tx.authorizations.len > 0) return error.InvalidAuthorizationTransaction;
        },
        2 => {
            if (!eips.eip_1559_is_enabled()) return error.InvalidTransactionType;
            if (tx.max_fee_per_gas == null) return error.InvalidTransactionType;
            if (tx.access_list.len > 0 and !eips.is_eip_active(2930)) return error.AccessListNotAllowed;
            if (tx.blob_hashes.len > 0 or tx.max_fee_per_blob_gas != null) return error.InvalidBlobTransaction;
            if (tx.authorizations.len > 0) return error.InvalidAuthorizationTransaction;
        },
        3 => {
            if (!eips.is_eip_active(4844)) return error.InvalidBlobTransaction;
            if (tx.max_fee_per_gas == null) return error.InvalidTransactionType;
            if (tx.access_list.len > 0 and !eips.is_eip_active(2930)) return error.AccessListNotAllowed;
            if (tx.authorizations.len > 0) return error.InvalidAuthorizationTransaction;
            eips.validate_blob_gas(
                true,
                tx.blob_hashes,
                tx.max_fee_per_blob_gas orelse block_blob_base_fee,
                block_blob_base_fee,
                tx.to,
            ) catch |err| switch (err) {
                error.MaxFeePerBlobGasTooLow => return error.MaxFeePerBlobGasBelowBlobBaseFee,
                else => return error.InvalidBlobTransaction,
            };
        },
        4 => {
            if (!eips.is_eip_active(7702)) return error.InvalidAuthorizationTransaction;
            if (tx.max_fee_per_gas == null) return error.InvalidTransactionType;
            if (tx.access_list.len > 0 and !eips.is_eip_active(2930)) return error.AccessListNotAllowed;
            if (tx.blob_hashes.len > 0 or tx.max_fee_per_blob_gas != null) return error.InvalidBlobTransaction;
            if (tx.to == null or tx.authorizations.len == 0) return error.InvalidAuthorizationTransaction;
        },
        else => return error.InvalidTransactionType,
    }
    eips.validate_transaction_gas_limit(tx.gas_limit) catch return error.GasLimitExceedsCap;
    if (tx.to == null and hardfork.isAtLeast(.SHANGHAI) and tx.input.len > primitives.GasConstants.MaxInitcodeSize) {
        return error.InitcodeTooLarge;
    }
}

/// Compute effective EIP-1559 or legacy gas price with EIP-1559 fee validation.
pub fn computeEffectiveGasPrice(tx: Transaction, base_fee: u256) TxError!u256 {
    const max_fee = tx.max_fee_per_gas orelse return tx.gas_price;
    if (tx.max_priority_fee_per_gas > max_fee) return error.PriorityFeeExceedsMaxFee;
    if (max_fee < base_fee) return error.MaxFeeBelowBaseFee;
    const cap = std.math.add(u256, base_fee, tx.max_priority_fee_per_gas) catch max_fee;
    return @min(max_fee, cap);
}

/// Compute intrinsic gas cost and EIP-7623 calldata floor for a transaction.
/// On Amsterdam+ applies EIP-2780 resource-based intrinsic gas breakdown.
pub fn computeGasSchedule(eips: eips_mod.Eips, tx: Transaction) struct { intrinsic: u64, floor: u64 } {
    const is_create = tx.to == null;
    const tokens = eips.tokens_in_calldata(tx.input);
    var list_gas: u128 = 0;
    for (tx.access_list) |entry| {
        list_gas += 2400 + @as(u128, entry.storage_keys.len) * 1900;
    }
    list_gas += @as(u128, tx.authorizations.len) * 25_000;
    const base_intrinsic = eips.tx_intrinsic_base_gas(tx.from, tx.to, tx.value);
    const intrinsic_wide: u128 = @as(u128, base_intrinsic) +
        @as(u128, eips.calldata_gas_cost(tokens, is_create, tx.input.len)) + list_gas;
    const intrinsic: u64 = if (intrinsic_wide > std.math.maxInt(u64))
        std.math.maxInt(u64)
    else
        @intCast(intrinsic_wide);
    return .{ .intrinsic = intrinsic, .floor = eips.tx_floor_gas_cost(tx.from, tx.to, tx.value, tokens) };
}

fn prewarmTransaction(comptime EvmType: type, vm: *EvmType, eips: eips_mod.Eips, tx: Transaction) !void {
    if (tx.access_list.len == 0 and comptime @hasDecl(EvmType, "prewarmTransactionFast")) {
        if (vm.prewarmTransactionFast(tx.from, tx.to, vm.block_info.coinbase)) return;
    }
    try vm.warmPrecompiles();
    try eips.pre_warm_transaction_addresses(&vm.access_list, tx.from, tx.to, vm.block_info.coinbase);
    for (tx.access_list) |entry| {
        try vm.access_list.pre_warm_addresses(&[_]Address{entry.address});
        for (entry.storage_keys) |slot| _ = try vm.access_list.access_storage_slot(entry.address, slot);
    }
}

pub const ExecuteOptions = struct {
    clone_output: bool = true,
    clone_logs: bool = true,
    proof_verifier: ?ProofVerifier = null,
};

/// Validate and execute a full Ethereum transaction on `vm`, committing state changes
/// and returning an owned `TxResult`. Caller must call `result.deinit(allocator)`.
/// Rejects `tx.disable_balance_check == true` to prevent unbacked ETH minting; use
/// `simulateTx` for reverting eth_call simulations.
pub fn executeTx(
    comptime EvmType: type,
    allocator: std.mem.Allocator,
    vm: *EvmType,
    tx: Transaction,
) TxError!TxResult {
    return executeTxWithOptions(EvmType, allocator, vm, tx, .{});
}

/// Execute a transaction inside a guaranteed-reverting ephemeral view/snapshot
/// (`eth_call` / gas estimation). Permits `tx.disable_balance_check == true`
/// because all state mutations are unconditionally discarded on return.
pub fn simulateTx(
    comptime EvmType: type,
    allocator: std.mem.Allocator,
    vm: *EvmType,
    tx: Transaction,
    options: ExecuteOptions,
) TxError!TxResult {
    const mark = vm.statefulSnapshot() catch return error.HostFailure;
    defer vm.statefulRevert(mark);
    const previous = vm.suppress_dump;
    vm.suppress_dump = true;
    defer vm.suppress_dump = previous;
    const db = vm.database;
    if (comptime @hasDecl(EvmType.Db, "begin_ephemeral_view") and @hasDecl(EvmType.Db, "discard_ephemeral_view")) {
        db.begin_ephemeral_view() catch return error.HostFailure;
        defer db.discard_ephemeral_view();
        return executeTxInternal(EvmType, allocator, vm, tx, options, true);
    }
    const depth = db.snapshot_depth();
    _ = db.create_snapshot() catch return error.HostFailure;
    defer db.revert_to_depth(depth);
    return executeTxInternal(EvmType, allocator, vm, tx, options, true);
}

/// Validate and execute a full Ethereum transaction with control over whether
/// return bytes and logs are heap-cloned into the returned `TxResult`.
pub fn executeTxWithOptions(
    comptime EvmType: type,
    allocator: std.mem.Allocator,
    vm: *EvmType,
    tx: Transaction,
    options: ExecuteOptions,
) TxError!TxResult {
    return executeTxInternal(EvmType, allocator, vm, tx, options, false);
}

/// Only a reverting simulation may estimate beyond the current block budget.
/// Block executors additionally enforce the remaining cumulative gas limit.
fn validateBlockLimit(requested: u64, limit: u64, simulation: bool) TxError!void {
    if (!simulation and requested > limit) return error.GasLimitExceedsBlock;
}

test "serial block gas admission uses the entire declared limit" {
    var prng = std.Random.DefaultPrng.init(7825);
    for (0..128) |_| {
        const limit = prng.random().int(u64);
        try validateBlockLimit(limit, limit, false);
        try validateBlockLimit(limit -| 1, limit, false);
        try validateBlockLimit(std.math.maxInt(u64), limit, true);
        if (limit < std.math.maxInt(u64)) {
            try testing.expectError(error.GasLimitExceedsBlock, validateBlockLimit(limit + 1, limit, false));
        }
    }
}

fn executeTxInternal(
    comptime EvmType: type,
    allocator: std.mem.Allocator,
    vm: *EvmType,
    tx: Transaction,
    options: ExecuteOptions,
    allow_balance_check_bypass: bool,
) TxError!TxResult {
    const hardfork = EvmType.Frame.config.hardfork;
    const eips = EvmType.eips_config;
    if (tx.disable_balance_check and !allow_balance_check_bypass) {
        return error.BalanceCheckBypassNotAllowed;
    }
    if (tx.tx_type == 6) {
        return executeFrameTxInternal(EvmType, allocator, vm, tx, options, allow_balance_check_bypass);
    }
    try validateTxEnvelope(eips, hardfork, tx, vm.block_info.blob_base_fee);
    try validateBlockLimit(tx.gas_limit, vm.block_info.gas_limit, allow_balance_check_bypass);

    const base_fee = if (eips.eip_1559_is_enabled()) vm.block_info.base_fee else 0;
    if (tx.max_fee_per_gas == null and tx.gas_price < base_fee) return error.MaxFeeBelowBaseFee;
    const effective_price = try computeEffectiveGasPrice(tx, base_fee);
    const schedule = computeGasSchedule(eips, tx);
    if (tx.gas_limit < @max(schedule.intrinsic, schedule.floor)) return error.GasBelowIntrinsic;

    vm.resetForTxKeepingTouches();
    // The next entry point may be call or simulate on this same VM.
    // Keep block-level dump touches but discard transaction-local state.
    defer vm.discardTransactionState();
    const db = vm.database;
    var sender = (db.get_account(tx.from.bytes) catch return error.HostFailure) orelse Account.zero();
    // EIP-3607: reject transactions from accounts with code. A delegated EOA
    // may send only while EIP-7702 is active (same rule as `Evm.call`).
    if (EvmType.senderHasCode(sender)) return error.SenderHasCode;
    if (tx.nonce) |expected| {
        if (sender.nonce != expected) return error.NonceMismatch;
    }
    const next_nonce = std.math.add(u64, sender.nonce, 1) catch return error.NonceOverflow;

    var blob_fee: u256 = 0;
    var max_blob_fee: u256 = 0;
    if (tx.max_fee_per_blob_gas) |cap| {
        if (cap < vm.block_info.blob_base_fee) return error.MaxFeePerBlobGasBelowBlobBaseFee;
    }
    if (tx.blob_hashes.len != 0) {
        const blob_gas: u256 = @as(u256, tx.blob_hashes.len) * 131_072;
        blob_fee = std.math.mul(u256, blob_gas, @as(u256, vm.block_info.blob_base_fee)) catch
            return error.InsufficientBalance;
        // The sender must cover the blobs at the cap, and is charged at the base fee.
        max_blob_fee = if (tx.max_fee_per_blob_gas) |cap|
            (std.math.mul(u256, blob_gas, cap) catch return error.InsufficientBalance)
        else
            blob_fee;
    }
    const max_price = tx.max_fee_per_gas orelse effective_price;
    const actual_gas_cost = std.math.mul(u256, @as(u256, tx.gas_limit), effective_price) catch
        return error.InsufficientBalance;
    const max_gas_cost = if (max_price == effective_price)
        actual_gas_cost
    else
        std.math.mul(u256, @as(u256, tx.gas_limit), max_price) catch return error.InsufficientBalance;
    const max_gas_and_blob = if (max_blob_fee == 0)
        max_gas_cost
    else
        std.math.add(u256, max_gas_cost, max_blob_fee) catch return error.InsufficientBalance;
    const max_upfront = if (tx.value == 0)
        max_gas_and_blob
    else
        std.math.add(u256, max_gas_and_blob, tx.value) catch return error.InsufficientBalance;
    const actual_upfront = if (blob_fee == 0)
        actual_gas_cost
    else
        std.math.add(u256, actual_gas_cost, blob_fee) catch return error.InsufficientBalance;
    if (!tx.disable_balance_check and sender.balance < max_upfront) return error.InsufficientBalance;

    // Fast path for plain 21,000-gas EOA-to-EOA transfers: single-pass in-place
    // balance/nonce update with zero snapshots and zero undo log entries.
    if (comptime eips.is_eip_active(161) and
        !EvmType.tracing_enabled and
        EvmType.Inspector == void and
        @hasDecl(EvmType.Db, "apply_plain_eoa_tx"))
    {
        if (tx.to) |to| {
            if (tx.input.len == 0 and
                tx.access_list.len == 0 and
                tx.authorizations.len == 0 and
                !tx.disable_balance_check and
                schedule.intrinsic == schedule.floor and
                vm.depth == 0 and
                vm.runtime_precompile_overrides.len == 0 and
                vm.stateful_precompile_dispatcher == null and
                vm.consensus_touched.items.len == 0 and
                !EvmType.hasComptimePrecompileOverride(to) and
                !EvmType.isBuiltinPrecompileActive(to))
            {
                const gas_used = schedule.intrinsic;
                const gas_fee = @as(u256, gas_used) * effective_price;
                const tip: u256 = if (eips.eip_1559_is_enabled())
                    effective_price -| @as(u256, vm.block_info.base_fee)
                else
                    effective_price;
                const coinbase_fee = @as(u256, gas_used) * tip;
                if (db.apply_plain_eoa_tx(
                    tx.from.bytes,
                    to.bytes,
                    vm.block_info.coinbase.bytes,
                    gas_fee + blob_fee,
                    tx.value,
                    next_nonce,
                    coinbase_fee,
                ) catch return error.HostFailure) {
                    configureVmContext(EvmType, vm, tx, effective_price);
                    vm.state_gas_reservoir = 0;
                    vm.state_gas_from_gas_left = 0;
                    vm.touchAddress(tx.from) catch return error.HostFailure;
                    vm.touchAddress(to) catch return error.HostFailure;
                    if (coinbase_fee > 0) vm.touchAddress(vm.block_info.coinbase) catch return error.HostFailure;
                    return TxResult{
                        .success = true,
                        .gas_used = gas_used,
                        .gas_left = tx.gas_limit - gas_used,
                        .effective_gas_price = effective_price,
                        .refund = 0,
                        .output = &.{},
                        .created_address = null,
                        .logs = &.{},
                        .trace = null,
                    };
                }
            }
        }
    }

    const depth = db.snapshot_depth();
    _ = db.create_snapshot() catch return error.HostFailure;
    errdefer db.revert_to_depth(depth);
    const mark = vm.statefulSnapshot() catch return error.HostFailure;
    errdefer vm.statefulRevert(mark);
    if (comptime @hasDecl(EvmType.Db, "debit_and_bump_nonce")) {
        db.debit_and_bump_nonce(
            tx.from.bytes,
            if (tx.disable_balance_check) 0 else actual_upfront,
            next_nonce,
        ) catch return error.HostFailure;
    } else {
        if (!tx.disable_balance_check) sender.balance -= actual_upfront;
        sender.nonce = next_nonce;
        db.set_account(tx.from.bytes, sender) catch return error.HostFailure;
    }
    vm.touchAddress(tx.from) catch return error.HostFailure;

    configureVmContext(EvmType, vm, tx, effective_price);
    const saved_skip = vm.skip_balance_checks;
    vm.skip_balance_checks = tx.disable_balance_check;
    defer vm.skip_balance_checks = saved_skip;
    const gas_split = eips.eip_8037_split_gas(tx.gas_limit, schedule.intrinsic);
    const exec_gas = gas_split.exec_gas;
    vm.state_gas_reservoir = gas_split.reservoir;
    vm.state_gas_from_gas_left = 0;
    var auth_refund: u64 = 0;
    var call_res = message: {
        if (tx.to) |to| {
            if (tx.input.len == 0 and tx.access_list.len == 0 and tx.authorizations.len == 0) {
                if (vm.plainTransfer(tx.from, to, tx.value, exec_gas) catch return error.HostFailure) |result| {
                    if (tx.value == 0) vm.touchAddress(to) catch return error.HostFailure;
                    break :message result;
                }
            }
        }
        prewarmTransaction(EvmType, vm, eips, tx) catch return error.HostFailure;
        auth_refund = try processAuthorizations(EvmType, allocator, vm, eips, tx);
        if (tx.to) |to| {
            const cached_non_delegated = if (comptime @hasDecl(EvmType.Db, "cachedCode"))
                db.cachedCode(to.bytes) != null
            else
                false;
            if (!cached_non_delegated) {
                const to_acc = db.get_account(to.bytes) catch return error.HostFailure;
                if (to_acc) |acc| {
                    if (acc.delegated_address) |target| {
                        vm.access_list.pre_warm_addresses(&[_]Address{target}) catch return error.HostFailure;
                    }
                    if (tx.value == 0 and acc.is_empty()) {
                        vm.touchAddress(to) catch return error.HostFailure;
                    }
                } else if (tx.value == 0) {
                    vm.touchAddress(to) catch return error.HostFailure;
                }
            }
        }
        break :message runInnerMessage(EvmType, vm, tx, exec_gas);
    };
    errdefer if (call_res.trace) |*t| t.deinit();
    if (vm.host_failure != null) return error.HostFailure;

    const total_gas_left = @min(tx.gas_limit, call_res.gas_left +| vm.state_gas_reservoir);
    vm.state_gas_reservoir = 0;
    vm.state_gas_from_gas_left = 0;
    const settled = try settlePostExecution(
        EvmType,
        vm,
        tx,
        tx.from,
        effective_price,
        schedule.floor,
        auth_refund,
        call_res.success,
        total_gas_left,
    );
    const owned_output = if (options.clone_output and call_res.output.len > 0) try allocator.dupe(u8, call_res.output) else &.{};
    errdefer if (owned_output.len > 0) allocator.free(owned_output);
    const owned_logs = if (options.clone_logs and call_res.success) try vm.cloneLogsTo(allocator) else &.{};

    const trace = call_res.trace;
    call_res.trace = null;
    db.commit_to_depth(depth);
    vm.statefulCommit(mark);
    return TxResult{
        .success = call_res.success,
        .gas_used = settled.gas_used,
        .gas_left = tx.gas_limit - settled.gas_used,
        .effective_gas_price = effective_price,
        .refund = settled.refund,
        .output = owned_output,
        .created_address = if (call_res.success) call_res.created_address else null,
        .logs = owned_logs,
        .trace = trace,
    };
}

fn configureVmContext(comptime EvmType: type, vm: *EvmType, tx: Transaction, effective_price: u256) void {
    vm.origin = tx.from;
    vm.gas_price = effective_price;
    vm.context.gas_limit = tx.gas_limit;
    vm.context.blob_versioned_hashes = tx.blob_hashes;
    vm.context.is_blob_transaction = tx.tx_type == 3;
    vm.context.max_fee_per_blob_gas = tx.max_fee_per_blob_gas orelse 0;
    vm.context.max_fee_per_gas = tx.max_fee_per_gas;
    vm.context.max_priority_fee_per_gas = tx.max_priority_fee_per_gas;
}

fn processAuthorizations(
    comptime EvmType: type,
    allocator: std.mem.Allocator,
    vm: *EvmType,
    eips: eips_mod.Eips,
    tx: Transaction,
) TxError!u64 {
    if (tx.authorizations.len == 0) return 0;
    var unmetered: i64 = std.math.maxInt(i64);
    const AuthProc = AuthorizationProcessorFor(EvmType.Db);
    var proc = AuthProc{
        .db = vm.database,
        .chain_id = vm.block_info.chain_id,
        .gas_remaining = &unmetered,
        .eips = eips,
    };
    var applied = proc.processAuthorizationListWithResults(allocator, tx.authorizations) catch return error.HostFailure;
    defer applied.deinit(allocator);
    for (applied.results) |res| {
        if (res.authority) |authority| {
            vm.access_list.pre_warm_addresses(&[_]Address{authority}) catch return error.HostFailure;
            vm.touchAddress(authority) catch return error.HostFailure;
        }
    }
    return if (applied.refund > 0) @intCast(applied.refund) else 0;
}

fn runInnerMessage(comptime EvmType: type, vm: *EvmType, tx: Transaction, exec_gas: u64) EvmType.CallResult {
    vm.tracer.assert(exec_gas <= tx.gas_limit, "runInnerMessage: exec_gas exceeds tx.gas_limit");
    if (tx.to) |to| {
        return vm.runInnerWithRoots(.{ .call = .{
            .caller = tx.from,
            .to = to,
            .value = tx.value,
            .input = tx.input,
            .gas = exec_gas,
        } });
    }
    vm.tx_sender_nonce_incremented = true;
    return vm.runInnerWithRoots(.{ .create = .{
        .caller = tx.from,
        .value = tx.value,
        .init_code = tx.input,
        .gas = exec_gas,
    } });
}

fn settlePostExecution(
    comptime EvmType: type,
    vm: *EvmType,
    tx: Transaction,
    payer: Address,
    effective_price: u256,
    floor: u64,
    auth_refund: u64,
    keep_effects: bool,
    gas_left: u64,
) TxError!struct { gas_used: u64, refund: u64 } {
    const db = vm.database;
    vm.tracer.assert(gas_left <= tx.gas_limit, "settlePostExecution: gas_left exceeds tx.gas_limit");
    const raw_refund = auth_refund + if (keep_effects) vm.gas_refund_counter else 0;
    const eips = EvmType.eips_config;
    const settled = fork_gas.settleGas(tx.gas_limit, gas_left, raw_refund, floor, eips.is_eip_active(3529));
    vm.tracer.assert(settled.refund <= tx.gas_limit -| gas_left, "settlePostExecution: refund exceeds raw gas");
    const gas_used = settled.gas_used;
    vm.tracer.assert(gas_used <= tx.gas_limit, "settlePostExecution: gas_used exceeds tx.gas_limit");

    if (!tx.disable_balance_check) {
        if (effective_price > 0 and tx.gas_limit > gas_used) {
            const refund_wei = @as(u256, tx.gas_limit - gas_used) * effective_price;
            if (comptime @hasDecl(EvmType.Db, "credit_balance")) {
                if (!(db.credit_balance(payer.bytes, refund_wei) catch return error.HostFailure)) {
                    return error.HostFailure;
                }
            } else {
                var payer_acc = (db.get_account(payer.bytes) catch return error.HostFailure) orelse Account.zero();
                payer_acc.balance = std.math.add(u256, payer_acc.balance, refund_wei) catch return error.HostFailure;
                db.set_account(payer.bytes, payer_acc) catch return error.HostFailure;
            }
        }

        const tip: u256 = if (eips.eip_1559_is_enabled()) effective_price -| @as(u256, vm.block_info.base_fee) else effective_price;
        if ((tip > 0 and gas_used > 0) or !eips.is_eip_active(161)) {
            const fee = @as(u256, gas_used) * tip;
            if (comptime @hasDecl(EvmType.Db, "credit_balance")) {
                if (!(db.credit_balance(vm.block_info.coinbase.bytes, fee) catch return error.HostFailure)) {
                    return error.HostFailure;
                }
            } else {
                var cb = (db.get_account(vm.block_info.coinbase.bytes) catch return error.HostFailure) orelse
                    Account.zero();
                cb.balance = std.math.add(u256, cb.balance, fee) catch return error.HostFailure;
                db.set_account(vm.block_info.coinbase.bytes, cb) catch return error.HostFailure;
            }
            vm.touchAddress(vm.block_info.coinbase) catch return error.HostFailure;
        }
    }

    if (keep_effects and vm.self_destruct.count() > 0) {
        var it = vm.self_destruct.iterator();
        while (it.next()) |entry| {
            db.delete_account(entry.key_ptr.bytes) catch return error.HostFailure;
        }
    }
    if (comptime eips.is_eip_active(161)) {
        const cb_paid = !tx.disable_balance_check and gas_used > 0 and
            (if (eips.eip_1559_is_enabled()) effective_price > @as(u256, vm.block_info.base_fee) else effective_price > 0);
        if (!cb_paid) {
            if (db.get_account(vm.block_info.coinbase.bytes) catch return error.HostFailure) |cb_acc| {
                if (cb_acc.is_empty()) db.delete_account(vm.block_info.coinbase.bytes) catch return error.HostFailure;
            }
        }
        if (vm.consensus_touched.items.len > 0) {
            vm.pruneTouchedEmptyAccounts() catch return error.HostFailure;
        }
    }
    return .{ .gas_used = gas_used, .refund = settled.refund };
}

/// Execute a protocol system call (EIP-4788, EIP-2935, EIP-7002, EIP-7251) from `SYSTEM_ADDRESS`.
/// Fails closed if `target` has no deployed bytecode (`error.SystemContractMissing`) or if the
/// system call reverts/halts unsuccessfully (`error.SystemCallFailed`).
pub fn runSystemCall(comptime EvmType: type, vm: *EvmType, target: Address, input: []const u8) TxError!void {
    const acc = (vm.database.get_account(target.bytes) catch return error.HostFailure) orelse
        return error.SystemContractMissing;
    if (std.mem.allEqual(u8, &acc.code_hash, 0) or
        std.mem.eql(u8, &acc.code_hash, &primitives.EMPTY_CODE_HASH)) return error.SystemContractMissing;
    vm.resetForTx();
    defer vm.resetForTx();
    vm.origin = SYSTEM_ADDRESS;
    vm.gas_price = 0;
    vm.context.gas_limit = 30_000_000;
    var res = vm.inner_call(.{ .call = .{
        .caller = SYSTEM_ADDRESS,
        .to = target,
        .value = 0,
        .input = input,
        .gas = 30_000_000,
    } });
    defer if (res.trace) |*trace| trace.deinit();
    if (vm.host_failure != null) return error.HostFailure;
    if (!res.success) return error.SystemCallFailed;
    vm.tracer.assert(vm.depth == 0, "runSystemCall: call depth not unwound after system call");
}

/// Execute a protocol system call and return an owned copy of its output bytes
/// (used by Prague EIP-7002 withdrawal requests and EIP-7251 consolidation requests).
/// Caller owns the returned slice and must free it with `allocator.free`.
pub fn runSystemCallWithOutput(
    comptime EvmType: type,
    allocator: std.mem.Allocator,
    vm: *EvmType,
    target: Address,
    input: []const u8,
) TxError![]u8 {
    const acc = (vm.database.get_account(target.bytes) catch return error.HostFailure) orelse
        return error.SystemContractMissing;
    if (std.mem.allEqual(u8, &acc.code_hash, 0) or
        std.mem.eql(u8, &acc.code_hash, &primitives.EMPTY_CODE_HASH)) return error.SystemContractMissing;
    vm.resetForTx();
    defer vm.resetForTx();
    // A successful inner call may consume the queue. Keep both stores reversible
    // until the caller owns the request bytes.
    const db = vm.database;
    const snapshot = db.create_snapshot() catch return error.HostFailure;
    errdefer db.revert_to_snapshot(snapshot) catch |err| {
        @import("log.zig").err("system call rollback failed with {s}", .{@errorName(err)});
    };
    const mark = vm.statefulSnapshot() catch return error.HostFailure;
    errdefer vm.statefulRevert(mark);
    vm.origin = SYSTEM_ADDRESS;
    vm.gas_price = 0;
    vm.context.gas_limit = 30_000_000;
    var res = vm.inner_call(.{ .call = .{
        .caller = SYSTEM_ADDRESS,
        .to = target,
        .value = 0,
        .input = input,
        .gas = 30_000_000,
    } });
    defer if (res.trace) |*trace| trace.deinit();
    if (vm.host_failure != null) return error.HostFailure;
    if (!res.success) return error.SystemCallFailed;
    vm.tracer.assert(vm.depth == 0, "runSystemCallWithOutput: call depth not unwound after system call");
    const owned: []u8 = if (res.output.len == 0) &.{} else try allocator.dupe(u8, res.output);
    errdefer if (owned.len != 0) allocator.free(owned);
    db.commit_snapshot(snapshot) catch return error.HostFailure;
    vm.statefulCommit(mark);
    return owned;
}

fn appendRlpLengthPrefix(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    len: usize,
    short_base: u8,
    long_base: u8,
) !void {
    if (len < 56) {
        try out.append(allocator, @intCast(short_base + len));
        return;
    }
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, @intCast(len), .big);
    var start: usize = 0;
    while (start < 8 and buf[start] == 0) start += 1;
    const len_bytes = buf[start..];
    try out.append(allocator, @intCast(long_base + len_bytes.len));
    try out.appendSlice(allocator, len_bytes);
}

fn appendRlpBytes(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    if (bytes.len == 1 and bytes[0] < 0x80) {
        try out.append(allocator, bytes[0]);
        return;
    }
    try appendRlpLengthPrefix(allocator, out, bytes.len, 0x80, 0xb7);
    try out.appendSlice(allocator, bytes);
}

fn appendRlpUint(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u256) !void {
    if (value == 0) {
        try out.append(allocator, 0x80);
        return;
    }
    var buf: [32]u8 = undefined;
    std.mem.writeInt(u256, &buf, value, .big);
    var start: usize = 0;
    while (start < 32 and buf[start] == 0) start += 1;
    try appendRlpBytes(allocator, out, buf[start..]);
}

/// Compute the canonical EIP-8141 signature hash `keccak256(0x06 || RLP(...))`
/// committing to `chain_id`, `keyed_nonce`, `sender`, fee caps, `gas_limit`,
/// `access_list`, `frames` (with every `VERIFY` frame's calldata masked to empty),
/// and `eip8288_claims`.
pub fn computeFrameSigningHash(
    allocator: std.mem.Allocator,
    chain_id: u64,
    tx: Transaction,
    nonce_seq: u64,
    max_fee_per_gas: u256,
) std.mem.Allocator.Error![32]u8 {
    var access_list_payload: std.ArrayList(u8) = .empty;
    defer access_list_payload.deinit(allocator);
    var single_al: std.ArrayList(u8) = .empty;
    defer single_al.deinit(allocator);
    var keys_payload: std.ArrayList(u8) = .empty;
    defer keys_payload.deinit(allocator);
    for (tx.access_list) |entry| {
        single_al.items.len = 0;
        keys_payload.items.len = 0;
        try appendRlpBytes(allocator, &single_al, &entry.address.bytes);
        for (entry.storage_keys) |slot| {
            var slot_be: [32]u8 = undefined;
            std.mem.writeInt(u256, &slot_be, slot, .big);
            try appendRlpBytes(allocator, &keys_payload, &slot_be);
        }
        try appendRlpLengthPrefix(allocator, &single_al, keys_payload.items.len, 0xc0, 0xf7);
        try single_al.appendSlice(allocator, keys_payload.items);
        try appendRlpLengthPrefix(allocator, &access_list_payload, single_al.items.len, 0xc0, 0xf7);
        try access_list_payload.appendSlice(allocator, single_al.items);
    }

    var frames_payload: std.ArrayList(u8) = .empty;
    defer frames_payload.deinit(allocator);
    var single_frame: std.ArrayList(u8) = .empty;
    defer single_frame.deinit(allocator);

    for (tx.frames) |f| {
        single_frame.items.len = 0;
        try appendRlpUint(allocator, &single_frame, @backingInt(f.mode));
        try appendRlpBytes(allocator, &single_frame, &f.target.bytes);
        try appendRlpUint(allocator, &single_frame, f.gas_limit);
        const data_slice: []const u8 = if (f.mode == .verify) &.{} else f.data;
        try appendRlpBytes(allocator, &single_frame, data_slice);
        try appendRlpLengthPrefix(allocator, &frames_payload, single_frame.items.len, 0xc0, 0xf7);
        try frames_payload.appendSlice(allocator, single_frame.items);
    }

    var claims_payload: std.ArrayList(u8) = .empty;
    defer claims_payload.deinit(allocator);
    for (tx.eip8288_claims) |c| {
        const encoded = c.encode();
        try appendRlpBytes(allocator, &claims_payload, &encoded);
    }

    const keyed_nonce: u256 = (@as(u256, tx.nonce_key) << 64) | @as(u256, nonce_seq);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try appendRlpUint(allocator, &body, chain_id);
    try appendRlpUint(allocator, &body, keyed_nonce);
    try appendRlpBytes(allocator, &body, &tx.from.bytes);
    try appendRlpUint(allocator, &body, tx.max_priority_fee_per_gas);
    try appendRlpUint(allocator, &body, max_fee_per_gas);
    try appendRlpUint(allocator, &body, tx.gas_limit);
    try appendRlpLengthPrefix(allocator, &body, access_list_payload.items.len, 0xc0, 0xf7);
    try body.appendSlice(allocator, access_list_payload.items);
    try appendRlpLengthPrefix(allocator, &body, frames_payload.items.len, 0xc0, 0xf7);
    try body.appendSlice(allocator, frames_payload.items);
    try appendRlpLengthPrefix(allocator, &body, claims_payload.items.len, 0xc0, 0xf7);
    try body.appendSlice(allocator, claims_payload.items);

    var header: std.ArrayList(u8) = .empty;
    defer header.deinit(allocator);
    try header.append(allocator, 0x06);
    try appendRlpLengthPrefix(allocator, &header, body.items.len, 0xc0, 0xf7);

    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    hasher.update(header.items);
    hasher.update(body.items);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

/// Execute an EIP-8141 Frame Transaction (`tx_type == 6`) with EIP-8250 keyed nonces
/// and optional EIP-8288 recursive proof verification.
pub fn executeFrameTx(
    comptime EvmType: type,
    allocator: std.mem.Allocator,
    vm: *EvmType,
    tx: Transaction,
    options: ExecuteOptions,
) TxError!TxResult {
    return executeFrameTxInternal(EvmType, allocator, vm, tx, options, false);
}

fn executeFrameTxInternal(
    comptime EvmType: type,
    allocator: std.mem.Allocator,
    vm: *EvmType,
    tx: Transaction,
    options: ExecuteOptions,
    allow_balance_check_bypass: bool,
) TxError!TxResult {
    const eips = EvmType.eips_config;
    if (tx.disable_balance_check and !allow_balance_check_bypass) return error.BalanceCheckBypassNotAllowed;
    if (!eips.is_eip_active(8141)) return error.InvalidTransactionType;
    if (tx.frames.len == 0 or tx.frames.len > MAX_FRAMES) return error.InvalidFrameTransaction;
    if (tx.nonce_key != 0 and !eips.is_eip_active(8250)) return error.InvalidFrameTransaction;
    // Reject unsupported legacy / blob / EIP-7702 fields on Type 0x06 Frame Transactions.
    if (tx.to != null or tx.value != 0 or tx.input.len != 0 or tx.authorizations.len != 0 or tx.blob_hashes.len != 0) {
        return error.InvalidFrameTransaction;
    }

    try validateBlockLimit(tx.gas_limit, vm.block_info.gas_limit, allow_balance_check_bypass);
    if (tx.eip8288_claims.len > 0) {
        if (!eips.is_eip_active(8288)) return error.InvalidProof;
        const verifier = options.proof_verifier orelse return error.InvalidProof;
        if (!verifier.verify(verifier.context, tx.eip8288_claims, tx.eip8288_proof)) {
            return error.InvalidProof;
        }
    }

    eips.validate_transaction_gas_limit(tx.gas_limit) catch return error.GasLimitExceedsCap;
    const base_fee = if (eips.eip_1559_is_enabled()) vm.block_info.base_fee else 0;
    const max_price = tx.max_fee_per_gas orelse return error.InvalidFrameTransaction;
    const effective_price = try computeEffectiveGasPrice(tx, base_fee);

    var list_gas: u128 = 0;
    for (tx.access_list) |entry| {
        list_gas += 2400 + @as(u128, entry.storage_keys.len) * 1900;
    }
    var frame_tokens: u64 = 0;
    var frame_gas_sum: u128 = 0;
    for (tx.frames) |f| {
        frame_tokens +|= eips.tokens_in_calldata(f.data);
        if (f.mode == .verify and f.gas_limit > MAX_VERIFY_GAS) return error.InvalidFrameTransaction;
        frame_gas_sum += f.gas_limit;
    }
    const intrinsic_wide: u128 = 15_000 + @as(u128, tx.frames.len) * 2_000 +
        @as(u128, eips.calldata_gas_cost(frame_tokens, false, 0)) + list_gas;
    if (intrinsic_wide > std.math.maxInt(u64)) return error.GasBelowIntrinsic;
    const intrinsic: u64 = @intCast(intrinsic_wide);
    const floor = eips.floor_gas_cost(frame_tokens);
    if (tx.gas_limit < @max(intrinsic, floor)) return error.GasBelowIntrinsic;
    // Enforce that sum(frame.gas_limit) + intrinsic fits inside tx.gas_limit (no silent clamping).
    if (intrinsic_wide + frame_gas_sum > @as(u128, tx.gas_limit)) return error.InvalidFrameTransaction;

    vm.resetForTxKeepingTouches();
    // The next entry point may be call or simulate on this same VM.
    // Keep block-level dump touches but discard transaction-local state.
    defer vm.discardTransactionState();
    const db = vm.database;
    const sender = (db.get_account(tx.from.bytes) catch return error.HostFailure) orelse Account.zero();
    // EIP-8141 relaxes EIP-3607 for Type 0x06 so smart-contract PQ wallets originate directly.
    // Validate the expected nonce (account nonce for key 0, EIP-8250 storage slot for key != 0)
    // WITHOUT mutating state before payment approval.
    const current_nonce: u64 = if (tx.nonce_key == 0) blk: {
        break :blk sender.nonce;
    } else blk: {
        const slot = keyedNonceSlot(tx.from, tx.nonce_key);
        const stored = db.get_storage(EIP8250_NONCE_MANAGER.bytes, slot) catch return error.HostFailure;
        if (stored > std.math.maxInt(u64)) return error.NonceOverflow;
        break :blk @intCast(stored);
    };
    if (tx.nonce) |expected| {
        if (current_nonce != expected) return error.NonceMismatch;
    }
    const next_nonce = std.math.add(u64, current_nonce, 1) catch return error.NonceOverflow;

    const max_gas_cost = std.math.mul(u256, @as(u256, tx.gas_limit), max_price) catch return error.InsufficientBalance;
    const actual_gas_cost = std.math.mul(
        u256,
        @as(u256, tx.gas_limit),
        effective_price,
    ) catch return error.InsufficientBalance;

    const depth = db.snapshot_depth();
    _ = db.create_snapshot() catch return error.HostFailure;
    errdefer db.revert_to_depth(depth);
    const mark = vm.statefulSnapshot() catch return error.HostFailure;
    errdefer vm.statefulRevert(mark);

    configureVmContext(EvmType, vm, tx, effective_price);
    const saved_skip = vm.skip_balance_checks;
    vm.skip_balance_checks = tx.disable_balance_check;
    defer vm.skip_balance_checks = saved_skip;

    const signing_hash = try computeFrameSigningHash(
        allocator,
        vm.block_info.chain_id,
        tx,
        current_nonce,
        max_price,
    );

    var frame_state = FrameTxState{
        .sender = tx.from,
        .nonce_key = tx.nonce_key,
        .nonce_seq = current_nonce,
        .max_priority_fee_per_gas = tx.max_priority_fee_per_gas,
        .max_fee_per_gas = max_price,
        .max_fee_per_blob_gas = tx.max_fee_per_blob_gas orelse 0,
        .signing_hash = signing_hash,
        .frames = tx.frames,
        .claims = tx.eip8288_claims,
    };
    vm.frame_tx = &frame_state;
    defer vm.frame_tx = null;

    prewarmTransaction(EvmType, vm, eips, tx) catch return error.HostFailure;

    var gas_remaining: u64 = tx.gas_limit - intrinsic;
    var all_success = true;
    var payment_collected = false;
    var last_output: []const u8 = &.{};

    for (tx.frames, 0..) |f, idx| {
        frame_state.current_frame_index = idx;
        frame_state.approved_in_current_frame = false;

        switch (f.mode) {
            .verify => {},
            .default => {
                if (!frame_state.payment_approved) return error.NotApproved;
            },
            .sender => {
                if (!frame_state.execution_approved or !frame_state.payment_approved) return error.NotApproved;
            },
        }

        const frame_gas = f.gas_limit;
        var res = switch (f.mode) {
            .verify => vm.runInnerWithRoots(.{ .staticcall = .{
                .caller = ENTRY_POINT_ADDRESS,
                .to = f.target,
                .input = f.data,
                .gas = frame_gas,
            } }),
            .sender => vm.runInnerWithRoots(.{ .call = .{
                .caller = tx.from,
                .to = f.target,
                .value = 0,
                .input = f.data,
                .gas = frame_gas,
            } }),
            .default => vm.runInnerWithRoots(.{ .call = .{
                .caller = ENTRY_POINT_ADDRESS,
                .to = f.target,
                .value = 0,
                .input = f.data,
                .gas = frame_gas,
            } }),
        };
        defer if (res.trace) |*t| t.deinit();
        if (vm.host_failure != null) return error.HostFailure;

        if (f.mode == .verify) {
            // EIP-8141: a VERIFY frame MUST succeed and execute APPROVE; otherwise the entire tx is invalid.
            if (!res.success or !frame_state.approved_in_current_frame) {
                return error.NotApproved;
            }
            if (frame_state.payment_approved and !payment_collected) {
                const payer = frame_state.payer orelse return error.NotApproved;
                if (!tx.disable_balance_check) {
                    var payer_acc = (db.get_account(payer.bytes) catch return error.HostFailure) orelse Account.zero();
                    if (payer_acc.balance < max_gas_cost) return error.InsufficientBalance;
                    payer_acc.balance -= actual_gas_cost;
                    db.set_account(payer.bytes, payer_acc) catch return error.HostFailure;
                    vm.touchAddress(payer) catch return error.HostFailure;
                }
                if (tx.nonce_key == 0) {
                    var sender_acc = (db.get_account(tx.from.bytes) catch return error.HostFailure) orelse Account.zero();
                    sender_acc.nonce = next_nonce;
                    db.set_account(tx.from.bytes, sender_acc) catch return error.HostFailure;
                    vm.touchAddress(tx.from) catch return error.HostFailure;
                } else {
                    const slot = keyedNonceSlot(tx.from, tx.nonce_key);
                    db.set_storage(EIP8250_NONCE_MANAGER.bytes, slot, next_nonce) catch return error.HostFailure;
                    vm.touchAddress(EIP8250_NONCE_MANAGER) catch return error.HostFailure;
                    vm.touchStorageSlot(EIP8250_NONCE_MANAGER, slot) catch return error.HostFailure;
                }
                payment_collected = true;
            }
        }

        const used = frame_gas -| res.gas_left;
        gas_remaining -|= used;
        frame_state.frame_statuses[idx] = if (res.success) 1 else 0;
        if (!res.success) all_success = false;
        last_output = res.output;
    }

    if (!frame_state.payment_approved or !payment_collected) return error.NotApproved;
    const payer = frame_state.payer orelse return error.NotApproved;

    const settled = try settlePostExecution(
        EvmType,
        vm,
        tx,
        payer,
        effective_price,
        floor,
        0,
        true,
        gas_remaining,
    );
    const owned_output = if (options.clone_output and last_output.len > 0) try allocator.dupe(u8, last_output) else &.{};
    errdefer if (owned_output.len > 0) allocator.free(owned_output);
    const owned_logs = if (options.clone_logs and vm.logs.items.len > 0) try vm.cloneLogsTo(allocator) else &.{};

    db.commit_to_depth(depth);
    vm.statefulCommit(mark);
    return TxResult{
        .success = all_success,
        .gas_used = settled.gas_used,
        .gas_left = tx.gas_limit - settled.gas_used,
        .effective_gas_price = effective_price,
        .refund = settled.refund,
        .output = owned_output,
        .created_address = null,
        .logs = owned_logs,
        .trace = null,
    };
}

/// Apply EIP-4895 post-block validator withdrawals atomically to `database`.
/// If any withdrawal overflows `u256` or fails on the host, the entire batch
/// rolls back via a snapshot so no partial credits leak into state.
pub fn applyWithdrawals(database: anytype, withdrawals: []const Withdrawal) TxError!void {
    if (withdrawals.len == 0) return;
    const DbT = @TypeOf(database.*);
    const has_snapshots = @hasDecl(DbT, "create_snapshot") and
        @hasDecl(DbT, "snapshot_depth") and
        @hasDecl(DbT, "revert_to_depth") and
        @hasDecl(DbT, "commit_to_depth");
    if (comptime has_snapshots) {
        const depth = database.snapshot_depth();
        _ = database.create_snapshot() catch return error.HostFailure;
        errdefer database.revert_to_depth(depth);
        try creditWithdrawals(database, withdrawals);
        database.commit_to_depth(depth);
        return;
    }
    if (comptime !@hasDecl(DbT, "create_snapshot") or !@hasDecl(DbT, "commit_snapshot") or
        !@hasDecl(DbT, "revert_to_snapshot")) return error.HostFailure;

    const id = database.create_snapshot() catch return error.HostFailure;
    errdefer database.revert_to_snapshot(id) catch |err| {
        @import("log.zig").err("withdrawal rollback failed with {s}", .{@errorName(err)});
    };
    try creditWithdrawals(database, withdrawals);
    database.commit_snapshot(id) catch return error.HostFailure;
}

fn creditWithdrawals(database: anytype, withdrawals: []const Withdrawal) TxError!void {
    for (withdrawals) |w| {
        if (w.amount_wei == 0) continue;
        var acc = (database.get_account(w.address.bytes) catch return error.HostFailure) orelse Account.zero();
        acc.balance = std.math.add(u256, acc.balance, w.amount_wei) catch return error.HostFailure;
        database.set_account(w.address.bytes, acc) catch return error.HostFailure;
    }
}

const testing = std.testing;

test "tx_runner computes effective EIP-1559 gas price and rejects invalid caps" {
    try testing.expectEqual(@as(u256, 15), try computeEffectiveGasPrice(.{
        .from = primitives.ZERO_ADDRESS,
        .gas_limit = 21_000,
        .max_fee_per_gas = 20,
        .max_priority_fee_per_gas = 5,
    }, 10));
    try testing.expectEqual(@as(u256, 12), try computeEffectiveGasPrice(.{
        .from = primitives.ZERO_ADDRESS,
        .gas_limit = 21_000,
        .max_fee_per_gas = 12,
        .max_priority_fee_per_gas = 5,
    }, 10));
    try testing.expectError(error.MaxFeeBelowBaseFee, computeEffectiveGasPrice(.{
        .from = primitives.ZERO_ADDRESS,
        .gas_limit = 21_000,
        .max_fee_per_gas = 9,
        .max_priority_fee_per_gas = 1,
    }, 10));
    try testing.expectError(error.PriorityFeeExceedsMaxFee, computeEffectiveGasPrice(.{
        .from = primitives.ZERO_ADDRESS,
        .gas_limit = 21_000,
        .max_fee_per_gas = 10,
        .max_priority_fee_per_gas = 11,
    }, 10));
}

test "tx_runner computes Osaka intrinsic gas and EIP-7623 floor" {
    const eips = eips_mod.Eips{ .hardfork = .OSAKA };
    const calldata: [100]u8 = @splat(0xAB);
    const sched = computeGasSchedule(eips, .{
        .from = primitives.ZERO_ADDRESS,
        .to = Address.fromU256(1),
        .gas_limit = 100_000,
        .input = &calldata,
    });
    try testing.expectEqual(@as(u64, 21_000 + 100 * 16), sched.intrinsic);
    try testing.expectEqual(@as(u64, 21_000 + 400 * 10), sched.floor);
}

test "EIP-8141 Frame Transaction VERIFY->APPROVE->SENDER, EIP-8250 keyed nonce, and EIP-8288 ProofVerifier" {
    const allocator = testing.allocator;
    const Evm = @import("evm.zig").Evm;
    const Database = @import("storage/database.zig").Database;
    const BlockInfo = @import("block/block_info.zig").BlockInfo(.{});
    const TransactionContext = @import("block/transaction_context.zig").TransactionContext;
    const pq_precompiles = @import("pq_precompiles.zig");

    const BogotaPqEvm = Evm(.{
        .eips = .{ .hardfork = .BOGOTA },
        .precompile_overrides = &pq_precompiles.all_overrides,
    });

    var db = Database.init(allocator);
    defer db.deinit();

    const sender = Address.fromU256(0x1111);
    const target = Address.fromU256(0x2222);

    // VERIFY wallet bytecode:
    //   PUSH1 0x00 TXPARAMLOAD -> expects 6 (tx_type)
    //   PUSH1 0x06 EQ PUSH1 0x0e JUMPI INVALID
    //   JUMPDEST (pc=14): PUSH1 0x02 PUSH1 0x00 PUSH1 0x00 APPROVE (scope=2, len=0, off=0)
    const verify_code = [_]u8{
        0x60, 0x00, 0xb0, // PUSH1 0, TXPARAMLOAD
        0x60, 0x06, 0x14, // PUSH1 6, EQ
        0x60, 0x0a, 0x57, // PUSH1 10, JUMPI
        0xfe, // INVALID
        0x5b, // JUMPDEST (pc=10)
        0x60, 0x02, 0x60, 0x00, 0x60, 0x00, 0xaa, // PUSH1 2 (scope), PUSH1 0 (len), PUSH1 0 (off), APPROVE
    };

    // SENDER target bytecode: PUSH2 0xCAFE PUSH1 0x00 SSTORE STOP
    const target_code = [_]u8{
        0x61, 0xca, 0xfe, // PUSH2 0xCAFE
        0x60, 0x00, // PUSH1 0
        0x55, // SSTORE
        0x00, // STOP
    };

    const verify_hash = try db.set_code(&verify_code);
    try db.set_account(sender.bytes, .{
        .balance = 10_000_000_000_000_000_000,
        .nonce = 0,
        .code_hash = verify_hash,
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });

    const target_hash = try db.set_code(&target_code);
    try db.set_account(target.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = target_hash,
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .prev_randao = @splat(0),
        .gas_limit = 30_000_000,
        .coinbase = Address.fromU256(0x9999),
        .base_fee = 1,
    };
    const tx_ctx = TransactionContext{
        .gas_limit = 1_000_000,
        .coinbase = block_info.coinbase,
        .chain_id = 1,
    };

    var vm = try BogotaPqEvm.init(allocator, &db, block_info, tx_ctx, 10, sender);
    defer vm.deinit();

    // 1. SENDER frame without prior APPROVE must fail with error.NotApproved.
    const unapproved_frames = [_]TxFrame{
        .{ .mode = .sender, .target = target, .gas_limit = 100_000, .data = &.{} },
    };
    vm.block_info.gas_limit = 199_999;
    try testing.expectError(error.GasLimitExceedsBlock, executeFrameTx(BogotaPqEvm, allocator, &vm, .{
        .tx_type = 6,
        .from = sender,
        .gas_limit = 200_000,
        .max_fee_per_gas = 10,
        .frames = &unapproved_frames,
    }, .{}));
    vm.block_info.gas_limit = block_info.gas_limit;
    try testing.expectError(error.NotApproved, executeTx(BogotaPqEvm, allocator, &vm, .{
        .tx_type = 6,
        .from = sender,
        .nonce_key = 7,
        .nonce = 0,
        .gas_limit = 200_000,
        .max_fee_per_gas = 10,
        .max_priority_fee_per_gas = 1,
        .frames = &unapproved_frames,
    }));

    // 2. Full VERIFY -> APPROVE -> SENDER with EIP-8250 keyed nonce + EIP-8288 ProofVerifier hook.
    const frames = [_]TxFrame{
        .{ .mode = .verify, .target = sender, .gas_limit = 100_000, .data = "pq-sig-payload" },
        .{ .mode = .sender, .target = target, .gas_limit = 150_000, .data = &.{} },
    };
    const claims = [_]Eip8288Claim{.{
        .scheme = 1,
        .data_hash = @splat(0xaa),
        .vk_hash = @splat(0xbb),
    }};
    const VerifierImpl = struct {
        fn ok(_: ?*anyopaque, c: []const Eip8288Claim, proof: []const u8) bool {
            return c.len == 1 and std.mem.eql(u8, proof, "leanpcs-proof");
        }
    };

    // Missing verifier must fail with InvalidProof
    try testing.expectError(error.InvalidProof, executeTxWithOptions(BogotaPqEvm, allocator, &vm, .{
        .tx_type = 6,
        .from = sender,
        .nonce_key = 7,
        .nonce = 0,
        .gas_limit = 350_000,
        .max_fee_per_gas = 10,
        .max_priority_fee_per_gas = 1,
        .frames = &frames,
        .eip8288_claims = &claims,
        .eip8288_proof = "leanpcs-proof",
    }, .{}));

    var res = try executeTxWithOptions(BogotaPqEvm, allocator, &vm, .{
        .tx_type = 6,
        .from = sender,
        .nonce_key = 7,
        .nonce = 0,
        .gas_limit = 350_000,
        .max_fee_per_gas = 10,
        .max_priority_fee_per_gas = 1,
        .frames = &frames,
        .eip8288_claims = &claims,
        .eip8288_proof = "leanpcs-proof",
    }, .{
        .proof_verifier = .{ .verify = &VerifierImpl.ok },
    });
    defer res.deinit(allocator);
    try testing.expect(res.success);
    try testing.expectEqual(@as(u256, 0xCAFE), try db.get_storage(target.bytes, 0));

    // C3 regression: replaying the same EIP-8250 keyed nonce (nonce_key=7, nonce=0) MUST fail with NonceMismatch.
    try testing.expectError(error.NonceMismatch, executeTxWithOptions(BogotaPqEvm, allocator, &vm, .{
        .tx_type = 6,
        .from = sender,
        .nonce_key = 7,
        .nonce = 0,
        .gas_limit = 350_000,
        .max_fee_per_gas = 10,
        .max_priority_fee_per_gas = 1,
        .frames = &frames,
        .eip8288_claims = &claims,
        .eip8288_proof = "leanpcs-proof",
    }, .{
        .proof_verifier = .{ .verify = &VerifierImpl.ok },
    }));
}

test "EIP-8141 canonical RLP signing hash commits to gas_limit and access_list while masking VERIFY data" {
    const allocator = testing.allocator;
    const sender = Address.fromU256(0x1111);
    const target = Address.fromU256(0x2222);
    const frames = [_]TxFrame{
        .{ .mode = .verify, .target = sender, .gas_limit = 100_000, .data = "pq-sig-payload" },
        .{ .mode = .sender, .target = target, .gas_limit = 100_000, .data = &.{} },
    };
    const frames_alt_verify = [_]TxFrame{
        .{ .mode = .verify, .target = sender, .gas_limit = 100_000, .data = "other-sig-payload" },
        .{ .mode = .sender, .target = target, .gas_limit = 100_000, .data = &.{} },
    };
    const claims = [_]Eip8288Claim{.{
        .scheme = 1,
        .data_hash = @splat(0xaa),
        .vk_hash = @splat(0xbb),
    }};
    const base_tx = Transaction{
        .tx_type = 6,
        .from = sender,
        .nonce_key = 7,
        .nonce = 0,
        .gas_limit = 300_000,
        .max_fee_per_gas = 10,
        .max_priority_fee_per_gas = 1,
        .frames = &frames,
        .eip8288_claims = &claims,
    };
    const digest = try computeFrameSigningHash(allocator, 1, base_tx, 0, 10);

    // Masking invariant: changing VERIFY frame calldata MUST NOT alter the signing hash.
    var alt_verify_tx = base_tx;
    alt_verify_tx.frames = &frames_alt_verify;
    try testing.expectEqualSlices(u8, &digest, &(try computeFrameSigningHash(allocator, 1, alt_verify_tx, 0, 10)));

    // Anti-malleability: changing gas_limit or access_list MUST alter the signing hash.
    var alt_gas_tx = base_tx;
    alt_gas_tx.gas_limit = 300_001;
    try testing.expect(!std.mem.eql(u8, &digest, &(try computeFrameSigningHash(allocator, 1, alt_gas_tx, 0, 10))));

    const al_keys = [_]u256{42};
    const al = [_]AccessListEntry{.{ .address = target, .storage_keys = &al_keys }};
    var alt_al_tx = base_tx;
    alt_al_tx.access_list = &al;
    try testing.expect(!std.mem.eql(u8, &digest, &(try computeFrameSigningHash(allocator, 1, alt_al_tx, 0, 10))));
}

test "EIP-8141 security invariants: C1 unauthorized approver, C2 unapproved default, C5 ENTRY_POINT caller, H2 verify revert, sponsor payer" {
    const allocator = testing.allocator;
    const Evm = @import("evm.zig").Evm;
    const Database = @import("storage/database.zig").Database;
    const BlockInfo = @import("block/block_info.zig").BlockInfo(.{});
    const TransactionContext = @import("block/transaction_context.zig").TransactionContext;

    const BogotaEvm = Evm(.{ .eips = .{ .hardfork = .BOGOTA } });
    var db = Database.init(allocator);
    defer db.deinit();

    const victim = Address.fromU256(0x1111);
    const attacker = Address.fromU256(0xbad1);
    const sponsor = Address.fromU256(0x5555);
    const target = Address.fromU256(0x2222);

    // Victim wallet: asserts CALLER == ENTRY_POINT_ADDRESS (0xaa), then APPROVE(0) (execution only).
    const victim_exec_only_code = [_]u8{
        0x33, // CALLER (pc=0)
        0x60, 0xaa, // PUSH1 0xaa (pc=1..2)
        0x14, // EQ (pc=3)
        0x60, 0x08, // PUSH1 8 (pc=4..5)
        0x57, // JUMPI (pc=6)
        0xfe, // INVALID (pc=7)
        0x5b, // JUMPDEST (pc=8)
        0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0xaa, // APPROVE(scope=0, len=0, off=0)
    };
    // Attacker contract: tries APPROVE(2) for victim!
    const attacker_code = [_]u8{
        0x60, 0x02, 0x60, 0x00, 0x60, 0x00, 0xaa, // APPROVE(scope=2)
    };
    // Sponsor paymaster: APPROVE(1) (payment only).
    const sponsor_code = [_]u8{
        0x60, 0x01, 0x60, 0x00, 0x60, 0x00, 0xaa, // APPROVE(scope=1)
    };
    // Reverting verifier: REVERT(0, 0)
    const revert_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xfd };
    // Target: writes 0xBEEF to slot 1
    const target_code = [_]u8{ 0x61, 0xbe, 0xef, 0x60, 0x01, 0x55, 0x00 };

    const victim_init_bal: u256 = 1_000_000_000;
    const sponsor_init_bal: u256 = 1_000_000_000;
    try db.set_account(victim.bytes, .{
        .balance = victim_init_bal,
        .nonce = 0,
        .code_hash = try db.set_code(&victim_exec_only_code),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });
    try db.set_account(attacker.bytes, .{
        .balance = 1_000_000_000,
        .nonce = 0,
        .code_hash = try db.set_code(&attacker_code),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });
    try db.set_account(sponsor.bytes, .{
        .balance = sponsor_init_bal,
        .nonce = 0,
        .code_hash = try db.set_code(&sponsor_code),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });
    try db.set_account(target.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(&target_code),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });
    const rev_addr = Address.fromU256(0x7777);
    try db.set_account(rev_addr.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(&revert_code),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .prev_randao = @splat(0),
        .gas_limit = 30_000_000,
        .coinbase = Address.fromU256(0x9999),
        .base_fee = 1,
    };
    const tx_ctx = TransactionContext{ .gas_limit = 1_000_000, .coinbase = block_info.coinbase, .chain_id = 1 };
    var vm = try BogotaEvm.init(allocator, &db, block_info, tx_ctx, 10, victim);
    defer vm.deinit();

    // C1: attacker VERIFY contract attempting APPROVE(2) for victim MUST fail & leave victim untouched.
    const c1_frames = [_]TxFrame{
        .{ .mode = .verify, .target = attacker, .gas_limit = 100_000 },
        .{ .mode = .sender, .target = target, .gas_limit = 100_000 },
    };
    try testing.expectError(error.NotApproved, executeTx(BogotaEvm, allocator, &vm, .{
        .tx_type = 6,
        .from = victim,
        .gas_limit = 300_000,
        .max_fee_per_gas = 10,
        .max_priority_fee_per_gas = 1,
        .frames = &c1_frames,
    }));
    try testing.expectEqual(victim_init_bal, (try db.get_account(victim.bytes)).?.balance);
    try testing.expectEqual(@as(u64, 0), (try db.get_account(victim.bytes)).?.nonce);

    // C2: DEFAULT-only frame without payment approval MUST fail & leave victim untouched.
    const c2_frames = [_]TxFrame{
        .{ .mode = .default, .target = target, .gas_limit = 100_000 },
    };
    try testing.expectError(error.NotApproved, executeTx(BogotaEvm, allocator, &vm, .{
        .tx_type = 6,
        .from = victim,
        .gas_limit = 200_000,
        .max_fee_per_gas = 10,
        .max_priority_fee_per_gas = 1,
        .frames = &c2_frames,
    }));
    try testing.expectEqual(victim_init_bal, (try db.get_account(victim.bytes)).?.balance);

    // H2: Reverting VERIFY frame MUST fail the entire transaction.
    const h2_frames = [_]TxFrame{
        .{ .mode = .verify, .target = rev_addr, .gas_limit = 100_000 },
    };
    try testing.expectError(error.NotApproved, executeTx(BogotaEvm, allocator, &vm, .{
        .tx_type = 6,
        .from = victim,
        .gas_limit = 200_000,
        .max_fee_per_gas = 10,
        .max_priority_fee_per_gas = 1,
        .frames = &h2_frames,
    }));

    // C5 + Sponsor paymaster flow:
    // Frame 0: VERIFY victim (asserts CALLER == 0xaa, calls APPROVE(0) execution)
    // Frame 1: VERIFY sponsor (calls APPROVE(1) payment)
    // Frame 2: SENDER target (writes 0xBEEF to slot 1)
    // Victim balance MUST stay untouched; sponsor pays actual gas used; victim nonce bumps to 1.
    const sponsor_frames = [_]TxFrame{
        .{ .mode = .verify, .target = victim, .gas_limit = 100_000 },
        .{ .mode = .verify, .target = sponsor, .gas_limit = 100_000 },
        .{ .mode = .sender, .target = target, .gas_limit = 150_000 },
    };
    var res = try executeTx(BogotaEvm, allocator, &vm, .{
        .tx_type = 6,
        .from = victim,
        .nonce = 0,
        .gas_limit = 450_000,
        .max_fee_per_gas = 10,
        .max_priority_fee_per_gas = 1,
        .frames = &sponsor_frames,
    });
    defer res.deinit(allocator);
    try testing.expect(res.success);
    try testing.expectEqual(@as(u256, 0xBEEF), try db.get_storage(target.bytes, 1));
    try testing.expectEqual(victim_init_bal, (try db.get_account(victim.bytes)).?.balance);
    try testing.expectEqual(@as(u64, 1), (try db.get_account(victim.bytes)).?.nonce);
    const expected_sponsor_bal = sponsor_init_bal - @as(u256, res.gas_used) * res.effective_gas_price;
    try testing.expectEqual(expected_sponsor_bal, (try db.get_account(sponsor.bytes)).?.balance);
}

test "tx_runner applyWithdrawals rejects a database without rollback before writing" {
    var unsupported = struct {}{};
    try testing.expectError(error.HostFailure, applyWithdrawals(&unsupported, &.{
        .{ .address = Address.fromU256(0x1111), .amount_wei = 1 },
    }));
}

test "tx_runner applyWithdrawals handles zero-skip, accumulation, new account, and u256 overflow" {
    const stores = .{ @import("storage/database.zig").Database, @import("storage/memory_database.zig").MemoryDatabase };
    inline for (stores) |Database| {
        var db = Database.init(testing.allocator);
        defer db.deinit();

        const validator_a = Address{ .bytes = [_]u8{0xaa} ++ @as([19]u8, @splat(0)) };
        const validator_b = Address{ .bytes = [_]u8{0xbb} ++ @as([19]u8, @splat(0)) };
        const zero_target = Address{ .bytes = [_]u8{0xcc} ++ @as([19]u8, @splat(0)) };

        try db.set_account(
            validator_a.bytes,
            .{ .balance = 1_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) },
        );
        try applyWithdrawals(&db, &[_]Withdrawal{
            .{ .address = zero_target, .amount_wei = 0 },
            .{ .address = validator_a, .amount_wei = 500 },
            .{ .address = validator_b, .amount_wei = 2_500 },
        });
        try testing.expect((try db.get_account(zero_target.bytes)) == null);
        try testing.expectEqual(@as(u256, 1_500), (try db.get_account(validator_a.bytes)).?.balance);
        try testing.expectEqual(@as(u256, 2_500), (try db.get_account(validator_b.bytes)).?.balance);

        // Checked u256 addition must return error.HostFailure AND roll back earlier credits in the batch.
        try db.set_account(
            validator_a.bytes,
            .{ .balance = std.math.maxInt(u256) - 5, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) },
        );
        const outer = try db.create_snapshot();
        try testing.expectError(error.HostFailure, applyWithdrawals(&db, &[_]Withdrawal{
            .{ .address = validator_b, .amount_wei = 9_999 },
            .{ .address = validator_a, .amount_wei = 10 },
        }));
        try testing.expectEqual(@as(u256, 2_500), (try db.get_account(validator_b.bytes)).?.balance);
        try testing.expectEqual(std.math.maxInt(u256) - 5, (try db.get_account(validator_a.bytes)).?.balance);
        var prng = std.Random.DefaultPrng.init(4895);
        for (0..32) |_| {
            try testing.expectError(error.HostFailure, applyWithdrawals(&db, &.{
                .{ .address = zero_target, .amount_wei = prng.random().int(u64) },
                .{ .address = validator_a, .amount_wei = 6 },
            }));
            try testing.expect((try db.get_account(zero_target.bytes)) == null);
        }
        try applyWithdrawals(&db, &.{.{ .address = validator_b, .amount_wei = 1 }});
        try testing.expectEqual(@as(u256, 2_501), (try db.get_account(validator_b.bytes)).?.balance);
        try db.revert_to_snapshot(outer);
        try testing.expectEqual(@as(u256, 2_500), (try db.get_account(validator_b.bytes)).?.balance);
    }
}

test "tx_runner executeTx Types 0-3, admission errors, EIP-1559/3529/7623 settlement, and runSystemCall" {
    const allocator = testing.allocator;
    const Evm = @import("evm.zig").Evm;
    const Database = @import("storage/database.zig").Database;
    const BlockInfo = @import("block/block_info.zig").BlockInfo(.{});
    const TransactionContext = @import("block/transaction_context.zig").TransactionContext;

    const OsakaEvm = Evm(.{ .eips = .{ .hardfork = .OSAKA } });
    const alice = Address{ .bytes = [_]u8{0x11} ++ @as([19]u8, @splat(0)) };
    const bob = Address{ .bytes = [_]u8{0x22} ++ @as([19]u8, @splat(0)) };
    const coinbase = Address{ .bytes = [_]u8{0x99} ++ @as([19]u8, @splat(0)) };
    const sstore_contract = Address{ .bytes = [_]u8{0x33} ++ @as([19]u8, @splat(0)) };
    const sys_contract = Address{ .bytes = [_]u8{0x44} ++ @as([19]u8, @splat(0)) };

    var db = Database.init(allocator);
    defer db.deinit();
    try db.set_account(
        alice.bytes,
        .{ .balance = 1_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) },
    );

    // Contract that stores calldata word 0 into slot 0 and stops.
    const store_code = [_]u8{ 0x5f, 0x35, 0x5f, 0x55, 0x00 };
    const store_hash = try db.set_code(&store_code);
    try db.set_account(
        sstore_contract.bytes,
        .{ .balance = 0, .nonce = 1, .code_hash = store_hash, .storage_root = @splat(0) },
    );
    // System contract writes 0xCAFE to slot 7 when called by SYSTEM_ADDRESS.
    const sys_code = [_]u8{ 0x61, 0xca, 0xfe, 0x60, 0x07, 0x55, 0x00 };
    const sys_hash = try db.set_code(&sys_code);
    try db.set_account(
        sys_contract.bytes,
        .{ .balance = 0, .nonce = 1, .code_hash = sys_hash, .storage_root = @splat(0) },
    );

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 24_000_000,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .base_fee = 10,
        .prev_randao = @splat(0),
        .blob_base_fee = 2,
    };
    const tx_ctx = TransactionContext{
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .chain_id = 1,
    };

    var vm = try OsakaEvm.init(allocator, &db, block_info, tx_ctx, 0, alice);
    defer vm.deinit();

    // 1) runSystemCall mutates system contract storage without charging alice or bumping nonces.
    try runSystemCall(OsakaEvm, &vm, sys_contract, &.{});
    try testing.expectEqual(@as(u256, 0xCAFE), try db.get_storage(sys_contract.bytes, 7));
    try testing.expectEqual(@as(u64, 0), (try db.get_account(alice.bytes)).?.nonce);

    vm.block_info.gas_limit = 50_000;
    const depth = db.snapshot_depth();
    const transfer = Transaction{ .from = alice, .to = bob, .gas_limit = 50_001, .gas_price = 10 };
    try testing.expectError(error.GasLimitExceedsBlock, executeTx(OsakaEvm, allocator, &vm, transfer));
    try testing.expectEqual(depth, db.snapshot_depth());
    try testing.expectEqual(@as(u64, 0), (try db.get_account(alice.bytes)).?.nonce);
    try testing.expectEqual(@as(u256, 1_000_000_000), try db.get_balance(alice.bytes));
    for ([_]u64{ 49_999, 50_000 }) |limit| {
        const outer = try db.create_snapshot();
        var permitted = transfer;
        permitted.gas_limit = limit;
        var result = try executeTx(OsakaEvm, allocator, &vm, permitted);
        defer result.deinit(allocator);
        try testing.expect(result.success);
        try testing.expectEqual(@as(u64, 21_000), result.gas_used);
        try db.revert_to_snapshot(outer);
    }
    vm.block_info.gas_limit = block_info.gas_limit;

    // 2) Admission rejections leave state untouched.
    try testing.expectError(error.NonceMismatch, executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 2,
        .from = alice,
        .to = bob,
        .nonce = 5,
        .gas_limit = 21_000,
        .max_fee_per_gas = 20,
        .max_priority_fee_per_gas = 2,
    }));
    try testing.expectError(error.GasBelowIntrinsic, executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 2,
        .from = alice,
        .to = bob,
        .nonce = 0,
        .gas_limit = 20_999,
        .max_fee_per_gas = 20,
    }));
    try testing.expectError(error.GasLimitExceedsCap, executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 2,
        .from = alice,
        .to = bob,
        .nonce = 0,
        .gas_limit = 16_777_217, // EIP-7825 Osaka cap = 2^24
        .max_fee_per_gas = 20,
    }));
    try testing.expectError(error.SenderHasCode, executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 2,
        .from = sstore_contract,
        .to = bob,
        .gas_limit = 21_000,
        .max_fee_per_gas = 20,
    }));
    try testing.expectError(error.InsufficientBalance, executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 2,
        .from = alice,
        .to = bob,
        .nonce = 0,
        .value = 1_000_000_001,
        .gas_limit = 21_000,
        .max_fee_per_gas = 20,
    }));

    // 3) Type 0 legacy plain ETH transfer (exercises plainTransfer fast path + coinbase tip + burn).
    const alice_before = (try db.get_account(alice.bytes)).?.balance;
    var r0 = try executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 0,
        .from = alice,
        .to = bob,
        .nonce = 0,
        .value = 5_000,
        .gas_limit = 21_000,
        .gas_price = 15,
    });
    defer r0.deinit(allocator);
    try testing.expect(r0.success);
    try testing.expectEqual(@as(u64, 21_000), r0.gas_used);
    try testing.expectEqual(@as(u256, 15), r0.effective_gas_price);
    try testing.expectEqual(@as(u256, 5_000), (try db.get_account(bob.bytes)).?.balance);
    try testing.expectEqual(@as(u256, 21_000 * 5), (try db.get_account(coinbase.bytes)).?.balance);
    try testing.expectEqual(alice_before - 5_000 - 21_000 * 15, (try db.get_account(alice.bytes)).?.balance);

    try testing.expect(vm.touched_addresses.contains(coinbase));
    try testing.expectError(error.NonceMismatch, executeTx(OsakaEvm, allocator, &vm, .{
        .from = alice,
        .to = sstore_contract,
        .nonce = 0,
        .gas_limit = 50_000,
        .gas_price = 10,
    }));
    try testing.expect(vm.touched_addresses.contains(bob));

    // 4) Type 1 EIP-2930 access list + Type 2 EIP-1559 SSTORE set->clear refund (EIP-3529 1/5 cap).
    const al_keys = [_]u256{0};
    const al = [_]AccessListEntry{.{ .address = sstore_contract, .storage_keys = &al_keys }};
    var word_one: [32]u8 = @splat(0);
    word_one[31] = 1;
    var r1 = try executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 1,
        .from = alice,
        .to = sstore_contract,
        .nonce = 1,
        .gas_limit = 100_000,
        .gas_price = 12,
        .input = &word_one,
        .access_list = &al,
    });
    defer r1.deinit(allocator);
    try testing.expect(r1.success);
    try testing.expect(vm.touched_addresses.contains(bob));
    try testing.expectEqual(@as(u256, 1), try db.get_storage(sstore_contract.bytes, 0));

    // Clear slot 0 back to 0 -> triggers EIP-3529 refund.
    const word_zero: [32]u8 = @splat(0);
    var r2 = try executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 2,
        .from = alice,
        .to = sstore_contract,
        .nonce = 2,
        .gas_limit = 100_000,
        .max_fee_per_gas = 20,
        .max_priority_fee_per_gas = 3,
        .input = &word_zero,
    });
    defer r2.deinit(allocator);
    try testing.expect(r2.success);
    try testing.expect(r2.refund > 0);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(sstore_contract.bytes, 0));

    // 5) Type 3 EIP-4844 blob fee check + deduction.
    const blob_hashes = [_][32]u8{[_]u8{0x01} ++ @as([31]u8, @splat(0xab))};
    try testing.expectError(error.MaxFeePerBlobGasBelowBlobBaseFee, executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 3,
        .from = alice,
        .to = bob,
        .nonce = 3,
        .gas_limit = 21_000,
        .max_fee_per_gas = 20,
        .blob_hashes = &blob_hashes,
        .max_fee_per_blob_gas = 1, // below block blob_base_fee = 2
    }));
    const alice_pre_blob = (try db.get_account(alice.bytes)).?.balance;
    var r3 = try executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 3,
        .from = alice,
        .to = bob,
        .nonce = 3,
        .gas_limit = 21_000,
        .max_fee_per_gas = 20,
        .max_priority_fee_per_gas = 0,
        .blob_hashes = &blob_hashes,
        .max_fee_per_blob_gas = 5,
    });
    defer r3.deinit(allocator);
    try testing.expect(r3.success);
    const blob_fee: u256 = 131_072 * 2;
    try testing.expectEqual(alice_pre_blob - 21_000 * 10 - blob_fee, (try db.get_account(alice.bytes)).?.balance);

    // 6) Contract creation via to == null returns created_address and deploys runtime code.
    // Initcode: PUSH1 0x00, PUSH1 0x00, MSTORE8, PUSH1 0x01, PUSH1 0x00, RETURN -> deploys [0x00].
    const initcode = [_]u8{ 0x5f, 0x5f, 0x53, 0x60, 0x01, 0x5f, 0xf3 };
    var r4 = try executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 2,
        .from = alice,
        .to = null,
        .nonce = 4,
        .gas_limit = 200_000,
        .max_fee_per_gas = 20,
        .input = &initcode,
    });
    defer r4.deinit(allocator);
    try testing.expect(r4.success);
    try testing.expect(r4.created_address != null);
    const created_acc = (try db.get_account(r4.created_address.?.bytes)).?;
    try testing.expectEqualSlices(u8, &[_]u8{0x00}, try db.get_code(created_acc.code_hash));

    // 7) Contract emitting LOG2 with topics + payload exercises packed-slab TxResult.deinit.
    const log_contract = Address.fromU256(0x9003);
    // PUSH1 0x42, PUSH0, MSTORE, PUSH1 0xaa, PUSH1 0xbb, PUSH1 32, PUSH0, LOG2, STOP
    const log_code = [_]u8{ 0x60, 0x42, 0x5f, 0x52, 0x60, 0xaa, 0x60, 0xbb, 0x60, 0x20, 0x5f, 0xa2, 0x00 };
    const log_code_hash = try db.set_code(&log_code);
    try db.set_account(log_contract.bytes, .{ .balance = 0, .nonce = 1, .code_hash = log_code_hash, .storage_root = @as([32]u8, @splat(0)) });
    var r5 = try executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 2,
        .from = alice,
        .to = log_contract,
        .nonce = 5,
        .gas_limit = 100_000,
        .max_fee_per_gas = 20,
    });
    defer r5.deinit(allocator);
    try testing.expect(r5.success);
    try testing.expectEqual(@as(usize, 1), r5.logs.len);
    try testing.expectEqual(@as(usize, 2), r5.logs[0].topics.len);
    try testing.expectEqual(@as(u256, 0xbb), r5.logs[0].topics[0]);
    try testing.expectEqual(@as(u256, 0xaa), r5.logs[0].topics[1]);
    try testing.expectEqual(@as(usize, 32), r5.logs[0].data.len);
    try testing.expectEqual(@as(u8, 0x42), r5.logs[0].data[31]);

    // 8) EIP-7623: 100 non-zero calldata bytes cost 21_000 + 1_600 intrinsic, below the 21_000 + 4_000 floor.
    const calldata: [100]u8 = @splat(0xab);
    const alice_pre_floor = try db.get_balance(alice.bytes);
    var r6 = try executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 2,
        .from = alice,
        .to = bob,
        .nonce = 6,
        .gas_limit = 100_000,
        .max_fee_per_gas = 10,
        .input = &calldata,
    });
    defer r6.deinit(allocator);
    try testing.expect(r6.success);
    try testing.expectEqual(@as(u64, 25_000), r6.gas_used);
    try testing.expectEqual(alice_pre_floor - 25_000 * 10, try db.get_balance(alice.bytes));

    // 9) EIP-3529: two cold clears spend 21_000 + 2 * 5_005 = 31_010 and earn 9_600; the 1/5 cap binds at 6_202.
    const clear_contract = Address.fromU256(0x9004);
    // PUSH0, PUSH1 1, SSTORE, PUSH0, PUSH1 2, SSTORE, STOP
    const clear_code = [_]u8{ 0x5f, 0x60, 0x01, 0x55, 0x5f, 0x60, 0x02, 0x55, 0x00 };
    const clear_code_hash = try db.set_code(&clear_code);
    try db.set_account(clear_contract.bytes, .{ .balance = 0, .nonce = 1, .code_hash = clear_code_hash, .storage_root = @as([32]u8, @splat(0)) });
    try db.set_storage(clear_contract.bytes, 1, 1);
    try db.set_storage(clear_contract.bytes, 2, 1);
    const alice_pre_cap = try db.get_balance(alice.bytes);
    var r7 = try executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 2,
        .from = alice,
        .to = clear_contract,
        .nonce = 7,
        .gas_limit = 100_000,
        .max_fee_per_gas = 10,
    });
    defer r7.deinit(allocator);
    try testing.expect(r7.success);
    try testing.expectEqual(@as(u64, 6_202), r7.refund);
    try testing.expectEqual(@as(u64, 24_808), r7.gas_used);
    try testing.expectEqual(alice_pre_cap - 24_808 * 10, try db.get_balance(alice.bytes));
}

test "tx_runner fails closed on system calls, enforces envelope rules, and blocks balance bypass on executeTx" {
    const allocator = testing.allocator;
    const Evm = @import("evm.zig").Evm;
    const Database = @import("storage/database.zig").Database;
    const BlockInfo = @import("block/block_info.zig").BlockInfo(.{});
    const TransactionContext = @import("block/transaction_context.zig").TransactionContext;

    const OsakaEvm = Evm(.{ .eips = .{ .hardfork = .OSAKA } });
    const IstanbulEvm = Evm(.{ .eips = .{ .hardfork = .ISTANBUL } });
    const alice = Address.fromU256(0x1111);
    const bob = Address.fromU256(0x2222);
    const missing_sys = Address.fromU256(0x9991);
    const revert_sys = Address.fromU256(0x9992);
    const output_sys = Address.fromU256(0x9993);

    var db = Database.init(allocator);
    defer db.deinit();

    // Reverting system contract: PUSH0 PUSH0 REVERT
    try db.set_account(revert_sys.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(&[_]u8{ 0x5f, 0x5f, 0xfd }),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });
    // Write 123 to slot 1, then return 0xAB. A failed output copy must undo the write.
    try db.set_account(output_sys.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(&[_]u8{
            0x60, 123, 0x60, 1, 0x55, 0x60, 0xab, 0x5f, 0x53, 0x60, 0x01, 0x5f, 0xf3,
        }),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 100,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = Address.fromU256(0x9999),
        .base_fee = 10,
        .prev_randao = @splat(0),
        .blob_base_fee = 2,
    };
    const tx_ctx = TransactionContext{ .gas_limit = 30_000_000, .coinbase = block_info.coinbase, .chain_id = 1 };
    var vm = try OsakaEvm.init(allocator, &db, block_info, tx_ctx, 0, alice);
    defer vm.deinit();

    // Fail-closed system calls + Prague output capture.
    try testing.expectError(error.SystemContractMissing, runSystemCall(OsakaEvm, &vm, missing_sys, &.{}));
    try testing.expectError(error.SystemCallFailed, runSystemCall(OsakaEvm, &vm, revert_sys, &.{}));
    const outer = try db.create_snapshot();
    var empty: [0]u8 = .{};
    var buffer = std.heap.FixedBufferAllocator.init(&empty);
    try testing.expectError(error.OutOfMemory, runSystemCallWithOutput(OsakaEvm, buffer.allocator(), &vm, output_sys, &.{}));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(output_sys.bytes, 1));
    try testing.expectEqual(@as(usize, 1), db.snapshot_depth());
    const sys_out = try runSystemCallWithOutput(OsakaEvm, allocator, &vm, output_sys, &.{});
    defer allocator.free(sys_out);
    try testing.expectEqualSlices(u8, &[_]u8{0xab}, sys_out);
    try testing.expectEqual(@as(u256, 123), try db.get_storage(output_sys.bytes, 1));
    try db.revert_to_snapshot(outer);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(output_sys.bytes, 1));

    // Committing executeTx MUST reject disable_balance_check = true (prevents ETH minting),
    // while reverting simulateTx permits it and leaves state untouched.
    try testing.expectError(error.BalanceCheckBypassNotAllowed, executeTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 0,
        .from = alice,
        .to = bob,
        .value = 5_000,
        .gas_limit = 21_000,
        .gas_price = 10,
        .disable_balance_check = true,
    }));
    try testing.expect((try db.get_account(bob.bytes)) == null);

    var sim = try simulateTx(OsakaEvm, allocator, &vm, .{
        .tx_type = 0,
        .from = alice,
        .to = bob,
        .value = 5_000,
        .gas_limit = 21_000,
        .gas_price = 10,
        .disable_balance_check = true,
    }, .{});
    defer sim.deinit(allocator);
    try testing.expect(sim.success);
    try testing.expect((try db.get_account(bob.bytes)) == null);

    // Fork-aware envelope validation rejects mismatched type/field combinations.
    const al = [_]AccessListEntry{.{ .address = bob, .storage_keys = &.{} }};
    try testing.expectError(error.AccessListNotAllowed, validateTxEnvelope(OsakaEvm.eips_config, .OSAKA, .{
        .tx_type = 0,
        .from = alice,
        .to = bob,
        .gas_limit = 25_000,
        .gas_price = 10,
        .access_list = &al,
    }, 2));
    try testing.expectError(error.InvalidTransactionType, validateTxEnvelope(IstanbulEvm.eips_config, .ISTANBUL, .{
        .tx_type = 1,
        .from = alice,
        .to = bob,
        .gas_limit = 25_000,
        .gas_price = 10,
    }, 0));
    try testing.expectError(error.InvalidTransactionType, validateTxEnvelope(OsakaEvm.eips_config, .OSAKA, .{
        .tx_type = 2,
        .from = alice,
        .to = bob,
        .gas_limit = 25_000,
        .gas_price = 10,
    }, 2));
}

test "tx_runner EIP-3607 matches Evm.senderHasCode for normalized EIP-7702 senders across the Prague boundary" {
    const allocator = testing.allocator;
    const Evm = @import("evm.zig").Evm;
    const Database = @import("storage/database.zig").Database;
    const BlockInfo = @import("block/block_info.zig").BlockInfo(.{});
    const TransactionContext = @import("block/transaction_context.zig").TransactionContext;

    const alice = Address.fromU256(0x1111);
    const bob = Address.fromU256(0x2222);
    const contract = Address.fromU256(0x3333);
    const delegate = Address.fromU256(0xde1e);
    const no_7702 = [_]eips_mod.EipOverride{.{ .eip = 7702, .enabled = false }};
    // (EVM type, whether a delegated EOA may send)
    const cases = .{
        .{ Evm(.{ .eips = .{ .hardfork = .CANCUN } }), false },
        .{ Evm(.{ .eips = .{ .hardfork = .PRAGUE } }), true },
        .{ Evm(.{ .eips = .{ .hardfork = .OSAKA } }), true },
        .{ Evm(.{ .eips = .{ .hardfork = .PRAGUE, .overrides = &no_7702 } }), false },
    };
    inline for (cases) |case| {
        const ForkEvm = case[0];
        const allowed: bool = case[1];
        var db = Database.init(allocator);
        defer db.deinit();
        // Normalized delegated EOA: no code hash, delegated_address set.
        try db.set_account(alice.bytes, .{
            .balance = 1_000_000_000,
            .nonce = 4,
            .code_hash = @splat(0),
            .storage_root = primitives.EMPTY_TRIE_ROOT,
            .delegated_address = delegate,
        });
        try db.set_account(contract.bytes, .{
            .balance = 1_000_000_000,
            .nonce = 1,
            .code_hash = try db.set_code(&[_]u8{0x00}),
            .storage_root = primitives.EMPTY_TRIE_ROOT,
        });
        const stored = (try db.get_account(alice.bytes)).?;
        try testing.expectEqual(@as(?Address, delegate), stored.delegated_address);
        try testing.expect(!Account.is_code_hash_present(stored.code_hash));
        // tx_runner and Evm.call share one rule.
        try testing.expectEqual(!allowed, ForkEvm.senderHasCode(stored));
        try testing.expect(ForkEvm.senderHasCode((try db.get_account(contract.bytes)).?));

        const block_info = BlockInfo{
            .chain_id = 1,
            .number = 100,
            .timestamp = 1_800_000_000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = Address.fromU256(0x9999),
            .base_fee = 10,
            .prev_randao = @splat(0),
            .blob_base_fee = 2,
        };
        const tx_ctx = TransactionContext{ .gas_limit = 30_000_000, .coinbase = block_info.coinbase, .chain_id = 1 };
        var vm = try ForkEvm.init(allocator, &db, block_info, tx_ctx, 0, alice);
        defer vm.deinit();

        // Contract code is rejected on every fork, and state is untouched.
        try testing.expectError(error.SenderHasCode, executeTx(ForkEvm, allocator, &vm, .{
            .tx_type = 2,
            .from = contract,
            .to = bob,
            .nonce = 1,
            .value = 1,
            .gas_limit = 21_000,
            .max_fee_per_gas = 20,
        }));
        try testing.expectEqual(@as(u256, 1_000_000_000), (try db.get_account(contract.bytes)).?.balance);

        const tx = Transaction{
            .tx_type = 2,
            .from = alice,
            .to = bob,
            .nonce = 4,
            .value = 5_000,
            .gas_limit = 21_000,
            .max_fee_per_gas = 20,
            .max_priority_fee_per_gas = 2,
        };
        if (allowed) {
            var result = try executeTx(ForkEvm, allocator, &vm, tx);
            defer result.deinit(allocator);
            try testing.expect(result.success);
            try testing.expectEqual(@as(u64, 21_000), result.gas_used);
            try testing.expectEqual(@as(usize, 0), result.output.len);
            const after = (try db.get_account(alice.bytes)).?;
            try testing.expectEqual(@as(u64, 5), after.nonce);
            try testing.expectEqual(@as(u256, 1_000_000_000 - 5_000 - 21_000 * 12), after.balance);
            try testing.expectEqual(@as(?Address, delegate), after.delegated_address);
            try testing.expectEqual(@as(u256, 5_000), (try db.get_account(bob.bytes)).?.balance);
        } else {
            try testing.expectError(error.SenderHasCode, executeTx(ForkEvm, allocator, &vm, tx));
            const after = (try db.get_account(alice.bytes)).?;
            try testing.expectEqual(@as(u64, 4), after.nonce);
            try testing.expectEqual(@as(u256, 1_000_000_000), after.balance);
            try testing.expect((try db.get_account(bob.bytes)) == null);
        }
    }
}

test "tx_runner enforces the EIP-7594 six-blob transaction cap from Osaka only" {
    const allocator = testing.allocator;
    const Evm = @import("evm.zig").Evm;
    const Database = @import("storage/database.zig").Database;
    const BlockInfo = @import("block/block_info.zig").BlockInfo(.{});
    const TransactionContext = @import("block/transaction_context.zig").TransactionContext;

    const alice = Address.fromU256(0x1111);
    const bob = Address.fromU256(0x2222);
    const hashes: [7][32]u8 = @splat([_]u8{0x01} ++ @as([31]u8, @splat(0xab)));
    // (EVM type, whether a seven-blob transaction is valid)
    const bpo2 = eips_mod.Eips{ .hardfork = .OSAKA, .blob_schedule_override = eips_mod.BlobScheduleParams.BPO2 };
    const cases = .{
        .{ Evm(.{ .eips = .{ .hardfork = .PRAGUE } }), true },
        .{ Evm(.{ .eips = .{ .hardfork = .OSAKA } }), false },
        .{ Evm(.{ .eips = bpo2 }), false },
    };
    inline for (cases) |case| {
        const ForkEvm = case[0];
        const seven_ok: bool = case[1];
        var db = Database.init(allocator);
        defer db.deinit();
        const funds: u256 = 1_000_000_000_000;
        try db.set_account(alice.bytes, .{
            .balance = funds,
            .nonce = 0,
            .code_hash = @splat(0),
            .storage_root = primitives.EMPTY_TRIE_ROOT,
        });
        const block_info = BlockInfo{
            .chain_id = 1,
            .number = 100,
            .timestamp = 1_800_000_000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = Address.fromU256(0x9999),
            .base_fee = 10,
            .prev_randao = @splat(0),
            .blob_base_fee = 2,
        };
        const tx_ctx = TransactionContext{ .gas_limit = 30_000_000, .coinbase = block_info.coinbase, .chain_id = 1 };
        var vm = try ForkEvm.init(allocator, &db, block_info, tx_ctx, 0, alice);
        defer vm.deinit();

        const seven = Transaction{
            .tx_type = 3,
            .from = alice,
            .to = bob,
            .nonce = 0,
            .gas_limit = 21_000,
            .max_fee_per_gas = 10,
            .max_priority_fee_per_gas = 0,
            .blob_hashes = hashes[0..7],
            .max_fee_per_blob_gas = 2,
        };
        if (seven_ok) {
            var result = try executeTx(ForkEvm, allocator, &vm, seven);
            defer result.deinit(allocator);
            try testing.expect(result.success);
            const blob_fee: u256 = 7 * 131_072 * 2;
            try testing.expectEqual(funds - 21_000 * 10 - blob_fee, (try db.get_account(alice.bytes)).?.balance);
        } else {
            try testing.expectError(error.InvalidBlobTransaction, executeTx(ForkEvm, allocator, &vm, seven));
            const after = (try db.get_account(alice.bytes)).?;
            try testing.expectEqual(funds, after.balance);
            try testing.expectEqual(@as(u64, 0), after.nonce);
        }

        // Six blobs, the per-transaction cap, are valid on every fork.
        const nonce_before = (try db.get_account(alice.bytes)).?.nonce;
        const balance_before = (try db.get_account(alice.bytes)).?.balance;
        var six = seven;
        six.nonce = nonce_before;
        six.blob_hashes = hashes[0..6];
        var result = try executeTx(ForkEvm, allocator, &vm, six);
        defer result.deinit(allocator);
        try testing.expect(result.success);
        const after = (try db.get_account(alice.bytes)).?;
        try testing.expectEqual(nonce_before + 1, after.nonce);
        try testing.expectEqual(balance_before - 21_000 * 10 - 6 * 131_072 * 2, after.balance);
    }
}

test "serial settlement preserves earlier dump touches and tracks fee recipients" {
    const Vm = @import("evm.zig").Evm(.{ .eips = .{ .hardfork = .OSAKA }, .enable_precompiles = false });
    const Database = @import("storage/database.zig").Database;
    const allocator = testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const sender = Address.fromU256(0x1111);
    const previous = Address.fromU256(0x2222);
    const miner = Address.fromU256(0x3333);
    var vm = try Vm.init(allocator, &db, .{
        .number = 1,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = miner,
        .base_fee = 1,
        .prev_randao = @splat(0),
    }, .{ .gas_limit = 21_000, .coinbase = miner, .chain_id = 1 }, 1, sender);
    defer vm.deinit();
    var account = Account.zero();
    account.balance = 1;
    try db.set_account(previous.bytes, account);
    try db.set_storage(previous.bytes, 1, 42);
    try vm.touchAddress(previous);
    try vm.touchStorageSlot(previous, 1);
    const tx = Transaction{ .from = sender, .to = previous, .gas_limit = 21_000, .gas_price = 2 };
    vm.resetForTxKeepingTouches();
    _ = try settlePostExecution(Vm, &vm, tx, sender, 2, 21_000, 0, true, 0);
    var dump = try vm.dumpState(allocator);
    defer dump.deinit(allocator);
    const paid = dump.accounts.get("0x0000000000000000000000000000000000003333") orelse return error.MissingFee;
    try testing.expectEqual(@as(u256, 21_000), paid.balance);
    const prior = dump.accounts.get("0x0000000000000000000000000000000000002222") orelse return error.MissingRecipient;
    try testing.expectEqual(@as(u256, 42), prior.storage.get(1).?);
    var random = std.Random.DefaultPrng.init(1559);
    var expected: u256 = 21_000;
    for (0..32) |_| {
        const tip: u256 = random.random().int(u16);
        vm.resetForTxKeepingTouches();
        _ = try settlePostExecution(Vm, &vm, tx, sender, tip + 1, 21_000, 0, true, 0);
        expected += tip * 21_000;
        try testing.expectEqual(expected, try db.get_balance(miner.bytes));
        try testing.expect(vm.touched_addresses.contains(previous));
        try testing.expect(vm.touched_addresses.contains(miner));
    }
    vm.resetTouched();
    try testing.expectEqual(@as(usize, 0), vm.touched_addresses.count());
    try testing.expectEqual(@as(usize, 0), vm.touched_storage.count());
    try testing.expectEqual(expected, try db.get_balance(miner.bytes));
}

test "stateful precompile effects follow simulation and system output ownership" {
    const config = @import("evm_config.zig");
    const Vm = @import("evm.zig").Evm(.{ .eips = .{ .hardfork = .OSAKA } });
    const Database = @import("storage/database.zig").Database;
    const allocator = testing.allocator;
    const sender = Address.fromU256(0x1111);
    const target = comptime Address.fromU256(0x2222);
    const Counter = struct {
        value: usize = 0,
        depth: usize = 0,

        fn execute(raw: ?*anyopaque, call: config.StatefulPrecompileCall) anyerror!?config.StatefulPrecompileOutput {
            if (!call.address.equals(target)) return null;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.value += 1;
            return .{ .status = if (call.input.len == 0) .success else .revert, .gas_used = 10, .output = "x" };
        }
        fn snapshot(raw: ?*anyopaque) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.depth += 1;
            return self.value;
        }
        fn commit(raw: ?*anyopaque, _: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.depth -= 1;
        }
        fn revert(raw: ?*anyopaque, mark: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.value = mark;
            self.depth -= 1;
        }
    };
    var db = Database.init(allocator);
    defer db.deinit();
    var funded = Account.zero();
    funded.balance = 1_000_000;
    try db.set_account(sender.bytes, funded);
    var contract = Account.zero();
    contract.code_hash = try db.set_code(&.{0x00});
    try db.set_account(target.bytes, contract);
    var vm = try Vm.init(allocator, &db, .{
        .number = 1,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1,
        .prev_randao = @splat(0),
    }, .{ .gas_limit = 100_000, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1 }, 1, sender);
    defer vm.deinit();
    var state = Counter{};
    vm.setStatefulPrecompileDispatcher(.{
        .context = &state,
        .execute = Counter.execute,
        .on_snapshot = Counter.snapshot,
        .on_commit = Counter.commit,
        .on_revert = Counter.revert,
    });
    var message = vm.simulate(.{ .call = .{ .caller = sender, .to = target, .gas = 100_000, .value = 0, .input = &.{} } });
    defer message.deinit(allocator);
    try testing.expect(message.success);
    try testing.expectEqualStrings("x", message.output);
    try testing.expectEqual(Counter{}, state);
    var tx = Transaction{ .from = sender, .to = target, .gas_limit = 100_000, .gas_price = 1, .nonce = 0 };
    for ([_][]const u8{ "", "revert" }) |input| {
        tx.input = input;
        var simulated = try simulateTx(Vm, allocator, &vm, tx, .{});
        defer simulated.deinit(allocator);
        try testing.expectEqual(input.len == 0, simulated.success);
        try testing.expectEqual(Counter{}, state);
        try testing.expectEqual(@as(u64, 0), try db.get_nonce(sender.bytes));
    }
    var empty: [0]u8 = .{};
    var buffer = std.heap.FixedBufferAllocator.init(&empty);
    try testing.expectError(error.OutOfMemory, runSystemCallWithOutput(Vm, buffer.allocator(), &vm, target, &.{}));
    try testing.expectEqual(Counter{}, state);
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    tx.input = &.{};
    var real = try executeTx(Vm, allocator, &vm, tx);
    defer real.deinit(allocator);
    try testing.expect(real.success);
    try testing.expectEqual(Counter{ .value = 1 }, state);
}

test "a call after a serial transaction starts with cold storage and empty transient state" {
    const Vm = @import("evm.zig").Evm(.{ .eips = .{ .hardfork = .OSAKA } });
    const Database = @import("storage/database.zig").Database;
    const allocator = testing.allocator;
    const sender = Address.fromU256(0x1111);
    const target = Address.fromU256(0x2222);
    const miner = Address.fromU256(0x3333);
    const gas: u64 = 100_000;
    const code = [_]u8{
        0x5f, 0x54, 0x50, // read slot 0 and discard
        0x5f, 0x5c, 0x5f, 0x52, // save TLOAD(0)
        0x60, 0x01, 0x5f, 0x5d, // TSTORE(0, 1)
        0x60, 0x20, 0x5f, 0xf3, // return the previous transient value
    };
    for ([_]bool{ false, true }) |simulate| {
        var db = Database.init(allocator);
        defer db.deinit();
        var sender_account = Account.zero();
        sender_account.balance = 1_000_000;
        try db.set_account(sender.bytes, sender_account);
        var contract = Account.zero();
        contract.nonce = 1;
        contract.code_hash = try db.set_code(&code);
        try db.set_account(target.bytes, contract);
        var vm = try Vm.init(allocator, &db, .{
            .number = 1,
            .timestamp = 1_800_000_000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = miner,
            .base_fee = 0,
            .prev_randao = @splat(0),
        }, .{ .gas_limit = gas, .coinbase = miner, .chain_id = 1 }, 0, sender);
        defer vm.deinit();
        const params: Vm.CallParams = .{ .call = .{ .caller = sender, .to = target, .input = &.{}, .value = 0, .gas = gas } };
        var fresh = vm.call(params);
        defer fresh.deinit(allocator);
        try testing.expect(fresh.success);
        try testing.expectEqual(@as(u64, 23_324), gas - fresh.gas_left);
        try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), fresh.output);

        var tx = try executeTx(Vm, allocator, &vm, .{ .from = sender, .to = target, .gas_limit = gas });
        defer tx.deinit(allocator);
        try testing.expect(tx.success);
        try testing.expectEqual(gas - fresh.gas_left, tx.gas_used);
        try testing.expectEqualSlices(u8, fresh.output, tx.output);

        var reused = if (simulate) vm.simulate(params) else vm.call(params);
        defer reused.deinit(allocator);
        try testing.expect(reused.success);
        try testing.expectEqual(gas - fresh.gas_left, gas - reused.gas_left);
        try testing.expectEqualSlices(u8, fresh.output, reused.output);
    }
}

test "a transaction that reads a pending write keeps the failure the scheduler retries on" {
    const Database = @import("storage/database.zig").Database;
    const SpeculativeDb = @import("block/speculative_db.zig").SpeculativeDb;
    const mv = @import("block/mv_memory.zig");
    const Vm = @import("evm.zig").Evm(.{ .eips = .{ .hardfork = .OSAKA }, .DatabaseType = SpeculativeDb });
    const allocator = testing.allocator;
    const sender = Address.fromU256(0x1111);
    const target = Address.fromU256(0x2222);
    const miner = Address.fromU256(0x3333);
    const code = [_]u8{ 0x5f, 0x54, 0x00 }; // SLOAD(0), STOP

    var base = Database.init(allocator);
    defer base.deinit();
    var sender_account = Account.zero();
    sender_account.balance = 1_000_000;
    try base.set_account(sender.bytes, sender_account);
    var contract = Account.zero();
    contract.nonce = 1;
    contract.code_hash = try base.set_code(&code);
    try base.set_account(target.bytes, contract);

    var memory = mv.MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(2);
    var writer = SpeculativeDb.start(allocator, &memory, &base, 0, miner.bytes);
    defer writer.deinit();
    try writer.set_storage(target.bytes, 0, 7);
    var affected: [1]u64 = .{0};
    try writer.publish(0, 0, null, &affected);
    writer.markEstimate();

    var reader = SpeculativeDb.start(allocator, &memory, &base, 1, miner.bytes);
    defer reader.deinit();
    var vm = try Vm.init(allocator, &reader, .{
        .number = 1,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = miner,
        .base_fee = 0,
        .prev_randao = @splat(0),
    }, .{ .gas_limit = 100_000, .coinbase = miner, .chain_id = 1 }, 0, sender);
    defer vm.deinit();
    const tx: Transaction = .{ .from = sender, .to = target, .gas_limit = 100_000 };

    try testing.expectError(error.HostFailure, executeTx(Vm, allocator, &vm, tx));
    try testing.expectEqual(@as(?anyerror, error.Dependency), reader.failure);
    try testing.expectEqual(@as(?u32, 0), reader.dependency);

    // The retry sees the republished value and starts without the old failure.
    try writer.publish(0, 1, null, &affected);
    reader.reset(&memory, &base, 1, miner.bytes);
    var retried = try executeTx(Vm, allocator, &vm, tx);
    defer retried.deinit(allocator);
    try testing.expect(retried.success);
    try testing.expectEqual(@as(?anyerror, null), reader.failure);
    try testing.expectEqual(@as(u256, 7), try reader.get_storage(target.bytes, 0));
}
