//! Shared fixtures and state observations for the Cronos profile and peer benchmarks.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const Address = @import("voltaire").Address;

pub const sender = Address.fromU256(0xa11ce);
pub const target = Address.fromU256(0xc0de);
pub const proposer = Address.fromU256(0xb10c);
pub const collector = chains.cronos.fee_market.collector;
pub const initial_balance: u128 = 1_000_000_000_000_000_000_000;
pub const base_fee: u64 = 375_000_000_000;
pub const tip: u64 = 2_000_000_000;
pub const height = chains.cronos.hardforks.MAINNET.v1_5;
pub const timestamp = 1_761_813_794;
pub const warmup = 32;
pub const iterations = 160;

pub const Fixture = extern struct {
    name: [*:0]const u8,
    code: [*]const u8,
    code_len: usize,
    input: [*]const u8,
    input_len: usize,
    gas_limit: u64,
    value: u64,
    starting_slot: u64,
};

fn fixture(
    name: [:0]const u8,
    code: []const u8,
    input: []const u8,
    gas: u64,
    value: u64,
    starting_slot: u64,
) Fixture {
    return .{
        .name = name.ptr,
        .code = code.ptr,
        .code_len = code.len,
        .input = input.ptr,
        .input_len = input.len,
        .gas_limit = gas,
        .value = value,
        .starting_slot = starting_slot,
    };
}

const arithmetic = [_]u8{
    0x60, 0x80, // counter
    0x5b, // loop (pc=2)
    0x60, 0x03, 0x81, 0x02, 0x5f, 0x52, // mstore(0, counter * 3)
    0x60, 0x01, 0x90, 0x03, // decrement counter
    0x80, 0x60, 0x02, 0x57, // jump if nonzero
    0x50, 0x60, 0x20, 0x5f,
    0xf3,
};

const keccak = [_]u8{
    0x60, 0x80, // counter
    0x5b, // loop (pc=2)
    0x60, 0x20, 0x5f, 0x20, 0x50, // repeatedly hash the same zeroed memory
    0x60, 0x01, 0x90, 0x03, // decrement counter
    0x80, 0x60, 0x02, 0x57,
    0x50, 0x60, 0x20, 0x5f, 0x20, 0x5f, 0x52, // save and return the hash
    0x60, 0x20, 0x5f, 0xf3,
};

pub const fixtures = [_]Fixture{
    fixture("CRO transfer", "", "", 60_001, 1_000_000_000, 0),
    fixture("Storage write", &.{ 0x5f, 0x35, 0x80, 0x5f, 0x55, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 }, "\x42", 70_000, 0, 0),
    fixture("Storage clear", &.{ 0x5f, 0x5f, 0x55, 0x00 }, "", 40_000, 0, 1),
    fixture("Arithmetic loop", &arithmetic, "", 50_000, 0, 0),
    fixture("Keccak loop", &keccak, "", 50_000, 0, 0),
    fixture("Transient storage", &.{ 0x60, 0x42, 0x5f, 0x5d, 0x5f, 0x5c, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 }, "", 40_000, 0, 0),
    fixture("Reverted storage write", &.{ 0x60, 0x42, 0x5f, 0x55, 0x5f, 0x5f, 0xfd }, "", 60_000, 0, 0),
};

pub const State = extern struct {
    success: u8,
    gas_used: u64,
    sender_nonce: u64,
    base_paid: [32]u8,
    tip_paid: [32]u8,
    sender_balance: [32]u8,
    target_balance: [32]u8,
    collector_balance: [32]u8,
    proposer_balance: [32]u8,
    slot: [32]u8,
    output_hash: [32]u8,
};

pub const Result = extern struct {
    state: State,
    median_ns: f64,
};

fn word(value: u256) [32]u8 {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .big);
    return bytes;
}

fn balance(db: *evm.Database, address: Address) ![32]u8 {
    return word(if (try db.get_account(address.bytes)) |account| account.balance else 0);
}

fn observe(db: *evm.Database, receipt: chains.host_common.ExecutionReceipt) !State {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(receipt.output, &hash, .{});
    return .{
        .success = @intFromBool(receipt.success),
        .gas_used = receipt.gas_used,
        .sender_nonce = (try db.get_account(sender.bytes) orelse return error.MissingSender).nonce,
        .base_paid = word(receipt.base_fee_paid),
        .tip_paid = word(receipt.priority_fee_paid),
        .sender_balance = try balance(db, sender),
        .target_balance = try balance(db, target),
        .collector_balance = try balance(db, collector),
        .proposer_balance = try balance(db, proposer),
        .slot = word(try db.get_storage(target.bytes, 0)),
        .output_hash = hash,
    };
}

pub fn run(
    comptime profile: chains.EvmProfile,
    io: std.Io,
    allocator: std.mem.Allocator,
    sample: Fixture,
) !Result {
    var db = evm.Database.init(allocator);
    defer db.deinit();
    var account = evm.Account.zero();
    account.balance = initial_balance;
    try db.set_account(sender.bytes, account);
    if (sample.code_len != 0) {
        account = evm.Account.zero();
        account.nonce = 1;
        account.code_hash = try db.set_code(sample.code[0..sample.code_len]);
        try db.set_account(target.bytes, account);
    }
    if (sample.starting_slot != 0) try db.set_storage(target.bytes, 0, sample.starting_slot);
    const block: chains.hosts.cronos.Block = .{
        .number = height,
        .timestamp = timestamp,
        .proposer = proposer,
        .base_fee = base_fee,
    };
    var host = try chains.CronosHost(.mainnet, .PRAGUE, profile).init(allocator, &db, block, null);
    defer host.deinit();

    var state: State = undefined;
    var timings: [iterations]u64 = undefined;
    for (0..warmup + iterations) |i| {
        const snap = try db.create_snapshot();
        try host.setBlock(block);
        const start = std.Io.Clock.awake.now(io);
        var receipt = try host.execute(.{
            .sender = sender,
            .to = target,
            .gas_limit = sample.gas_limit,
            .value = sample.value,
            .input = sample.input[0..sample.input_len],
            .fee = .{ .dynamic = .{ .max_fee_per_gas = base_fee + tip, .max_priority_fee_per_gas = tip } },
        });
        const ns: u64 = @intCast(@max(0, start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        defer receipt.deinit(allocator);
        const observed = try observe(&db, receipt);
        if (i == 0) state = observed;
        if (!std.meta.eql(state, observed)) return error.UnstableExecution;
        if (i >= warmup) timings[i - warmup] = ns;
        try db.revert_to_snapshot(snap);
    }

    std.mem.sort(u64, &timings, {}, std.sort.asc(u64));
    const median = @as(f64, @floatFromInt(timings[iterations / 2 - 1] + timings[iterations / 2])) / 2;
    return .{ .state = state, .median_ns = median };
}
