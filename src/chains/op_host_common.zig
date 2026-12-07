//! Shared OP Stack frame-execution engine used by OP Mainnet, Ink, X Layer, and World Chain.
//!
//! Centralizes the `evm.layer2.executor` frame contract (intrinsic gas, EIP-3607 /
//! EIP-7702 sender-code checks, deposit validity including max-nonce CREATE deposits,
//! EIP-2929/2930 warm set via `vm.warmPrecompiles()`, EIP-7702 authorizations,
//! checked frame execution, EIP-3529 refunds, EIP-7623 calldata floor, and post-fee
//! SELFDESTRUCT/EIP-161 finalization) so all OP Stack hosts stay consensus-identical.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const executor = evm.layer2.executor;
const deposits = evm.layer2.optimism.deposit;

pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;
pub const Hardfork = evm.Hardfork;
pub const Transaction = executor.Transaction;
pub const Authorization = executor.Authorization;
pub const Outcome = deposits.Outcome;

pub const FrameGas = struct {
    price: u256,
    intrinsic: u64,
    floor: u64,
    origin: Account,
};

pub const FrameOutcome = struct {
    success: bool,
    reverted: bool,
    gas_left: u64,
    created_address: ?Address = null,
    output: []u8 = &.{},
};

pub const Options = struct {
    /// Enforce `eips.validate_transaction_gas_limit(tx.gas_limit)` on non-deposit txs.
    enforce_tx_gas_cap: bool = false,
    /// Upper bound for `tx.gas_limit`; null uses `host.block.gas_limit`.
    max_gas_capacity: ?u64 = null,
    /// Enable the frameless plain-transfer fast path when `host.plain_transfers` is true.
    allow_plain_transfers: bool = false,
    /// Capture frame output & created address into `host.frame_output` / `host.frame_created`.
    capture_frame_output: bool = true,
};

pub fn hasNonEmptyCode(acc: Account) bool {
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

/// EIP-3607: a sender with code cannot originate a user tx, except an EIP-7702
/// delegated EOA on Prague+.
pub fn checkSenderCode(comptime hardfork: Hardfork, database: *Database, origin: Account) !void {
    if (!hasNonEmptyCode(origin) and origin.delegated_address == null) return;
    if (comptime !hardfork.isAtLeast(.PRAGUE)) return error.SenderHasCode;
    if (origin.delegated_address != null) return;
    const code = try database.get_code(origin.code_hash);
    _ = evm.AuthorizationProcessor.parseDelegationDesignator(code) catch return error.SenderHasCode;
}

/// Validate one OP Stack transaction before frame execution.
/// Returns `null` when a deposit fails validity (including max-nonce CREATE deposits),
/// which `executor` records as a failed deposit instead of aborting the block.
pub fn validateFrame(
    comptime eips: evm.Eips,
    comptime hardfork: Hardfork,
    comptime max_initcode_size: usize,
    comptime options: Options,
    database: *Database,
    block_base_fee: u256,
    block_gas_limit: u64,
    tx: Transaction,
) !?FrameGas {
    const is_deposit = tx.deposit != null;
    const is_create = !tx.is_call;
    const price = try executor.gasPrice(tx);
    if (tx.base_fee != block_base_fee) return error.BaseFeeMismatch;
    if (comptime options.max_gas_capacity) |cap| {
        if (tx.gas_limit > cap) return error.GasLimitExceedsEvmCapacity;
    } else {
        if (tx.gas_limit > block_gas_limit) return error.GasLimitExceedsBlockLimit;
    }
    if (comptime options.enforce_tx_gas_cap) {
        if (!is_deposit) try eips.validate_transaction_gas_limit(tx.gas_limit);
    }
    if (tx.is_call != (tx.to != null)) return error.CallTargetMismatch;
    if (tx.authorization_list.len != 0 and (comptime !hardfork.isAtLeast(.PRAGUE))) {
        return error.AuthorizationListUnsupported;
    }
    const origin = (try database.get_account(tx.sender.bytes)) orelse Account.zero();
    const tokens = eips.tokens_in_calldata(tx.input);
    const calldata_gas = eips.calldata_gas_cost(tokens, is_create, tx.input.len);
    const intrinsic_wide = @as(u128, eips.intrinsic_gas_cost(is_create)) + calldata_gas +| listIntrinsicGas(tx);
    const floor = eips.floor_gas_cost(tokens);
    const below_intrinsic = tx.gas_limit < intrinsic_wide or tx.gas_limit < floor;
    const has_shanghai = comptime hardfork.isAtLeast(.SHANGHAI);
    const initcode_too_large = has_shanghai and is_create and tx.input.len > max_initcode_size;
    const nonce_overflow = !(is_deposit and tx.is_call) and origin.nonce == std.math.maxInt(u64);
    if (is_deposit) {
        if (below_intrinsic or initcode_too_large or tx.value > origin.balance or nonce_overflow) {
            return null;
        }
    } else {
        if (below_intrinsic) return error.IntrinsicGasTooLow;
        if (initcode_too_large) return error.CreateInitCodeSizeLimit;
        try checkSenderCode(hardfork, database, origin);
        if (nonce_overflow) return error.NonceOverflow;
    }
    return .{
        .price = price,
        .intrinsic = @intCast(intrinsic_wide),
        .floor = floor,
        .origin = origin,
    };
}

/// Apply EIP-7702 authorizations and warm every recovered authority.
pub fn applyAuthorizations(
    allocator: std.mem.Allocator,
    database: *Database,
    vm: anytype,
    chain_id: u64,
    comptime eips: evm.Eips,
    list: []const Authorization,
) !u64 {
    var unmetered: i64 = std.math.maxInt(i64);
    var processor = evm.AuthorizationProcessor{
        .db = database,
        .chain_id = chain_id,
        .gas_remaining = &unmetered,
        .eips = eips,
    };
    var applied = try processor.processAuthorizationListWithResults(allocator, list);
    defer applied.deinit(allocator);
    for (applied.results) |tuple| {
        if (tuple.authority) |authority| {
            try vm.access_list.pre_warm_addresses(&[_]Address{authority});
        }
    }
    return std.math.cast(u64, applied.refund) orelse error.AuthorizationRefundOutOfRange;
}

/// EIP-2929 warm set: fork precompiles + OP Stack overrides (via zero-spill
/// `vm.warmPrecompiles()`), sender, destination, coinbase, then EIP-2930 access list.
pub fn warmAccess(vm: anytype, comptime eips: evm.Eips, tx: Transaction, coinbase: Address) !void {
    try vm.warmPrecompiles();
    try eips.pre_warm_transaction_addresses(&vm.access_list, tx.sender, tx.to, coinbase);
    for (tx.access_list) |entry| {
        try vm.access_list.pre_warm_addresses(&[_]Address{entry.address});
        for (entry.storage_keys) |key| _ = try vm.access_list.access_storage_slot(entry.address, key);
    }
}

/// Post-fee SELFDESTRUCT deletion and EIP-161 empty-account pruning.
pub fn finalize(database: *Database, vm: anytype, succeeded: bool) !void {
    if (succeeded) {
        var destroyed = vm.self_destruct.iterator();
        while (destroyed.next()) |entry| {
            try database.delete_account(entry.key_ptr.bytes);
        }
    }
    for (vm.consensus_touched.items) |addr| {
        if (try database.get_account(addr.bytes)) |account| {
            if (account.is_empty()) try database.delete_account(addr.bytes);
        }
    }
}

/// Execute one OP Stack EVM frame before fee settlement on any host exposing
/// `Spec`, `Config`, `allocator`, `database`, `block`, `vm`, and (when
/// `options.capture_frame_output`) `clearFrame`/`frame_output`/`frame_created`.
pub fn executeFrameBeforeFees(
    comptime Host: type,
    comptime options: Options,
    self: *Host,
    tx: Transaction,
    effects: *Host.Finalization,
    chain_id: u64,
) !executor.Result {
    const eips = Host.Config.eips;
    const hardfork = Host.Spec.hardfork;
    const is_deposit = tx.deposit != null;
    self.vm.resetForTx();
    const valid = (try validateFrame(
        eips,
        hardfork,
        Host.Spec.max_initcode_size,
        options,
        self.database,
        self.block.base_fee,
        self.block.gas_limit,
        tx,
    )) orelse {
        return .{ .outcome = .halt, .gas_used = tx.gas_limit, .invalid = true };
    };
    if (!(is_deposit and tx.is_call)) {
        var origin = valid.origin;
        origin.nonce += 1;
        try self.database.set_account(tx.sender.bytes, origin);
    }
    defer self.database.clear_transient_storage();
    self.vm.origin = tx.sender;
    self.vm.gas_price = valid.price;
    self.vm.context.gas_limit = tx.gas_limit;
    const execution_gas = tx.gas_limit - valid.intrinsic;

    var auth_refund: u64 = 0;
    var res: evm.CallResult = undefined;
    var used_plain = false;
    if (comptime options.allow_plain_transfers) {
        if (self.plain_transfers and tx.authorization_list.len == 0) {
            if (tx.to) |to| {
                if (try self.vm.plainTransfer(tx.sender, to, tx.value, execution_gas)) |plain| {
                    if (plain.success) {
                        res = plain;
                        used_plain = true;
                    }
                }
            }
        }
    }
    if (!used_plain) {
        try warmAccess(&self.vm, eips, tx, self.block.coinbase);
        if (tx.authorization_list.len != 0) {
            auth_refund = try applyAuthorizations(
                self.allocator,
                self.database,
                &self.vm,
                chain_id,
                eips,
                tx.authorization_list,
            );
        }
        try self.vm.warmDelegatedTarget(tx.to);
        const params: evm.CallParams = if (tx.to) |to|
            .{ .call = .{ .caller = tx.sender, .to = to, .value = tx.value, .input = tx.input, .gas = execution_gas } }
        else
            .{ .create = .{ .caller = tx.sender, .value = tx.value, .init_code = tx.input, .gas = execution_gas } };
        if (tx.to == null) self.vm.tx_sender_nonce_incremented = true;
        self.database.failure = null;
        const depth = self.database.snapshot_depth();
        res = self.vm.runInnerWithRoots(params);
        if (self.vm.host_failure) |err| {
            if (res.trace) |*t| t.deinit();
            if (self.database.snapshot_depth() > depth) self.database.revert_to_depth(depth);
            return err;
        }
        if (self.database.snapshot_depth() != depth) {
            if (res.trace) |*t| t.deinit();
            if (self.database.snapshot_depth() > depth) self.database.revert_to_depth(depth);
            return error.FrameSnapshotImbalance;
        }
        if (res.gas_left > execution_gas) {
            if (res.trace) |*t| t.deinit();
            return error.GasAccountingMismatch;
        }
    }
    defer if (res.trace) |*t| t.deinit();

    if (comptime options.capture_frame_output) {
        if (comptime @hasDecl(Host, "clearFrame")) {
            self.clearFrame();
            if (res.output.len > 0) self.frame_output = try self.allocator.dupe(u8, res.output);
        } else {
            self.frame_output = res.output;
        }
        self.frame_created = res.created_address;
    }

    effects.succeeded = res.success;
    try self.vm.touchForPruning(self.block.coinbase);
    const used_before_refund = tx.gas_limit - res.gas_left;
    const refund_counter = auth_refund +| (if (res.success) self.vm.gas_refund_counter else 0);
    const refund = eips.eip_3529_gas_refund_cap(used_before_refund, refund_counter);
    const outcome: Outcome = if (res.success) .success else if (res.reverted) .revert else .halt;
    return .{ .outcome = outcome, .gas_used = @max(used_before_refund - refund, valid.floor) };
}

const testing = std.testing;

test "op_host_common: validateFrame handles EIP-7702 senders, call/target mismatch, and max-nonce CREATE deposit" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const sender = Address.fromU256(0xA11CE);
    const delegate = Address.fromU256(0xDE1E);
    const eips = evm.Eips{ .hardfork = .PRAGUE };

    // Delegated EOA (code hash 0xef0100 + delegate) must be allowed on Prague and rejected on Cancun.
    var deleg_code: [23]u8 = undefined;
    deleg_code[0] = 0xef;
    deleg_code[1] = 0x01;
    deleg_code[2] = 0x00;
    @memcpy(deleg_code[3..23], &delegate.bytes);
    const deleg_hash = try db.set_code(&deleg_code);
    try db.set_account(sender.bytes, .{
        .balance = 1_000_000,
        .nonce = 0,
        .code_hash = deleg_hash,
        .storage_root = @splat(0),
    });
    const call_tx = Transaction{
        .sender = sender,
        .to = delegate,
        .is_call = true,
        .envelope = &.{0x02},
        .gas_limit = 21_000,
        .base_fee = 1,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 1, .max_priority_fee_per_gas = 0 } },
    };
    const prague_ok = try validateFrame(eips, .PRAGUE, 49_152, .{}, &db, 1, 30_000_000, call_tx);
    try testing.expect(prague_ok != null);
    try testing.expectError(
        error.SenderHasCode,
        validateFrame(.{ .hardfork = .CANCUN }, .CANCUN, 49_152, .{}, &db, 1, 30_000_000, call_tx),
    );

    // Call/target mismatch must fail loudly.
    var bad_call = call_tx;
    bad_call.to = null;
    try testing.expectError(
        error.CallTargetMismatch,
        validateFrame(eips, .PRAGUE, 49_152, .{}, &db, 1, 30_000_000, bad_call),
    );

    // Max-nonce CREATE deposit returns null (failed deposit) instead of fatal NonceOverflow.
    try db.set_account(sender.bytes, .{
        .balance = 1_000_000,
        .nonce = std.math.maxInt(u64),
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    const max_nonce_create_deposit = Transaction{
        .sender = sender,
        .to = null,
        .is_call = false,
        .deposit = .{ .source_hash = @splat(1), .mint = 0, .is_system_transaction = false },
        .envelope = &.{0x7e},
        .gas_limit = 60_000,
        .base_fee = 1,
    };
    try testing.expectEqual(
        @as(?FrameGas, null),
        try validateFrame(eips, .PRAGUE, 49_152, .{}, &db, 1, 30_000_000, max_nonce_create_deposit),
    );
}
