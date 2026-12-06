//! Types and helpers of `TempoHost`: the receipt, the internal request shape, the
//! EVM-backed `storage.State` and fee-token inference.
//!
//! Owned by the `chains` package module (`src/chains_package.zig`).

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");

const tempo = evm.chains.tempo;
const storage = tempo.storage;
pub const Call = tempo.tx.Call;
pub const ExecutionReceipt = host_common.ExecutionReceipt;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;

/// Outcome of one Tempo transaction: EVM result plus the TIP-20 fee settlement.
pub const TempoReceipt = struct {
    /// `base_fee_paid` and `priority_fee_paid` are attodollars (18 decimals).
    receipt: ExecutionReceipt,
    fee_payer: Address,
    fee_token: Address,
    /// Token units taken before execution.
    fee_collected: u256,
    /// Token units kept after the refund.
    fee_spent: u256,
    /// Token units credited to the validator, in the validator's token.
    validator_credit: u256,
    /// True when the transaction qualifies for the payment gas lane.
    payment: bool,

    pub fn deinit(self: *TempoReceipt, allocator: std.mem.Allocator) void {
        self.receipt.deinit(allocator);
    }
};

/// One transaction after signature recovery, in the shape the pipeline runs.
pub const Request = struct {
    sender: Address,
    fee_payer: Address,
    calls: []const Call,
    gas_limit: u64,
    max_fee: u256,
    priority_fee: u256,
    nonce_key: u256,
    nonce: u64,
    fee_token: ?Address,
    intrinsic: tempo.tx.IntrinsicGas,
    is_tempo_tx: bool,
    payment: bool,
};

/// `storage.State` over the transaction's EVM: reads warm the access list and
/// writes go through the journal, exactly as an opcode would.
pub fn VmState(comptime EvmType: type) type {
    return struct {
        fn of(ctx: *anyopaque) *EvmType {
            return @ptrCast(@alignCast(ctx));
        }
        fn sload(ctx: *anyopaque, address: Address, slot: u256) anyerror!storage.SlotRead {
            const vm = of(ctx);
            const cost = try vm.access_list.access_storage_slot(address, slot);
            const value = vm.get_storage(address, slot);
            const original = vm.get_original_storage(address, slot) orelse value;
            return .{ .value = value, .original = original, .is_cold = cost > storage.WARM_READ_GAS };
        }
        fn sstore(ctx: *anyopaque, address: Address, slot: u256, value: u256) anyerror!void {
            try of(ctx).set_storage(address, slot, value);
        }
        fn emitLog(ctx: *anyopaque, address: Address, topics: []const u256, data: []const u8) anyerror!void {
            try of(ctx).emit_log(address, topics, data);
        }
        fn account(ctx: *anyopaque, address: Address) anyerror!storage.AccountRead {
            const vm = of(ctx);
            const cost = try vm.access_list.access_address(address);
            const acc = try vm.database.get_account(address.bytes);
            return .{
                .has_code = if (acc) |a| a.has_code() else false,
                .is_cold = cost > storage.WARM_READ_GAS,
            };
        }
        const vtable = storage.State.VTable{
            .sload = sload,
            .sstore = sstore,
            .emit_log = emitLog,
            .account = account,
        };
        pub fn state(vm: *EvmType) storage.State {
            return .{ .ctx = vm, .vtable = &vtable };
        }
    };
}

pub fn rollback(db: *Database, snap: u64) void {
    db.revert_to_snapshot(snap) catch |err| {
        evm.log.err("tempo host: rollback of snapshot {d} failed: {s}", .{ snap, @errorName(err) });
    };
}

pub fn hasNonEmptyCode(acc: Account) bool {
    return !std.mem.allEqual(u8, &acc.code_hash, 0) and
        !std.mem.eql(u8, &acc.code_hash, &primitives.EMPTY_CODE_HASH);
}

const TRANSFER_SELECTORS = [_][4]u8{
    tempo.abi.tip20.transfer,
    tempo.abi.tip20.transfer_with_memo,
    tempo.abi.tip20.distribute_reward,
};

/// The TIP-20 every call targets with a transfer-like selector, if any.
pub fn inferredFeeToken(calls: []const Call) ?Address {
    var token: ?Address = null;
    for (calls) |call| {
        const to = call.to orelse return null;
        if (!tempo.system_contracts.isTip20(to)) return null;
        if (token) |seen| {
            if (!seen.equals(to)) return null;
        }
        const sel = tempo.abi.selectorOf(call.input) orelse return null;
        var known = false;
        for (TRANSFER_SELECTORS) |wanted| known = known or std.mem.eql(u8, &sel, &wanted);
        if (!known) return null;
        token = to;
    }
    return token;
}

const testing = std.testing;

test "inferredFeeToken needs every call to be a transfer on one TIP-20" {
    const token = tempo.system_contracts.PATH_USD;
    const other = tempo.system_contracts.tip20Address(2);
    const transfer = tempo.abi.tip20.transfer ++ @as([64]u8, @splat(0));
    const approve = tempo.abi.tip20.approve ++ @as([64]u8, @splat(0));
    try testing.expect(inferredFeeToken(&.{.{ .to = token, .input = &transfer }}).?.equals(token));
    try testing.expect(inferredFeeToken(&.{
        .{ .to = token, .input = &transfer },
        .{ .to = token, .input = &transfer },
    }).?.equals(token));
    try testing.expect(inferredFeeToken(&.{
        .{ .to = token, .input = &transfer },
        .{ .to = other, .input = &transfer },
    }) == null);
    try testing.expect(inferredFeeToken(&.{.{ .to = token, .input = &approve }}) == null);
    try testing.expect(inferredFeeToken(&.{.{ .to = Address.fromU256(0xC0DE), .input = &transfer }}) == null);
    try testing.expect(inferredFeeToken(&.{.{ .to = null, .input = &transfer }}) == null);
    try testing.expect(inferredFeeToken(&.{.{ .to = token, .input = &.{ 1, 2 } }}) == null);
    try testing.expect(inferredFeeToken(&.{}) == null);

    var zero = Account.zero();
    try testing.expect(!hasNonEmptyCode(zero));
    zero.code_hash = primitives.EMPTY_CODE_HASH;
    try testing.expect(!hasNonEmptyCode(zero));
    zero.code_hash[0] ^= 1;
    try testing.expect(hasNonEmptyCode(zero));
}
