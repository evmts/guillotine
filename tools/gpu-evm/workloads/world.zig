//! State of a generated workload: externally owned accounts and contracts.
//!
//! Every contract keeps a model of its storage. A generator writes the model while it emits
//! transactions, so after the batches ran the post-state can be compared slot by slot with a
//! model that never executed any bytecode (`post.zig`).
const std = @import("std");
const types = @import("../types.zig");
const shape = @import("shape.zig");

pub const Address = types.Address;
pub const gwei: u256 = 1_000_000_000;
pub const ether: u256 = gwei * gwei;

pub const Options = struct {
    seed: u64 = 1,
    /// Transactions per batch.
    txs: u32 = 1024,
    /// Batches that the state must last for.
    batches: u32 = 16,
    /// Percentage of transactions that go to the hot spot of the workload.
    conflict: u32 = 0,
    /// Externally owned accounts that send transactions; 0 picks 4 per transaction of a batch.
    users: u32 = 0,
    /// Contracts that share the load (tokens, pools, markets, factories); 0 picks the default.
    pools: u32 = 0,
    /// Work per transaction of the compute workloads; 0 picks the default.
    work: u32 = 0,
    /// Consecutive transactions per sender; 0 picks the default.
    chain: u32 = 0,
};

pub const User = struct { address: Address, nonce: u64, balance: u256 };

/// The address as the EVM sees it on the stack.
pub fn word(address: Address) u256 {
    return std.mem.readInt(u160, &address, .big);
}

/// The low 20 bytes of a word.
pub fn addressOf(value: u256) Address {
    var out: Address = undefined;
    std.mem.writeInt(u160, &out, @truncate(value), .big);
    return out;
}

/// Address literal in hexadecimal digits without 0x.
pub fn literal(comptime digits: *const [40]u8) Address {
    return comptime blk: {
        var out: Address = undefined;
        _ = std.fmt.hexToBytes(&out, digits) catch |e| @compileError(@errorName(e));
        break :blk out;
    };
}

pub fn keccak(bytes: []const u8) u256 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(bytes, &out, .{});
    return std.mem.readInt(u256, &out, .big);
}

/// keccak256 of two words, the way Solidity derives mapping slots.
pub fn keccakPair(first: u256, second: u256) u256 {
    var bytes: [64]u8 = undefined;
    std.mem.writeInt(u256, bytes[0..32], first, .big);
    std.mem.writeInt(u256, bytes[32..64], second, .big);
    return keccak(&bytes);
}

/// Slot of `mapping[key]` where the mapping is declared at `slot`.
pub fn mapped(slot: u256, key: u256) u256 {
    return keccakPair(key, slot);
}

/// Slot of `mapping[outer][inner]`.
pub fn mapped2(slot: u256, outer: u256, inner: u256) u256 {
    return mapped(mapped(slot, outer), inner);
}

/// Address of a CREATE2 deployment.
pub fn create2(deployer: Address, salt: u256, code_hash: u256) Address {
    var bytes: [85]u8 = undefined;
    bytes[0] = 0xff;
    bytes[1..21].* = deployer;
    std.mem.writeInt(u256, bytes[21..53], salt, .big);
    std.mem.writeInt(u256, bytes[53..85], code_hash, .big);
    return addressOf(keccak(&bytes));
}

/// Address of a CREATE deployment or of a creation transaction.
pub fn created(deployer: Address, nonce: u64) Address {
    var bytes: [31]u8 = undefined;
    var big: [8]u8 = undefined;
    std.mem.writeInt(u64, &big, nonce, .big);
    const digits = big[@clz(nonce) / 8 ..];
    const size: u8 = if (nonce > 0x7f) @intCast(1 + digits.len) else 1;
    bytes[0] = 0xc0 + 21 + size;
    bytes[1] = 0x94;
    bytes[2..22].* = deployer;
    if (nonce > 0x7f) {
        bytes[22] = @intCast(0x80 + digits.len);
        @memcpy(bytes[23..][0..digits.len], digits);
    } else {
        bytes[22] = if (nonce == 0) 0x80 else @intCast(nonce);
    }
    return addressOf(keccak(bytes[0 .. 22 + size]));
}

/// Deterministic address for a contract of the workload.
pub fn named(name: []const u8, index: usize) Address {
    var h = std.crypto.hash.sha3.Keccak256.init(.{});
    h.update("gpu-evm/");
    h.update(name);
    h.update(&std.mem.toBytes(std.mem.nativeToBig(u64, index)));
    var out: [32]u8 = undefined;
    h.final(&out);
    return out[12..32].*;
}

const Slots = std.array_hash_map.Auto(u256, u256);

/// A contract with the storage it must have once all emitted transactions ran.
pub const Contract = struct {
    arena: std.mem.Allocator,
    recorder: *shape.Recorder,
    address: Address,
    code: []const u8,
    nonce: u64 = 1,
    balance: u256 = 0,
    storage: Slots = .empty,
    /// False when the generator does not predict every slot; `post.zig` then skips the storage.
    modeled: bool = true,

    /// The value for a decision of the generator, not of the contract.
    pub fn peek(self: *const Contract, key: u256) u256 {
        return self.storage.get(key) orelse 0;
    }
    pub fn get(self: *const Contract, key: u256) u256 {
        self.note(.slot, key, .read);
        return self.peek(key);
    }
    pub fn set(self: *Contract, key: u256, value: u256) !void {
        self.note(.slot, key, .write);
        try self.storage.put(self.arena, key, value);
    }
    pub fn add(self: *Contract, key: u256, value: u256) !void {
        self.note(.slot, key, .add);
        const entry = try self.storage.getOrPutValue(self.arena, key, 0);
        entry.value_ptr.* +%= value;
    }
    pub fn sub(self: *Contract, key: u256, value: u256) !void {
        try self.add(key, 0 -% value);
    }
    /// The contract sends ether.
    pub fn pay(self: *Contract, value: u256) void {
        self.note(.balance, 0, .add);
        self.balance -= value;
    }
    /// The contract creates `n` contracts.
    pub fn createdMore(self: *Contract, n: u64) void {
        self.note(.nonce, 0, .write);
        self.nonce += n;
    }
    fn note(self: *const Contract, field: @FieldType(shape.Place, "field"), key: u256, kind: shape.Kind) void {
        self.recorder.note(.{ .owner = @intFromPtr(self), .field = field, .key = key }, kind);
    }
};

const Decoded = struct { text: []const u8, bytes: []const u8 };

pub const World = struct {
    /// Users that never send in turn: hot recipients, exchange wallets, token owners.
    pub const reserved = 64;

    arena: std.mem.Allocator,
    options: Options,
    prng: std.Random.DefaultPrng,
    users: []User,
    contracts: std.array_hash_map.Auto(Address, *Contract) = .empty,
    /// Bytecode that was already decoded, see `tokens.shared`.
    decoded: std.ArrayList(Decoded) = .empty,
    block: types.Block,
    cursor: u32 = reserved,
    /// Addresses that `fresh` handed out.
    fresh_count: u64 = 0,
    recorder: shape.Recorder,

    pub fn init(arena: std.mem.Allocator, options: Options) !World {
        var self: World = .{
            .arena = arena,
            .options = options,
            .prng = .init(options.seed),
            .recorder = .{ .arena = arena },
            .users = undefined,
            .block = .{
                .coinbase = named("coinbase", 0),
                .number = 26_498_000,
                .timestamp = 1_798_000_000,
                .base_fee = @intCast(gwei),
                .prevrandao = keccakPair(options.seed, 0),
            },
        };
        const senders = if (options.users != 0) options.users else @max(4 * options.txs, 1024);
        self.users = try arena.alloc(User, senders + reserved);
        const random = self.prng.random();
        for (self.users) |*user| {
            random.bytes(&user.address);
            user.nonce = random.uintLessThan(u64, 500);
            user.balance = ether + random.uintLessThan(u64, 1 << 63);
            user.balance *= 100;
        }
        return self;
    }

    /// Users that take turns as sender or recipient.
    pub fn turnCount(self: *const World) u32 {
        return @intCast(self.users.len - reserved);
    }

    /// The user whose turn follows `index`.
    pub fn after(self: *const World, index: u32) u32 {
        return if (index + 1 == self.users.len) reserved else index + 1;
    }

    /// The next user in turn. `turnCount()` consecutive picks are all different.
    pub fn turn(self: *World) u32 {
        const at = self.cursor;
        self.cursor = self.after(at);
        return at;
    }

    /// True for `percent` of the calls.
    pub fn chance(self: *World, percent: u32) bool {
        return self.prng.random().uintLessThan(u32, 100) < percent;
    }

    /// An address that holds nothing yet.
    pub fn fresh(self: *World) Address {
        var out: Address = undefined;
        self.prng.random().bytes(&out);
        self.fresh_count += 1;
        return out;
    }

    /// A random number below `limit`.
    pub fn below(self: *World, limit: u64) u64 {
        return self.prng.random().uintLessThan(u64, limit);
    }

    /// The contract at `address`. The first call for an address creates it.
    pub fn deploy(self: *World, address: Address, code: []const u8) !*Contract {
        const entry = try self.contracts.getOrPut(self.arena, address);
        if (entry.found_existing) return entry.value_ptr.*;
        const contract = try self.arena.create(Contract);
        contract.* = .{ .arena = self.arena, .recorder = &self.recorder, .address = address, .code = code };
        entry.value_ptr.* = contract;
        return contract;
    }

    /// Copies the state as it is now: the pre-state when no transaction was emitted yet. The order
    /// is shuffled, so neighbours in a batch are no neighbours in the tables of an engine.
    pub fn accounts(self: *World, arena: std.mem.Allocator) ![]types.Account {
        const out = try arena.alloc(types.Account, self.users.len + self.contracts.count());
        for (out[0..self.users.len], self.users) |*account, user| {
            account.* = .{ .address = user.address, .nonce = user.nonce, .balance = user.balance };
        }
        for (out[self.users.len..], self.contracts.values()) |*account, contract| {
            account.* = .{
                .address = contract.address,
                .nonce = contract.nonce,
                .balance = contract.balance,
                .code = contract.code,
                .storage = try slotsOf(arena, contract),
            };
        }
        var prng = std.Random.DefaultPrng.init(self.options.seed ^ 0x5bf0_3635);
        prng.random().shuffle(types.Account, out);
        return out;
    }

    fn slotsOf(arena: std.mem.Allocator, contract: *const Contract) ![]types.Slot {
        var out = try std.ArrayList(types.Slot).initCapacity(arena, contract.storage.count());
        for (contract.storage.keys(), contract.storage.values()) |key, value| {
            if (value != 0) out.appendAssumeCapacity(.{ .key = key, .value = value });
        }
        return out.items;
    }
};

test "deployment addresses" {
    // Cryptokitties and the first contract of the same deployer, and the examples of EIP-1014.
    const deployer = literal("6ac7ea33f8831ea9dcc53393aaa88b25a785dbf0");
    try std.testing.expectEqual(literal("cd234a471b72ba2f1ccf0a70fcaba648a5eecd8d"), created(deployer, 0));
    try std.testing.expectEqual(literal("343c43a37d37dff08ae8c4a11544c718abb4fcf8"), created(deployer, 1));
    const empty: Address = @splat(0);
    const hash = keccak(&.{0x00});
    try std.testing.expectEqual(literal("4d1a2e2bb4f88f0250f26ffff098b0b30b26bf38"), create2(empty, 0, hash));
}
