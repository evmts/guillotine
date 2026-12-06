//! Read-only ArbGasInfo and ArbRetryableTx methods on the persisted Orbit fee state.
const std = @import("std");
const evm = @import("evm");
const Address = @import("voltaire").Address;
const arb = evm.layer2.arbitrum;
const ops = arb.precompiles_ops;
const layout = arb.storage_layout;
const system = arb.chain_config.ARBOS_ADDRESS.bytes;

pub const Method = enum {
    minimum,
    poster_price,
    inertia,
    reward_rate,
    reward_recipient,
    accounting,
    current_fee,
    wei_prices,
    gas_prices,
    lifetime,
    redeemer,

    pub fn find(address: Address, sel: [4]u8) ?Method {
        const selector: u32 = @bitCast(sel);
        if (address.equals(arb.chain_config.ARB_RETRYABLE_TX_ADDRESS)) return switch (selector) {
            @as(u32, @bitCast(ops.SEL_GET_LIFETIME)) => .lifetime,
            @as(u32, @bitCast(ops.SEL_GET_CURRENT_REDEEMER)) => .redeemer,
            else => null,
        };
        if (!address.equals(arb.chain_config.ARB_GAS_INFO_ADDRESS)) return null;
        return switch (selector) {
            @as(u32, @bitCast(ops.SEL_GET_MIN_GAS_PRICE)) => .minimum,
            @as(u32, @bitCast(ops.SEL_GET_L1_BASE_FEE_EST)),
            @as(u32, @bitCast(ops.SEL_GET_L1_GAS_PRICE_EST)),
            => .poster_price,
            @as(u32, @bitCast(ops.SEL_GET_L1_BASE_FEE_INERTIA)) => .inertia,
            @as(u32, @bitCast(ops.SEL_GET_L1_REWARD_RATE)) => .reward_rate,
            @as(u32, @bitCast(ops.SEL_GET_L1_REWARD_RECIPIENT)) => .reward_recipient,
            @as(u32, @bitCast(ops.SEL_GET_GAS_ACCOUNTING_PARAMS)) => .accounting,
            @as(u32, @bitCast(ops.SEL_GET_CURRENT_TX_L1_FEES)) => .current_fee,
            @as(u32, @bitCast(ops.SEL_GET_PRICES_IN_WEI)) => .wei_prices,
            @as(u32, @bitCast(ops.SEL_GET_PRICES_IN_ARB_GAS)) => .gas_prices,
            else => null,
        };
    }

    fn reads(method: Method) u8 {
        return switch (method) {
            .lifetime, .redeemer, .current_fee => 0,
            .wei_prices, .accounting => 2,
            else => 1,
        };
    }

    fn words(method: Method) u8 {
        return switch (method) {
            .wei_prices => 6,
            .gas_prices, .accounting => 3,
            else => 1,
        };
    }
};

pub const Views = struct {
    db: *evm.Database,
    block_base_fee: u256,
    current_poster_fee: u256,
    current_redeemer: Address,

    fn prices(self: Views, method: Method, out: *[6]u256) !void {
        const l1 = try self.db.get_storage(system, layout.slot(.l1_pricing, 7));
        const per_byte = @as(u512, l1) * 16;
        const per_tx = per_byte * 140;
        const base = self.block_base_fee;
        if (method == .gas_prices) {
            out[0] = if (base == 0) 0 else @truncate(per_tx / base);
            out[1] = if (base == 0) 0 else @truncate(per_byte / base);
            out[2] = 20_000;
            return;
        }
        const minimum = try self.db.get_storage(system, layout.slot(.l2_pricing, 3));
        out.* = .{ @truncate(per_tx), @truncate(per_byte), base *% 20_000, @min(minimum, base), base -| minimum, base };
    }

    fn values(self: Views, method: Method, out: *[6]u256) !void {
        out[0] = switch (method) {
            .minimum => try self.db.get_storage(system, layout.slot(.l2_pricing, 3)),
            .poster_price => try self.db.get_storage(system, layout.slot(.l1_pricing, 7)),
            .inertia => @as(u64, @truncate(try self.db.get_storage(system, layout.slot(.l1_pricing, 2)))),
            .reward_rate => @as(u64, @truncate(try self.db.get_storage(system, layout.slot(.l1_pricing, 3)))),
            .reward_recipient => @as(u160, @truncate(try self.db.get_storage(system, layout.slot(.l1_pricing, 0)))),
            .lifetime => arb.chain_config.RETRYABLE_LIFETIME_SECONDS,
            .redeemer => self.current_redeemer.toU256(),
            .current_fee => self.current_poster_fee,
            .accounting => blk: {
                out[1] = @as(u64, @truncate(try self.db.get_storage(system, layout.slot(.l2_pricing, 1))));
                out[2] = out[1];
                break :blk @as(u64, @truncate(try self.db.get_storage(system, layout.slot(.l2_pricing, 0))));
            },
            .wei_prices, .gas_prices => return self.prices(method, out),
        };
    }

    pub fn read(
        self: Views,
        method: Method,
        args: usize,
        gas: u64,
        alloc: std.mem.Allocator,
    ) !evm.StatefulPrecompileOutput {
        const open = arb.precompiles_sys.STATE_OPEN_GAS;
        if (gas < open) return .{ .status = .halt, .gas_used = gas };
        const words = method.words();
        const copied = @as(u64, args / 32) + @intFromBool(args % 32 != 0);
        const cost = open * (@as(u64, 1) + method.reads()) + 3 * (copied + words);
        if (gas < cost) return .{ .status = .revert, .gas_used = gas };
        var values_: [6]u256 = undefined;
        try self.values(method, &values_);
        return .{ .status = .success, .gas_used = cost, .output = try arb.abi.encodeWords(alloc, values_[0..words]) };
    }

    pub fn call(self: Views, params: evm.StatefulPrecompileCall) !?evm.StatefulPrecompileOutput {
        const selector = arb.abi.readSelector(params.input) orelse return null;
        const method = Method.find(params.address, selector) orelse return null;
        if (params.value != 0 or params.kind == .delegatecall or params.kind == .callcode)
            return .{ .status = .revert, .gas_used = params.gas_limit };
        return try self.read(method, params.input.len - 4, params.gas_limit, params.allocator);
    }
};

test "Robinhood Chain ArbGasInfo and retryable views match block 99999999 STATICCALL traces" {
    const alloc = std.testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    try db.set_storage(system, layout.slot(.l1_pricing, 7), 782_007);
    try db.set_storage(system, layout.slot(.l2_pricing, 3), 20_000_000);
    try db.set_storage(system, layout.slot(.l2_pricing, 0), 7_000_000);
    try db.set_storage(system, layout.slot(.l2_pricing, 1), 32_000_000);
    const views = Views{
        .db = &db,
        .block_base_fee = 20_060_000,
        .current_poster_fee = 0,
        .current_redeemer = Address.fromU256(0),
    };
    const rows = [_]struct { method: Method, cost: u64, words: []const u256 }{
        .{ .method = .minimum, .cost = 1603, .words = &.{20_000_000} },
        .{ .method = .poster_price, .cost = 1603, .words = &.{782_007} },
        .{ .method = .accounting, .cost = 2409, .words = &.{ 7_000_000, 32_000_000, 32_000_000 } },
        .{ .method = .wei_prices, .cost = 2418, .words = &.{
            1_751_695_680, 12_512_112, 401_200_000_000, 20_000_000, 60_000, 20_060_000,
        } },
        .{ .method = .lifetime, .cost = 803, .words = &.{604_800} },
        .{ .method = .redeemer, .cost = 803, .words = &.{0} },
    };
    for (rows) |row| {
        const res = try views.read(row.method, 0, row.cost, alloc);
        defer alloc.free(res.output);
        try std.testing.expectEqual(evm.StatefulPrecompileStatus.success, res.status);
        try std.testing.expectEqual(row.cost, res.gas_used);
        try std.testing.expectEqual(row.words.len * 32, res.output.len);
        for (row.words, 0..) |value, i| try std.testing.expectEqual(value, arb.abi.readWord(res.output, i).?);
        const short = try views.read(row.method, 1, row.cost, alloc);
        try std.testing.expectEqual(evm.StatefulPrecompileStatus.revert, short.status);
    }
    const retryable = arb.chain_config.ARB_RETRYABLE_TX_ADDRESS;
    const rpc = arb.chain_config.NODE_INTERFACE_RPC_ADDRESS;
    try std.testing.expectEqual(Method.lifetime, Method.find(retryable, ops.SEL_GET_LIFETIME).?);
    try std.testing.expectEqual(@as(?Method, null), Method.find(rpc, ops.SEL_GET_LIFETIME));
}
