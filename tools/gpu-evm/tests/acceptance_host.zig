//! Programs and helpers of the acceptance tests.
const std = @import("std");
const gpu = @import("gpu");
const code = @import("acceptance_asm.zig").code;
const types = gpu.types;
const testing = std.testing;

pub const alice = address(1);
pub const bob = address(2);
pub const carol = address(3);
pub const cell = address(0x10);
pub const other_cell = address(0x20);
pub const door_a = address(0x11);
pub const door_b = address(0x12);
pub const door_c = address(0x13);
pub const vault = address(0x14);
pub const reader = address(0x15);
pub const factory = address(0x16);
pub const link = address(0x17);
pub const lock = address(0x18);
pub const picky = address(0x19);
pub const delegated = address(0x1a);
pub const miner = address(0x99);
pub const rich: u256 = 10_000_000_000_000_000_000;

pub fn address(n: u8) types.Address {
    var a: types.Address = @splat(0xa0);
    a[19] = n;
    return a;
}

pub fn number(a: types.Address) u256 {
    return std.mem.readInt(u160, &a, .big);
}

pub fn lit(comptime a: types.Address) []const u8 {
    return std.fmt.comptimePrint(" 0x{x} ", .{comptime number(a)});
}

/// Without calldata it returns slot 0, otherwise it stores the first word there.
pub const cell_code = code("calldatasize @set jumpi 0 sload 0 mstore 32 0 return set: 0 calldataload 0 sstore stop");
/// Returns the balance of the address in the first word.
pub const reader_code = code("0 calldataload balance 0 mstore 32 0 return");
/// Keeps what it is paid. Called without value it returns everything above 50 wei to the caller.
pub const vault_code = code("callvalue @keep jumpi 0 0 0 0 50 selfbalance sub caller gas call stop keep: stop");
/// Creates a contract that destroys itself in its init code (ORIGIN SELFDESTRUCT).
pub const factory_init = code("origin selfdestruct");
pub const factory_code = code("0x32ff 0 mstore 0 2 30 0 create2 0 mstore 32 0 return");
/// If `cell` is not zero, stores 1 in `other_cell`.
pub const link_code = code("32 0 0 0 0" ++ lit(cell) ++ "gas call pop 0 mload iszero @end jumpi" ++
    " 1 0 mstore 0 0 32 0 0" ++ lit(other_cell) ++ "gas call pop end: stop");
/// A reentrancy lock in slot 0 around a store to the caller's own slot.
pub const lock_code = code("0 sload @busy jumpi 1 0 sstore 1 caller sstore 0 0 sstore stop busy: 0 0 revert");
/// Calls an account that carries an EIP-7702 delegation while `other_cell` is zero.
pub const picky_code = code("32 0 0 0 0" ++ lit(other_cell) ++ "gas call pop 0 mload @fine jumpi" ++
    " 0 0 0 0 0" ++ lit(delegated) ++ "gas call pop fine: stop");
pub const delegation = [_]u8{ 0xef, 0x01, 0x00 } ++ address(0x77);

/// Forwards calldata and value to `target` and passes on output and failure.
pub fn door(comptime target: types.Address) []const u8 {
    return comptime code("calldatasize 0 0 calldatacopy 0 0 calldatasize 0 callvalue" ++ lit(target) ++
        "gas call returndatasize 0 0 returndatacopy @ok jumpi returndatasize 0 revert ok: returndatasize 0 return");
}

/// Calls `target` with the calldata and reverts.
pub fn undo(comptime target: types.Address) []const u8 {
    return comptime code("calldatasize 0 0 calldatacopy 0 0 calldatasize 0 0" ++ lit(target) ++
        "gas call pop 0 0 revert");
}

/// Calls `target` with the calldata and ignores the result.
pub fn ignore(comptime target: types.Address) []const u8 {
    return comptime code("calldatasize 0 0 calldatacopy 0 0 calldatasize 0 0" ++ lit(target) ++ "gas call pop stop");
}

pub fn word(n: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, n, .big);
    return out;
}

pub const Run = struct {
    arena: std.heap.ArenaAllocator,
    receipts: []types.Receipt,
    post: []types.Account,
    stats: gpu.engine.Stats,

    pub fn deinit(self: *Run) void {
        self.arena.deinit();
    }

    pub fn account(self: *const Run, a: types.Address) ?types.Account {
        for (self.post) |one| if (std.mem.eql(u8, &one.address, &a)) return one;
        return null;
    }

    pub fn slot(self: *const Run, a: types.Address, key: u256) u256 {
        const found = self.account(a) orelse return 0;
        for (found.storage) |one| if (one.key == key) return one.value;
        return 0;
    }

    pub fn output(self: *const Run, tx: usize) !u256 {
        try testing.expectEqual(types.Status.success, self.receipts[tx].status);
        try testing.expectEqual(@as(usize, 32), self.receipts[tx].output.len);
        return std.mem.readInt(u256, self.receipts[tx].output[0..32], .big);
    }

    pub fn speculated(self: *const Run) !void {
        try testing.expect(self.stats.rounds > 1);
        try testing.expect(self.stats.conflicts > 0);
    }

    pub fn parallel(self: *const Run) !void {
        try testing.expectEqual(@as(u32, 1), self.stats.rounds);
        try testing.expectEqual(@as(u32, 0), self.stats.conflicts);
    }
};

pub fn newEngine() !gpu.engine.Engine {
    return .init(testing.allocator, .{ .accounts = 256, .slots = 256, .max_txs = 256, .data_bytes = 1 << 16 });
}

pub const block: types.Block = .{ .coinbase = miner };

pub fn run(pre: []const types.Account, txs: []const types.Transaction) !Run {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    var engine = try newEngine();
    defer engine.deinit();
    try engine.load(pre);
    const outcome = try engine.execute(try engine.encode(txs), block);
    if (outcome == .refused) {
        std.debug.print("refused: {any}\n", .{outcome.refused});
        return error.Refused;
    }
    const receipts = try engine.receipts(arena.allocator(), outcome);
    const post = try engine.dump(arena.allocator());
    return .{ .receipts = receipts, .post = post, .stats = outcome.committed, .arena = arena };
}

/// The batch is refused at transaction `tx` and the state stays as it was.
pub fn refused(pre: []const types.Account, txs: []const types.Transaction, tx: u32, status: types.Status) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var engine = try newEngine();
    defer engine.deinit();
    try engine.load(pre);
    const before = try engine.dump(arena.allocator());
    const outcome = try engine.execute(try engine.encode(txs), block);
    try testing.expect(outcome == .refused);
    try testing.expectEqual(tx, outcome.refused.tx);
    try testing.expectEqual(status, outcome.refused.status);
    try testing.expectEqualDeep(before, try engine.dump(arena.allocator()));
}

pub fn person(a: types.Address) types.Account {
    return .{ .address = a, .balance = rich };
}

pub fn contract(a: types.Address, text: []const u8) types.Account {
    return .{ .address = a, .nonce = 1, .code = text };
}

pub fn call(from: types.Address, nonce: u64, to: types.Address, value: u256, data: []const u8) types.Transaction {
    return .{ .from = from, .to = to, .nonce = nonce, .gas_limit = 500_000, .value = value, .data = data };
}

/// `cell` behind two doors.
pub fn shared(initial: []const types.Slot) [6]types.Account {
    var one = contract(cell, cell_code);
    one.storage = initial;
    return .{
        person(alice),                person(bob),                  person(carol), one,
        contract(door_a, door(cell)), contract(door_b, door(cell)),
    };
}

/// Returns the code hash of the address in the first word.
pub const hasher_code = code("0 calldataload extcodehash 0 mstore 32 0 return");

/// Pays the amount in the first word to the caller and fails when it cannot. Without calldata it only
/// keeps what it is paid.
pub const purse_code = code("0 0 0 0 0 calldataload caller gas call @ok jumpi 0 0 revert ok: stop");

/// Passes its value on to `target` and fails when that fails.
pub fn payer(comptime target: types.Address) []const u8 {
    return comptime code("0 0 0 0 callvalue" ++ lit(target) ++ "gas call @ok jumpi 0 0 revert ok: stop");
}

/// The address at which `factory` creates and destroys an account.
pub fn madeAddress() types.Address {
    var init_hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(factory_init, &init_hash, .{});
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&([_]u8{0xff} ++ factory ++ word(0) ++ init_hash), &hash, .{});
    return hash[12..32].*;
}
