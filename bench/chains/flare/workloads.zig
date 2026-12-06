//! Shared fixtures and state observations for the Flare profile and peer benchmarks.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const Address = @import("voltaire").Address;

pub const sender = Address.fromU256(0xa11ce);
pub const target = chains.flare.system_contracts.SUBMISSION;
pub const proposer = chains.flare.system_contracts.COINBASE;
pub const collector = chains.flare.system_contracts.BURN;
pub const initial_balance: u128 = 1_000_000_000_000_000_000_000;
pub const base_fee: u64 = 500_000_000_000;
pub const tip: u64 = 2_000_000_000;
pub const height = 70_000_000;
pub const timestamp = 1_794_405_600;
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

const AMM_QUOTE_CODE = [_]u8{
    0x60, 0x00, // acc = 0
    0x60, 0x40, // i = 64
    0x5b, // JUMPDEST (pc=4)
    0x63, 0x00, 0x0f, 0x42, 0x40, // PUSH4 1_000_000 (x)
    0x63, 0x00, 0x1e, 0x84, 0x80, // PUSH4 2_000_000 (y)
    0x61, 0x03, 0xe8, // PUSH2 1000 (dx)
    0x61, 0x03, 0xe5, // PUSH2 997
    0x02, // [dx997, y, x, i, acc]
    0x80, // [dx997, dx997, y, x, i, acc]
    0x82, // [y, dx997, dx997, y, x, i, acc]
    0x02, // [num, dx997, y, x, i, acc]
    0x90, // [dx997, num, y, x, i, acc]
    0x83, // [x, dx997, num, y, x, i, acc]
    0x61, 0x03, 0xe8, // [1000, x, dx997, num, y, x, i, acc]
    0x02, // [x1000, dx997, num, y, x, i, acc]
    0x01, // [denom, num, y, x, i, acc]
    0x90, // [num, denom, y, x, i, acc]
    0x04, // [out, y, x, i, acc]
    0x91, // SWAP2 -> [x, y, out, i, acc]
    0x50, // POP x
    0x50, // POP y -> [out, i, acc]
    0x90, // SWAP1 -> [i, out, acc]
    0x91, // SWAP2 -> [acc, out, i]
    0x01, // ADD -> [acc+out, i]
    0x90, // SWAP1 -> [i, acc+out]
    0x60,
    0x01,
    0x90,
    0x03, // i -= 1
    0x80,
    0x60,
    0x04,
    0x57, // JUMPI
    0x50,
    0x60,
    0x00,
    0x55, // SSTORE(0, acc)
    0x00,
};

// ABI-shaped price read and update kernels, isolated from live registry state.
const read = "\x5f\x54\x5f\x52\x60\x05\x60\x20\x52\x42\x60\x40\x52\x60\x60\x5f\xf3";
const update = "\x60\x04\x35\x5f\x55\x60\x01\x5f\x52\x60\x20\x5f\xf3";
const query = chains.flare.system_contracts.feed([_]u8{ 1, 'F', 'L', 'R', '/', 'U', 'S', 'D' } ++ @as([13]u8, @splat(0)));
const submission = "\x6c\x53\x2f\xae".* ++ word(235_009);

// Hash the response then verify its sorted pair with a zero sibling against a pinned Relay root.
const response = word(200) ++ word(112233) ++ word(42);
const root = blk: {
    @setEvalBranchQuota(200000);
    var leaf: [32]u8 = undefined;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&response, &leaf, .{});
    std.crypto.hash.sha3.Keccak256.hash(&(word(0) ++ leaf), &hash, .{});
    break :blk hash;
};
const proof = "\x60\x60\x5f\x5f\x37\x60\x60\x5f\x20\x60\x20\x52".* ++
    "\x60\x60\x35\x5f\x52\x60\x40\x5f\x20\x7f".* ++ root ++ "\x14\x5f\x52\x60\x20\x5f\xf3".*;

pub const fixtures = [_]Fixture{
    fixture("FLR transfer", "", "", 21_000, 1_000_000_000_000_000_000, 0),
    fixture("FTSO v2 feed read", read, &query, 40_000, 0, 235_008),
    fixture("FTSO v2 feed update", update, &submission, 51_000, 0, 235_008),
    fixture("FDC valid proof", &proof, &(response ++ word(0)), 40_000, 0, 0),
    fixture("FDC invalid proof", &proof, &(word(201) ++ word(112233) ++ word(42) ++ word(0)), 40_000, 0, 0),
    fixture("AMM 64 quotes", &AMM_QUOTE_CODE, "", 90_000, 0, 0),
    fixture("Reverted submission", "\x5f\x5f\xfd", &submission, 100_001, 0, 0),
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
    const block: chains.host_common.Block = .{
        .number = height,
        .timestamp = timestamp,
        .chain_id = 14,
        .coinbase = proposer,
        .gas_limit = 15_000_000,
        .base_fee = base_fee,
    };
    var host = try chains.FlareHost(.Helicon, profile).init(allocator, &db, block);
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
        if (receipt.success == (sample.gas_limit == 100_001)) return error.UnexpectedStatus;
        if (sample.code_len == proof.len and !std.mem.eql(u8, receipt.output, &word(@intFromBool(sample.input[31] == 200))))
            return error.IncorrectProof;
        if (sample.code_len == read.len and (try chains.flare.system_contracts.decodeFeed(receipt.output)).value != 235_008)
            return error.IncorrectFeed;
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
