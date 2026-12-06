//! Shared fixtures and full-width outcomes for the profile sweep and peer bridge.
const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const Address = chains.host_common.Address;
const sender = Address.fromU256(0xa11ce);
const recipient = Address.fromU256(0xc0de);
const author = Address.fromU256(0xbeef);
const collector = chains.gnosis.MAINNET_SPEC.base_fee_sink.collector;

const Fixture = struct { name: []const u8, blob: bool, value: u64, success: bool, hex: []const u8 };
pub const fixtures = blk: {
    const file = @embedFile("workloads.txt");
    var rows = std.mem.tokenizeScalar(u8, file, '\n');
    var result: [std.mem.count(u8, file, "\n")]Fixture = undefined;
    for (&result) |*fixture| {
        var fields = std.mem.splitScalar(u8, rows.next().?, '|');
        fixture.* = .{ .name = fields.next().?, .blob = std.mem.eql(u8, fields.next().?, "4844"), .value = std.fmt.parseInt(u64, fields.next().?, 10) catch @compileError("invalid fixture amount"), .success = std.mem.eql(u8, fields.next().?, "ok"), .hex = fields.next().? };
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
    const block = chains.host_common.Block{ .chain_id = 100, .number = 45_000_000, .timestamp = chains.gnosis.MAINNET.osaka, .coinbase = author, .base_fee = 100, .gas_limit = 17_000_000 };
    var host = try chains.GnosisHost(.mainnet, .OSAKA, profile).init(alloc, &db, block);
    defer host.deinit();
    const hash = [1]u8{1} ++ @as([31]u8, @splat(0xab));
    const tx = chains.host_common.Transaction{
        .kind = if (fixture.blob) .eip4844 else .eip1559,
        .sender = sender,
        .to = recipient,
        .gas_limit = 1_000_000,
        .value = fixture.value,
        .fee = .{ .dynamic = .{ .max_priority_fee_per_gas = 3, .max_fee_per_gas = 110 } },
        .blob_hashes = if (fixture.blob) &.{hash} else &.{},
        .max_fee_per_blob_gas = if (fixture.blob) 2_000_000_000 else null,
    };
    var times: [81]u64 = undefined;
    var state: State = undefined;
    const warmup = 24;
    for (0..warmup + times.len) |i| {
        try host.setBlock(block);
        const snapshot = try db.create_snapshot();
        const start = std.Io.Clock.awake.now(io);
        var receipt = try host.execute(tx);
        const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        defer receipt.deinit(alloc);
        if (i >= warmup) times[i - warmup] = @intCast(elapsed);
        if (receipt.success != fixture.success) return error.UnexpectedStatus;
        var output: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(receipt.output, &output, .{});
        const account = (try db.get_account(sender.bytes)).?;
        const current = State{ .gas = receipt.gas_used, .nonce = account.nonce, .success = @intFromBool(receipt.success), .sender = word(account.balance), .recipient = word(try db.get_balance(recipient.bytes)), .collector = word(try db.get_balance(collector.bytes)), .author = word(try db.get_balance(author.bytes)), .slot = word(try db.get_storage(recipient.bytes, 0)), .output_hash = output };
        if (i != 0 and !std.meta.eql(state, current)) return error.UnstableOutcome;
        state = current;
        try db.revert_to_snapshot(snapshot);
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    return .{ .state = state, .median_ns = times[times.len / 2] };
}
