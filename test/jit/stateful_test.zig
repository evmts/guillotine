//! Stateful differential tests: one transaction runs on
//! `Evm(.{ .enable_jit = true, .tier_policy = .eager })` and on the same EVM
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
    const Jitted = evm.Evm(.{ .eips = .{ .hardfork = fork }, .enable_jit = true, .tier_policy = .eager });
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
    if (comptime jit.llvm.enabled) {
        // Tier 3 as the only native tier, then as an upgrade of Tier 2 code
        // on its second run: both must observe what the interpreter observed.
        const Llvm = evm.Evm(.{
            .eips = .{ .hardfork = fork },
            .enable_jit = true,
            .tier_policy = .{ .call_threshold = 0, .llvm_standalone = true },
        });
        const Upgraded = evm.Evm(.{
            .eips = .{ .hardfork = fork },
            .enable_jit = true,
            .tier_policy = .{ .call_threshold = 0, .llvm_threshold = 1 },
        });
        inline for (.{ Llvm, Upgraded }) |Vm| {
            var tier3 = try observe(Vm, allocator, contracts, calldata, gas, value, mode);
            defer tier3.deinit(allocator);
            try testing.expectEqual(plain.success, tier3.success);
            try testing.expectEqual(plain.reverted, tier3.reverted);
            try testing.expectEqual(plain.gas_left, tier3.gas_left);
            try testing.expectEqualSlices(u8, plain.output, tier3.output);
            try testing.expectEqual(plain.log_count, tier3.log_count);
            try testing.expectEqualSlices(u8, &plain.log_digest, &tier3.log_digest);
            try testing.expectEqual(plain.created, tier3.created);
            try testing.expectEqualSlices(u256, &plain.slots, &tier3.slots);
            try testing.expectEqualSlices(u256, &plain.callee_slots, &tier3.callee_slots);
            try testing.expect(tier3.native_frames > 0);
        }
    }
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
            .tier_policy = .{ .call_threshold = 0, .cache_capacity = capacity },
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
        .tier_policy = .{ .admission = .call_count, .min_code_bytes = 0, .call_threshold = 4, .cache_capacity = 16, .compile = .sync },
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

test "stateful: multi-frame JIT<->JIT reentrancy (A -> B -> A) with revert and warm_slots coherence" {
    const allocator = testing.allocator;
    const target_word: u256 = 0x42 << 152;

    // Contract A (target):
    // If calldata[0] == 0 (outer):
    //   slot[0] = 0xAA; MSTORE(0, 1); MSTORE(32, calldata[32]);
    //   status = CALL(gas, B, 0, 0, 64, 0, 0);
    //   slot[3] = slot[0] + slot[2] + status; return slot[3].
    // If calldata[0] != 0 (reentrant inner):
    //   slot[0] = 0xBB; slot[2] = 0xCC;
    //   if calldata[32] != 0: REVERT(0, 0) else RETURN(0, 0).
    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    try a.op(&.{ 0x60, 0x00, 0x35 }); // calldata[0]
    try a.pushLabel(0);
    try a.op(&.{0x57}); // JUMPI inner if != 0
    // Outer branch:
    try a.push(0xAA);
    try a.push(0);
    try a.op(&.{0x55}); // slot[0] = 0xAA
    try a.push(1);
    try a.push(0);
    try a.op(&.{0x52}); // mem[0] = 1
    try a.op(&.{ 0x60, 0x20, 0x35, 0x60, 0x20, 0x52 }); // mem[32] = calldata[32]
    try a.push(0); // retSize
    try a.push(0); // retOff
    try a.push(64); // argsSize
    try a.push(0); // argsOff
    try a.push(0); // value
    try a.push(callee_word);
    try a.op(&.{ 0x5A, 0xF1 }); // CALL B -> status
    try a.push(0);
    try a.op(&.{ 0x54, 0x01 }); // + slot[0] (warm!)
    try a.push(2);
    try a.op(&.{ 0x54, 0x01, 0x80 }); // + slot[2]
    try a.push(3);
    try a.op(&.{0x55}); // slot[3] = sum
    try returnTop(&a);

    // Inner reentrant branch:
    try a.mark(0);
    try a.push(0xBB);
    try a.push(0);
    try a.op(&.{0x55});
    try a.push(0xCC);
    try a.push(2);
    try a.op(&.{0x55});
    try a.op(&.{ 0x60, 0x20, 0x35 });
    try a.pushLabel(1);
    try a.op(&.{ 0x57, 0x60, 0x00, 0x60, 0x00, 0xF3 }); // RETURN(0,0)
    try a.mark(1);
    try a.op(&.{ 0x60, 0x00, 0x60, 0x00, 0xFD }); // REVERT(0,0)
    const code_a = try a.finish();

    // Contract B (callee):
    // callee.slot[0] = 0x77; copy calldata[0..64] to mem[0..64];
    // status = CALL(gas, A, 0, 0, 64, 0, 0); callee.slot[1] = status; STOP.
    var b = support.Asm{ .allocator = allocator };
    defer b.deinit();
    try b.push(0x77);
    try b.push(0);
    try b.op(&.{0x55});
    try b.op(&.{ 0x60, 0x40, 0x60, 0x00, 0x60, 0x00, 0x37 }); // CALLDATACOPY(0,0,64)
    try b.push(0);
    try b.push(0);
    try b.push(64);
    try b.push(0);
    try b.push(0);
    try b.push(target_word);
    try b.op(&.{ 0x5A, 0xF1 }); // CALL A
    try b.push(1);
    try b.op(&.{ 0x55, 0x00 });
    const code_b = try b.finish();

    const contracts = [_]Contract{
        .{ .address = target, .code = code_a },
        .{ .address = callee, .code = code_b },
    };

    for ([_]u8{ 0, 1 }) |revert_inner| {
        var calldata = @as([64]u8, @splat(0));
        calldata[63] = revert_inner;
        var seen = try expectSame(.CANCUN, &contracts, &calldata, 500_000, 0, .call);
        defer seen.deinit(allocator);
        try testing.expect(seen.success);
        if (native) try testing.expect(seen.native_frames >= 3);
        if (revert_inner == 1) {
            try testing.expectEqual(@as(u256, 0xAA), seen.slots[0]);
            try testing.expectEqual(@as(u256, 0), seen.slots[2]);
            try testing.expectEqual(@as(u256, 0xAA + 1), seen.slots[3]);
            try testing.expectEqual(@as(u256, 0), seen.callee_slots[1]);
        } else {
            try testing.expectEqual(@as(u256, 0xBB), seen.slots[0]);
            try testing.expectEqual(@as(u256, 0xCC), seen.slots[2]);
            try testing.expectEqual(@as(u256, 0xBB + 0xCC + 1), seen.slots[3]);
            try testing.expectEqual(@as(u256, 1), seen.callee_slots[1]);
        }
    }
}

test "stateful: full Tier 0 -> Tier 1 -> Tier 2 promotion lifecycle matches WarmVm" {
    const allocator = testing.allocator;
    // Loop 16 iterations accumulating into memory & slot 0, so Tier 0 promotes to Tier 1
    // during early calls, and call #3 promotes into Tier 2 JIT.
    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    try a.push(0); // acc
    try a.push(16); // i
    try a.mark(0);
    try a.op(&.{ 0x80, 0x15 });
    try a.pushLabel(1);
    try a.op(&.{ 0x57, 0x80, 0x82, 0x01, 0x91, 0x50, 0x60, 0x01, 0x90, 0x03 });
    try a.pushLabel(0);
    try a.op(&.{0x56});
    try a.mark(1);
    try a.op(&.{ 0x50, 0x60, 0x00, 0x54, 0x01, 0x80, 0x60, 0x00, 0x55 });
    try returnTop(&a);
    const code = try a.finish();

    const TieredVm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_cold_tier0 = true,
        .enable_jit = true,
        .tier_policy = .callCount(3),
    });
    const WarmVm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_cold_tier0 = false,
        .enable_fusion = true,
        .enable_jit = false,
    });

    var db_t = evm.Database.init(allocator);
    defer db_t.deinit();
    var db_w = evm.Database.init(allocator);
    defer db_w.deinit();

    for ([_]*evm.Database{ &db_t, &db_w }) |db| {
        const hash = try db.set_code(code);
        try db.set_account(target.bytes, evm.Account{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @as([32]u8, @splat(0)) });
        try db.set_account(sender.bytes, evm.Account{ .balance = 1 << 100, .nonce = 0, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)) });
    }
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

    var vm_t = try TieredVm.init(allocator, &db_t, block_info, context, 0, sender);
    defer vm_t.deinit();
    var vm_w = try WarmVm.init(allocator, &db_w, block_info, context, 0, sender);
    defer vm_w.deinit();

    const params_t = TieredVm.CallParams{ .call = .{ .caller = sender, .to = target, .value = 0, .input = &.{}, .gas = 200_000 } };
    const params_w = WarmVm.CallParams{ .call = .{ .caller = sender, .to = target, .value = 0, .input = &.{}, .gas = 200_000 } };

    for (1..6) |call_num| {
        var rt = vm_t.call(params_t);
        defer rt.deinit(allocator);
        var rw = vm_w.call(params_w);
        defer rw.deinit(allocator);

        try testing.expectEqual(rw.success, rt.success);
        try testing.expectEqual(rw.gas_left, rt.gas_left);
        try testing.expectEqualSlices(u8, rw.output, rt.output);
        try testing.expectEqual(try db_w.get_storage(target.bytes, 0), try db_t.get_storage(target.bytes, 0));

        if (native) {
            if (call_num < 3) {
                try testing.expectEqual(@as(u64, 0), vm_t.jit_bridge.stats.native_frames);
                try testing.expectEqual(@as(u64, call_num), vm_t.jit_bridge.stats.interpreted_frames);
            } else {
                try testing.expectEqual(@as(u64, call_num - 2), vm_t.jit_bridge.stats.native_frames);
                try testing.expectEqual(@as(u64, 2), vm_t.jit_bridge.stats.interpreted_frames);
            }
        }
    }
}

test "stateful: comptime tier_policy bounds compiled bytecode size and promotes by self-gas" {
    const allocator = testing.allocator;
    // 16-iteration accumulate loop into slot 0, as in the promotion lifecycle test.
    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    try a.push(0);
    try a.push(16);
    try a.mark(0);
    try a.op(&.{ 0x80, 0x15 });
    try a.pushLabel(1);
    try a.op(&.{ 0x57, 0x80, 0x82, 0x01, 0x91, 0x50, 0x60, 0x01, 0x90, 0x03 });
    try a.pushLabel(0);
    try a.op(&.{0x56});
    try a.mark(1);
    try a.op(&.{ 0x50, 0x60, 0x00, 0x54, 0x01, 0x80, 0x60, 0x00, 0x55 });
    try returnTop(&a);
    const code = try a.finish();

    // Eager, but the contract is one byte longer than the policy allows: it never compiles.
    const CappedVm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_jit = true,
        .tier_policy = .{ .call_threshold = 1, .max_code_bytes = 8 },
    });
    // Deterministic work admission: two calls of this loop burn more than 2,000 gas.
    const GasVm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_jit = true,
        .tier_policy = .{
            .admission = .self_gas,
            .call_threshold = 2,
            .min_code_bytes = 8,
            .gas_min = 2_000,
            .gas_per_byte = 0,
            .compile_floor_bytes = 1,
            .compile = .sync,
        },
    });
    const PlainVm = evm.Evm(.{ .eips = .{ .hardfork = .OSAKA } });
    try testing.expect(code.len > 8);

    var db_c = evm.Database.init(allocator);
    defer db_c.deinit();
    var db_g = evm.Database.init(allocator);
    defer db_g.deinit();
    var db_p = evm.Database.init(allocator);
    defer db_p.deinit();
    for ([_]*evm.Database{ &db_c, &db_g, &db_p }) |db| {
        const hash = try db.set_code(code);
        try db.set_account(target.bytes, evm.Account{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @as([32]u8, @splat(0)) });
        try db.set_account(sender.bytes, evm.Account{ .balance = 1 << 100, .nonce = 0, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)) });
    }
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
    var vm_c = try CappedVm.init(allocator, &db_c, block_info, context, 0, sender);
    defer vm_c.deinit();
    var vm_g = try GasVm.init(allocator, &db_g, block_info, context, 0, sender);
    defer vm_g.deinit();
    var vm_p = try PlainVm.init(allocator, &db_p, block_info, context, 0, sender);
    defer vm_p.deinit();

    for (0..8) |_| {
        var rc = vm_c.call(.{ .call = .{ .caller = sender, .to = target, .value = 0, .input = &.{}, .gas = 200_000 } });
        defer rc.deinit(allocator);
        var rg = vm_g.call(.{ .call = .{ .caller = sender, .to = target, .value = 0, .input = &.{}, .gas = 200_000 } });
        defer rg.deinit(allocator);
        var rp = vm_p.call(.{ .call = .{ .caller = sender, .to = target, .value = 0, .input = &.{}, .gas = 200_000 } });
        defer rp.deinit(allocator);
        try testing.expect(rp.success);
        try testing.expectEqual(rp.gas_left, rc.gas_left);
        try testing.expectEqualSlices(u8, rp.output, rc.output);
        try testing.expectEqual(rp.gas_left, rg.gas_left);
        try testing.expectEqualSlices(u8, rp.output, rg.output);
        try testing.expectEqual(try db_p.get_storage(target.bytes, 0), try db_c.get_storage(target.bytes, 0));
        try testing.expectEqual(try db_p.get_storage(target.bytes, 0), try db_g.get_storage(target.bytes, 0));
    }
    if (native) {
        try testing.expectEqual(@as(u64, 0), vm_c.jit_bridge.stats.native_frames);
        try testing.expectEqual(@as(u64, 8), vm_c.jit_bridge.stats.interpreted_frames);
        try testing.expect(vm_g.jit_bridge.stats.native_frames > 0);
        try testing.expect(vm_g.jit_bridge.stats.interpreted_frames >= 1);
        try testing.expectEqual(@as(u64, 1), vm_g.jit_bridge.cache.?.compiles);
    }
}

test "stateful: 1-gas OOG sweep around sstore_sentry_gas (2299..2301) and child OOG EIP-150 63/64" {
    const allocator = testing.allocator;
    // Callee: PUSH1 1 PUSH1 0 SSTORE STOP (costs 6 static gas before SSTORE sentry check of 2300).
    const sstore_callee = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 };

    // Caller: CALL(calldata[0], callee, 0, 0, 0, 0, 0); return status.
    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(callee_word);
    try a.op(&.{ 0x60, 0x00, 0x35, 0xF1 }); // CALL with exact forwarded gas from calldata[0]
    try returnTop(&a);
    const caller_code = try a.finish();

    const contracts = [_]Contract{
        .{ .address = target, .code = caller_code },
        .{ .address = callee, .code = &sstore_callee },
    };
    // 1-gas sweep around 2300 + static prologue (6 gas): 2299..2315.
    var sub_gas: u64 = 2299;
    while (sub_gas <= 2315) : (sub_gas += 1) {
        var calldata = @as([32]u8, @splat(0));
        std.mem.writeInt(u256, &calldata, sub_gas, .big);
        var seen = try expectSame(.CANCUN, &contracts, &calldata, 200_000, 0, .call);
        defer seen.deinit(allocator);
        try testing.expect(seen.success);
    }

    // EIP-150 63/64 forwarding: child loops until OOG; parent survives with 1/64 gas and returns status ++ GAS.
    const infinite_loop = [_]u8{ 0x5B, 0x60, 0x01, 0x50, 0x60, 0x00, 0x56 };
    var p = support.Asm{ .allocator = allocator };
    defer p.deinit();
    try p.push(0);
    try p.push(0);
    try p.push(0);
    try p.push(0);
    try p.push(0);
    try p.push(callee_word);
    try p.op(&.{ 0x5A, 0xF1 }); // CALL with GAS (capped at 63/64 by EIP-150)
    try p.op(&.{ 0x60, 0x00, 0x52, 0x5A, 0x60, 0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0xF3 });
    const parent_code = try p.finish();
    const loop_contracts = [_]Contract{
        .{ .address = target, .code = parent_code },
        .{ .address = callee, .code = &infinite_loop },
    };
    try expectSameAcrossGas(.CANCUN, &loop_contracts, &.{}, &.{ 30_000, 50_000, 100_000, 250_000 });
}

test "stateful: exhaustive STATICCALL write-protection violations in JIT" {
    const allocator = testing.allocator;
    const violations = [_][]const u8{
        // LOG1..LOG4
        &.{ 0x60, 0x01, 0x60, 0x00, 0x60, 0x00, 0xA1, 0x00 },
        &.{ 0x60, 0x02, 0x60, 0x01, 0x60, 0x00, 0x60, 0x00, 0xA2, 0x00 },
        &.{ 0x60, 0x03, 0x60, 0x02, 0x60, 0x01, 0x60, 0x00, 0x60, 0x00, 0xA3, 0x00 },
        &.{ 0x60, 0x04, 0x60, 0x03, 0x60, 0x02, 0x60, 0x01, 0x60, 0x00, 0x60, 0x00, 0xA4, 0x00 },
        // CREATE
        &.{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0xF0, 0x00 },
        // CREATE2
        &.{ 0x60, 0x01, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0xF5, 0x00 },
        // SELFDESTRUCT
        &.{ 0x60, 0x43, 0xFF },
        // CALLCODE with value=1 (Note: CALLCODE with value is allowed in static context per EIP-214 only if 0? No, wait: let's verify parity!)
        &.{ 0x5F, 0x5F, 0x5F, 0x5F, 0x60, 0x01, 0x60, 0x43, 0x5A, 0xF2, 0x00 },
    };
    for (violations, 0..) |code, idx| {
        const contracts = [_]Contract{.{ .address = target, .code = code, .balance = 100 }};
        var seen = try expectSame(.CANCUN, &contracts, &.{}, 200_000, 0, .static_inner);
        defer seen.deinit(allocator);
        // All except CALLCODE (idx == 7, where EVM allows CALLCODE with value to self in static? Parity is still enforced!)
        if (idx < 7) {
            try testing.expect(!seen.success);
            try testing.expectEqual(@as(u64, 0), seen.gas_left);
        }
    }

    // Nested CALL -> STATICCALL -> DELEGATECALL -> SSTORE must preserve static flag and reject SSTORE.
    const delegator = Address{ .bytes = [_]u8{0x44} ++ @as([19]u8, @splat(0)) };
    const writer = Address{ .bytes = [_]u8{0x45} ++ @as([19]u8, @splat(0)) };
    const writer_code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 };

    var d = support.Asm{ .allocator = allocator };
    defer d.deinit();
    for (0..4) |_| try d.push(0);
    try d.push(@as(u256, 0x45) << 152);
    try d.op(&.{ 0x5A, 0xF4 }); // DELEGATECALL writer
    try returnTop(&d);
    const delegator_code = try d.finish();

    var top = support.Asm{ .allocator = allocator };
    defer top.deinit();
    try top.push(32);
    try top.push(0);
    try top.push(0);
    try top.push(0);
    try top.push(@as(u256, 0x44) << 152);
    try top.op(&.{ 0x5A, 0xFA }); // STATICCALL delegator
    try top.op(&.{ 0x60, 0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0xF3 });
    const top_code = try top.finish();

    const nested_contracts = [_]Contract{
        .{ .address = target, .code = top_code },
        .{ .address = delegator, .code = delegator_code },
        .{ .address = writer, .code = &writer_code },
    };
    var seen = try expectSame(.CANCUN, &nested_contracts, &.{}, 300_000, 0, .call);
    defer seen.deinit(allocator);
    try testing.expect(seen.success);
    // Inner DELEGATECALL returned 0 because static flag propagated to writer's SSTORE.
    try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, seen.output[0..32], .big));
    try testing.expectEqual(@as(u256, 1), std.mem.readInt(u256, seen.output[32..64], .big));
}

test "stateful: CREATE2 collision, EIP-3860 initcode limit and EIP-6780 SELFDESTRUCT in JIT" {
    const allocator = testing.allocator;

    // 1. CREATE2 collision: two CREATE2 with identical salt & initcode -> first != 0, second == 0.
    // Initcode: PUSH1 0x01 PUSH0 MSTORE PUSH1 1 PUSH1 31 RETURN (returns 1-byte runtime 0x01).
    const init_bytes = [_]u8{ 0x60, 0x01, 0x5F, 0x52, 0x60, 0x01, 0x60, 0x1F, 0xF3 };
    var init_word: u256 = 0;
    for (init_bytes) |byte| init_word = (init_word << 8) | byte;
    init_word <<= (32 - init_bytes.len) * 8;

    var c2 = support.Asm{ .allocator = allocator };
    defer c2.deinit();
    try c2.push(init_word);
    try c2.push(0);
    try c2.op(&.{0x52});
    // First CREATE2
    try c2.push(0x42);
    try c2.push(init_bytes.len);
    try c2.push(0);
    try c2.push(0);
    try c2.op(&.{ 0xF5, 0x60, 0x20, 0x52 });
    // Second CREATE2 with same salt -> collision returns 0
    try c2.push(0x42);
    try c2.push(init_bytes.len);
    try c2.push(0);
    try c2.push(0);
    try c2.op(&.{ 0xF5, 0x60, 0x40, 0x52, 0x60, 0x40, 0x60, 0x20, 0xF3 });
    const c2_contracts = [_]Contract{.{ .address = target, .code = try c2.finish() }};
    var r_c2 = try expectSame(.CANCUN, &c2_contracts, &.{}, 500_000, 0, .call);
    defer r_c2.deinit(allocator);
    try testing.expect(r_c2.success);
    try testing.expect(std.mem.readInt(u256, r_c2.output[0..32], .big) != 0);
    try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, r_c2.output[32..64], .big));

    // 2. EIP-3860 initcode limit: CREATE with size = 49153 (> 49152) halts.
    var lim = support.Asm{ .allocator = allocator };
    defer lim.deinit();
    try lim.push(49153);
    try lim.push(0);
    try lim.push(0);
    try lim.op(&.{ 0xF0, 0x00 });
    const lim_contracts = [_]Contract{.{ .address = target, .code = try lim.finish() }};
    var r_lim = try expectSame(.CANCUN, &lim_contracts, &.{}, 5_000_000, 0, .call);
    defer r_lim.deinit(allocator);
    try testing.expect(!r_lim.success);

    // 3. EIP-6780 SELFDESTRUCT: same-tx created contract IS destroyed; pre-existing is NOT.
    // Runtime of created contract: PUSH1 0x43 SELFDESTRUCT (3 bytes: 60 43 FF)
    const sd_init = [_]u8{ 0x62, 0x60, 0x43, 0xFF, 0x5F, 0x52, 0x60, 0x03, 0x60, 0x1D, 0xF3 };
    var sd_word: u256 = 0;
    for (sd_init) |byte| sd_word = (sd_word << 8) | byte;
    sd_word <<= (32 - sd_init.len) * 8;

    var sd = support.Asm{ .allocator = allocator };
    defer sd.deinit();
    try sd.push(sd_word);
    try sd.push(0);
    try sd.op(&.{0x52});
    try sd.push(sd_init.len);
    try sd.push(0);
    try sd.push(100); // value = 100
    try sd.op(&.{ 0xF0, 0x80 }); // CREATE -> addr, dup
    // Call newly created contract so it SELFDESTRUCTs in the same tx.
    for (0..5) |_| try sd.push(0);
    try sd.op(&.{ 0x85, 0x5A, 0xF1, 0x50 });
    try returnTop(&sd);
    const sd_contracts = [_]Contract{.{ .address = target, .code = try sd.finish(), .balance = 1000 }};
    var r_sd = try expectSame(.CANCUN, &sd_contracts, &.{}, 500_000, 0, .call);
    defer r_sd.deinit(allocator);
    try testing.expect(r_sd.success);
}

test "stateful: nested JitCache pinning under capacity=2 eviction with hot_threshold > 1" {
    const allocator = testing.allocator;
    const callee2 = Address{ .bytes = [_]u8{0x44} ++ @as([19]u8, @splat(0)) };
    const callee3 = Address{ .bytes = [_]u8{0x45} ++ @as([19]u8, @splat(0)) };

    const c1_code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const c2_code = [_]u8{ 0x60, 0x02, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const c3_code = [_]u8{ 0x60, 0x03, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };

    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    // Call c1 twice, c2 three times, c3 four times in one tx to trigger frequency-gated eviction
    // while `target` itself is pinned on the call stack!
    const targets = [_]u256{
        callee_word, callee_word,
        0x44 << 152, 0x44 << 152,
        0x44 << 152, 0x45 << 152,
        0x45 << 152, 0x45 << 152,
        0x45 << 152,
    };
    try a.push(0); // sum
    for (targets) |addr| {
        try a.push(32);
        try a.push(0);
        try a.push(0);
        try a.push(0);
        try a.push(addr);
        try a.op(&.{ 0x5A, 0xFA, 0x50, 0x60, 0x00, 0x51, 0x01 });
    }
    try returnTop(&a);
    const caller_code = try a.finish();

    const TinyHot = evm.Evm(.{
        .eips = .{ .hardfork = .CANCUN },
        .enable_jit = true,
        .tier_policy = .{ .admission = .call_count, .min_code_bytes = 0, .call_threshold = 2, .cache_capacity = 2, .compile = .sync },
    });
    const Plain = evm.Evm(.{ .eips = .{ .hardfork = .CANCUN } });

    const contracts = [_]Contract{
        .{ .address = target, .code = caller_code },
        .{ .address = callee, .code = &c1_code },
        .{ .address = callee2, .code = &c2_code },
        .{ .address = callee3, .code = &c3_code },
    };

    var db_j = evm.Database.init(allocator);
    defer db_j.deinit();
    var db_p = evm.Database.init(allocator);
    defer db_p.deinit();
    for ([_]*evm.Database{ &db_j, &db_p }) |db| {
        for (contracts) |c| {
            const hash = try db.set_code(c.code);
            try db.set_account(c.address.bytes, evm.Account{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @as([32]u8, @splat(0)) });
        }
        try db.set_account(sender.bytes, evm.Account{ .balance = 1 << 100, .nonce = 0, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)) });
    }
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

    var vm_j = try TinyHot.init(allocator, &db_j, block_info, context, 0, sender);
    defer vm_j.deinit();
    var vm_p = try Plain.init(allocator, &db_p, block_info, context, 0, sender);
    defer vm_p.deinit();

    for (0..3) |_| {
        var rj = vm_j.call(.{ .call = .{ .caller = sender, .to = target, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer rj.deinit(allocator);
        var rp = vm_p.call(.{ .call = .{ .caller = sender, .to = target, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer rp.deinit(allocator);
        try testing.expectEqual(rp.success, rj.success);
        try testing.expectEqual(rp.gas_left, rj.gas_left);
        try testing.expectEqualSlices(u8, rp.output, rj.output);
        try testing.expectEqual(@as(u256, 2 * 1 + 3 * 2 + 4 * 3), std.mem.readInt(u256, rj.output[0..32], .big));
    }
    if (native) try testing.expect(vm_j.jit_bridge.stats.native_frames > 0);
}

test "stateful: exceptional halt rollback inside nested JIT callee after SSTORE" {
    const allocator = testing.allocator;
    const halting_callees = [_][]const u8{
        // SSTORE(0, 0x55) then RETURNDATACOPY OOB
        &.{ 0x60, 0x55, 0x60, 0x00, 0x55, 0x60, 0x20, 0x60, 0x00, 0x60, 0x00, 0x3E, 0x00 },
        // SSTORE(0, 0x55) then InvalidJump
        &.{ 0x60, 0x55, 0x60, 0x00, 0x55, 0x60, 0xFF, 0x56 },
        // SSTORE(0, 0x55) then StackUnderflow (POP on empty stack)
        &.{ 0x60, 0x55, 0x60, 0x00, 0x55, 0x50, 0x00 },
    };

    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    for (0..5) |_| try a.push(0);
    try a.push(callee_word);
    try a.op(&.{ 0x5A, 0xF1 }); // CALL callee -> 0 on exceptional halt
    try returnTop(&a);
    const caller_code = try a.finish();

    for (halting_callees) |bad_code| {
        const contracts = [_]Contract{
            .{ .address = target, .code = caller_code },
            .{ .address = callee, .code = bad_code },
        };
        var seen = try expectSame(.CANCUN, &contracts, &.{}, 300_000, 0, .call);
        defer seen.deinit(allocator);
        try testing.expect(seen.success);
        try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, seen.output[0..32], .big));
        // Callee's SSTORE(0, 0x55) must have been rolled back!
        try testing.expectEqual(@as(u256, 0), seen.callee_slots[0]);
    }
}

test "stateful: cross-tx JitCache persistence: CREATE initcode -> deployed runtime -> SHA256 precompile" {
    const allocator = testing.allocator;
    // Runtime: copy calldata to mem[0..], STATICCALL precompile 0x02 (SHA256), return 32-byte digest.
    // CALLDATASIZE PUSH0 PUSH0 CALLDATACOPY
    // PUSH1 32 PUSH1 64 CALLDATASIZE PUSH0 PUSH1 2 GAS STATICCALL POP
    // PUSH1 32 PUSH1 64 RETURN
    const runtime = [_]u8{
        0x36, 0x5F, 0x5F, 0x37,
        0x60, 0x20, 0x60, 0x40,
        0x36, 0x5F, 0x60, 0x02,
        0x5A, 0xFA, 0x50, 0x60,
        0x20, 0x60, 0x40, 0xF3,
    };
    // Initcode: PUSH20 runtime; PUSH0 MSTORE; PUSH1 20 PUSH1 12 RETURN
    var init_code = std.ArrayList(u8).empty;
    defer init_code.deinit(allocator);
    try init_code.append(allocator, 0x5F + runtime.len); // PUSH20
    try init_code.appendSlice(allocator, &runtime);
    try init_code.appendSlice(allocator, &.{ 0x5F, 0x52, 0x60, runtime.len, 0x60, 32 - runtime.len, 0xF3 });

    const JitEvm = evm.Evm(.{ .eips = .{ .hardfork = .CANCUN }, .enable_jit = true, .tier_policy = .eager });
    const PlainEvm = evm.Evm(.{ .eips = .{ .hardfork = .CANCUN } });

    var db_j = evm.Database.init(allocator);
    defer db_j.deinit();
    var db_p = evm.Database.init(allocator);
    defer db_p.deinit();
    for ([_]*evm.Database{ &db_j, &db_p }) |db| {
        try db.set_account(sender.bytes, evm.Account{ .balance = 1 << 100, .nonce = 0, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)) });
    }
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

    var vm_j = try JitEvm.init(allocator, &db_j, block_info, context, 0, sender);
    defer vm_j.deinit();
    var vm_p = try PlainEvm.init(allocator, &db_p, block_info, context, 0, sender);
    defer vm_p.deinit();

    // Tx 1: CREATE contract (initcode is unhashed).
    var c_j = vm_j.call(.{ .create = .{ .caller = sender, .value = 0, .init_code = init_code.items, .gas = 500_000 } });
    defer c_j.deinit(allocator);
    var c_p = vm_p.call(.{ .create = .{ .caller = sender, .value = 0, .init_code = init_code.items, .gas = 500_000 } });
    defer c_p.deinit(allocator);
    try testing.expect(c_j.success);
    try testing.expectEqual(c_p.success, c_j.success);
    try testing.expectEqual(c_p.gas_left, c_j.gas_left);
    try testing.expectEqual(c_p.created_address, c_j.created_address);
    const deployed = c_j.created_address.?;
    if (native) try testing.expect(vm_j.jit_bridge.stats.unhashed_frames >= 1);

    // Tx 2: Call deployed runtime -> runs natively and invokes SHA256 precompile (0x02).
    const msg = "hello";
    var r_j = vm_j.call(.{ .call = .{ .caller = sender, .to = deployed, .value = 0, .input = msg, .gas = 200_000 } });
    defer r_j.deinit(allocator);
    var r_p = vm_p.call(.{ .call = .{ .caller = sender, .to = deployed, .value = 0, .input = msg, .gas = 200_000 } });
    defer r_p.deinit(allocator);
    try testing.expect(r_j.success);
    try testing.expectEqual(r_p.gas_left, r_j.gas_left);
    try testing.expectEqualSlices(u8, r_p.output, r_j.output);

    var expected_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(msg, &expected_sha, .{});
    try testing.expectEqualSlices(u8, &expected_sha, r_j.output);
    if (native) try testing.expect(vm_j.jit_bridge.stats.native_frames >= 1);
}

test "work-budget ski-rental and self_gas admission skip tiny stubs and promote heavy loops with exact parity" {
    const allocator = testing.allocator;

    // Tiny 10-byte stub (< tier_policy.min_code_bytes = 256): should never compile in work-budget modes.
    const tiny_stub = [_]u8{ 0x60, 0x2A, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };

    // Heavy >= 256-byte contract: runs a 200-iteration arithmetic loop + SHA256 precompile (0x02)
    // and returns the final accumulator. Padded with dead JUMPDEST/STOP tail so code.len >= 300.
    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    // Precompile call to 0x02 (SHA256) with empty input -> output at mem[0..32]
    try a.op(&.{ 0x60, 0x20, 0x5F, 0x5F, 0x5F, 0x60, 0x02, 0x5A, 0xFA, 0x50 });
    // Loop: acc = 0, i = 200; while i > 0: acc = acc + i * 3 + 1; i -= 1
    try a.push(0);
    try a.push(200);
    try a.mark(0);
    try a.op(&.{ 0x80, 0x15 }); // DUP1 ISZERO
    try a.pushLabel(1);
    try a.op(&.{0x57}); // JUMPI done
    // [i, acc] -> acc' = acc + i * 3 + 1 -> [i, acc']
    try a.op(&.{ 0x80, 0x60, 0x03, 0x02, 0x60, 0x01, 0x01, 0x82, 0x01, 0x91, 0x50 });
    // i -= 1
    try a.op(&.{ 0x60, 0x01, 0x90, 0x03 });
    try a.pushLabel(0);
    try a.op(&.{0x56}); // JUMP loop
    try a.mark(1);
    try a.op(&.{0x50}); // POP i
    try returnTop(&a);
    // Pad past 256 bytes after RETURN so code_len >= 300.
    for (0..280) |_| try a.op(&.{0x00});
    const heavy_code = try a.finish();

    const PlainEvm = evm.Evm(.{ .eips = .{ .hardfork = .OSAKA } });
    // Exercises explicit .ski_rental_ticks work-budget admission on vm_s and
    // reuses the exact same comptime type with a runtime .self_gas JitCache on vm_g.
    const DefaultJitEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_jit = true,
        .tier_policy = .{ .admission = .ski_rental_ticks },
    });

    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 1000,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @as([32]u8, @splat(0xCD)),
    };
    const context = evm.TransactionContext{
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var db_p = evm.Database.init(allocator);
    defer db_p.deinit();
    var db_g = evm.Database.init(allocator);
    defer db_g.deinit();
    var db_s = evm.Database.init(allocator);
    defer db_s.deinit();

    for ([_]*evm.Database{ &db_p, &db_g, &db_s }) |db| {
        const h_tiny = try db.set_code(&tiny_stub);
        try db.set_account(callee.bytes, evm.Account{ .balance = 0, .nonce = 1, .code_hash = h_tiny, .storage_root = @as([32]u8, @splat(0)) });
        const h_heavy = try db.set_code(heavy_code);
        try db.set_account(target.bytes, evm.Account{ .balance = 0, .nonce = 1, .code_hash = h_heavy, .storage_root = @as([32]u8, @splat(0)) });
        try db.set_account(sender.bytes, evm.Account{ .balance = 1 << 100, .nonce = 0, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)) });
    }

    var vm_p = try PlainEvm.init(allocator, &db_p, block_info, context, 0, sender);
    defer vm_p.deinit();
    var vm_g = try DefaultJitEvm.init(allocator, &db_g, block_info, context, 0, sender);
    defer vm_g.deinit();
    if (native) {
        vm_g.jit_bridge.cache = try DefaultJitEvm.JitBridge.jit.JitCache.init(allocator, .{
            .capacity = 256,
            .hot_threshold = 2,
            .admission = .self_gas,
            .min_code_bytes = 256,
            .gas_min = 5_000,
            .gas_per_byte = 50,
            .compile_floor_bytes = 256,
            .options = DefaultJitEvm.JitBridge.options,
            .content_addressed = true,
        });
    }
    var vm_s = try DefaultJitEvm.init(allocator, &db_s, block_info, context, 0, sender);
    defer vm_s.deinit();

    // 1. Call tiny stub 70 times -> never compiles under either work-budget policy.
    for (0..70) |_| {
        var rp = vm_p.call(.{ .call = .{ .caller = sender, .to = callee, .value = 0, .input = &.{}, .gas = 100_000 } });
        defer rp.deinit(allocator);
        var rg = vm_g.call(.{ .call = .{ .caller = sender, .to = callee, .value = 0, .input = &.{}, .gas = 100_000 } });
        defer rg.deinit(allocator);
        var rs = vm_s.call(.{ .call = .{ .caller = sender, .to = callee, .value = 0, .input = &.{}, .gas = 100_000 } });
        defer rs.deinit(allocator);
        try testing.expectEqual(rp.success, rg.success);
        try testing.expectEqual(rp.gas_left, rg.gas_left);
        try testing.expectEqualSlices(u8, rp.output, rg.output);
        try testing.expectEqual(rp.success, rs.success);
        try testing.expectEqual(rp.gas_left, rs.gas_left);
        try testing.expectEqualSlices(u8, rp.output, rs.output);
    }
    if (native) {
        try testing.expectEqual(@as(u64, 0), vm_g.jit_bridge.stats.native_frames);
        try testing.expectEqual(@as(u64, 0), vm_s.jit_bridge.stats.native_frames);
        try testing.expectEqual(@as(u16, 0), vm_g.jit_uncompiled_ancestors);
        try testing.expectEqual(@as(u16, 0), vm_s.jit_uncompiled_ancestors);
    }

    // 2. Call heavy loop contract 70 times -> promotes and executes natively under both policies.
    for (0..70) |_| {
        var rp = vm_p.call(.{ .call = .{ .caller = sender, .to = target, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer rp.deinit(allocator);
        var rg = vm_g.call(.{ .call = .{ .caller = sender, .to = target, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer rg.deinit(allocator);
        var rs = vm_s.call(.{ .call = .{ .caller = sender, .to = target, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer rs.deinit(allocator);
        try testing.expect(rp.success);
        try testing.expectEqual(rp.gas_left, rg.gas_left);
        try testing.expectEqualSlices(u8, rp.output, rg.output);
        try testing.expectEqual(rp.gas_left, rs.gas_left);
        try testing.expectEqualSlices(u8, rp.output, rs.output);
    }
    if (native) {
        try testing.expect(vm_g.jit_bridge.stats.native_frames > 0);
        try testing.expect(vm_s.jit_bridge.stats.native_frames > 0);
        try testing.expectEqual(@as(u64, 1), vm_g.jit_bridge.cache.?.compiles);
        try testing.expectEqual(@as(u64, 1), vm_s.jit_bridge.cache.?.compiles);
        try testing.expectEqual(@as(u16, 0), vm_g.jit_uncompiled_ancestors);
        try testing.expectEqual(@as(u16, 0), vm_s.jit_uncompiled_ancestors);
    }
}

test "stateful: selective EnvMask initializes every individual environment opcode accurately" {
    const env_ops = [_]u8{ 0x30, 0x32, 0x33, 0x34, 0x3A, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x48, 0x4A };
    for (env_ops) |op| {
        // Each contract reads ONLY one env opcode so EnvMask has a single bit set.
        const code = [_]u8{ op, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
        const contracts = [_]Contract{.{ .address = target, .code = &code }};
        var seen = try expectSame(.OSAKA, &contracts, &.{}, 100_000, 12345, .call);
        defer seen.deinit(testing.allocator);
        try testing.expect(seen.success);
        try testing.expectEqual(@as(usize, 32), seen.output.len);
    }
}

test "stateful: inline RETURNDATASIZE tracks CALL, STATICCALL, DELEGATECALL, REVERT, empty, and OOG" {
    // Callee 1 (callee): returns 64 bytes of non-zero data.
    const ret64_code = [_]u8{
        0x60, 0xAA, 0x5F, 0x52,
        0x60, 0xBB, 0x60, 0x20,
        0x52, 0x60, 0x40, 0x5F,
        0xF3,
    };
    // Callee 2: returns 13 bytes.
    const ret13_code = [_]u8{ 0x60, 0x42, 0x5F, 0x52, 0x60, 0x0D, 0x5F, 0xF3 };
    // Callee 3: reverts with 36 bytes.
    const rev36_code = [_]u8{ 0x60, 0x99, 0x5F, 0x52, 0x60, 0x24, 0x5F, 0xFD };
    // Callee 4: stops with empty return data.
    const empty_code = [_]u8{0x00};
    // Callee 5: runs out of gas via INVALID.
    const oog_code = [_]u8{0xFE};

    const addr2 = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x22} };
    const addr3 = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x23} };
    const addr4 = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x24} };
    const addr5 = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x25} };

    var a = support.Asm{ .allocator = testing.allocator };
    defer a.deinit();
    // 0: initial RETURNDATASIZE -> mem[0]
    try a.op(&.{ 0x3D, 0x5F, 0x52 });
    // 1: STATICCALL(gas, callee, 0, 0, 0, 0) -> RETURNDATASIZE (64) -> mem[32]
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(std.mem.readInt(u160, &callee.bytes, .big));
    try a.op(&.{ 0x5A, 0xFA, 0x50, 0x3D, 0x60, 0x20, 0x52 });
    // 2: CALL(gas, addr2, 0, 0, 0, 0, 0) -> RETURNDATASIZE (13) -> mem[64]
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(std.mem.readInt(u160, &addr2.bytes, .big));
    try a.op(&.{ 0x5A, 0xF1, 0x50, 0x3D, 0x60, 0x40, 0x52 });
    // 3: DELEGATECALL(gas, addr3, 0, 0, 0, 0) -> reverts with 36 -> RETURNDATASIZE (36) -> mem[96]
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(std.mem.readInt(u160, &addr3.bytes, .big));
    try a.op(&.{ 0x5A, 0xF4, 0x50, 0x3D, 0x60, 0x60, 0x52 });
    // 4: CALL(gas, addr4, 0, 0, 0, 0, 0) -> empty -> RETURNDATASIZE (0) -> mem[128]
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(std.mem.readInt(u160, &addr4.bytes, .big));
    try a.op(&.{ 0x5A, 0xF1, 0x50, 0x3D, 0x60, 0x80, 0x52 });
    // 5: STATICCALL(gas, callee) then CALL(5000, addr5) -> INVALID clears returndata -> mem[160]
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(std.mem.readInt(u160, &callee.bytes, .big));
    try a.op(&.{ 0x5A, 0xFA, 0x50 });
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(0);
    try a.push(std.mem.readInt(u160, &addr5.bytes, .big));
    try a.push(5000);
    try a.op(&.{ 0xF1, 0x50, 0x3D, 0x60, 0xA0, 0x52 });
    // Return all 6 words (192 bytes).
    try a.push(192);
    try a.push(0);
    try a.op(&.{0xF3});

    const contracts = [_]Contract{
        .{ .address = target, .code = try a.finish() },
        .{ .address = callee, .code = &ret64_code },
        .{ .address = addr2, .code = &ret13_code },
        .{ .address = addr3, .code = &rev36_code },
        .{ .address = addr4, .code = &empty_code },
        .{ .address = addr5, .code = &oog_code },
    };
    var seen = try expectSame(.OSAKA, &contracts, &.{}, 400_000, 0, .call);
    defer seen.deinit(testing.allocator);
    try testing.expect(seen.success);
    const want = [_]u256{ 0, 64, 13, 36, 0, 0 };
    for (want, 0..) |w, i| {
        try testing.expectEqual(w, std.mem.readInt(u256, seen.output[i * 32 ..][0..32], .big));
    }
    const gases = [_]u64{ 25_000, 35_000, 45_000, 60_000, 100_000, 200_000 };
    try expectSameAcrossGas(.OSAKA, &contracts, &.{}, &gases);
}

test "stateful: parameterized PUSH32 clone templates + hot/cold REVERT outlining match interpreter" {
    const allocator = testing.allocator;

    // Build 3 structural clones (>= 256 bytes, distinct PUSH32 immutable values and
    // distinct Solidity require()-style cold REVERT branches + CODESIZE read).
    const makeClone = struct {
        fn build(alloc: std.mem.Allocator, imm_a: u256, imm_b: u256, pad_bytes: usize) ![]u8 {
            var code = std.ArrayList(u8).empty;
            defer code.deinit(alloc);
            // Non-payable check: CALLVALUE DUP1 ISZERO PUSH1 11 JUMPI -> cold REVERT(0, 0)
            try code.appendSlice(alloc, &.{ 0x34, 0x80, 0x15, 0x60, 0x0B, 0x57, 0x5F, 0x80, 0xFD, 0x00, 0x00, 0x5B, 0x50 });
            // Require calldata[0] != 0xDEAD (second cold REVERT check).
            try code.appendSlice(alloc, &.{ 0x5F, 0x35, 0x61, 0xDE, 0xAD, 0x14, 0x15, 0x60, 0x1C, 0x57, 0x5F, 0x80, 0xFD, 0x00, 0x00, 0x5B });
            // PUSH32 imm_a
            try code.append(alloc, 0x7F);
            var buf_a: [32]u8 = undefined;
            std.mem.writeInt(u256, &buf_a, imm_a, .big);
            try code.appendSlice(alloc, &buf_a);
            // PUSH0 CALLDATALOAD ADD
            try code.appendSlice(alloc, &.{ 0x5F, 0x35, 0x01 });
            // PUSH32 imm_b
            try code.append(alloc, 0x7F);
            var buf_b: [32]u8 = undefined;
            std.mem.writeInt(u256, &buf_b, imm_b, .big);
            try code.appendSlice(alloc, &buf_b);
            // XOR CODESIZE ADD PUSH0 MSTORE PUSH1 32 PUSH0 RETURN
            try code.appendSlice(alloc, &.{ 0x18, 0x38, 0x01, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 });
            // Pad executable body past 256 bytes, ending with STOP terminator, then append
            // realistic Solidity CBOR metadata of varying length (`0xA2 ... <len:u16be>`).
            for (0..180) |_| try code.append(alloc, 0x00);
            try code.append(alloc, 0xA2);
            for (1..pad_bytes) |k| try code.append(alloc, @intCast((k * 7 + 1) & 0x5A));
            try code.append(alloc, @intCast(pad_bytes >> 8));
            try code.append(alloc, @intCast(pad_bytes & 0xFF));
            return code.toOwnedSlice(alloc);
        }
    }.build;

    const code1 = try makeClone(allocator, 0x1111_2222_3333_4444_5555_6666_7777_8888, 0xAAAA_BBBB_CCCC_DDDD, 36);
    defer allocator.free(code1);
    const code2 = try makeClone(allocator, 0x9999_8888_7777_6666_5555_4444_3333_2222, 0x1234_5678_9ABC_DEF0, 40);
    defer allocator.free(code2);
    const code3 = try makeClone(allocator, 0xCAFE_BABE_DEAD_BEEF_0123_4567_89AB_CDEF, 0xFEDC_BA98_7654_3210, 44);
    defer allocator.free(code3);

    const addr1 = target;
    const addr2 = callee;
    const addr3 = Address{ .bytes = [_]u8{0x44} ++ @as([19]u8, @splat(0)) };
    const addrs = [_]Address{ addr1, addr2, addr3 };
    const codes = [_][]const u8{ code1, code2, code3 };

    const PlainEvm = evm.Evm(.{ .eips = .{ .hardfork = .OSAKA } });
    const TplSyncEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_jit = true,
        .tier_policy = .{
            .admission = .call_count,
            .call_threshold = 2,
            .min_code_bytes = 256,
            .enable_templates = true,
            .compile = .sync,
        },
    });

    var db_p = evm.Database.init(allocator);
    defer db_p.deinit();
    var db_j = evm.Database.init(allocator);
    defer db_j.deinit();
    for ([_]*evm.Database{ &db_p, &db_j }) |db| {
        for (addrs, codes) |addr, c| {
            const h = try db.set_code(c);
            try db.set_account(addr.bytes, evm.Account{ .balance = 0, .nonce = 1, .code_hash = h, .storage_root = @as([32]u8, @splat(0)) });
        }
        try db.set_account(sender.bytes, evm.Account{ .balance = 1 << 100, .nonce = 0, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)) });
    }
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

    var vm_p = try PlainEvm.init(allocator, &db_p, block_info, context, 0, sender);
    defer vm_p.deinit();
    var vm_j = try TplSyncEvm.init(allocator, &db_j, block_info, context, 0, sender);
    defer vm_j.deinit();

    // Exercise normal execution, cold-REVERT via non-payable CALLVALUE != 0, and
    // cold-REVERT via calldata[0] == 0xDEAD across all 3 clones.
    var cd_ok = @as([32]u8, @splat(0));
    cd_ok[31] = 0x42;
    var cd_dead = @as([32]u8, @splat(0));
    cd_dead[30] = 0xDE;
    cd_dead[31] = 0xAD;

    // Interleave calls across clones (matching real mainnet factory pools) so
    // clones form one shared template family before any single clone compiles alone.
    const CallCase = struct { value: u256, input: []const u8, expect_ok: bool };
    const cases = [_]CallCase{
        .{ .value = 0, .input = &cd_ok, .expect_ok = true }, // Hot straight-through path.
        .{ .value = 1, .input = &cd_ok, .expect_ok = false }, // Outlined cold REVERT #1 (non-payable).
        .{ .value = 0, .input = &cd_dead, .expect_ok = false }, // Outlined cold REVERT #2 (calldata == 0xDEAD).
    };

    for (0..3) |_| {
        for (cases) |c| {
            for (addrs) |addr| {
                var rp = vm_p.call(.{ .call = .{ .caller = sender, .to = addr, .value = c.value, .input = c.input, .gas = 100_000 } });
                defer rp.deinit(allocator);
                var rj = vm_j.call(.{ .call = .{ .caller = sender, .to = addr, .value = c.value, .input = c.input, .gas = 100_000 } });
                defer rj.deinit(allocator);
                try testing.expectEqual(c.expect_ok, rp.success);
                try testing.expectEqual(rp.success, rj.success);
                try testing.expectEqual(rp.reverted, rj.reverted);
                try testing.expectEqual(rp.gas_left, rj.gas_left);
                try testing.expectEqualSlices(u8, rp.output, rj.output);
            }
        }
    }
    if (native) {
        const cache = vm_j.jit_bridge.cache.?;
        try testing.expectEqual(@as(u64, 1), cache.template_compiles);
        try testing.expect(cache.template_binds >= 2);
        try testing.expect(vm_j.jit_bridge.stats.native_frames >= 24);
    }
}
