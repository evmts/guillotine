//! Transactions that spend their gas on arithmetic, hashing and memory. Every transaction comes
//! from another sender and stores its result under that sender, so nothing conflicts.
const std = @import("std");
const world = @import("world.zig");
const tokens = @import("tokens.zig");
const code = @import("code.zig");
const calldata = @import("calldata.zig");
const fixed = @import("fixed.zig");
const Batch = @import("batch.zig").Batch;
const World = world.World;
const word = world.word;

const Work = struct {
    contract: *world.Contract,
    amount: u32,

    fn init(w: *World, name: code.Local, amount: u32) !Work {
        return .{
            .contract = try w.deploy(world.named(@tagName(name), 0), try tokens.shared(w, code.local(name))),
            .amount = if (w.options.work == 0) amount else w.options.work,
        };
    }

    /// Sends a call and records the result that slot `mapping(address => uint)` 0 must hold.
    fn send(self: Work, b: *Batch, label: []const u8, data: []const u8, gas: u64, result: u256) !void {
        const user = b.world.turn();
        try b.send(label, user, self.contract.address, .{ .gas = gas, .data = data });
        try self.contract.set(world.mapped(0, word(b.world.users[user].address)), result);
    }
};

/// MathLab.sol: 512-bit mulDiv, compound interest, square root, exponential and logarithm.
/// `work` is the number of rounds (8), each about 7,000 gas.
pub const Math = struct {
    work: Work,

    pub fn init(w: *World) !*Math {
        const self = try w.arena.create(Math);
        self.* = .{ .work = try .init(w, .MathLab, 8) };
        return self;
    }

    pub fn emit(self: *Math, b: *Batch) !void {
        const seed = b.world.prng.random().int(u256) | 1 << 255;
        const rounds = self.work.amount;
        const data = try calldata.call(b.arena, "run(uint256,uint256)", &.{ seed, rounds });
        try self.work.send(b, "fixed-point math", data, 100_000 + 12_000 * @as(u64, rounds), fixed.run(seed, rounds));
    }
};

/// Hasher.sol: hash chains over 32 to 256 bytes and trees built in memory. `work` is the number
/// of keccak256 calls (256).
pub const Keccak = struct {
    work: Work,

    pub fn init(w: *World) !*Keccak {
        const self = try w.arena.create(Keccak);
        self.* = .{ .work = try .init(w, .Hasher, 256) };
        return self;
    }

    pub fn emit(self: *Keccak, b: *Batch) !void {
        const seed = b.world.prng.random().int(u256);
        const rounds = self.work.amount;
        const gas = 100_000 + 600 * @as(u64, rounds);
        if (b.world.chance(50)) {
            const size = 32 * (1 + b.world.below(8));
            const data = try calldata.call(b.arena, "chain(bytes32,uint256,uint256)", &.{ seed, rounds, size });
            try self.work.send(b, "keccak chain", data, gas, chain(seed, rounds, size));
        } else {
            const leaves = @max(std.math.floorPowerOfTwo(u32, rounds) / 2, 1);
            const data = try calldata.call(b.arena, "tree(bytes32,uint256)", &.{ seed, leaves });
            try self.work.send(b, "keccak tree", data, gas, try tree(b.arena, seed, leaves));
        }
    }

    fn chain(seed: u256, rounds: usize, size: usize) u256 {
        var buffer: [256]u8 = @splat(0);
        var h = seed;
        for (0..rounds) |_| {
            std.mem.writeInt(u256, buffer[0..32], h, .big);
            h = world.keccak(buffer[0..size]);
        }
        return h;
    }

    fn tree(arena: std.mem.Allocator, seed: u256, leaves: usize) !u256 {
        const nodes = try arena.alloc(u256, leaves);
        for (nodes, 0..) |*node, i| node.* = world.keccakPair(seed, i);
        var n = leaves / 2;
        while (n > 0) : (n /= 2) {
            for (0..n) |i| nodes[i] = world.keccakPair(nodes[2 * i], nodes[2 * i + 1]);
        }
        return nodes[0];
    }
};

/// Sorter.sol: quicksort of `work` (128) words, a sieve of Eratosthenes and string building.
pub const Memory = struct {
    work: Work,

    pub fn init(w: *World) !*Memory {
        const self = try w.arena.create(Memory);
        self.* = .{ .work = try .init(w, .Sorter, 128) };
        return self;
    }

    pub fn emit(self: *Memory, b: *Batch) !void {
        const n = self.work.amount;
        const seed = b.world.prng.random().int(u256);
        switch (b.world.below(4)) {
            0, 1 => {
                const data = try calldata.call(b.arena, "sort(uint256,uint256)", &.{ seed, n });
                try self.work.send(b, "quicksort", data, 100_000 + 5_000 * @as(u64, n), try sort(b.arena, seed, n));
            },
            2 => {
                const limit = 4 * n;
                const data = try calldata.call(b.arena, "sieve(uint256)", &.{limit});
                try self.work.send(b, "sieve", data, 100_000 + 1_200 * @as(u64, limit), try sieve(b.arena, limit));
            },
            else => {
                const parts = @max(n / 16, 1);
                const data = try calldata.call(b.arena, "text(uint256,uint256)", &.{ seed, parts });
                const gas = 100_000 + 60_000 * @as(u64, parts);
                try self.work.send(b, "string building", data, gas, try text(b.arena, seed, parts));
            },
        }
    }

    fn sort(arena: std.mem.Allocator, first: u256, n: usize) !u256 {
        const a = try arena.alloc(u256, n);
        var seed = first;
        for (a) |*item| {
            seed = seed *% 6364136223846793005 +% 1442695040888963407;
            item.* = seed >> 64;
        }
        std.mem.sort(u256, a, {}, std.sort.asc(u256));
        var digest: u256 = n;
        for (a) |item| digest = digest *% 31 +% item;
        return digest;
    }

    fn sieve(arena: std.mem.Allocator, limit: usize) !u256 {
        const composite = try arena.alloc(bool, limit + 1);
        @memset(composite, false);
        var count: u256 = 0;
        for (2..limit + 1) |i| {
            if (composite[i]) continue;
            count += 1;
            var j = i * i;
            while (j <= limit) : (j += i) composite[j] = true;
        }
        return count;
    }

    fn text(arena: std.mem.Allocator, seed: u256, parts: usize) !u256 {
        var out: std.ArrayList(u8) = .empty;
        for (0..parts) |i| {
            if (i > 0) try out.append(arena, ',');
            try out.print(arena, "{{\"id\":{d}}}", .{world.keccakPair(seed, i)});
        }
        return world.keccak(out.items);
    }
};

/// Airdrop.sol: every transaction proves a leaf of one Merkle tree and marks it as claimed.
/// 256 neighbouring claims share a bitmap word. Claims arrive in random order, so a batch of N
/// claims from a tree of L leaves has about N * 256 / L claims per word, and those conflict.
pub const Merkle = struct {
    contract: *world.Contract,
    /// Level by level, leaves first.
    nodes: []u256,
    leaves: u32,
    next: u32 = 0,

    pub fn init(w: *World) !*Merkle {
        const self = try w.arena.create(Merkle);
        const claims = @as(u64, w.options.txs) * w.options.batches;
        if (claims > 1 << 20) return error.TooManyClaims;
        const leaves = std.math.ceilPowerOfTwoAssert(u32, @intCast(@max(claims, 4096)));
        self.* = .{
            .contract = try w.deploy(world.named("Airdrop", 0), try tokens.shared(w, code.local(.Airdrop))),
            .nodes = try w.arena.alloc(u256, 2 * leaves - 1),
            .leaves = leaves,
        };
        for (self.nodes[0..leaves], 0..) |*node, i| node.* = leaf(i);
        var from: usize = 0;
        var width: usize = leaves;
        while (width > 1) : (width /= 2) {
            const level = self.nodes[from..][0..width];
            const above = self.nodes[from + width ..][0 .. width / 2];
            for (above, 0..) |*node, i| node.* = pair(level[2 * i], level[2 * i + 1]);
            from += width;
        }
        try self.contract.set(1, self.nodes[self.nodes.len - 1]);
        return self;
    }

    pub fn emit(self: *Merkle, b: *Batch) !void {
        if (self.next == self.leaves) return error.ClaimsExhausted;
        const index = (self.next *% 0x9e37_79b1) & (self.leaves - 1);
        self.next += 1;
        const account = holder(index);
        const depth = std.math.log2_int(u32, self.leaves);
        const words = try b.arena.alloc(u256, 5 + depth);
        words[0..5].* = .{ index, word(account), amountOf(index), 0x80, depth };
        var from: usize = 0;
        var width: usize = self.leaves;
        var at: usize = index;
        for (words[5..]) |*sibling| {
            sibling.* = self.nodes[from + (at ^ 1)];
            from += width;
            width /= 2;
            at /= 2;
        }
        const data = try calldata.call(b.arena, "claim(uint256,address,uint256,bytes32[])", words);
        try b.send("merkle claim", b.world.turn(), self.contract.address, .{ .gas = 200_000, .data = data });
        const bitmap = world.mapped(2, index >> 8);
        const bit = @as(u256, 1) << @intCast(index & 255);
        try self.contract.set(bitmap, self.contract.get(bitmap) | bit);
        try self.contract.add(world.mapped(3, word(account)), amountOf(index));
    }

    fn holder(index: usize) world.Address {
        return world.named("claimant", index);
    }
    fn amountOf(index: usize) u256 {
        return world.ether + index;
    }
    fn leaf(index: usize) u256 {
        var bytes: [84]u8 = undefined;
        std.mem.writeInt(u256, bytes[0..32], index, .big);
        bytes[32..52].* = holder(index);
        std.mem.writeInt(u256, bytes[52..84], amountOf(index), .big);
        return world.keccak(&bytes);
    }
    fn pair(a: u256, b: u256) u256 {
        return world.keccakPair(@min(a, b), @max(a, b));
    }
};
