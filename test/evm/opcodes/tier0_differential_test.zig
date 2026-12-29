//! Differential tests of the execution tiers.
//!
//! `ColdVm` (the default configuration) starts every code in the Tier 0 baseline
//! interpreter and moves it to Tier 1 one basic block at a time: a block is
//! published and runs in Tier 1 on its second counted visit, and a loop that
//! keeps repeating moves to Tier 1 in the middle of a call. `WarmVm` has Tier 0
//! disabled: every call runs the whole Tier 1 dispatch schedule.
//!
//! Every scenario runs the same call twice on both machines from the same state and
//! requires the same success flag, gas left, output, logs, storage, balances and
//! nonces after each call.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const ColdVm = evm.Evm(.{});
const WarmVm = evm.Evm(.{ .enable_cold_tier0 = false });
const Address = primitives.Address;

comptime {
    if (!ColdVm.cold_tier0_enabled) @compileError("the default EVM must run cold code in Tier 0");
    if (WarmVm.cold_tier0_enabled) @compileError("enable_cold_tier0 = false must disable Tier 0");
}

const origin = Address{ .bytes = @as([20]u8, @splat(0xA0)) };

/// A test contract address. The high byte keeps it clear of the precompiles,
/// which occupy the low addresses (0x01..0x11 and 0x100 on Osaka).
fn addr(byte: u8) Address {
    var bytes: [20]u8 = @splat(0);
    bytes[18] = 0xAA;
    bytes[19] = byte;
    return .{ .bytes = bytes };
}

/// `addr(byte)` as the word a contract pushes to name it.
fn addrWord(byte: u8) u256 {
    return 0xAA00 + @as(u256, byte);
}

const Contract = struct {
    address: Address,
    code: []const u8,
    balance: u256 = 0,
};

const Call = struct {
    to: Address,
    input: []const u8 = &.{},
    gas: u64 = 1_000_000,
    value: u256 = 0,
};

/// Everything one call leaves behind that a consensus client can observe.
const Observed = struct {
    success: bool,
    gas_left: u64,
    output: []u8,
    /// Keccak-free digest of the logs: every address, topic and data byte in order.
    logs: []u8,
    /// Storage slots 0..7, balance and nonce of every contract and of the origin.
    state: []u256,

    fn deinit(self: *Observed, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
        allocator.free(self.logs);
        allocator.free(self.state);
    }
};

const Run = struct {
    first: Observed,
    second: Observed,
    /// Blocks published in Tier 1 after the first call (zero without Tier 0).
    published_after_first: usize,

    fn deinit(self: *Run, allocator: std.mem.Allocator) void {
        self.first.deinit(allocator);
        self.second.deinit(allocator);
    }
};

const watched_slots = 8;

fn observe(allocator: std.mem.Allocator, db: *evm.Database, contracts: []const Contract, result: anytype) !Observed {
    const output = try allocator.dupe(u8, result.output);
    errdefer allocator.free(output);

    var logs = std.ArrayList(u8).empty;
    errdefer logs.deinit(allocator);
    for (result.logs) |log| {
        try logs.appendSlice(allocator, &log.address.bytes);
        try logs.append(allocator, @intCast(log.topics.len));
        for (log.topics) |topic| {
            var word: [32]u8 = undefined;
            std.mem.writeInt(u256, &word, topic, .big);
            try logs.appendSlice(allocator, &word);
        }
        try logs.appendSlice(allocator, log.data);
        try logs.append(allocator, 0xFF);
    }

    var state = std.ArrayList(u256).empty;
    errdefer state.deinit(allocator);
    for (contracts) |contract| {
        var slot: u256 = 0;
        while (slot < watched_slots) : (slot += 1) {
            try state.append(allocator, try db.get_storage(contract.address.bytes, slot));
        }
        const account = try db.get_account(contract.address.bytes);
        try state.append(allocator, if (account) |found| found.balance else 0);
        try state.append(allocator, if (account) |found| found.nonce else 0);
        try state.append(allocator, @intFromBool(account != null));
    }
    const sender = try db.get_account(origin.bytes);
    try state.append(allocator, if (sender) |found| found.balance else 0);
    try state.append(allocator, if (sender) |found| found.nonce else 0);

    const owned_logs = try logs.toOwnedSlice(allocator);
    errdefer allocator.free(owned_logs);
    return .{
        .success = result.success,
        .gas_left = result.gas_left,
        .output = output,
        .logs = owned_logs,
        .state = try state.toOwnedSlice(allocator),
    };
}

/// Deploy `contracts` into a fresh database and make `call` twice.
fn runOn(comptime Vm: type, allocator: std.mem.Allocator, contracts: []const Contract, call: Call) !Run {
    var db = evm.Database.init(allocator);
    defer db.deinit();

    var sender = evm.Account.zero();
    sender.balance = 1_000_000_000_000_000_000;
    try db.set_account(origin.bytes, sender);
    for (contracts) |contract| {
        var account = evm.Account.zero();
        account.code_hash = try db.set_code(contract.code);
        account.balance = contract.balance;
        try db.set_account(contract.address.bytes, account);
    }

    var block = evm.BlockInfo.init();
    block.number = 1000;
    block.timestamp = 1_700_000_000;
    var vm = try Vm.init(
        allocator,
        &db,
        block,
        .{ .gas_limit = 30_000_000, .coinbase = addr(0xC0), .chain_id = 1 },
        0,
        origin,
    );
    defer vm.deinit();

    var first_result = vm.call(.{ .call = .{ .caller = origin, .to = call.to, .value = call.value, .input = call.input, .gas = call.gas } });
    defer first_result.deinit(allocator);
    var first = try observe(allocator, &db, contracts, first_result);
    errdefer first.deinit(allocator);
    const published_after_first = vm.dispatch_cache.blockStats().ready_blocks;

    var second_result = vm.call(.{ .call = .{ .caller = origin, .to = call.to, .value = call.value, .input = call.input, .gas = call.gas } });
    defer second_result.deinit(allocator);
    const second = try observe(allocator, &db, contracts, second_result);

    return .{ .first = first, .second = second, .published_after_first = published_after_first };
}

fn expectSameObserved(comptime call_name: []const u8, cold: Observed, warm: Observed) !void {
    // Each mismatch is logged with its values: in Debug builds the error return
    // trace of a deep call chain is too long to show which check failed.
    if (warm.success != cold.success) {
        std.log.err("{s}: success differs: tier1={} tier0={}", .{ call_name, warm.success, cold.success });
        return error.TierMismatch;
    }
    if (warm.gas_left != cold.gas_left) {
        std.log.err("{s}: gas_left differs: tier1={d} tier0={d}", .{ call_name, warm.gas_left, cold.gas_left });
        return error.TierMismatch;
    }
    if (!std.mem.eql(u8, warm.output, cold.output)) {
        std.log.err("{s}: output differs: tier1={x} tier0={x}", .{ call_name, warm.output, cold.output });
        return error.TierMismatch;
    }
    if (!std.mem.eql(u8, warm.logs, cold.logs)) {
        std.log.err("{s}: logs differ: tier1={x} tier0={x}", .{ call_name, warm.logs, cold.logs });
        return error.TierMismatch;
    }
    if (!std.mem.eql(u256, warm.state, cold.state)) {
        std.log.err("{s}: state differs: tier1={any} tier0={any}", .{ call_name, warm.state, cold.state });
        return error.TierMismatch;
    }
}

/// Run the scenario on both machines and require identical observations after the
/// first call (Tier 0 against Tier 1) and after the second (promoted against Tier 1).
/// Returns the cold machine's run for scenario-specific checks.
fn expectTiersAgree(allocator: std.mem.Allocator, contracts: []const Contract, call: Call) !Run {
    var warm = try runOn(WarmVm, allocator, contracts, call);
    defer warm.deinit(allocator);
    var cold = try runOn(ColdVm, allocator, contracts, call);
    errdefer cold.deinit(allocator);
    try expectSameObserved("first call", cold.first, warm.first);
    try expectSameObserved("second call", cold.second, warm.second);
    return cold;
}

/// Bytecode assembler for tests: opcodes, PUSHes sized to their value, and labels.
const Asm = struct {
    bytes: [16384]u8 = undefined,
    len: usize = 0,

    fn op(self: *Asm, opcode: u8) void {
        self.bytes[self.len] = opcode;
        self.len += 1;
    }

    fn ops(self: *Asm, opcodes: []const u8) void {
        for (opcodes) |opcode| self.op(opcode);
    }

    /// PUSH `value` with the smallest PUSH1..PUSH32 that holds it.
    fn push(self: *Asm, value: u256) void {
        const bits: usize = 256 - @as(usize, @clz(value));
        const size: usize = @max(1, (bits + 7) / 8);
        self.op(@intCast(0x5F + size));
        var index: usize = size;
        while (index > 0) : (index -= 1) {
            self.op(@truncate(value >> @intCast((index - 1) * 8)));
        }
    }

    /// PUSH2 of a code position, so forward references have a fixed width.
    fn pushPc(self: *Asm, pc: usize) void {
        self.ops(&.{ 0x61, @intCast(pc >> 8), @intCast(pc & 0xFF) });
    }

    /// Emit a JUMPDEST and return its position.
    fn label(self: *Asm) usize {
        const pc = self.len;
        self.op(0x5B);
        return pc;
    }

    /// MSTORE the top of the stack at `offset`.
    fn mstoreAt(self: *Asm, offset: u256) void {
        self.push(offset);
        self.op(0x52);
    }

    /// RETURN memory[0..size].
    fn returnMemory(self: *Asm, size: u256) void {
        self.push(size);
        self.push(0);
        self.op(0xF3);
    }

    fn code(self: *const Asm) []const u8 {
        return self.bytes[0..self.len];
    }
};

test "tiers agree: arithmetic, comparison and bitwise opcodes" {
    const allocator = std.testing.allocator;
    var a = Asm{};
    const x: u256 = 0xFFFF_FFFF_0123_4567_89AB_CDEF_0000_0000_FFFF_FFFF_FFFF_FFFF_8000_0000_0000_0001;
    const y: u256 = 0x1234_5678_9ABC_DEF0_0FED_CBA9_8765_4321;
    // Binary opcodes: ADD MUL SUB DIV SDIV MOD SMOD EXP SIGNEXTEND LT GT SLT SGT EQ
    // AND OR XOR BYTE SHL SHR SAR. Each result is folded into an accumulator.
    a.push(0);
    for ([_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x0A, 0x0B, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17, 0x18, 0x1A, 0x1B, 0x1C, 0x1D }) |opcode| {
        for ([_][2]u256{ .{ x, y }, .{ y, x }, .{ 7, x }, .{ 300, y }, .{ 0, x }, .{ x, 0 } }) |pair| {
            a.push(pair[1]);
            a.push(pair[0]);
            a.op(opcode);
            a.op(0x18); // XOR into the accumulator
            a.push(3);
            a.op(0x02); // spread the bits so later results do not cancel
        }
    }
    // Unary: ISZERO NOT CLZ. Ternary: ADDMOD MULMOD.
    for ([_]u8{ 0x15, 0x19, 0x1E }) |opcode| {
        a.push(y);
        a.op(opcode);
        a.op(0x01);
    }
    for ([_]u8{ 0x08, 0x09 }) |opcode| {
        a.push(y);
        a.push(x);
        a.push(x);
        a.op(opcode);
        a.op(0x01);
    }
    a.mstoreAt(0);
    a.returnMemory(32);

    var run = try expectTiersAgree(allocator, &.{.{ .address = addr(0x10), .code = a.code() }}, .{ .to = addr(0x10) });
    defer run.deinit(allocator);
    try std.testing.expect(run.first.success);
    try std.testing.expectEqual(@as(usize, 32), run.first.output.len);
    // The first call reached every block once: Tier 0 ran it and nothing was translated.
    try std.testing.expectEqual(@as(usize, 0), run.published_after_first);
}

test "tiers agree: stack, memory, calldata, code and environment opcodes" {
    const allocator = std.testing.allocator;
    var a = Asm{};
    // DUP1..DUP16 and SWAP1..SWAP16 over sixteen distinct items.
    var item: u256 = 1;
    while (item <= 17) : (item += 1) a.push(item * 0x0101);
    var depth: u8 = 0;
    while (depth < 16) : (depth += 1) {
        a.op(0x80 + depth);
        a.op(0x90 + depth);
        a.op(0x01);
    }
    a.mstoreAt(0);
    // Environment and block opcodes, one 32-byte word each from offset 0x20.
    var offset: u256 = 0x20;
    for ([_]u8{ 0x30, 0x32, 0x33, 0x34, 0x36, 0x38, 0x3A, 0x3D, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x4A, 0x58, 0x59, 0x5F }) |opcode| {
        a.op(opcode);
        a.mstoreAt(offset);
        offset += 0x20;
    }
    // CALLDATALOAD inside, across and past the end; BLOCKHASH; BLOBHASH; BALANCE;
    // EXTCODESIZE; EXTCODEHASH of self and of an empty account.
    for ([_][2]u256{ .{ 0, 0x35 }, .{ 30, 0x35 }, .{ 1000, 0x35 }, .{ 999, 0x40 }, .{ 0, 0x49 }, .{ addrWord(0x10), 0x31 }, .{ addrWord(0x10), 0x3B }, .{ addrWord(0x10), 0x3F }, .{ 0x99, 0x3F } }) |entry| {
        a.push(entry[0]);
        a.op(@intCast(entry[1]));
        a.mstoreAt(offset);
        offset += 0x20;
    }
    // CALLDATACOPY, CODECOPY, EXTCODECOPY and MCOPY, in bounds and past the source.
    a.push(40);
    a.push(4);
    a.push(offset);
    a.op(0x37);
    a.push(64);
    a.push(a.len);
    a.push(offset + 0x40);
    a.op(0x39);
    a.push(48);
    a.push(0);
    a.push(offset + 0x80);
    a.push(addrWord(0x10));
    a.op(0x3C);
    a.push(0x60);
    a.push(0x08);
    a.push(offset + 0xC0);
    a.op(0x5E);
    // MSTORE8, MLOAD, MSIZE, KECCAK256 over everything written, POP, GAS.
    a.push(0xAB);
    a.push(offset + 0x123);
    a.op(0x53);
    a.push(offset + 0x100);
    a.op(0x51);
    a.op(0x50);
    a.op(0x59);
    a.push(0);
    a.op(0x20);
    a.mstoreAt(0);
    a.op(0x5A);
    a.mstoreAt(0x20);
    a.op(0x59);
    a.push(0);
    a.op(0xF3);

    const input = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF } ++ @as([36]u8, @splat(0x77));
    var run = try expectTiersAgree(allocator, &.{.{ .address = addr(0x10), .code = a.code(), .balance = 12345 }}, .{ .to = addr(0x10), .input = &input });
    defer run.deinit(allocator);
    try std.testing.expect(run.first.success);
    try std.testing.expect(run.first.output.len > 0x200);
}

test "tiers agree: storage, transient storage, refunds and logs" {
    const allocator = std.testing.allocator;
    var a = Asm{};
    // Cold and warm SLOAD, set, reset, clear and restore on several slots.
    for ([_][2]u256{ .{ 0, 1 }, .{ 0, 2 }, .{ 0, 0 }, .{ 1, 5 }, .{ 1, 5 }, .{ 2, 9 }, .{ 2, 0 }, .{ 2, 9 }, .{ 3, 0 } }) |write| {
        a.push(write[0]);
        a.op(0x54);
        a.op(0x50);
        a.push(write[1]);
        a.push(write[0]);
        a.op(0x55);
    }
    // slot 4 counts calls, so the second call starts from different storage.
    a.push(4);
    a.op(0x54);
    a.push(1);
    a.op(0x01);
    a.push(4);
    a.op(0x55);
    // TSTORE / TLOAD.
    a.push(0xBEEF);
    a.push(7);
    a.op(0x5D);
    a.push(7);
    a.op(0x5C);
    a.mstoreAt(0);
    // LOG0..LOG4 over memory[0..32].
    var topics: u8 = 0;
    while (topics <= 4) : (topics += 1) {
        var topic: u8 = 0;
        while (topic < topics) : (topic += 1) a.push(@as(u256, 0x1000) + topic);
        a.push(32);
        a.push(0);
        a.op(0xA0 + topics);
    }
    a.op(0x5A);
    a.mstoreAt(0x20);
    a.returnMemory(0x40);

    var run = try expectTiersAgree(allocator, &.{.{ .address = addr(0x10), .code = a.code() }}, .{ .to = addr(0x10) });
    defer run.deinit(allocator);
    try std.testing.expect(run.first.success);
    try std.testing.expect(run.first.logs.len > 0);
    try std.testing.expect(run.first.gas_left != run.second.gas_left);
}

test "tiers agree: nested CALL, STATICCALL, DELEGATECALL, CALLCODE, reverts and precompiles" {
    const allocator = std.testing.allocator;

    // 0x20: stores CALLVALUE + 1 at slot 0, logs, returns CALLER and ADDRESS.
    var callee = Asm{};
    callee.op(0x34);
    callee.push(1);
    callee.op(0x01);
    callee.push(0);
    callee.op(0x55);
    callee.op(0x33);
    callee.mstoreAt(0);
    callee.op(0x30);
    callee.mstoreAt(0x20);
    callee.push(0x40);
    callee.push(0);
    callee.op(0xA0);
    callee.returnMemory(0x40);

    // 0x21: reverts with 4 bytes of data after writing storage.
    var reverter = Asm{};
    reverter.push(1);
    reverter.push(1);
    reverter.op(0x55);
    reverter.push(0xDEADBEEF);
    reverter.mstoreAt(0);
    reverter.push(4);
    reverter.push(28);
    reverter.op(0xFD);

    // 0x22: runs an undefined opcode.
    const invalid = [_]u8{ 0x60, 0x01, 0x0C };

    var caller = Asm{};
    var out: u256 = 0x100;
    // CALL-family opcode, target, value. Each call's success flag and return data
    // size are recorded, and its return data is copied to memory.
    const calls = [_]struct { opcode: u8, target: u256, value: u256 }{
        .{ .opcode = 0xF1, .target = addrWord(0x20), .value = 0 },
        .{ .opcode = 0xF1, .target = addrWord(0x20), .value = 5 },
        .{ .opcode = 0xFA, .target = addrWord(0x20), .value = 0 }, // SSTORE and LOG under STATICCALL
        .{ .opcode = 0xF4, .target = addrWord(0x20), .value = 0 },
        .{ .opcode = 0xF2, .target = addrWord(0x20), .value = 3 },
        .{ .opcode = 0xF1, .target = addrWord(0x21), .value = 0 },
        .{ .opcode = 0xF1, .target = addrWord(0x22), .value = 0 },
        .{ .opcode = 0xF1, .target = 0x99, .value = 1 }, // new account
        .{ .opcode = 0xF1, .target = 0x99, .value = 1_000_000 }, // more than the balance
        .{ .opcode = 0xFA, .target = 0x02, .value = 0 }, // SHA256
        .{ .opcode = 0xFA, .target = 0x04, .value = 0 }, // identity
        .{ .opcode = 0xFA, .target = 0x01, .value = 0 }, // ECRECOVER on garbage
    };
    for (calls) |call| {
        caller.push(0x40); // retSize
        caller.push(0x80); // retOffset
        caller.push(0x24); // argsSize
        caller.push(0); // argsOffset
        if (call.opcode == 0xF1 or call.opcode == 0xF2) caller.push(call.value);
        caller.push(call.target);
        caller.push(50_000);
        caller.op(call.opcode);
        caller.mstoreAt(out);
        caller.op(0x3D);
        caller.mstoreAt(out + 0x20);
        // RETURNDATACOPY of the whole return data.
        caller.op(0x3D);
        caller.push(0);
        caller.push(out + 0x40);
        caller.op(0x3E);
        out += 0xA0;
    }
    caller.op(0x5A);
    caller.mstoreAt(out);
    caller.returnMemory(out + 0x20);

    const contracts = [_]Contract{
        .{ .address = addr(0x10), .code = caller.code(), .balance = 1000 },
        .{ .address = addr(0x20), .code = callee.code() },
        .{ .address = addr(0x21), .code = reverter.code() },
        .{ .address = addr(0x22), .code = &invalid },
    };
    var run = try expectTiersAgree(allocator, &contracts, .{ .to = addr(0x10), .input = &@as([36]u8, @splat(0x5A)) });
    defer run.deinit(allocator);
    try std.testing.expect(run.first.success);
    try std.testing.expect(run.first.logs.len > 0);
}

test "tiers agree: CREATE, CREATE2 and SELFDESTRUCT" {
    const allocator = std.testing.allocator;
    // Init code: store 7 at slot 0, return one byte of runtime code (STOP).
    const init_code = [_]u8{ 0x60, 0x07, 0x5F, 0x55, 0x60, 0x01, 0x5F, 0xF3 };
    var a = Asm{};
    a.push(std.mem.readInt(u64, &init_code, .big));
    a.mstoreAt(0);
    // CREATE(value 1, memory[24..32])
    a.push(8);
    a.push(24);
    a.push(1);
    a.op(0xF0);
    a.mstoreAt(0x40);
    // CREATE2 with salt 0x55, then the same again: the second collides.
    var attempt: u8 = 0;
    while (attempt < 2) : (attempt += 1) {
        a.push(0x55);
        a.push(8);
        a.push(24);
        a.push(0);
        a.op(0xF5);
        a.mstoreAt(@as(u256, 0x60) + @as(u256, attempt) * 0x20);
    }
    // CREATE whose init code reverts.
    a.push(0x60016000FD);
    a.mstoreAt(0xA0);
    a.push(5);
    a.push(0xA0 + 27);
    a.push(0);
    a.op(0xF0);
    a.mstoreAt(0xC0);
    a.op(0x5A);
    a.mstoreAt(0xE0);
    // Log what was created, then SELFDESTRUCT to a fresh beneficiary.
    a.push(0x100);
    a.push(0);
    a.op(0xA0);
    a.push(addrWord(0x77));
    a.op(0xFF);

    const contracts = [_]Contract{
        .{ .address = addr(0x10), .code = a.code(), .balance = 500 },
        .{ .address = addr(0x77), .code = &.{} },
    };
    // The colliding CREATE2 consumes all the gas it was forwarded (63/64 of what is
    // left), so the call starts with enough for the instructions after it.
    var run = try expectTiersAgree(allocator, &contracts, .{ .to = addr(0x10), .gas = 10_000_000 });
    defer run.deinit(allocator);
    if (!run.first.success or run.first.logs.len == 0) {
        std.log.err("CREATE scenario: success={} gas_left={d} logs={d} bytes", .{ run.first.success, run.first.gas_left, run.first.logs.len });
        return error.ScenarioDidNotRun;
    }
}

test "tiers agree: every exceptional halt consumes all gas the same way" {
    const allocator = std.testing.allocator;
    const programs = [_][]const u8{
        &.{0x01}, // stack underflow
        &.{ 0x60, 0x01, 0x80, 0x56 }, // jump to a non-JUMPDEST
        &.{ 0x60, 0x04, 0x56, 0x60, 0x5B, 0x00 }, // jump into PUSH data
        &.{ 0x60, 0xFF, 0x56 }, // jump past the end of the code
        &.{ 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x56 }, // jump to 2^256 - 1
        &.{ 0x60, 0x01, 0x60, 0x09, 0x57, 0xFE, 0x5B, 0x00 }, // taken JUMPI to a non-JUMPDEST
        &.{ 0x5F, 0x60, 0x09, 0x57, 0x60, 0x2A, 0x5F, 0x52, 0x00 }, // untaken JUMPI with an invalid target
        &.{0xFE}, // INVALID
        &.{0x0C}, // undefined opcode
        &.{ 0x60, 0x01, 0xEF }, // 0xEF
        &.{ 0x5B, 0x5F, 0x80, 0x5F, 0x56 }, // stack overflow in a loop
        &.{ 0x5B, 0x5F, 0x56 }, // infinite loop: out of gas
        &.{ 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x51 }, // MLOAD out of range
        &.{ 0x60, 0x20, 0x5F, 0x3E }, // RETURNDATACOPY past the return data
        &.{ 0x60, 0x01, 0x5F, 0xFD }, // REVERT with one byte
        &.{ 0x60, 0x2A, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xFD }, // REVERT with a word
        &.{ 0x60, 0x2A, 0x60 }, // truncated PUSH1 at the end: pushes zero, then stops
        &.{ 0x60, 0x2A, 0x5F, 0x52, 0x61, 0xFF }, // truncated PUSH2
        &.{ 0x7F, 0x01, 0x02 }, // truncated PUSH32
        &.{}, // empty code
        &.{0x00}, // STOP
        &.{ 0x5B, 0x5B, 0x5B }, // runs off the end
    };
    for (programs) |program| {
        for ([_]u64{ 1_000_000, 100, 3, 0 }) |gas| {
            var run = try expectTiersAgree(allocator, &.{.{ .address = addr(0x10), .code = program }}, .{ .to = addr(0x10), .gas = gas + 21_000 });
            run.deinit(allocator);
        }
    }
}

test "tiers agree: write protection under STATICCALL" {
    const allocator = std.testing.allocator;
    // Each writer tries one state change. The caller STATICCALLs it and returns the flag.
    const writers = [_][]const u8{
        &.{ 0x60, 0x01, 0x5F, 0x55, 0x00 }, // SSTORE
        &.{ 0x60, 0x01, 0x5F, 0x5D, 0x00 }, // TSTORE
        &.{ 0x5F, 0x5F, 0xA0, 0x00 }, // LOG0
        &.{ 0x5F, 0x5F, 0x5F, 0xF0, 0x00 }, // CREATE
        &.{ 0x5F, 0x5F, 0x5F, 0x5F, 0xF5, 0x00 }, // CREATE2
        &.{ 0x5F, 0xFF }, // SELFDESTRUCT
        &.{ 0x5F, 0x5F, 0x5F, 0x5F, 0x60, 0x01, 0x60, 0x99, 0x5A, 0xF1, 0x00 }, // CALL with value
        &.{ 0x5F, 0x5F, 0x5F, 0x5F, 0x5F, 0x60, 0x99, 0x5A, 0xF1, 0x00 }, // CALL without value
        &.{ 0x5F, 0x54, 0x5F, 0x5C, 0x00 }, // SLOAD and TLOAD
    };
    var a = Asm{};
    a.push(0);
    a.push(0);
    a.push(0);
    a.push(0);
    a.push(addrWord(0x20));
    a.push(100_000);
    a.op(0xFA);
    a.mstoreAt(0);
    a.op(0x5A);
    a.mstoreAt(0x20);
    a.returnMemory(0x40);
    for (writers) |writer| {
        const contracts = [_]Contract{
            .{ .address = addr(0x10), .code = a.code() },
            .{ .address = addr(0x20), .code = writer, .balance = 10 },
        };
        var run = try expectTiersAgree(allocator, &contracts, .{ .to = addr(0x10) });
        run.deinit(allocator);
    }
}

test "tiers agree: EIP-7702 delegated code and Osaka CLZ and P256VERIFY" {
    const allocator = std.testing.allocator;
    // The delegate: CLZ of calldata word 0, a P256VERIFY call on 160 bytes of
    // calldata, and the storage write happens in the delegating account.
    var a = Asm{};
    a.push(0);
    a.op(0x35);
    a.op(0x1E);
    a.mstoreAt(0);
    a.push(0);
    a.op(0x51);
    a.push(0);
    a.op(0x55);
    a.push(160);
    a.push(0);
    a.push(0x100);
    a.op(0x37);
    a.push(0x20);
    a.push(0x20);
    a.push(160);
    a.push(0x100);
    a.push(0x100); // P256VERIFY
    a.push(20_000);
    a.op(0xFA);
    a.mstoreAt(0x40);
    a.op(0x3D);
    a.mstoreAt(0x60);
    a.op(0x5A);
    a.mstoreAt(0x80);
    a.returnMemory(0xA0);

    const designator = [_]u8{ 0xEF, 0x01, 0x00 } ++ addr(0x20).bytes;
    const contracts = [_]Contract{
        .{ .address = addr(0x10), .code = &designator },
        .{ .address = addr(0x20), .code = a.code() },
    };
    const input = @as([8]u8, @splat(0)) ++ @as([152]u8, @splat(0x3C));
    var delegated = try expectTiersAgree(allocator, &contracts, .{ .to = addr(0x10), .input = &input });
    defer delegated.deinit(allocator);
    try std.testing.expect(delegated.first.success);
    var direct = try expectTiersAgree(allocator, &contracts, .{ .to = addr(0x20), .input = &input });
    defer direct.deinit(allocator);
    try std.testing.expect(direct.first.success);
}

test "tiers agree: a hot loop promotes in the middle of the call (OSR)" {
    const allocator = std.testing.allocator;
    // sum = 0; i = iterations; loop: memory[0] += i; sum = keccak-free mix;
    // i -= 1; while i != 0. Stack, memory and gas are all live across the loop
    // head, so on-stack replacement must carry each of them over exactly.
    for ([_]u256{ 10, 600, 1000, 5000 }) |iterations| {
        var a = Asm{};
        a.push(0x1234); // a value that stays below the loop's own items
        a.push(iterations);
        const head = a.label();
        a.op(0x80); // DUP1 i
        a.push(0);
        a.op(0x51); // MLOAD
        a.op(0x01);
        a.push(3);
        a.op(0x02);
        a.mstoreAt(0);
        a.op(0x80);
        a.push(0x20);
        a.op(0x53); // MSTORE8 grows memory use beyond one word
        a.push(1);
        a.op(0x90);
        a.op(0x03); // i - 1
        a.op(0x80);
        a.pushPc(head);
        a.op(0x57);
        a.op(0x50);
        a.mstoreAt(0x40); // the value pushed before the loop
        a.op(0x5A);
        a.mstoreAt(0x60);
        a.returnMemory(0x80);

        var run = try expectTiersAgree(allocator, &.{.{ .address = addr(0x10), .code = a.code() }}, .{ .to = addr(0x10), .gas = 2_000_000 });
        defer run.deinit(allocator);
        try std.testing.expect(run.first.success);
        try std.testing.expectEqual(@as(u256, 0x1234), std.mem.readInt(u256, run.first.output[0x40..0x60], .big));
        // The loop body is the one block reached more than once: its second
        // iteration publishes it and the rest run in Tier 1. The block before the
        // loop and the one after it ran once and stay untranslated.
        try std.testing.expectEqual(@as(usize, 1), run.published_after_first);
    }
}

test "tiers agree: OSR out of gas, in nested calls and in init code" {
    const allocator = std.testing.allocator;
    // An endless counting loop that writes storage every iteration: it promotes,
    // then runs out of gas in Tier 1 and everything is reverted.
    var spinner = Asm{};
    spinner.push(0);
    const spin = spinner.label();
    spinner.push(1);
    spinner.op(0x01);
    spinner.op(0x80);
    spinner.push(0);
    spinner.op(0x55);
    spinner.pushPc(spin);
    spinner.op(0x56);

    // A bounded loop that returns its counter and the gas left.
    var counter = Asm{};
    counter.push(0);
    const count = counter.label();
    counter.push(1);
    counter.op(0x01);
    counter.op(0x80);
    counter.push(4000);
    counter.op(0x11); // GT: 4000 > counter
    counter.pushPc(count);
    counter.op(0x57);
    counter.mstoreAt(0);
    counter.op(0x5A);
    counter.mstoreAt(0x20);
    counter.returnMemory(0x40);

    // Calls the spinner (fails), the counter twice, and creates a contract whose
    // init code is the counter loop.
    var outer = Asm{};
    for ([_]u8{ 0x20, 0x21, 0x21 }) |target| {
        outer.push(0x40);
        outer.push(@as(u256, target) * 0x40);
        outer.push(0);
        outer.push(0);
        outer.push(0);
        outer.push(addrWord(target));
        outer.push(400_000);
        outer.op(0xF1);
        outer.op(0x50);
    }
    outer.push(counter.len);
    outer.push(0x400);
    outer.push(0x1000);
    outer.op(0x39); // CODECOPY placeholder length is patched below
    const codecopy_offset_at = outer.len - 1 - 3 - 3;
    outer.push(counter.len);
    outer.push(0x1000);
    outer.push(0);
    outer.op(0xF0);
    outer.mstoreAt(0);
    outer.op(0x5A);
    outer.mstoreAt(0x20);
    outer.returnMemory(0x1000);
    // Append the counter loop as data and point CODECOPY at it.
    const data_at = outer.len;
    outer.ops(counter.code());
    outer.bytes[codecopy_offset_at + 1] = @intCast(data_at >> 8);
    outer.bytes[codecopy_offset_at + 2] = @intCast(data_at & 0xFF);

    const contracts = [_]Contract{
        .{ .address = addr(0x10), .code = outer.code() },
        .{ .address = addr(0x20), .code = spinner.code() },
        .{ .address = addr(0x21), .code = counter.code() },
    };
    var run = try expectTiersAgree(allocator, &contracts, .{ .to = addr(0x10), .gas = 3_000_000 });
    defer run.deinit(allocator);
    try std.testing.expect(run.first.success);
    // The loops of the spinner and of the counter were both published during the first call.
    try std.testing.expect(run.published_after_first >= 2);

    var alone = try expectTiersAgree(allocator, &contracts, .{ .to = addr(0x20), .gas = 300_000 });
    defer alone.deinit(allocator);
    try std.testing.expect(!alone.first.success);
    try std.testing.expectEqual(@as(u64, 0), alone.first.gas_left);
}

test "tiers agree: generated programs" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x7143_D1FF);
    const random = prng.random();

    // A callee for the generated CALLs: returns its calldata size and writes storage.
    const callee = [_]u8{ 0x36, 0x5F, 0x52, 0x36, 0x60, 0x01, 0x55, 0x60, 0x20, 0x5F, 0xF3 };

    var code: [160]u8 = undefined;
    var round: usize = 0;
    while (round < 1500) : (round += 1) {
        var len: usize = 0;
        // Start with a full hand of small values so most instructions have operands.
        while (len < 24) : (len += 2) {
            code[len] = 0x60;
            code[len + 1] = random.uintLessThan(u8, 0x60);
        }
        var jumpdests: [16]u8 = undefined;
        var jumpdest_count: usize = 0;
        while (len + 34 < code.len) {
            switch (random.uintLessThan(u8, 20)) {
                0...5 => {
                    code[len] = 0x60;
                    code[len + 1] = random.uintLessThan(u8, 0x80);
                    len += 2;
                },
                6 => {
                    const size = random.intRangeAtMost(u8, 2, 32);
                    code[len] = 0x5F + size;
                    random.bytes(code[len + 1 ..][0..size]);
                    len += 1 + @as(usize, size);
                },
                7 => {
                    if (jumpdest_count < jumpdests.len) {
                        jumpdests[jumpdest_count] = @intCast(len);
                        jumpdest_count += 1;
                    }
                    code[len] = 0x5B;
                    len += 1;
                },
                8 => {
                    // A jump to a known JUMPDEST, forward or backward, usually conditional.
                    const target = if (jumpdest_count > 0) jumpdests[random.uintLessThan(usize, jumpdest_count)] else random.int(u8);
                    code[len] = 0x60;
                    code[len + 1] = target;
                    code[len + 2] = if (random.uintLessThan(u8, 4) == 0) 0x56 else 0x57;
                    len += 3;
                },
                9, 10 => {
                    code[len] = 0x80 + random.uintLessThan(u8, 32); // DUP or SWAP
                    len += 1;
                },
                11 => {
                    // A call to the callee, a precompile or an empty account.
                    const targets = [_]u8{ 0x20, 0x20, 0x01, 0x02, 0x04, 0x05, 0x99 };
                    const kinds = [_]u8{ 0xF1, 0xF2, 0xF4, 0xFA };
                    const kind = kinds[random.uintLessThan(usize, kinds.len)];
                    const prefix = [_]u8{ 0x60, 0x20, 0x60, 0x40, 0x60, 0x20, 0x5F };
                    @memcpy(code[len..][0..prefix.len], &prefix);
                    len += prefix.len;
                    if (kind == 0xF1 or kind == 0xF2) {
                        code[len] = 0x60;
                        code[len + 1] = random.uintLessThan(u8, 3);
                        len += 2;
                    }
                    // PUSH2 target: the callee at `addr(0x20)`, else a low address.
                    const target = targets[random.uintLessThan(usize, targets.len)];
                    code[len] = 0x61;
                    code[len + 1] = if (target == 0x20) 0xAA else 0x00;
                    code[len + 2] = target;
                    code[len + 3] = 0x61;
                    code[len + 4] = random.int(u8);
                    code[len + 5] = random.int(u8);
                    code[len + 6] = kind;
                    len += 7;
                },
                else => {
                    // Any byte at all: defined, undefined, terminating.
                    code[len] = random.int(u8);
                    len += 1;
                },
            }
        }
        const contracts = [_]Contract{
            .{ .address = addr(0x10), .code = code[0..len], .balance = 100 },
            .{ .address = addr(0x20), .code = &callee },
        };
        const gas: u64 = if (round % 3 == 0) 60_000 else 400_000;
        var run = expectTiersAgree(allocator, &contracts, .{ .to = addr(0x10), .gas = gas, .input = &@as([40]u8, @splat(0x11)) }) catch |err| {
            std.log.err("tier mismatch in generated program {d}: {x}", .{ round, code[0..len] });
            return err;
        };
        run.deinit(allocator);
    }
}

test "tiers agree: trailing PUSH1..PUSH32 at exact end of bytecode" {
    const allocator = std.testing.allocator;
    // Place a non-zero sentinel right after the sliced bytecode so any
    // out-of-bounds read at `code_end[0]` executes INVALID (0xFE) instead of STOP.
    var buf: [64]u8 = @splat(0xFE);
    for (1..33) |size| {
        const len = 1 + size;
        buf[0] = @intCast(0x5F + size);
        for (1..len) |i| buf[i] = @intCast(i);
        buf[len] = 0xFE;
        var run = try expectTiersAgree(
            allocator,
            &.{.{ .address = addr(0x10), .code = buf[0..len] }},
            .{ .to = addr(0x10) },
        );
        defer run.deinit(allocator);
        try std.testing.expect(run.first.success);
    }
}

test "tiers agree: PUSH1..PUSH32 truncated by the end of bytecode push zero-padded data and stop" {
    const allocator = std.testing.allocator;
    var buf: [40]u8 = undefined;
    // A complete `JUMPDEST PUSH1 0` costs what every truncated variant must cost.
    var whole = try expectTiersAgree(
        allocator,
        &.{.{ .address = addr(0x10), .code = &.{ 0x5B, 0x60, 0x00 } }},
        .{ .to = addr(0x10), .gas = 100_000 },
    );
    defer whole.deinit(allocator);
    try std.testing.expect(whole.first.success);
    for (1..33) |size| {
        // No data byte, half of them, and all but one.
        for ([_]usize{ 0, size / 2, size - 1 }) |present| {
            // JUMPDEST first, so the truncated PUSH is not the frame's first opcode.
            buf[0] = 0x5B;
            buf[1] = @intCast(0x5F + size);
            for (0..present) |i| buf[2 + i] = 0xFF;
            const call: Call = .{ .to = addr(0x10), .gas = 100_000 };
            var run = try expectTiersAgree(
                allocator,
                &.{.{ .address = addr(0x10), .code = buf[0 .. 2 + present] }},
                call,
            );
            defer run.deinit(allocator);
            try std.testing.expect(run.first.success);
            try std.testing.expect(run.second.success);
            // JUMPDEST and the PUSH are charged; the implicit STOP is free.
            try std.testing.expectEqual(whole.first.gas_left, run.first.gas_left);
            try std.testing.expectEqual(@as(usize, 0), run.first.output.len);
        }
    }
}

test "tiers agree: init code that ends in a truncated PUSH32 deploys empty code" {
    const allocator = std.testing.allocator;
    // MSTORE a word whose first byte is PUSH32, then CREATE with that one byte as
    // init code: it runs from a per-frame copy, not from database-owned code.
    const code = [_]u8{0x7F} ++ [_]u8{0x7F} ++ @as([31]u8, @splat(0)) ++ [_]u8{
        0x5F, 0x52, // PUSH0 MSTORE
        0x60, 0x01, 0x5F, 0x5F, 0xF0, // PUSH1 1 PUSH0 PUSH0 CREATE
        0x5F, 0x55, // PUSH0 SSTORE
        0x00,
    };
    var run = try expectTiersAgree(
        allocator,
        &.{.{ .address = addr(0x10), .code = &code }},
        .{ .to = addr(0x10) },
    );
    defer run.deinit(allocator);
    try std.testing.expect(run.first.success);
    // Slot 0 of the caller holds the new contract's address.
    try std.testing.expect(run.first.state[0] != 0);
}

test "fast delegatecall and staticcall halt OOG on cold address gas shortage" {
    const allocator = std.testing.allocator;
    // Matches EEST test_value_transfer_gas_calculation[gas_shortage_1-callee_opcode_DELEGATECALL]
    // and the analogous STATICCALL cold-target case with track_state_dump=false so the
    // native register-ABI fast path is active.
    const FastEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .track_state_dump = false,
        .enable_cold_tier0 = false,
    });
    const caller = primitives.Address.fromU256(0x1001);
    const outer = primitives.Address.fromU256(0x2002);
    const mid = primitives.Address.fromU256(0x3003);
    const cold_empty = primitives.Address.fromU256(0xc0f6dc9e5836f54caadbf59cc69346c508e1992b);
    const cold_code = primitives.Address.fromU256(0xd0f6dc9e5836f54caadbf59cc69346c508e1992b);

    // Sub-callee: PUSH0 PUSH0 PUSH0 PUSH0 PUSH20 <target> GAS <DELEGATECALL|STATICCALL>
    // Static cost of pushes+GAS+opcode = 4*2 + 3 + 2 + 100 = 113; cold surcharge = 2500 -> needs 2613.
    // Forwarding 2612 (0x0a34) is 1 gas short of the cold surcharge and MUST OOG (subcall returns 0).
    for ([_]struct { op: u8, target: primitives.Address }{
        .{ .op = 0xF4, .target = cold_empty },
        .{ .op = 0xFA, .target = cold_code },
    }) |tc| {
        var mid_asm = Asm{};
        mid_asm.ops(&.{ 0x5F, 0x5F, 0x5F, 0x5F });
        mid_asm.push(tc.target.toU256());
        mid_asm.ops(&.{ 0x5A, tc.op });

        // Outer: CALL(gas=2612, mid, value=0, 0, 0, 0, 0); SSTORE(0, result)
        var outer_asm = Asm{};
        outer_asm.ops(&.{ 0x5F, 0x5F, 0x5F, 0x5F, 0x5F });
        outer_asm.push(mid.toU256());
        outer_asm.push(2612);
        outer_asm.op(0xF1);
        outer_asm.ops(&.{ 0x5F, 0x55 });

        var db = evm.Database.init(allocator);
        defer db.deinit();
        const zero_hash: [32]u8 = @splat(0);
        try db.set_account(caller.bytes, .{ .balance = 10_000_000_000, .nonce = 0, .code_hash = zero_hash, .storage_root = zero_hash });
        const outer_hash = try db.set_code(outer_asm.code());
        try db.set_account(outer.bytes, .{ .balance = 0, .nonce = 1, .code_hash = outer_hash, .storage_root = zero_hash });
        const mid_hash = try db.set_code(mid_asm.code());
        try db.set_account(mid.bytes, .{ .balance = 0, .nonce = 1, .code_hash = mid_hash, .storage_root = zero_hash });
        const target_hash = try db.set_code(&.{0x00});
        try db.set_account(cold_code.bytes, .{ .balance = 0, .nonce = 1, .code_hash = target_hash, .storage_root = zero_hash });

        var vm: FastEvm = undefined;
        try vm.initInPlace(allocator, &db, .{
            .number = 1,
            .timestamp = 1000,
            .gas_limit = 30_000_000,
            .coinbase = primitives.ZERO_ADDRESS,
            .base_fee = 7,
            .prev_randao = zero_hash,
            .chain_id = 1,
            .difficulty = 0,
            .blob_base_fee = 1,
            .blob_versioned_hashes = &.{},
        }, .{ .gas_limit = 500_000, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1 }, 10, caller);
        defer vm.deinit();

        var res = vm.call(.{ .call = .{
            .caller = caller,
            .to = outer,
            .value = 0,
            .input = &.{},
            .gas = 500_000,
        } });
        defer res.deinit(allocator);

        try std.testing.expect(res.success);
        // Sub-call MUST have run out of gas and returned 0 (stored in slot 0 of outer).
        const stored = try db.get_storage(outer.bytes, 0);
        try std.testing.expectEqual(@as(u256, 0), stored);
    }
}
