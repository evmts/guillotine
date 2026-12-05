//! Stateful differential tests: one transaction runs on
//! `Evm(.{ .enable_jit = true, .jit_hot_threshold = 0 })` and on the same EVM
//! without the JIT, each over its own copy of the same state. Success, revert
//! flag, gas left, output, logs, created address and the storage the program
//! wrote must be identical, and the JIT run must really have run natively.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const jit = @import("jit_evm.zig").jit;
const support = @import("support.zig").Support(jit);

const testing = std.testing;
const Address = primitives.Address;

const target = Address{ .bytes = [_]u8{0x42} ++ @as([19]u8, @splat(0)) };
const callee = Address{ .bytes = [_]u8{0x43} ++ @as([19]u8, @splat(0)) };
const sender = Address{ .bytes = [_]u8{0x10} ++ @as([19]u8, @splat(0)) };
const callee_word: u256 = 0x43 << 152;

const native = jit.compiler.native_supported;

const Contract = struct { address: Address, code: []const u8, balance: u256 = 0 };

const Observed = struct {
    success: bool,
    reverted: bool,
    gas_left: u64,
    output: []u8,
    log_count: usize,
    log_digest: [32]u8,
    created: ?Address,
    slots: [6]u256,
    callee_slots: [2]u256,
    native_frames: u64,

    fn deinit(self: *Observed, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }
};

const Mode = enum { call, simulate, static_inner };

fn observe(
    comptime Vm: type,
    allocator: std.mem.Allocator,
    contracts: []const Contract,
    calldata: []const u8,
    gas: u64,
    value: u256,
    mode: Mode,
) !Observed {
    var db = evm.Database.init(allocator);
    defer db.deinit();
    for (contracts) |contract| {
        const code_hash = try db.set_code(contract.code);
        try db.set_account(contract.address.bytes, evm.Account{
            .balance = contract.balance,
            .nonce = 1,
            .code_hash = code_hash,
            .storage_root = @as([32]u8, @splat(0)),
        });
    }
    try db.set_account(sender.bytes, evm.Account{
        .balance = 1 << 100,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });
    try db.set_storage(target.bytes, 1, 0x1111);
    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 1000,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @as([32]u8, @splat(0xAB)),
    };
    const context = evm.TransactionContext{
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };
    var vm = try Vm.init(allocator, &db, block_info, context, 9, sender);
    defer vm.deinit();
    const params = Vm.CallParams{ .call = .{
        .caller = sender,
        .to = target,
        .value = value,
        .input = calldata,
        .gas = gas,
    } };
    var result = switch (mode) {
        .call => vm.call(params),
        .simulate => vm.simulate(params),
        .static_inner => vm.inner_call(.{ .staticcall = .{
            .caller = sender,
            .to = target,
            .input = calldata,
            .gas = gas,
        } }),
    };
    defer if (mode != .static_inner) result.deinit(allocator);

    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    for (result.logs) |entry| {
        hasher.update(&entry.address.bytes);
        hasher.update(std.mem.sliceAsBytes(entry.topics));
        hasher.update(entry.data);
    }
    var observed = Observed{
        .success = result.success,
        .reverted = result.reverted,
        .gas_left = result.gas_left,
        .output = try allocator.dupe(u8, result.output),
        .log_count = result.logs.len,
        .log_digest = undefined,
        .created = result.created_address,
        .slots = undefined,
        .callee_slots = undefined,
        .native_frames = if (@hasField(Vm, "jit_bridge") and @TypeOf(vm.jit_bridge) != void) vm.jit_bridge.stats.native_frames else 0,
    };
    errdefer observed.deinit(allocator);
    hasher.final(&observed.log_digest);
    for (&observed.slots, 0..) |*slot, key| slot.* = try db.get_storage(target.bytes, key);
    for (&observed.callee_slots, 0..) |*slot, key| slot.* = try db.get_storage(callee.bytes, key);
    return observed;
}

/// Runs the transaction with and without the JIT and requires identical
/// observations. Returns the JIT run's observation.
fn expectSame(
    comptime fork: evm.Hardfork,
    contracts: []const Contract,
    calldata: []const u8,
    gas: u64,
    value: u256,
    mode: Mode,
) !Observed {
    const allocator = testing.allocator;
    const Jitted = evm.Evm(.{ .eips = .{ .hardfork = fork }, .enable_jit = true, .jit_hot_threshold = 0 });
    const Plain = evm.Evm(.{ .eips = .{ .hardfork = fork } });
    var plain = try observe(Plain, allocator, contracts, calldata, gas, value, mode);
    defer plain.deinit(allocator);
    var jitted = try observe(Jitted, allocator, contracts, calldata, gas, value, mode);
    errdefer jitted.deinit(allocator);

    try testing.expectEqual(plain.success, jitted.success);
    try testing.expectEqual(plain.reverted, jitted.reverted);
    try testing.expectEqual(plain.gas_left, jitted.gas_left);
    try testing.expectEqualSlices(u8, plain.output, jitted.output);
    try testing.expectEqual(plain.log_count, jitted.log_count);
    try testing.expectEqualSlices(u8, &plain.log_digest, &jitted.log_digest);
    try testing.expectEqual(plain.created, jitted.created);
    try testing.expectEqualSlices(u256, &plain.slots, &jitted.slots);
    try testing.expectEqualSlices(u256, &plain.callee_slots, &jitted.callee_slots);
    try testing.expectEqual(@as(u64, 0), plain.native_frames);
    if (native) try testing.expect(jitted.native_frames > 0);
    return jitted;
}

/// `expectSame` at every gas value of `gases`, to cross each out-of-gas edge.
fn expectSameAcrossGas(comptime fork: evm.Hardfork, contracts: []const Contract, calldata: []const u8, gases: []const u64) !void {
    for (gases) |gas| {
        var seen = try expectSame(fork, contracts, calldata, gas, 0, .call);
        seen.deinit(testing.allocator);
    }
}

/// Appends `MSTORE(0, top); RETURN(0, 32)`.
fn returnTop(a: *support.Asm) !void {
    try a.push(0);
    try a.op(&.{0x52});
    try a.push(32);
    try a.push(0);
    try a.op(&.{0xF3});
}

test "stateful: SLOAD and SSTORE across set, reset, clear and no-op with refunds" {
    var a = support.Asm{ .allocator = testing.allocator };
    defer a.deinit();
    // slot0 = 7 (set); slot1 = 0 (clear, refund); slot1 = 5 (dirty); slot2 = slot0 + slot1;
    // slot0 = 7 (no-op); return slot2.
    try a.push(7);
    try a.push(0);
    try a.op(&.{0x55});
    try a.push(0);
    try a.push(1);
    try a.op(&.{0x55});
    try a.push(5);
    try a.push(1);
    try a.op(&.{0x55});
    try a.push(0);
    try a.op(&.{0x54});
    try a.push(1);
    try a.op(&.{ 0x54, 0x01, 0x80 });
    try a.push(2);
    try a.op(&.{0x55});
    try a.push(7);
    try a.push(0);
    try a.op(&.{0x55});
    try returnTop(&a);
    const code = try a.finish();
    const contracts = [_]Contract{.{ .address = target, .code = code }};
    inline for (.{ evm.Hardfork.ISTANBUL, evm.Hardfork.BERLIN, evm.Hardfork.CANCUN, evm.Hardfork.OSAKA }) |fork| {
        var seen = try expectSame(fork, &contracts, &.{}, 200_000, 0, .call);
        defer seen.deinit(testing.allocator);
        try testing.expect(seen.success);
        try testing.expectEqual(@as(u256, 12), seen.slots[2]);
        try testing.expectEqual(@as(u256, 12), std.mem.readInt(u256, seen.output[0..32], .big));
    }
    // Every gas value around the intrinsic cost, the SSTORE sentry and each charge.
    var gases: [160]u64 = undefined;
    for (&gases, 0..) |*gas, index| gas.* = 21_000 + index * 450;
    try expectSameAcrossGas(.CANCUN, &contracts, &.{}, &gases);
}

test "stateful: TLOAD and TSTORE" {
    var a = support.Asm{ .allocator = testing.allocator };
    defer a.deinit();
    try a.push(0xABCD);
    try a.push(3);
    try a.op(&.{0x5D});
    try a.push(3);
    try a.op(&.{0x5C});
    try a.push(4);
    try a.op(&.{ 0x5C, 0x01 });
    try returnTop(&a);
    const contracts = [_]Contract{.{ .address = target, .code = try a.finish() }};
    var seen = try expectSame(.CANCUN, &contracts, &.{}, 100_000, 0, .call);
    defer seen.deinit(testing.allocator);
    try testing.expectEqual(@as(u256, 0xABCD), std.mem.readInt(u256, seen.output[0..32], .big));
    // Before Cancun both opcodes are undefined.
    var old = try expectSame(.SHANGHAI, &contracts, &.{}, 100_000, 0, .call);
    defer old.deinit(testing.allocator);
    try testing.expect(!old.success);
}

test "stateful: LOG0 to LOG4 with memory expansion" {
    var a = support.Asm{ .allocator = testing.allocator };
    defer a.deinit();
    try a.push(0xDEADBEEF);
    try a.push(0);
    try a.op(&.{0x52});
    for (0..5) |topics| {
        for (0..topics) |topic| try a.push(0x1000 + topic);
        try a.push(32 + topics * 40);
        try a.push(topics);
        try a.op(&.{@intCast(0xA0 + topics)});
    }
    try a.op(&.{0x59});
    try returnTop(&a);
    const contracts = [_]Contract{.{ .address = target, .code = try a.finish() }};
    var seen = try expectSame(.CANCUN, &contracts, &.{}, 200_000, 0, .call);
    defer seen.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 5), seen.log_count);
    var gases: [60]u64 = undefined;
    for (&gases, 0..) |*gas, index| gas.* = 21_000 + index * 137;
    try expectSameAcrossGas(.CANCUN, &contracts, &.{}, &gases);
}

test "stateful: environment and block opcodes" {
    var a = support.Asm{ .allocator = testing.allocator };
    defer a.deinit();
    // XOR of every environment value, so one wrong value changes the output.
    const ops = [_]u8{ 0x30, 0x32, 0x33, 0x34, 0x3A, 0x38, 0x3D, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x4A, 0x36, 0x5A };
    try a.push(0);
    for (ops) |op| try a.op(&.{ op, 0x18 });
    try a.push(999);
    try a.op(&.{ 0x40, 0x18 }); // BLOCKHASH
    try a.push(0);
    try a.op(&.{ 0x49, 0x18 }); // BLOBHASH
    try a.op(&.{ 0x30, 0x31, 0x18 }); // BALANCE(ADDRESS)
    try a.op(&.{ 0x30, 0x3B, 0x18 }); // EXTCODESIZE(ADDRESS)
    try a.op(&.{ 0x30, 0x3F, 0x18 }); // EXTCODEHASH(ADDRESS)
    // CODECOPY(32, 0, 16); CALLDATACOPY(64, 1, 40); EXTCODECOPY(self, 128, 3, 20)
    try a.push(16);
    try a.push(0);
    try a.push(32);
    try a.op(&.{0x39});
    try a.push(40);
    try a.push(1);
    try a.push(64);
    try a.op(&.{0x37});
    try a.push(20);
    try a.push(3);
    try a.push(128);
    try a.op(&.{ 0x30, 0x3C });
    try a.push(0);
    try a.op(&.{0x52});
    try a.push(160);
    try a.push(0);
    try a.op(&.{0xF3});
    const contracts = [_]Contract{.{ .address = target, .code = try a.finish(), .balance = 12345 }};
    const calldata = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    inline for (.{ evm.Hardfork.CANCUN, evm.Hardfork.OSAKA }) |fork| {
        var seen = try expectSame(fork, &contracts, &calldata, 300_000, 5, .call);
        defer seen.deinit(testing.allocator);
        try testing.expect(seen.success);
        try testing.expectEqual(@as(usize, 160), seen.output.len);
    }
}

/// Callee: slot0 += calldata word; returns CALLER ^ ADDRESS ^ CALLVALUE.
fn calleeCode(a: *support.Asm) ![]const u8 {
    try a.push(0);
    try a.op(&.{ 0x35, 0x5F, 0x54, 0x01, 0x5F, 0x55 });
    try a.op(&.{ 0x33, 0x30, 0x18, 0x34, 0x18 });
    try returnTop(a);
    return a.finish();
}

/// Caller: MSTORE(0, 9); <kind>(gas, callee, [value], 0, 32, 64, 32);
/// returns memory[32..128] = status, callee output, RETURNDATASIZE.
fn callerCode(a: *support.Asm, kind: u8, value: u256) ![]const u8 {
    try a.push(9);
    try a.push(0);
    try a.op(&.{0x52});
    try a.push(32);
    try a.push(64);
    try a.push(32);
    try a.push(0);
    if (kind == 0xF1 or kind == 0xF2) try a.push(value);
    try a.push(callee_word);
    try a.op(&.{ 0x5A, kind });
    try a.push(32);
    try a.op(&.{0x52});
    try a.op(&.{0x3D});
    try a.push(96);
    try a.op(&.{0x52});
    try a.push(96);
    try a.push(32);
    try a.op(&.{0xF3});
    return a.finish();
}

test "stateful: CALL, CALLCODE, DELEGATECALL and STATICCALL into a compiled callee" {
    var c = support.Asm{ .allocator = testing.allocator };
    defer c.deinit();
    const callee_code = try calleeCode(&c);
    for ([_]u8{ 0xF1, 0xF2, 0xF4, 0xFA }) |kind| {
        var a = support.Asm{ .allocator = testing.allocator };
        defer a.deinit();
        const code = try callerCode(&a, kind, if (kind == 0xFA) 0 else 3);
        const contracts = [_]Contract{
            .{ .address = target, .code = code, .balance = 1000 },
            .{ .address = callee, .code = callee_code },
        };
        var seen = try expectSame(.CANCUN, &contracts, &.{}, 400_000, 0, .call);
        defer seen.deinit(testing.allocator);
        try testing.expect(seen.success);
        const status = std.mem.readInt(u256, seen.output[0..32], .big);
        // The callee writes storage, so only the static call fails.
        try testing.expectEqual(@as(u256, if (kind == 0xFA) 0 else 1), status);
        if (native) try testing.expect(seen.native_frames >= 2);
        var gases: [50]u64 = undefined;
        for (&gases, 0..) |*gas, index| gas.* = 21_000 + index * 997;
        try expectSameAcrossGas(.CANCUN, &contracts, &.{}, &gases);
    }
}

test "stateful: a REVERT rolls back storage and logs written natively" {
    var a = support.Asm{ .allocator = testing.allocator };
    defer a.deinit();
    try a.push(0x77);
    try a.push(4);
    try a.op(&.{0x55});
    try a.push(0);
    try a.push(0);
    try a.op(&.{0xA0});
    try a.push(0xBAD);
    try a.push(0);
    try a.op(&.{0x52});
    try a.push(32);
    try a.push(0);
    try a.op(&.{0xFD});
    const contracts = [_]Contract{.{ .address = target, .code = try a.finish() }};
    var seen = try expectSame(.CANCUN, &contracts, &.{}, 200_000, 0, .call);
    defer seen.deinit(testing.allocator);
    try testing.expect(!seen.success);
    try testing.expect(seen.reverted);
    try testing.expectEqual(@as(u256, 0), seen.slots[4]);
    try testing.expectEqual(@as(usize, 0), seen.log_count);
    try testing.expectEqual(@as(u256, 0xBAD), std.mem.readInt(u256, seen.output[0..32], .big));
}

test "stateful: a static frame rejects SSTORE, TSTORE, LOG and value CALL" {
    const writers = [_][]const u8{
        &.{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 },
        &.{ 0x60, 0x01, 0x60, 0x00, 0x5D, 0x00 },
        &.{ 0x60, 0x00, 0x60, 0x00, 0xA0, 0x00 },
        &.{ 0x5F, 0x5F, 0x5F, 0x5F, 0x60, 0x01, 0x60, 0x43, 0x5A, 0xF1, 0x00 },
        &.{ 0x60, 0x00, 0x54, 0x00 },
    };
    for (writers, 0..) |code, index| {
        const contracts = [_]Contract{.{ .address = target, .code = code, .balance = 10 }};
        var seen = try expectSame(.CANCUN, &contracts, &.{}, 100_000, 0, .static_inner);
        defer seen.deinit(testing.allocator);
        // Only the SLOAD program may run in a static frame.
        try testing.expectEqual(index == writers.len - 1, seen.success);
        if (!seen.success) try testing.expectEqual(@as(u64, 0), seen.gas_left);
    }
}

test "stateful: CREATE and CREATE2 deploy code that then runs natively" {
    // Init code: returns the 10-byte runtime `PUSH1 0x2A PUSH0 MSTORE PUSH1 32 PUSH0 RETURN`.
    const runtime = [_]u8{ 0x60, 0x2A, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    var init: std.ArrayList(u8) = .empty;
    defer init.deinit(testing.allocator);
    // PUSH8 runtime; PUSH0; MSTORE; PUSH1 8; PUSH1 24; RETURN
    try init.append(testing.allocator, 0x67);
    try init.appendSlice(testing.allocator, &runtime);
    try init.appendSlice(testing.allocator, &.{ 0x5F, 0x52, 0x60, 0x08, 0x60, 0x18, 0xF3 });
    for ([_]u8{ 0xF0, 0xF5 }) |kind| {
        var a = support.Asm{ .allocator = testing.allocator };
        defer a.deinit();
        // Memory[0..32] = init code, left-aligned.
        var word: u256 = 0;
        for (init.items) |byte| word = (word << 8) | byte;
        try a.push(word << @intCast((32 - init.items.len) * 8));
        try a.push(0);
        try a.op(&.{0x52});
        if (kind == 0xF5) try a.push(0x5A17);
        try a.push(init.items.len);
        try a.push(0);
        try a.push(0);
        try a.op(&.{kind});
        // STATICCALL(gas, created, 0, 0, 32, 32); return created ++ result.
        try a.op(&.{0x80});
        try a.push(0);
        try a.op(&.{0x52});
        try a.push(32);
        try a.push(32);
        try a.push(0);
        try a.push(0);
        try a.op(&.{ 0x84, 0x5A, 0xFA, 0x50, 0x50 });
        try a.push(64);
        try a.push(0);
        try a.op(&.{0xF3});
        const contracts = [_]Contract{.{ .address = target, .code = try a.finish() }};
        var seen = try expectSame(.CANCUN, &contracts, &.{}, 500_000, 0, .call);
        defer seen.deinit(testing.allocator);
        try testing.expect(seen.success);
        try testing.expect(std.mem.readInt(u256, seen.output[0..32], .big) != 0);
        try testing.expectEqual(@as(u256, 0x2A), std.mem.readInt(u256, seen.output[32..64], .big));
        var gases: [40]u64 = undefined;
        for (&gases, 0..) |*gas, index| gas.* = 53_000 + index * 1_777;
        try expectSameAcrossGas(.CANCUN, &contracts, &.{}, &gases);
    }
}

test "stateful: SELFDESTRUCT ends the frame natively" {
    const code = [_]u8{ 0x60, 0x09, 0x60, 0x00, 0x55, 0x60, 0x43, 0xFF, 0x60, 0x01, 0x60, 0x01, 0x55 };
    const contracts = [_]Contract{.{ .address = target, .code = &code, .balance = 500 }};
    inline for (.{ evm.Hardfork.LONDON, evm.Hardfork.CANCUN }) |fork| {
        var seen = try expectSame(fork, &contracts, &.{}, 100_000, 0, .call);
        defer seen.deinit(testing.allocator);
        try testing.expect(seen.success);
        // The code after SELFDESTRUCT never ran, so slot 1 was never set to 1.
        try testing.expect(seen.slots[1] != 1);
    }
}

test "stateful: Evm.simulate runs natively and leaves state unchanged" {
    var a = support.Asm{ .allocator = testing.allocator };
    defer a.deinit();
    try a.push(1);
    try a.op(&.{0x54});
    try a.push(1);
    try a.op(&.{ 0x01, 0x80 });
    try a.push(1);
    try a.op(&.{0x55});
    try returnTop(&a);
    const contracts = [_]Contract{.{ .address = target, .code = try a.finish() }};
    var seen = try expectSame(.OSAKA, &contracts, &.{}, 100_000, 0, .simulate);
    defer seen.deinit(testing.allocator);
    try testing.expect(seen.success);
    try testing.expectEqual(@as(u256, 0x1112), std.mem.readInt(u256, seen.output[0..32], .big));
    // The simulated write is gone.
    try testing.expectEqual(@as(u256, 0x1111), seen.slots[1]);
}

test "stateful: a storage loop with a memory-held counter matches at many gas limits" {
    var a = support.Asm{ .allocator = testing.allocator };
    defer a.deinit();
    // for (i = 0; i < 12; i++) slot[i % 3] += i * calldata[0]
    try a.push(0);
    try a.mark(0);
    try a.op(&.{0x80});
    try a.push(12);
    try a.op(&.{ 0x11, 0x15 });
    try a.pushLabel(1);
    try a.op(&.{0x57});
    try a.op(&.{0x80});
    try a.push(0);
    try a.op(&.{ 0x35, 0x02 });
    try a.op(&.{0x81});
    try a.push(3);
    try a.op(&.{ 0x90, 0x06, 0x80, 0x54, 0x90, 0x91, 0x01, 0x90, 0x55 });
    try a.push(1);
    try a.op(&.{0x01});
    try a.pushLabel(0);
    try a.op(&.{0x56});
    try a.mark(1);
    try a.op(&.{0x00});
    const contracts = [_]Contract{.{ .address = target, .code = try a.finish() }};
    var calldata = @as([32]u8, @splat(0));
    calldata[31] = 5;
    var seen = try expectSame(.CANCUN, &contracts, &calldata, 400_000, 0, .call);
    defer seen.deinit(testing.allocator);
    try testing.expect(seen.success);
    try testing.expectEqual(@as(u256, (0 + 3 + 6 + 9) * 5), seen.slots[0]);
    var gases: [80]u64 = undefined;
    for (&gases, 0..) |*gas, index| gas.* = 21_200 + index * 1_313;
    try expectSameAcrossGas(.CANCUN, &contracts, &calldata, &gases);
}

test "stateful: a running program stays mapped while nested calls press on a tiny cache" {
    const allocator = testing.allocator;
    const callee2 = Address{ .bytes = [_]u8{0x44} ++ @as([19]u8, @splat(0)) };
    var c = support.Asm{ .allocator = allocator };
    defer c.deinit();
    const callee_code = try calleeCode(&c);
    // A second, different program: slot 1 = 5.
    const callee2_code = [_]u8{ 0x60, 0x05, 0x60, 0x01, 0x55, 0x00 };

    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    // Call both callees twice, then keep computing in the caller.
    for ([_]u256{ callee_word, 0x44 << 152, callee_word, 0x44 << 152 }) |address| {
        for (0..5) |_| try a.push(0);
        try a.push(address);
        try a.op(&.{ 0x5A, 0xF1, 0x50 });
    }
    try a.push(3);
    try a.op(&.{ 0x54, 0x5A, 0x01 });
    try a.push(3);
    try a.op(&.{0x55});
    try a.push(0x99);
    try returnTop(&a);
    const contracts = [_]Contract{
        .{ .address = target, .code = try a.finish() },
        .{ .address = callee, .code = callee_code },
        .{ .address = callee2, .code = &callee2_code },
    };

    const Plain = evm.Evm(.{ .eips = .{ .hardfork = .CANCUN } });
    var plain = try observe(Plain, allocator, &contracts, &.{}, 600_000, 0, .call);
    defer plain.deinit(allocator);
    // Capacity 1: the caller's program is pinned, so no callee can be cached.
    // Capacity 2: each callee evicts the other, never the running caller.
    inline for (.{ 1, 2 }) |capacity| {
        const Tiny = evm.Evm(.{
            .eips = .{ .hardfork = .CANCUN },
            .enable_jit = true,
            .jit_hot_threshold = 0,
            .jit_cache_capacity = capacity,
        });
        var tiny = try observe(Tiny, allocator, &contracts, &.{}, 600_000, 0, .call);
        defer tiny.deinit(allocator);
        try testing.expect(tiny.success);
        try testing.expectEqual(plain.gas_left, tiny.gas_left);
        try testing.expectEqualSlices(u8, plain.output, tiny.output);
        try testing.expectEqualSlices(u256, &plain.slots, &tiny.slots);
        try testing.expectEqualSlices(u256, &plain.callee_slots, &tiny.callee_slots);
        if (native) try testing.expectEqual(@as(u64, if (capacity == 1) 1 else 5), tiny.native_frames);
    }
}

test "stateful: nested CALL and STATICCALL perform exactly one JIT admission check per call" {
    if (!native) return;
    const allocator = testing.allocator;
    const static_callee = Address{ .bytes = [_]u8{0x45} ++ @as([19]u8, @splat(0)) };
    const static_word: u256 = 0x45 << 152;
    const mutable_code = [_]u8{ 0x60, 0x07, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const static_code = [_]u8{ 0x60, 0x09, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };

    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    // 2x CALL to callee, 2x STATICCALL to static_callee.
    for (0..2) |_| {
        for (0..5) |_| try a.push(0);
        try a.push(callee_word);
        try a.op(&.{ 0x5A, 0xF1, 0x50 });
        for (0..4) |_| try a.push(0);
        try a.push(static_word);
        try a.op(&.{ 0x5A, 0xFA, 0x50 });
    }
    try a.op(&.{0x00});
    const caller_code = try a.finish();

    const JitEvm = evm.Evm(.{
        .eips = .{ .hardfork = .CANCUN },
        .enable_jit = true,
        .jit_hot_threshold = 4,
        .jit_cache_capacity = 16,
    });
    var db = evm.Database.init(allocator);
    defer db.deinit();
    const contracts = [_]Contract{
        .{ .address = target, .code = caller_code },
        .{ .address = callee, .code = &mutable_code },
        .{ .address = static_callee, .code = &static_code },
    };
    for (contracts) |contract| {
        const code_hash = try db.set_code(contract.code);
        try db.set_account(contract.address.bytes, evm.Account{
            .balance = 0,
            .nonce = 1,
            .code_hash = code_hash,
            .storage_root = @as([32]u8, @splat(0)),
        });
    }
    try db.set_account(sender.bytes, evm.Account{
        .balance = 1 << 100,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });
    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 1000,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @as([32]u8, @splat(0xAB)),
    };
    const context = evm.TransactionContext{
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var vm = try JitEvm.init(allocator, &db, block_info, context, 0, sender);
    defer vm.deinit();
    const params = JitEvm.CallParams{ .call = .{
        .caller = sender,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = 400_000,
    } };

    // First tx: caller=1, mutable=2, static=2 -> all below threshold 4.
    var r1 = vm.call(params);
    defer r1.deinit(allocator);
    try testing.expect(r1.success);
    try testing.expectEqual(@as(u64, 0), vm.jit_bridge.stats.native_frames);
    try testing.expectEqual(@as(u64, 5), vm.jit_bridge.stats.interpreted_frames);

    // Second tx: caller=2, mutable=3..4 (1 native), static=3..4 (1 native).
    var r2 = vm.call(params);
    defer r2.deinit(allocator);
    try testing.expect(r2.success);
    try testing.expectEqual(@as(u64, 2), vm.jit_bridge.stats.native_frames);
    try testing.expectEqual(@as(u64, 8), vm.jit_bridge.stats.interpreted_frames);
}
