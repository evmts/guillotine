//! Fail-closed three-engine replay of independent Osaka witnessed frames.
const std = @import("std");
const evm = @import("evm");
const guest = @import("guest");
const primitives = @import("voltaire");

pub const Fixture = struct {
    code: []const u8,
    calldata: []const u8 = &.{},
    gas: u64 = 100_000,
    slots: []const guest.Slot = &.{},
    block_hashes: []const [32]u8 = &.{},
};

pub const Outcome = struct {
    success: bool,
    gas_used: u64,
    output: []const u8,
    log_count: usize = 0,
    logs_hash: [32]u8 = @splat(0),
    storage_hash: [32]u8,
};

pub const Difference = enum { success, gas_used, output, logs, post_state };

pub fn compare(left: Outcome, right: Outcome) ?Difference {
    if (left.success != right.success) return .success;
    if (left.gas_used != right.gas_used) return .gas_used;
    if (!std.mem.eql(u8, left.output, right.output)) return .output;
    if (left.log_count != right.log_count or !std.mem.eql(u8, &left.logs_hash, &right.logs_hash)) return .logs;
    if (!std.mem.eql(u8, &left.storage_hash, &right.storage_hash)) return .post_state;
    return null;
}

/// Reject account reads and subcalls whose authenticated account witnesses are not in this schema.
pub fn validate(f: Fixture) !void {
    if (f.gas > 538_443_775 or f.code.len > 0x6000) return error.FixtureLimitExceeded;
    var pc: usize = 0;
    while (pc < f.code.len) {
        const op = f.code[pc];
        const category = guest.host.category(op);
        if (category == .account_read or category == .call_or_selfdestruct)
            return error.AccountWitnessRequired;
        pc += if (op >= 0x60 and op <= 0x7f) @as(usize, op - 0x60) + 2 else 1;
    }
}

const caller = primitives.Address{ .bytes = @splat(0x11) };
const contract = primitives.Address{ .bytes = @splat(0x22) };

fn setup(db: *evm.Database, f: Fixture) !void {
    const hash = try db.set_code(f.code);
    try db.set_account(caller.bytes, .{
        .balance = 10_000_000_000,
        .nonce = 0,
        .code_hash = @splat(0),
        .storage_root = @splat(0),
    });
    try db.set_account(contract.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = hash,
        .storage_root = @splat(0),
    });
    for (f.slots) |slot| try db.set_storage(
        contract.bytes,
        std.mem.readInt(u256, &slot.key, .big),
        std.mem.readInt(u256, &slot.value, .big),
    );
}

fn intrinsic(f: Fixture) struct { ordinary: u64, floor: u64 } {
    var tokens: u64 = 0;
    for (f.calldata) |byte| tokens += if (byte == 0) @as(u64, 1) else 4;
    return .{ .ordinary = 21_000 + 4 * tokens, .floor = 21_000 + 10 * tokens };
}

const Trace = struct {
    pc: u64 = 0,
    opcode: u8 = 0,
    len: usize = 0,
    stack: [1024]u256 = undefined,
};

fn replay(bytes: []const u8, ws: *guest.Workspace, trace: *Trace) !guest.Result {
    const w = try guest.begin(bytes, ws);
    var status = guest.KernelStatus.running;
    while (status == guest.KernelStatus.running) {
        trace.pc = ws.regs[0];
        trace.opcode = guest.opcodeAt(&w, ws) orelse 0;
        trace.len = @intCast(ws.regs[1]);
        @memcpy(trace.stack[0..trace.len], ws.stack[0..trace.len]);
        status = guest.stepOne(&w, ws);
    }
    return guest.finish(bytes, &w, ws, status);
}

fn check(writer: *std.Io.Writer, engine: []const u8, expected: Outcome, actual: Outcome, trace: *const Trace) !void {
    const field = compare(expected, actual) orelse return;
    try writer.print(
        "{{\"status\":\"divergence\",\"engine\":\"{s}\",\"field\":\"{s}\"," ++
            "\"trace_engine\":\"verified_evm\",\"trace_position\":\"last_instruction\"," ++
            "\"pc\":{d},\"opcode\":{d},\"stack_bottom_first\":[",
        .{ engine, @tagName(field), trace.pc, trace.opcode },
    );
    for (trace.stack[0..trace.len], 0..) |value, i| {
        if (i != 0) try writer.writeAll(",");
        try writer.print("\"{x}\"", .{value});
    }
    try writer.writeAll("]}\n");
    try writer.flush();
    return error.ConsensusDivergence;
}

fn production(
    allocator: std.mem.Allocator,
    f: Fixture,
    expected: Outcome,
    writer: *std.Io.Writer,
    trace: *const Trace,
    refund: u64,
) !void {
    var db = evm.Database.init(allocator);
    defer db.deinit();
    try setup(&db, f);
    const block = evm.BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 0,
        .gas_limit = 1_000_000_000,
        .coinbase = primitives.Address.ZERO_ADDRESS,
        .difficulty = 0,
        .base_fee = 0,
        .prev_randao = @splat(0),
        .blob_base_fee = 0,
        .blob_versioned_hashes = &.{},
        .block_hashes = f.block_hashes,
    };
    const tx = evm.TransactionContext{
        .gas_limit = 1_000_000_000,
        .coinbase = primitives.Address.ZERO_ADDRESS,
        .chain_id = 1,
    };
    var vm = try evm.MainnetEvm.init(allocator, &db, block, tx, 0, caller);
    defer vm.deinit();
    const cost = intrinsic(f);
    const gas = f.gas + cost.ordinary;
    var result = vm.call(.{ .call = .{
        .caller = caller,
        .to = contract,
        .value = 0,
        .input = f.calldata,
        .gas = gas,
    } });
    defer result.deinit(allocator);
    var normalized = expected;
    const used = cost.ordinary + expected.gas_used;
    normalized.gas_used = @min(gas, @max(used - @min(refund, used / 5), cost.floor));
    var logs: [32]u8 = @splat(0);
    for (result.logs) |entry| guest.host.foldLog(&logs, entry.address.bytes, entry.topics, entry.data);
    try check(writer, "MainnetEvm", normalized, .{
        .success = result.success,
        .gas_used = gas - result.gas_left,
        .output = result.output,
        .log_count = result.logs.len,
        .logs_hash = logs,
        .storage_hash = try storageHash(f, &db, null),
    }, trace);
    // This schema excludes account mutation and subcalls, so metadata stays fixed.
    const account = (try db.get_account(contract.bytes)) orelse return error.MissingContract;
    if (account.balance != 0 or account.nonce != 1) return error.UnexpectedPostState;
}

pub fn run(allocator: std.mem.Allocator, f: Fixture, writer: *std.Io.Writer) !void {
    try validate(f);
    const witness = guest.witness_mod;
    const input = witness.Witness{
        .gas = f.gas,
        .code = f.code,
        .calldata = f.calldata,
        .slots = f.slots,
        .address = contract.bytes,
        .caller = caller.bytes,
        .origin = caller.bytes,
        .number = 1,
        .gas_limit = 1_000_000_000,
        .block_hashes = f.block_hashes,
    };
    const bytes = try allocator.alloc(u8, try input.encodedLen());
    defer allocator.free(bytes);
    _ = try witness.encode(input, bytes);
    const ws = try allocator.create(guest.Workspace);
    defer allocator.destroy(ws);
    var trace: Trace = .{};
    const result = try replay(bytes, ws, &trace);
    if (result.rejected != 0) return error.GuestRejected;
    const expected = Outcome{
        .success = result.success == 1,
        .gas_used = f.gas - result.gas_left,
        .output = result.output(ws),
        .log_count = result.log_count,
        .logs_hash = result.logs_hash,
        .storage_hash = result.storage_hash,
    };
    const minimal = try evm.tracer.MinimalEvm.initPtr(allocator);
    defer minimal.deinitPtr(allocator);
    try minimal.setBalance(caller, 10_000_000_000);
    try minimal.setCode(contract, f.code);
    minimal.block_number = 1;
    minimal.block_gas_limit = 1_000_000_000;
    minimal.block_hashes = f.block_hashes;
    minimal.origin = caller;
    for (f.slots) |slot| try minimal.setStorage(
        contract,
        std.mem.readInt(u256, &slot.key, .big),
        std.mem.readInt(u256, &slot.value, .big),
    );
    const oracle = try minimal.execute(f.code, @intCast(f.gas + 21_000), caller, contract, 0, f.calldata);
    var normalized = expected;
    normalized.gas_used += 21_000;
    normalized.gas_used -= @min(result.refund, normalized.gas_used / 5);
    try check(writer, "MinimalEvm", normalized, .{
        .success = oracle.success,
        .gas_used = 21_000 + f.gas - oracle.gas_left,
        .output = oracle.output,
        .log_count = @intCast(oracle.log_count),
        .logs_hash = oracle.logs_hash,
        .storage_hash = try storageHash(f, null, minimal),
    }, &trace);
    try production(allocator, f, expected, writer, &trace, result.refund);
    try writer.print("{{\"status\":\"verified\",\"engines\":3,\"frame_gas_used\":{d}}}\n", .{expected.gas_used});
}

test "shadow verifier rejects missing account witnesses and permits PUSH payloads" {
    try std.testing.expectError(error.AccountWitnessRequired, validate(.{ .code = &.{0xf1} }));
    try validate(.{ .code = &.{ 0x60, 0xa0, 0 } });
}

test "injected divergence emits structured diagnostics and fails closed" {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    const expected = Outcome{ .success = true, .gas_used = 3, .output = "a", .storage_hash = @splat(0) };
    const trace = Trace{ .pc = 7, .opcode = 0xf3, .len = 1, .stack = @splat(42) };
    var actual = expected;
    actual.gas_used += 1;
    try std.testing.expectError(error.ConsensusDivergence, check(&writer, "injected", expected, actual, &trace));
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"field\":\"gas_used\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"pc\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"2a\"") != null);
}

test "three engines match byte for byte across pure frame halts" {
    const programs = [_][]const u8{
        &.{0x00}, // STOP
        &.{0xfe}, // INVALID
        &.{0x01}, // Underflow
        &.{ 0x5f, 0x56 }, // Invalid jump
        &.{ 0x60, 7, 0x60, 35, 0x01, 0x5f, 0x52, 0x60, 32, 0x5f, 0xf3 }, // RETURN
        &.{ 0x60, 32, 0x5f, 0xfd }, // REVERT
        &.{ 0x60, 32, 0x5f, 0x5f, 0x37, 0x60, 32, 0x5f, 0xf3 }, // Calldata
    };
    for (programs) |code| {
        var buffer: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try run(std.testing.allocator, .{ .code = code, .calldata = &.{ 1, 0, 2 } }, &writer);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"status\":\"verified\"") != null);
    }
}

fn storageHash(f: Fixture, db: ?*evm.Database, minimal: ?*evm.tracer.MinimalEvm) ![32]u8 {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    for (f.slots) |slot| {
        const key = std.mem.readInt(u256, &slot.key, .big);
        const value = if (db) |database|
            try database.get_storage(contract.bytes, key)
        else if (minimal) |oracle|
            oracle.get_storage(contract, key)
        else
            return error.MissingStateSource;
        if (value == std.mem.readInt(u256, &slot.value, .big)) continue;
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        hasher.update(&slot.key);
        hasher.update(&bytes);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

test "three engines agree on storage log commitments refunds and rollback" {
    var key: [32]u8 = @splat(0);
    key[31] = 1;
    var value: [32]u8 = @splat(0);
    value[31] = 9;
    const slots = [_]guest.Slot{.{ .key = key, .value = value }};
    const programs = [_][]const u8{
        &.{ 0x60, 1, 0x54, 0x5f, 0x52, 0x60, 32, 0x5f, 0xf3 },
        &.{ 0x60, 7, 0x60, 1, 0x55, 0x60, 32, 0x5f, 0xa0, 0x00 },
        &.{ 0x5f, 0x60, 1, 0x55, 0x5f, 0x5f, 0xa0, 0x00 },
        &.{ 0x5f, 0x60, 1, 0x55, 0x5f, 0x5f, 0xa0, 0x5f, 0x5f, 0xfd },
        &.{ 0x30, 0x5f, 0x52, 0x60, 32, 0x5f, 0xf3 },
        &.{ 0x60, 42, 0x5f, 0x52, 0x60, 7, 0x60, 32, 0x5f, 0xa1, 0x00 },
        &.{ 0x60, 7, 0x60, 1, 0x5d, 0x60, 1, 0x5c, 0x5f, 0x52, 0x60, 32, 0x5f, 0xf3 },
        &.{ 0x5f, 0x5f, 0x20, 0x5f, 0x52, 0x60, 32, 0x5f, 0xf3 },
        &.{ 0x5f, 0x60, 1, 0x55, 0x5f, 0x5f, 0xa0, 0xfe },
    };
    for (programs) |code| {
        var buffer: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try run(std.testing.allocator, .{ .code = code, .slots = &slots }, &writer);
    }
}

test "every consensus field is checked with zero tolerance" {
    const baseline = Outcome{ .success = true, .gas_used = 0, .output = "", .storage_hash = @splat(0) };
    var changed = baseline;
    changed.success = false;
    try std.testing.expectEqual(Difference.success, compare(baseline, changed).?);
    changed = baseline;
    changed.output = "x";
    try std.testing.expectEqual(Difference.output, compare(baseline, changed).?);
    changed = baseline;
    changed.logs_hash[0] = 1;
    try std.testing.expectEqual(Difference.logs, compare(baseline, changed).?);
    changed = baseline;
    changed.storage_hash[0] = 1;
    try std.testing.expectEqual(Difference.post_state, compare(baseline, changed).?);
}
