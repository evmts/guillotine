//! Transaction-level tests of `Evm`: the CALL, STATICCALL and DELEGATECALL entry
//! points, `simulate`, rollback of the state a failing frame changed, the
//! no-allocation rollback primitives, sender nonce rules, gas fee payment
//! (EIP-1559 burn and tip, legacy pricing), and the EIP-4788 and EIP-2935 system
//! contracts filled by `beginBlock`. Every test builds its own database and runs
//! real bytecode through the public API.

const std = @import("std");
const testing = std.testing;
const primitives = @import("voltaire");
const Address = primitives.Address;
const Evm = @import("evm.zig").Evm;
const eips = @import("eips_and_hardforks/eips.zig");
const BlockInfo = @import("block/block_info.zig").BlockInfo(.{});
const Database = @import("storage/database.zig").Database;
const Account = @import("storage/database_interface_account.zig").Account;
const TransactionContext = @import("block/transaction_context.zig").TransactionContext;
const Opcode = @import("opcodes/opcode_data.zig").Opcode;
const beacon_roots = @import("eips_and_hardforks/beacon_roots.zig");
const historical_block_hashes = @import("eips_and_hardforks/historical_block_hashes.zig");

const TestEvm = Evm(.{});
const BerlinEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .BERLIN } });

const zero_hash = @as([32]u8, @splat(0));
const gwei: u256 = 1_000_000_000;
const test_sender = testAddress(0x10);
const test_coinbase = testAddress(0xC0);
const test_contract = testAddress(0x20);
const test_other = testAddress(0x30);
const test_third = testAddress(0x40);

fn testAddress(tag: u8) Address {
    return .{ .bytes = [_]u8{tag} ++ @as([19]u8, @splat(0)) };
}

/// The 32-byte word CALLER, ADDRESS and SSTORE of an address produce.
fn addressWord(address: Address) u256 {
    return std.mem.readInt(u160, &address.bytes, .big);
}

/// A 32-byte big-endian calldata word.
fn wordBytes(value: u256) [32]u8 {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .big);
    return bytes;
}

fn outputWord(result: *const TestEvm.CallResult, index: usize) !u256 {
    const start = index * 32;
    if (result.output.len < start + 32) return error.WordNotReturned;
    return std.mem.readInt(u256, result.output[start..][0..32], .big);
}

fn contractAddress(creator: Address, nonce: u64) !Address {
    return Address.getContractAddress(testing.allocator, creator, nonce);
}

/// Test-only bytecode builder. Pushes use the narrowest PUSHn (every PUSHn costs 3 gas).
const Code = struct {
    code: [1024]u8 = undefined,
    len: usize = 0,

    const CallArgs = struct {
        /// Null forwards all gas with the GAS opcode.
        gas: ?u256 = null,
        to: Address,
        value: u256 = 0,
        in_offset: u256 = 0,
        in_size: u256 = 0,
        out_offset: u256 = 0,
        out_size: u256 = 0,
    };

    fn byte(self: *Code, value: u8) !void {
        if (self.len == self.code.len) return error.ProgramTooLong;
        self.code[self.len] = value;
        self.len += 1;
    }

    fn op(self: *Code, opcode: Opcode) !void {
        try self.byte(@backingInt(opcode));
    }

    fn push(self: *Code, value: u256) !void {
        const bytes = wordBytes(value);
        var first: usize = 0;
        while (first < 31 and bytes[first] == 0) first += 1;
        try self.byte(@backingInt(Opcode.PUSH1) + @as(u8, @intCast(31 - first)));
        for (bytes[first..]) |b| try self.byte(b);
    }

    fn pushAddress(self: *Code, address: Address) !void {
        try self.push(addressWord(address));
    }

    /// SSTORE(slot, value).
    fn store(self: *Code, slot: u256, value: u256) !void {
        try self.push(value);
        try self.push(slot);
        try self.op(.SSTORE);
    }

    /// Stores the top stack item at `slot`.
    fn storeTop(self: *Code, slot: u256) !void {
        try self.push(slot);
        try self.op(.SSTORE);
    }

    /// CALL, CALLCODE, DELEGATECALL or STATICCALL; leaves the success flag on the stack.
    fn call(self: *Code, opcode: Opcode, args: CallArgs) !void {
        try self.push(args.out_size);
        try self.push(args.out_offset);
        try self.push(args.in_size);
        try self.push(args.in_offset);
        if (opcode == .CALL or opcode == .CALLCODE) try self.push(args.value);
        try self.pushAddress(args.to);
        if (args.gas) |gas| try self.push(gas) else try self.op(.GAS);
        try self.op(opcode);
    }

    /// CREATE of the `init_code.len <= 32` bytes `init_code` with `value`; leaves the
    /// created address (or 0) on the stack.
    fn create(self: *Code, init_code: []const u8, value: u256) !void {
        if (init_code.len > 32) return error.InitCodeTooLong;
        var chunk: [32]u8 = @splat(0);
        @memcpy(chunk[0..init_code.len], init_code);
        try self.push(std.mem.readInt(u256, &chunk, .big));
        try self.push(0);
        try self.op(.MSTORE);
        try self.push(init_code.len);
        try self.push(0);
        try self.push(value);
        try self.op(.CREATE);
    }

    /// Returns the top `count` stack items, the top item first.
    fn returnTop(self: *Code, count: u8) !void {
        for (0..count) |index| {
            try self.push(index * 32);
            try self.op(.MSTORE);
        }
        try self.returnMemory(@as(u256, count) * 32);
    }

    /// RETURN(0, size).
    fn returnMemory(self: *Code, size: u256) !void {
        try self.push(size);
        try self.push(0);
        try self.op(.RETURN);
    }

    /// REVERT(0, 0).
    fn revertEmpty(self: *Code) !void {
        try self.push(0);
        try self.push(0);
        try self.op(.REVERT);
    }

    fn slice(self: *const Code) []const u8 {
        return self.code[0..self.len];
    }
};

/// The transaction environment of `World.run`. The defaults are a free transaction
/// (gas price 0, base fee 0) from `test_sender`.
const Env = struct {
    origin: Address = test_sender,
    /// Null derives the EIP-1559 effective gas price from `max_fee_per_gas`.
    gas_price: ?u256 = 0,
    base_fee: u256 = 0,
    max_fee_per_gas: ?u256 = null,
    max_priority_fee_per_gas: u256 = 0,
};

fn testBlock(base_fee: u256) BlockInfo {
    return .{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = test_coinbase,
        .base_fee = base_fee,
        .prev_randao = zero_hash,
    };
}

fn testContext(env: Env) TransactionContext {
    return .{
        .gas_limit = 1_000_000,
        .coinbase = test_coinbase,
        .chain_id = 1,
        .max_fee_per_gas = env.max_fee_per_gas,
        .max_priority_fee_per_gas = env.max_priority_fee_per_gas,
    };
}

/// A top-level CALL from `test_sender`.
fn callTx(to: Address, value: u256, input: []const u8, gas: u64) TestEvm.CallParams {
    return .{ .call = .{ .caller = test_sender, .to = to, .value = value, .input = input, .gas = gas } };
}

/// A top-level CREATE from `test_sender`.
fn createTx(init_code: []const u8, gas: u64) TestEvm.CallParams {
    return .{ .create = .{ .caller = test_sender, .value = 0, .init_code = init_code, .gas = gas } };
}

/// Test-only state: a database with funded accounts and contracts.
const World = struct {
    db: Database,

    fn init() World {
        return .{ .db = Database.init(testing.allocator) };
    }

    fn deinit(self: *World) void {
        self.db.deinit();
    }

    /// A contract account with nonce 1 (EIP-161) holding `balance`.
    fn deploy(self: *World, address: Address, code: []const u8, balance: u256) !void {
        const code_hash = try self.db.set_code(code);
        try self.db.set_account(address.bytes, .{
            .balance = balance,
            .nonce = 1,
            .code_hash = code_hash,
            .storage_root = zero_hash,
        });
    }

    fn fund(self: *World, address: Address, balance: u256, nonce: u64) !void {
        try self.db.set_account(address.bytes, .{
            .balance = balance,
            .nonce = nonce,
            .code_hash = zero_hash,
            .storage_root = zero_hash,
        });
    }

    fn account(self: *World, address: Address) !Account {
        return (try self.db.get_account(address.bytes)) orelse error.AccountMissing;
    }

    fn storage(self: *World, address: Address, slot: u256) !u256 {
        return self.db.get_storage(address.bytes, slot);
    }

    /// Runs one transaction; the caller owns the result.
    fn run(self: *World, params: TestEvm.CallParams, env: Env) !TestEvm.CallResult {
        var evm = try TestEvm.init(
            testing.allocator,
            &self.db,
            testBlock(env.base_fee),
            testContext(env),
            env.gas_price,
            env.origin,
        );
        defer evm.deinit();
        return evm.call(params);
    }

    fn simulate(self: *World, params: TestEvm.CallParams) !TestEvm.CallResult {
        var evm = try TestEvm.init(testing.allocator, &self.db, testBlock(0), testContext(.{}), 0, test_sender);
        defer evm.deinit();
        return evm.simulate(params);
    }
};

/// Deploys `inner` at `test_other` and an outer contract at `test_contract` (balance
/// 1000) that CALLs it with `value`, stores the CALL flag in its slot 0 and 1 in its
/// slot 1, and stops. Runs a transaction to the outer contract, which must succeed.
fn runOuterCall(world: *World, inner: *const Code, inner_balance: u256, value: u256) !void {
    try world.deploy(test_other, inner.slice(), inner_balance);
    var outer = Code{};
    try outer.call(.CALL, .{ .to = test_other, .value = value });
    try outer.storeTop(0);
    try outer.store(1, 1);
    try outer.op(.STOP);
    try world.deploy(test_contract, outer.slice(), 1000);
    try world.fund(test_sender, 0, 0);
    var result = try world.run(callTx(test_contract, 0, &.{}, 1_000_000), .{});
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    // The outer frame's own writes stay whatever the inner frame did.
    try testing.expectEqual(@as(u256, 1), try world.storage(test_contract, 1));
}

// ====== Call entry points ======

test "EVM call_handler basic functionality" {
    var world = World.init();
    defer world.deinit();
    try world.deploy(test_contract, &[_]u8{@backingInt(Opcode.STOP)}, 0);
    var evm = try BerlinEvm.init(testing.allocator, &world.db, testBlock(0), testContext(.{}), 0, test_sender);
    defer evm.deinit();

    // inner_call charges no intrinsic gas; STOP costs nothing.
    const result = evm.inner_call(.{ .call = .{
        .caller = test_sender,
        .to = test_contract,
        .value = 0,
        .input = &.{},
        .gas = 1_000_000,
    } });
    try testing.expect(result.success);
    try testing.expectEqual(@as(u64, 1_000_000), result.gas_left);
    try testing.expectEqual(@as(usize, 0), result.output.len);
}

test "EVM staticcall handler prevents state changes" {
    var world = World.init();
    defer world.deinit();
    var code = Code{};
    try code.store(0, 1);
    try code.op(.STOP);
    try world.deploy(test_contract, code.slice(), 0);
    var evm = try BerlinEvm.init(testing.allocator, &world.db, testBlock(0), testContext(.{}), 0, test_sender);
    defer evm.deinit();

    const result = evm.inner_call(.{ .staticcall = .{
        .caller = test_sender,
        .to = test_contract,
        .input = &.{},
        .gas = 1_000_000,
    } });
    // SSTORE in a static context is an exceptional halt (EIP-214): all gas is consumed.
    try testing.expect(!result.success);
    try testing.expect(!result.reverted);
    try testing.expectEqual(@as(u64, 0), result.gas_left);
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 0));
}

test "EVM delegatecall handler preserves caller context" {
    var world = World.init();
    defer world.deinit();
    var code = Code{};
    try code.op(.CALLER);
    try code.returnTop(1);
    try world.deploy(test_contract, code.slice(), 0);
    var evm = try BerlinEvm.init(testing.allocator, &world.db, testBlock(0), testContext(.{}), 0, test_sender);
    defer evm.deinit();

    const original_caller = testAddress(0xAA);
    const result = evm.inner_call(.{ .delegatecall = .{
        .caller = original_caller,
        .to = test_contract,
        .input = &.{},
        .gas = 1_000_000,
    } });
    try testing.expect(result.success);
    try testing.expectEqual(addressWord(original_caller), try outputWord(&result, 0));
    // CALLER 2, PUSH1 0 3, MSTORE 3 + 3 memory, PUSH1 32 3, PUSH1 0 3, RETURN 0.
    try testing.expectEqual(@as(u64, 1_000_000 - 17), result.gas_left);
}

// ====== simulate ======

test "EVM simulate - reverts state changes but returns results" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 1_000_000, 5);
    var code = Code{};
    try code.store(0, 42);
    try code.op(.STOP);
    try world.deploy(test_contract, code.slice(), 0);
    try world.db.set_storage(test_contract.bytes, 0, 999);

    const params = callTx(test_contract, 100, &.{}, 100_000);
    var simulated = try world.simulate(params);
    defer simulated.deinit(testing.allocator);
    try testing.expect(simulated.success);
    // 21000 intrinsic + two PUSH1 + SSTORE of a cold nonzero slot to another nonzero
    // value (2100 cold + 2900 reset, EIP-2929/EIP-2200).
    try testing.expectEqual(@as(u64, 100_000 - 26_006), simulated.gas_left);

    try testing.expectEqual(@as(u256, 1_000_000), (try world.account(test_sender)).balance);
    try testing.expectEqual(@as(u64, 5), (try world.account(test_sender)).nonce);
    try testing.expectEqual(@as(u256, 0), (try world.account(test_contract)).balance);
    try testing.expectEqual(@as(u256, 999), try world.storage(test_contract, 0));

    // The same transaction through `call` commits every change.
    var committed = try world.run(params, .{});
    defer committed.deinit(testing.allocator);
    try testing.expect(committed.success);
    try testing.expectEqual(simulated.gas_left, committed.gas_left);
    try testing.expectEqual(@as(u256, 1_000_000 - 100), (try world.account(test_sender)).balance);
    try testing.expectEqual(@as(u64, 6), (try world.account(test_sender)).nonce);
    try testing.expectEqual(@as(u256, 100), (try world.account(test_contract)).balance);
    try testing.expectEqual(@as(u256, 42), try world.storage(test_contract, 0));
}

test "EVM simulate - works with CREATE operations" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 1_000_000, 10);
    // STOP at once: the created contract has empty code.
    const init_code = [_]u8{ 0x00, 0x00, 0xF3 };
    const expected = try contractAddress(test_sender, 10);

    var simulated = try world.simulate(createTx(&init_code, 100_000));
    defer simulated.deinit(testing.allocator);
    try testing.expect(simulated.success);
    try testing.expectEqual(expected, simulated.created_address.?);
    try testing.expect((try world.db.get_account(expected.bytes)) == null);
    try testing.expectEqual(@as(u64, 10), (try world.account(test_sender)).nonce);

    var committed = try world.run(createTx(&init_code, 100_000), .{});
    defer committed.deinit(testing.allocator);
    try testing.expect(committed.success);
    try testing.expectEqual(expected, committed.created_address.?);
    // EIP-161: a created account starts with nonce 1.
    try testing.expectEqual(@as(u64, 1), (try world.account(expected)).nonce);
    try testing.expectEqual(@as(u64, 11), (try world.account(test_sender)).nonce);
}

test "EVM simulate - handles failures without state changes" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 50, 0);

    // A value above the sender's balance makes the transaction invalid.
    var result = try world.simulate(callTx(test_other, 100, &.{}, 100_000));
    defer result.deinit(testing.allocator);
    try testing.expect(!result.success);
    try testing.expect(!result.reverted);
    try testing.expectEqual(@as(u64, 0), result.gas_left);
    try testing.expectStringStartsWith(result.error_info.?, "invalid transaction");
    try testing.expectEqual(@as(u256, 50), (try world.account(test_sender)).balance);
    try testing.expectEqual(@as(u64, 0), (try world.account(test_sender)).nonce);
    try testing.expect((try world.db.get_account(test_other.bytes)) == null);
}

// ====== Rollback of a failing frame ======

test "journal state application - storage change rollback" {
    var world = World.init();
    defer world.deinit();
    var inner = Code{};
    try inner.store(0x123, 0x789);
    try inner.revertEmpty();
    try world.db.set_storage(test_other.bytes, 0x123, 0x456);

    try runOuterCall(&world, &inner, 0, 0);
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 0));
    try testing.expectEqual(@as(u256, 0x456), try world.storage(test_other, 0x123));
}

test "journal state application - balance change rollback" {
    var world = World.init();
    defer world.deinit();
    var inner = Code{};
    try inner.revertEmpty();

    try runOuterCall(&world, &inner, 50, 300);
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 0));
    try testing.expectEqual(@as(u256, 1000), (try world.account(test_contract)).balance);
    try testing.expectEqual(@as(u256, 50), (try world.account(test_other)).balance);
}

test "journal state application - nonce change rollback" {
    var world = World.init();
    defer world.deinit();
    // CREATE raises the creator's nonce to 2 before the frame reverts.
    var inner = Code{};
    try inner.create(&.{}, 0);
    try inner.op(.POP);
    try inner.revertEmpty();

    try runOuterCall(&world, &inner, 0, 0);
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 0));
    try testing.expectEqual(@as(u64, 1), (try world.account(test_other)).nonce);
    const child = try contractAddress(test_other, 1);
    try testing.expect((try world.db.get_account(child.bytes)) == null);
}

/// Init code that deploys the one-byte code 0x2A.
const deploy_2a = [_]u8{ 0x60, 0x2A, 0x60, 0x00, 0x53, 0x60, 0x01, 0x60, 0x00, 0xF3 };

test "journal state application - code change rollback" {
    const child = try contractAddress(test_other, 1);
    for ([_]bool{ false, true }) |reverts| {
        var world = World.init();
        defer world.deinit();
        var inner = Code{};
        try inner.create(&deploy_2a, 0);
        try inner.op(.POP);
        if (reverts) try inner.revertEmpty() else try inner.op(.STOP);

        try runOuterCall(&world, &inner, 0, 0);
        if (!reverts) {
            try testing.expectEqual(@as(u256, 1), try world.storage(test_contract, 0));
            try testing.expectEqualSlices(u8, &.{0x2A}, try world.db.get_code_by_address(child.bytes));
            continue;
        }
        try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 0));
        try testing.expect((try world.db.get_account(child.bytes)) == null);
    }
}

test "journal state application - multiple changes rollback" {
    var world = World.init();
    defer world.deinit();
    // Storage, a value transfer, a nonce and a new contract's code, then REVERT.
    var inner = Code{};
    try inner.store(0xABC, 0x999);
    try inner.call(.CALL, .{ .to = test_third, .value = 7 });
    try inner.op(.POP);
    try inner.create(&deploy_2a, 0);
    try inner.op(.POP);
    try inner.revertEmpty();
    try world.db.set_storage(test_other.bytes, 0xABC, 0x111);

    try runOuterCall(&world, &inner, 500, 300);
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 0));
    try testing.expectEqual(@as(u256, 0x111), try world.storage(test_other, 0xABC));
    try testing.expectEqual(@as(u256, 1000), (try world.account(test_contract)).balance);
    const other = try world.account(test_other);
    try testing.expectEqual(@as(u256, 500), other.balance);
    try testing.expectEqual(@as(u64, 1), other.nonce);
    try testing.expect((try world.db.get_account(test_third.bytes)) == null);
    const child = try contractAddress(test_other, 1);
    try testing.expect((try world.db.get_account(child.bytes)) == null);
}

test "journal state application - nested snapshots rollback" {
    // The middle frame M (test_contract) writes 200 and calls the inner frame C
    // (test_other), which writes 300. Both slots start at 100.
    for ([_]bool{ false, true }) |outer_reverts| {
        var world = World.init();
        defer world.deinit();
        var inner = Code{};
        try inner.store(0, 300);
        if (outer_reverts) try inner.op(.STOP) else try inner.revertEmpty();
        try world.deploy(test_other, inner.slice(), 0);
        var middle = Code{};
        try middle.store(0, 200);
        try middle.call(.CALL, .{ .to = test_other });
        try middle.storeTop(1);
        if (outer_reverts) try middle.revertEmpty() else try middle.op(.STOP);
        try world.deploy(test_contract, middle.slice(), 0);
        try world.db.set_storage(test_contract.bytes, 0, 100);
        try world.db.set_storage(test_other.bytes, 0, 100);

        var result = try world.run(callTx(test_contract, 0, &.{}, 1_000_000), .{});
        defer result.deinit(testing.allocator);
        if (outer_reverts) {
            // Reverting M also undoes C's committed write.
            try testing.expect(result.reverted);
            try testing.expectEqual(@as(u256, 100), try world.storage(test_contract, 0));
            try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 1));
            try testing.expectEqual(@as(u256, 100), try world.storage(test_other, 0));
            continue;
        }
        // Reverting C keeps M's write.
        try testing.expect(result.success);
        try testing.expectEqual(@as(u256, 200), try world.storage(test_contract, 0));
        try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 1));
        try testing.expectEqual(@as(u256, 100), try world.storage(test_other, 0));
    }
}

test "journal state application - empty journal rollback" {
    var world = World.init();
    defer world.deinit();
    var inner = Code{};
    try inner.revertEmpty();
    try runOuterCall(&world, &inner, 50, 0);
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 0));
    try testing.expectEqual(@as(u256, 50), (try world.account(test_other)).balance);

    // A transaction whose only frame reverts without changes: the sender pays and
    // its nonce rises, nothing else changes.
    var result = try world.run(callTx(test_other, 0, &.{}, 100_000), .{});
    defer result.deinit(testing.allocator);
    try testing.expect(result.reverted);
    try testing.expectEqual(@as(usize, 0), result.output.len);
    try testing.expectEqual(@as(u64, 100_000 - 21_006), result.gas_left);
    try testing.expectEqual(@as(u64, 2), (try world.account(test_sender)).nonce);
    try testing.expectEqual(@as(u256, 50), (try world.account(test_other)).balance);
    try testing.expectEqual(@as(u64, 1), (try world.account(test_other)).nonce);
}

/// Forwards to `std.testing.allocator` while `enabled`; refuses every allocation,
/// resize and remap while not. Frees always forward.
const SwitchAllocator = struct {
    enabled: bool = true,

    fn allocator(self: *SwitchAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *SwitchAllocator = @ptrCast(@alignCast(context));
        if (!self.enabled) return null;
        return testing.allocator.rawAlloc(len, alignment, ret);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *SwitchAllocator = @ptrCast(@alignCast(context));
        if (!self.enabled) return false;
        return testing.allocator.rawResize(memory, alignment, len, ret);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *SwitchAllocator = @ptrCast(@alignCast(context));
        if (!self.enabled) return null;
        return testing.allocator.rawRemap(memory, alignment, len, ret);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        _ = context;
        testing.allocator.rawFree(memory, alignment, ret);
    }
};

test "EVM revert_to_snapshot uses no allocation and fully reverts" {
    // A failing frame is rolled back with `Journal.revert_to_snapshot` and
    // `Database.revert_to_depth`. Both run here with every allocation refused.
    var switch_allocator = SwitchAllocator{};
    const allocator = switch_allocator.allocator();
    var db = Database.init(allocator);
    defer db.deinit();
    var evm = try TestEvm.init(allocator, &db, testBlock(0), testContext(.{}), 0, test_sender);
    defer evm.deinit();

    const address = testAddress(0xAA);
    try db.set_storage(address.bytes, 1, 0x1111);
    try db.set_storage(address.bytes, 2, 0x2222);
    var before = Account.zero();
    before.balance = 123456;
    before.nonce = 7;
    try db.set_account(address.bytes, before);

    const depth = db.snapshot_depth();
    _ = try db.create_snapshot();
    const snapshot = try evm.create_snapshot();
    try evm.journal.record_storage_change(snapshot, address, 1, 0x1111);
    try db.set_storage(address.bytes, 1, 0xAAAA);
    try evm.journal.record_storage_change(snapshot, address, 2, 0x2222);
    try db.set_storage(address.bytes, 2, 0xBBBB);
    try evm.journal.record_balance_change(snapshot, address, before.balance);
    try evm.journal.record_nonce_change(snapshot, address, before.nonce);
    var after = before;
    after.balance = 999999;
    after.nonce = 9;
    try db.set_account(address.bytes, after);
    try testing.expectEqual(@as(u256, 0xAAAA), try db.get_storage(address.bytes, 1));
    try testing.expectEqual(@as(usize, 4), evm.journal.entry_count());

    switch_allocator.enabled = false;
    evm.journal.revert_to_snapshot(snapshot);
    db.revert_to_depth(depth);
    switch_allocator.enabled = true;

    try testing.expectEqual(@as(u256, 0x1111), try db.get_storage(address.bytes, 1));
    try testing.expectEqual(@as(u256, 0x2222), try db.get_storage(address.bytes, 2));
    const reverted = (try db.get_account(address.bytes)).?;
    try testing.expectEqual(@as(u256, 123456), reverted.balance);
    try testing.expectEqual(@as(u64, 7), reverted.nonce);
    try testing.expectEqual(@as(usize, 0), evm.journal.entry_count());
    try testing.expectEqual(@as(?u256, null), evm.journal.get_original_storage(address, 1));
    try testing.expectEqual(depth, db.snapshot_depth());
}

// ====== System contracts ======

test "EIP-4788: beacon block root storage and retrieval" {
    var world = World.init();
    defer world.deinit();
    const beacon = beacon_roots.BEACON_ROOTS_ADDRESS;
    try world.deploy(beacon, &beacon_roots.BEACON_ROOTS_CODE, 0);
    try world.fund(test_sender, 0, 0);
    const root = [32]u8{
        0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0,
        0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0,
    };
    const timestamp: u64 = 1710338135;
    var block = testBlock(0);
    block.number = 19426587;
    block.timestamp = timestamp;
    block.beacon_root = root;

    var evm = try TestEvm.init(testing.allocator, &world.db, block, testContext(.{}), 0, test_sender);
    defer evm.deinit();
    try evm.beginBlock();
    // Ring slot `timestamp % 8191` holds the timestamp, the slot 8191 above it the root.
    const slot: u256 = timestamp % beacon_roots.HISTORY_BUFFER_LENGTH;
    try testing.expectEqual(@as(u256, timestamp), try world.storage(beacon, slot));
    try testing.expectEqual(std.mem.readInt(u256, &root, .big), try world.storage(beacon, slot + 8191));

    // The contract's `get` returns the root for the stored timestamp.
    const query = wordBytes(timestamp);
    var found = evm.call(callTx(beacon, 0, &query, 100_000));
    defer found.deinit(testing.allocator);
    try testing.expect(found.success);
    try testing.expectEqualSlices(u8, &root, found.output);

    // A timestamp the ring does not hold reverts.
    const missing = wordBytes(timestamp + 1);
    var refused = evm.call(callTx(beacon, 0, &missing, 100_000));
    defer refused.deinit(testing.allocator);
    try testing.expect(refused.reverted);
}

fn historyQuery(evm: *TestEvm, number: u256) !TestEvm.CallResult {
    const query = wordBytes(number);
    return evm.call(callTx(historical_block_hashes.HISTORY_CONTRACT_ADDRESS, 0, &query, 100_000));
}

fn parentHash(number: u64) [32]u8 {
    return @splat(@as(u8, @intCast(number % 251)) + 1);
}

test "EIP-2935: historical block hashes via system contract" {
    var world = World.init();
    defer world.deinit();
    const history = historical_block_hashes.HISTORY_CONTRACT_ADDRESS;
    try world.deploy(history, &historical_block_hashes.HISTORY_CODE, 0);
    try world.fund(test_sender, 0, 0);
    var evm = try TestEvm.init(testing.allocator, &world.db, testBlock(0), testContext(.{}), 0, test_sender);
    defer evm.deinit();
    // Blocks 9998..10001 store the hashes of blocks 9997..10000.
    var number: u64 = 9998;
    while (number <= 10001) : (number += 1) {
        var block = testBlock(0);
        block.number = number;
        block.parent_hash = parentHash(number - 1);
        evm.setBlockInfo(block);
        try evm.beginBlock();
    }
    const latest = parentHash(10000);
    try testing.expectEqual(std.mem.readInt(u256, &latest, .big), try world.storage(history, 10000 % 8191));

    for ([_]u64{ 9997, 9999, 10000 }) |requested| {
        var result = try historyQuery(&evm, requested);
        defer result.deinit(testing.allocator);
        try testing.expect(result.success);
        const expected = parentHash(requested);
        try testing.expectEqualSlices(u8, &expected, result.output);
    }
    // The oldest block in the window (10001 - 8191) was never written: zero.
    var oldest = try historyQuery(&evm, 1810);
    defer oldest.deinit(testing.allocator);
    try testing.expect(oldest.success);
    try testing.expectEqualSlices(u8, &zero_hash, oldest.output);
    // Block 1809 shares its slot with block 10000 but is outside the window; the
    // current block is not served either.
    for ([_]u64{ 1809, 10001 }) |requested| {
        var result = try historyQuery(&evm, requested);
        defer result.deinit(testing.allocator);
        try testing.expect(result.reverted);
    }
}

// ====== End-to-end message calls ======

test "E2E STATICCALL - read-only enforcement" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 1_000_000, 0);
    var writer = Code{};
    try writer.store(0, 0x42);
    try writer.push(1);
    try writer.returnTop(1);
    try world.deploy(test_contract, writer.slice(), 0);
    var reader = Code{};
    try reader.push(0);
    try reader.op(.SLOAD);
    try reader.returnTop(1);
    try world.deploy(test_other, reader.slice(), 0);
    try world.db.set_storage(test_other.bytes, 0, 0x1234);
    // A value-bearing CALL from inside a static context.
    var payer = Code{};
    try payer.call(.CALL, .{ .to = test_other, .value = 1 });
    try payer.returnTop(1);
    try world.deploy(test_third, payer.slice(), 100);

    const static_to = struct {
        fn params(to: Address) TestEvm.CallParams {
            return .{ .staticcall = .{ .caller = test_sender, .to = to, .input = &.{}, .gas = 100_000 } };
        }
    }.params;

    var write = try world.run(static_to(test_contract), .{});
    defer write.deinit(testing.allocator);
    try testing.expect(!write.success and !write.reverted);
    try testing.expectEqual(@as(u64, 0), write.gas_left);
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 0));

    var read = try world.run(static_to(test_other), .{});
    defer read.deinit(testing.allocator);
    try testing.expect(read.success);
    try testing.expectEqual(@as(usize, 32), read.output.len);
    try testing.expectEqual(@as(u256, 0x1234), try outputWord(&read, 0));

    var pay = try world.run(static_to(test_third), .{});
    defer pay.deinit(testing.allocator);
    try testing.expect(!pay.success and !pay.reverted);
    try testing.expectEqual(@as(u256, 100), (try world.account(test_third)).balance);
    try testing.expectEqual(@as(u256, 0), (try world.account(test_other)).balance);
}

test "E2E DELEGATECALL - context preservation" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 1_000_000, 0);
    // Stores CALLER, ADDRESS, the first calldata word and CALLVALUE in slots 0..3.
    var implementation = Code{};
    try implementation.op(.CALLER);
    try implementation.storeTop(0);
    try implementation.op(.ADDRESS);
    try implementation.storeTop(1);
    try implementation.push(0);
    try implementation.op(.CALLDATALOAD);
    try implementation.storeTop(2);
    try implementation.op(.CALLVALUE);
    try implementation.storeTop(3);
    try implementation.push(1);
    try implementation.returnTop(1);
    try world.deploy(test_other, implementation.slice(), 0);
    // Copies its calldata to memory and DELEGATECALLs the implementation with it.
    var proxy = Code{};
    try proxy.push(32);
    try proxy.push(0);
    try proxy.push(0);
    try proxy.op(.CALLDATACOPY);
    try proxy.call(.DELEGATECALL, .{ .to = test_other, .in_size = 32, .out_size = 32 });
    try proxy.op(.POP);
    try proxy.returnMemory(32);
    try world.deploy(test_contract, proxy.slice(), 0);

    const input = wordBytes(0xABCDEF);
    var result = try world.run(callTx(test_contract, 5, &input, 200_000), .{});
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(u256, 1), try outputWord(&result, 0));
    try testing.expectEqual(addressWord(test_sender), try world.storage(test_contract, 0));
    try testing.expectEqual(addressWord(test_contract), try world.storage(test_contract, 1));
    try testing.expectEqual(@as(u256, 0xABCDEF), try world.storage(test_contract, 2));
    try testing.expectEqual(@as(u256, 5), try world.storage(test_contract, 3));
    try testing.expectEqual(@as(u256, 5), (try world.account(test_contract)).balance);
    for (0..4) |slot| try testing.expectEqual(@as(u256, 0), try world.storage(test_other, slot));
}

test "E2E CALL with value transfer" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 10_000_000, 0);
    var receiver = Code{};
    try receiver.op(.CALLVALUE);
    try receiver.storeTop(0);
    try receiver.op(.CALLER);
    try receiver.storeTop(1);
    try receiver.push(1);
    try receiver.returnTop(1);
    try world.deploy(test_contract, receiver.slice(), 1000);

    const amount: u256 = 123456;
    var result = try world.run(callTx(test_contract, amount, &.{}, 100_000), .{});
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(u256, 10_000_000 - amount), (try world.account(test_sender)).balance);
    try testing.expectEqual(@as(u256, 1000 + amount), (try world.account(test_contract)).balance);
    try testing.expectEqual(amount, try world.storage(test_contract, 0));
    try testing.expectEqual(addressWord(test_sender), try world.storage(test_contract, 1));
}

test "E2E nested calls - CALL -> DELEGATECALL -> STATICCALL" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 1_000_000, 0);
    // final: returns [0x99, CALLER].
    var final = Code{};
    try final.op(.CALLER);
    try final.push(0x99);
    try final.returnTop(2);
    try world.deploy(test_third, final.slice(), 0);
    // middle: STATICCALLs final and returns its 64 bytes.
    var middle = Code{};
    try middle.call(.STATICCALL, .{ .to = test_third, .out_size = 64 });
    try middle.op(.POP);
    try middle.returnMemory(64);
    try world.deploy(test_other, middle.slice(), 0);
    // entry: DELEGATECALLs middle, writes its own slot 0 and returns the 64 bytes.
    var entry = Code{};
    try entry.call(.DELEGATECALL, .{ .to = test_other, .out_size = 64 });
    try entry.op(.POP);
    try entry.store(0, 0xAA);
    try entry.returnMemory(64);
    try world.deploy(test_contract, entry.slice(), 0);

    var result = try world.run(callTx(test_contract, 0, &.{}, 500_000), .{});
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 64), result.output.len);
    try testing.expectEqual(@as(u256, 0x99), try outputWord(&result, 0));
    // middle runs in entry's context, so final's caller is entry.
    try testing.expectEqual(addressWord(test_contract), try outputWord(&result, 1));
    try testing.expectEqual(@as(u256, 0xAA), try world.storage(test_contract, 0));
    try testing.expectEqual(@as(u256, 0), try world.storage(test_other, 0));
    try testing.expectEqual(@as(u256, 0), try world.storage(test_third, 0));
}

test "E2E call types - gas consumption differences" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 10_000_000, 0);
    var code = Code{};
    try code.push(1);
    try code.returnTop(1);
    try world.deploy(test_contract, code.slice(), 0);

    const gas: u64 = 100_000;
    const kinds = [_]TestEvm.CallParams{
        callTx(test_contract, 0, &.{}, gas),
        .{ .staticcall = .{ .caller = test_sender, .to = test_contract, .input = &.{}, .gas = gas } },
        .{ .delegatecall = .{ .caller = test_sender, .to = test_contract, .input = &.{}, .gas = gas } },
    };
    // A top-level frame pays the 21000 intrinsic gas whatever its kind, plus
    // 4 PUSH1, MSTORE and one word of memory: 18.
    for (kinds) |params| {
        var result = try world.run(params, .{});
        defer result.deinit(testing.allocator);
        try testing.expect(result.success);
        try testing.expectEqual(@as(u64, 21_018), gas - result.gas_left);
        try testing.expectEqual(@as(u256, 1), try outputWord(&result, 0));
    }
}

test "E2E CALL failure scenarios" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 100, 0);
    var code = Code{};
    try code.revertEmpty();
    try world.deploy(test_contract, code.slice(), 0);

    // REVERT returns the gas it did not use: 21000 intrinsic + two PUSH1.
    var reverted = try world.run(callTx(test_contract, 0, &.{}, 100_000), .{});
    defer reverted.deinit(testing.allocator);
    try testing.expect(!reverted.success and reverted.reverted);
    try testing.expectEqual(@as(u64, 100_000 - 21_006), reverted.gas_left);
    try testing.expectEqual(@as(u64, 1), (try world.account(test_sender)).nonce);

    // A value above the balance makes the transaction invalid: nothing changes.
    var poor = try world.run(callTx(test_contract, 1000, &.{}, 100_000), .{});
    defer poor.deinit(testing.allocator);
    try testing.expect(!poor.success and !poor.reverted);
    try testing.expectEqual(@as(u64, 0), poor.gas_left);
    try testing.expectStringStartsWith(poor.error_info.?, "invalid transaction");
    try testing.expectEqual(@as(u256, 100), (try world.account(test_sender)).balance);
    try testing.expectEqual(@as(u64, 1), (try world.account(test_sender)).nonce);

    // Zero gas fails validation and is rejected as a transaction.
    const zero_gas = callTx(test_contract, 0, &.{}, 0);
    try testing.expectError(TestEvm.CallParams.ValidationError.GasZeroError, zero_gas.validate());
    var rejected = try world.run(zero_gas, .{});
    defer rejected.deinit(testing.allocator);
    try testing.expect(!rejected.success);
    try testing.expectEqualStrings("invalid transaction: gas limit is zero", rejected.error_info.?);
    try testing.expectEqual(@as(u64, 1), (try world.account(test_sender)).nonce);
}

// ====== Sender nonce ======

test "top-level CALL increments sender nonce" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 1_000_000, 5);
    var result = try world.run(callTx(test_other, 0, &.{}, 100_000), .{});
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(u64, 100_000 - 21_000), result.gas_left);
    try testing.expectEqual(@as(u64, 6), (try world.account(test_sender)).nonce);
}

test "top-level CREATE increments sender nonce once" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 1_000_000, 5);
    var init_code = Code{};
    try init_code.returnMemory(0);
    var result = try world.run(createTx(init_code.slice(), 100_000), .{});
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    // The address comes from the nonce before the transaction's increment.
    try testing.expectEqual(try contractAddress(test_sender, 5), result.created_address.?);
    try testing.expectEqual(@as(u64, 6), (try world.account(test_sender)).nonce);
}

test "failed CALL transaction still increments nonce" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 100, 3);
    // A frame that halts (INVALID) consumes its gas, and the sender nonce still rises.
    try world.deploy(test_contract, &[_]u8{@backingInt(Opcode.INVALID)}, 0);
    var halted = try world.run(callTx(test_contract, 0, &.{}, 100_000), .{});
    defer halted.deinit(testing.allocator);
    try testing.expect(!halted.success and !halted.reverted);
    try testing.expectEqual(@as(u64, 0), halted.gas_left);
    try testing.expectEqual(@as(u64, 4), (try world.account(test_sender)).nonce);

    // A transaction the sender cannot pay for is invalid and never executes, so its
    // nonce is not used.
    var invalid = try world.run(callTx(test_other, 1000, &.{}, 100_000), .{});
    defer invalid.deinit(testing.allocator);
    try testing.expect(!invalid.success);
    try testing.expectStringStartsWith(invalid.error_info.?, "invalid transaction");
    try testing.expectEqual(@as(u64, 4), (try world.account(test_sender)).nonce);
}

test "sequential transactions increment nonce correctly" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 10_000_000, 0);
    for (0..3) |_| {
        var result = try world.run(callTx(test_other, 0, &.{}, 100_000), .{});
        defer result.deinit(testing.allocator);
        try testing.expect(result.success);
    }
    var init_code = Code{};
    try init_code.returnMemory(0);
    for ([_]u64{ 3, 4 }) |nonce| {
        var result = try world.run(createTx(init_code.slice(), 100_000), .{});
        defer result.deinit(testing.allocator);
        try testing.expect(result.success);
        try testing.expectEqual(try contractAddress(test_sender, nonce), result.created_address.?);
    }
    try testing.expectEqual(@as(u64, 5), (try world.account(test_sender)).nonce);
}

test "nested calls don't increment origin nonce" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 1_000_000, 10);
    var callee = Code{};
    try callee.returnMemory(0);
    try world.deploy(test_other, callee.slice(), 0);
    var caller = Code{};
    try caller.call(.CALL, .{ .to = test_other });
    try caller.returnTop(1);
    try world.deploy(test_contract, caller.slice(), 0);

    var result = try world.run(callTx(test_contract, 0, &.{}, 500_000), .{});
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(u256, 1), try outputWord(&result, 0));
    try testing.expectEqual(@as(u64, 11), (try world.account(test_sender)).nonce);
    // A message call changes no nonce.
    try testing.expectEqual(@as(u64, 1), (try world.account(test_contract)).nonce);
    try testing.expectEqual(@as(u64, 1), (try world.account(test_other)).nonce);
}

// ====== Gas fees ======

test "Gas fees deducted from sender balance" {
    var world = World.init();
    defer world.deinit();
    const balance: u256 = 1_000_000_000_000_000_000;
    try world.fund(test_sender, balance, 0);
    var result = try world.run(callTx(test_other, 0, &.{}, 21_000), .{ .gas_price = 20 * gwei, .base_fee = 10 * gwei });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(u64, 0), result.gas_left);
    try testing.expectEqual(balance - 20 * gwei * 21_000, (try world.account(test_sender)).balance);
    // The coinbase earns the tip, gas price minus base fee (EIP-1559).
    try testing.expectEqual(10 * gwei * 21_000, (try world.account(test_coinbase)).balance);
}

test "Transaction fails if insufficient balance for gas" {
    var world = World.init();
    defer world.deinit();
    try world.fund(test_sender, 100, 0);
    var result = try world.run(callTx(test_other, 0, &.{}, 21_000), .{ .gas_price = 20 * gwei, .base_fee = 10 * gwei });
    defer result.deinit(testing.allocator);
    try testing.expect(!result.success);
    try testing.expectEqual(@as(u64, 0), result.gas_left);
    try testing.expectStringStartsWith(result.error_info.?, "invalid transaction: sender balance");
    const sender = try world.account(test_sender);
    try testing.expectEqual(@as(u256, 100), sender.balance);
    try testing.expectEqual(@as(u64, 0), sender.nonce);
    try testing.expect((try world.db.get_account(test_coinbase.bytes)) == null);
}

test "EIP-1559 correctly splits base fee and priority fee" {
    const balance: u256 = 1_000_000_000_000_000_000;
    const base_fee = 10 * gwei;
    // A legacy gas price of 15 gwei, and a type-2 transaction with fee cap 20 gwei and
    // tip cap 2 gwei, whose effective price is min(20, 10 + 2) = 12 gwei.
    const cases = [_]struct { env: Env, price: u256 }{
        .{ .env = .{ .gas_price = 15 * gwei, .base_fee = base_fee }, .price = 15 * gwei },
        .{ .env = .{
            .gas_price = null,
            .base_fee = base_fee,
            .max_fee_per_gas = 20 * gwei,
            .max_priority_fee_per_gas = 2 * gwei,
        }, .price = 12 * gwei },
    };
    for (cases) |case| {
        var world = World.init();
        defer world.deinit();
        try world.fund(test_sender, balance, 0);
        var result = try world.run(callTx(test_other, 0, &.{}, 21_000), case.env);
        defer result.deinit(testing.allocator);
        try testing.expect(result.success);
        const paid = balance - (try world.account(test_sender)).balance;
        const tip = (try world.account(test_coinbase)).balance;
        try testing.expectEqual(case.price * 21_000, paid);
        try testing.expectEqual((case.price - base_fee) * 21_000, tip);
        // The base fee part is burned.
        try testing.expectEqual(base_fee * 21_000, paid - tip);
    }
}

test "Pre-EIP-1559 all fees go to coinbase" {
    var world = World.init();
    defer world.deinit();
    const balance: u256 = 1_000_000_000_000_000_000;
    try world.fund(test_sender, balance, 0);
    var evm = try BerlinEvm.init(testing.allocator, &world.db, testBlock(0), testContext(.{}), 20 * gwei, test_sender);
    defer evm.deinit();
    var result = evm.call(.{ .call = .{
        .caller = test_sender,
        .to = test_other,
        .value = 0,
        .input = &.{},
        .gas = 21_000,
    } });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    const fee = 20 * gwei * 21_000;
    try testing.expectEqual(balance - fee, (try world.account(test_sender)).balance);
    try testing.expectEqual(fee, (try world.account(test_coinbase)).balance);
}

test "Zero gas price transactions work without balance changes" {
    var world = World.init();
    defer world.deinit();
    const balance: u256 = 1_000_000_000_000_000_000;
    try world.fund(test_sender, balance, 0);
    var result = try world.run(callTx(test_other, 0, &.{}, 21_000), .{});
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(balance, (try world.account(test_sender)).balance);
    // A zero fee writes nothing, and the touched empty coinbase is not kept (EIP-161).
    try testing.expect((try world.db.get_account(test_coinbase.bytes)) == null);
}
