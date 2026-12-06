//! Mantle Regolith deposit message, including the separate MNT and BVM_ETH mint fields.
const std = @import("std");
const evm = @import("evm");
const common = @import("../host_common.zig");
const m = evm.chains.mantle;
const Address = common.Address;

pub const Deposit = struct {
    from: Address,
    to: ?Address,
    mint: u256 = 0,
    value: u256 = 0,
    eth_mint: u256 = 0,
    eth_value: u256 = 0,
    gas: u64,
    data: []const u8 = &.{},
    is_system: bool = false,
};

fn balanceKey(account: Address) u256 {
    var padded: [64]u8 = @splat(0);
    @memcpy(padded[12..32], &account.bytes);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&padded, &hash, .{});
    return std.mem.readInt(u256, &hash, .big);
}

fn emit(h: anytype, topics: []const u256, value: u256) !void {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .big);
    try h.vm.emit_log(m.system_contracts.BVM_ETH, topics, &bytes);
}

fn mint(h: anytype, recipient: Address, value: u256) !void {
    if (value == 0) return;
    const addr = m.system_contracts.BVM_ETH.bytes;
    const key = balanceKey(recipient);
    try h.database.set_storage(addr, key, (try h.database.get_storage(addr, key)) +% value);
    try h.database.set_storage(addr, 2, (try h.database.get_storage(addr, 2)) +% value);
    const topic = 0x0f6798a560793a54c3bcfe86a93cde1e73087d944c0ea20544137d4121396885;
    try emit(h, &.{ topic, recipient.toU256() }, value);
}

fn transfer(h: anytype, tx: Deposit, to: Address) !bool {
    if (tx.eth_value == 0 or tx.from.eql(to)) return true;
    const addr = m.system_contracts.BVM_ETH.bytes;
    const from = balanceKey(tx.from);
    const src = try h.database.get_storage(addr, from);
    if (tx.eth_value > src) return false;
    const key = balanceKey(to);
    try h.database.set_storage(addr, from, src - tx.eth_value);
    try h.database.set_storage(addr, key, (try h.database.get_storage(addr, key)) +% tx.eth_value);
    const topic = 0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef;
    try emit(h, &.{ topic, tx.from.toU256(), to.toU256() }, tx.eth_value);
    return true;
}

fn run(h: anytype, tx: Deposit, budget: u64, floor: u64) !common.ExecutionReceipt {
    const gas = tx.gas - budget;
    h.vm.origin = tx.from;
    h.vm.gas_price = 0;
    h.vm.context.gas_limit = tx.gas;
    try h.warmTransactionAccess(.{ .sender = tx.from, .to = tx.to, .gas_limit = tx.gas });
    try h.vm.warmDelegatedTarget(tx.to);
    const params: evm.CallParams = if (tx.to) |to|
        .{ .call = .{ .caller = tx.from, .to = to, .value = tx.value, .input = tx.data, .gas = gas } }
    else
        .{ .create = .{ .caller = tx.from, .value = tx.value, .init_code = tx.data, .gas = gas } };
    h.vm.tx_sender_nonce_incremented = tx.to == null;
    var res = try h.runFrameChecked(params, gas);
    defer if (res.trace) |*t| t.deinit();
    try h.prune(res.success);
    const output: []u8 = if (res.output.len == 0) &.{} else try h.allocator.dupe(u8, res.output);
    return .{
        .success = res.success,
        .gas_used = @max(tx.gas - res.gas_left, floor),
        .gas_billed = 0,
        .effective_gas_price = 0,
        .base_fee_paid = 0,
        .priority_fee_paid = 0,
        .created_address = res.created_address,
        .output = output,
    };
}

pub fn execute(comptime net: m.hardforks.Network, h: anytype, tx: Deposit) !common.ExecutionReceipt {
    if (!tx.is_system and tx.gas > h.block.gas_limit) return error.GasLimitExceedsBlockLimit;
    const db = h.database;
    const depth = db.snapshot_depth();
    const snap = try db.create_snapshot();
    errdefer db.revert_to_depth(depth);
    h.vm.resetForTx();
    errdefer h.vm.logs.clearRetainingCapacity();
    defer db.clear_transient_storage();
    const nonce = try db.get_nonce(tx.from.bytes);
    const to = tx.to orelse try Address.calculateCreateAddress(h.allocator, tx.from, nonce);
    const upgraded = net == .mainnet or h.block.timestamp >= 1_720_594_800;
    try common.creditAccount(db, tx.from, tx.mint);
    try mint(h, if (upgraded) tx.from else to, tx.eth_mint);
    const logs = h.vm.logs.items.len;
    const nested = try db.create_snapshot();
    try m.system_contracts.upgradeOwner(net, db, h.block.timestamp);
    const eips = @TypeOf(h.*).Config.eips;
    const tokens = eips.tokens_in_calldata(tx.data);
    const floor = eips.floor_gas_cost(tokens);
    const create = tx.to == null;
    const intrinsic = eips.intrinsic_gas_cost(create) + eips.calldata_gas_cost(tokens, create, tx.data.len);
    const oversize = create and @TypeOf(h.*).Spec.hardfork.isAtLeast(.SHANGHAI) and
        tx.data.len > @TypeOf(h.*).Spec.max_initcode_size;
    const valid = !tx.is_system and !oversize and tx.gas >= @max(intrinsic, floor) and
        tx.value <= try db.get_balance(tx.from.bytes) and (!upgraded or try transfer(h, tx, to));
    var receipt: common.ExecutionReceipt = if (valid) result: {
        try db.set_nonce(tx.from.bytes, nonce +% 1);
        break :result try run(h, tx, intrinsic, floor);
    } else invalid: {
        try db.revert_to_snapshot(nested);
        h.vm.logs.shrinkRetainingCapacity(logs);
        try db.set_nonce(tx.from.bytes, nonce +% 1);
        break :invalid .{
            .success = false,
            .gas_used = tx.gas,
            .gas_billed = 0,
            .effective_gas_price = 0,
            .base_fee_paid = 0,
            .priority_fee_paid = 0,
        };
    };
    errdefer receipt.deinit(h.allocator);
    if (valid) try db.commit_snapshot(nested);
    try db.commit_snapshot(snap);
    return receipt;
}

test "Mantle deposit nonce and mint persist when BVM ETH transfer fails" {
    const alloc = std.testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const sender = Address.fromU256(31);
    const recipient = Address.fromU256(32);
    const Host = @import("host.zig").MantleHost(.mainnet, .arsia, .portable);
    var h = try Host.init(alloc, &db, .{
        .number = 100_000_000,
        .timestamp = m.hardforks.MAINNET.arsia,
        .chain_id = 5000,
        .coinbase = m.system_contracts.SEQUENCER,
        .base_fee = 300,
        .gas_limit = 10_000_000,
    });
    defer h.deinit();
    var failed = try h.executeDeposit(.{
        .from = sender,
        .to = recipient,
        .gas = 80_000,
        .mint = 7,
        .eth_mint = 5,
        .eth_value = 6,
    });
    defer failed.deinit(alloc);
    try std.testing.expect(!failed.success);
    try std.testing.expectEqual(@as(u64, 80_000), failed.gas_used);
    try std.testing.expectEqual(@as(u64, 1), try db.get_nonce(sender.bytes));
    try std.testing.expectEqual(@as(u256, 7), try db.get_balance(sender.bytes));
    var ok = try h.executeDeposit(.{ .from = sender, .to = recipient, .gas = 80_000, .value = 2, .eth_value = 5 });
    defer ok.deinit(alloc);
    try std.testing.expect(ok.success);
    try std.testing.expectEqual(@as(u64, 21_000), ok.gas_used);
    try std.testing.expectEqual(@as(u256, 2), try db.get_balance(recipient.bytes));
    const eth = m.system_contracts.BVM_ETH.bytes;
    try std.testing.expectEqual(@as(u256, 5), try db.get_storage(eth, balanceKey(recipient)));
    try std.testing.expectEqual(@as(u256, 5), try db.get_storage(m.system_contracts.BVM_ETH.bytes, 2));
}
