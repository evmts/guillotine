//! Shared fixtures and full-width outcomes for the profile sweep and peer bridge.
const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const Address = chains.host_common.Address;
const sender = Address.fromU256(0x7e5f4552091a69125d5dfcb7b8c2659029395bdf);
const recipient = Address.fromU256(0xc0de);
const author = chains.mantle.system_contracts.SEQUENCER;
const collector = chains.mantle.MAINNET_SPEC.base_fee_sink.collector;

const Fixture = struct { name: []const u8, envelope: []const u8, value: u64, success: bool, hex: []const u8, data: []const u8 };
pub const fixtures = blk: {
    @setEvalBranchQuota(100_000);
    const file = @embedFile("workloads.txt");
    var rows = std.mem.tokenizeScalar(u8, file, '\n');
    var result: [std.mem.count(u8, file, "\n")]Fixture = undefined;
    for (&result) |*fixture| {
        var fields = std.mem.splitScalar(u8, rows.next().?, '|');
        fixture.* = .{
            .name = fields.next().?,
            .envelope = fields.next().?,
            .value = std.fmt.parseInt(u64, fields.next().?, 10) catch @compileError("invalid fixture amount"),
            .success = std.mem.eql(u8, fields.next().?, "ok"),
            .hex = fields.next().?,
            .data = fields.next() orelse "",
        };
    }
    break :blk result;
};

pub const State = extern struct {
    gas: u64,
    nonce: u64,
    success: u8,
    sender: [32]u8,
    recipient: [32]u8,
    collector: [32]u8,
    author: [32]u8,
    l1: [32]u8,
    operator: [32]u8,
    slot: [32]u8,
    output_hash: [32]u8,
};
pub const Sample = extern struct { state: State, median_ns: u64 };

fn word(value: u256) [32]u8 {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .big);
    return bytes;
}

pub fn run(io: std.Io, comptime profile: chains.EvmProfile, fixture: Fixture) !Sample {
    const alloc = std.heap.smp_allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    try db.set_balance(sender.bytes, 1_000_000_000_000_000_000_000);
    if (fixture.hex.len != 0) {
        var bytes: [128]u8 = undefined;
        const code = try std.fmt.hexToBytes(&bytes, fixture.hex);
        var acc = evm.Account.zero();
        acc.nonce = 1;
        acc.code_hash = try db.set_code(code);
        try db.set_account(recipient.bytes, acc);
    }
    const contracts = chains.mantle.system_contracts;
    try db.set_storage(contracts.ORACLE.bytes, 0, 4000);
    try db.set_storage(contracts.L1_BLOCK.bytes, 1, 100);
    try db.set_storage(contracts.L1_BLOCK.bytes, 7, 10);
    try db.set_storage(contracts.L1_BLOCK.bytes, 3, (@as(u256, 3125) << 96) | (@as(u256, 5000) << 64));
    try db.set_storage(contracts.L1_BLOCK.bytes, 8, (@as(u256, 3) << 64) | 7);
    const block = chains.host_common.Block{
        .chain_id = 5000,
        .number = 100_000_000,
        .timestamp = chains.mantle.hardforks.MAINNET.arsia + 2,
        .coinbase = author,
        .base_fee = 100,
        .gas_limit = 200_000_000,
    };
    var host = try chains.MantleHost(.mainnet, .arsia, profile).init(alloc, &db, block);
    defer host.deinit();
    var input: [1024]u8 = undefined;
    var raw: [2048]u8 = undefined;
    const encoded = try std.fmt.hexToBytes(&raw, fixture.envelope);
    const tx = chains.host_common.Transaction{
        .kind = .eip1559,
        .sender = sender,
        .to = recipient,
        .gas_limit = 1_000_000,
        .value = fixture.value,
        .input = try std.fmt.hexToBytes(&input, fixture.data),
        .fee = .{ .dynamic = .{ .max_priority_fee_per_gas = 3, .max_fee_per_gas = 110 } },
    };
    var times: [81]u64 = undefined;
    var state: State = undefined;
    const warmup = 24;
    for (0..warmup + times.len) |i| {
        try host.setBlock(block);
        const snapshot = try db.create_snapshot();
        const start = std.Io.Clock.awake.now(io);
        var receipt = try host.execute(tx, encoded);
        const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        defer receipt.deinit(alloc);
        if (i >= warmup) times[i - warmup] = @intCast(elapsed);
        if (receipt.success != fixture.success) return error.UnexpectedStatus;
        var output: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(receipt.output, &output, .{});
        const account = (try db.get_account(sender.bytes)).?;
        const current = State{
            .gas = receipt.gas_used,
            .nonce = account.nonce,
            .success = @intFromBool(receipt.success),
            .sender = word(account.balance),
            .recipient = word(try db.get_balance(recipient.bytes)),
            .collector = word(try db.get_balance(collector.bytes)),
            .author = word(try db.get_balance(author.bytes)),
            .l1 = word(try db.get_balance(contracts.L1.bytes)),
            .operator = word(try db.get_balance(contracts.OPERATOR.bytes)),
            .slot = word(try db.get_storage(recipient.bytes, 0)),
            .output_hash = output,
        };
        if (i != 0 and !std.meta.eql(state, current)) return error.UnstableOutcome;
        state = current;
        try db.revert_to_snapshot(snapshot);
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    return .{ .state = state, .median_ns = times[times.len / 2] };
}
