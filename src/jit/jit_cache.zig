//! Bounded cache of compiled programs.
//!
//! Key: the caller's 32-byte code hash plus `Options.bits()`. Compiled code
//! embeds its options (opcode set, EXP byte gas), so the same bytecode under
//! two forks is two entries.
//!
//! Index: an open-addressed table of `2 * capacity` or more slots (a power of
//! two) with linear probing. A slot holds a 64-bit tag and an entry number,
//! so a probe reads dense arrays and touches an entry only on a tag match.
//! Tag collisions, even of all 64 bits, are resolved by comparing the full
//! key; removal shifts later slots back, so there are no tombstones.
//!
//! Hit: each `lookup` counts a hit and makes the entry the most recently
//! used. Code compiles on the hit that reaches `hot_threshold`; until then,
//! and forever for ineligible code, `lookup` returns null and the host
//! interprets. A compiled entry is returned only when the presented bytes
//! equal the bytes it was compiled from; a different code under the same key
//! gets null and leaves the entry unchanged. A host whose hashes are content
//! addresses sets `content_addressed` and pays for a length check only.
//!
//! Eviction: inserting a new key at `capacity` first removes the least
//! recently used entry that is not pinned, whatever its state, and frees its
//! program. A host pins a program while it runs (`pin`, `unpin`). When every
//! entry is pinned a new key is not inserted and its `lookup` returns null.

const std = @import("std");
const compiler = @import("compiler.zig");
const jit_mem = @import("jit_mem.zig");
const options_mod = @import("options.zig");

const Options = options_mod.Options;

pub const Program = compiler.Program;

pub const Config = struct {
    capacity: usize = 64,
    hot_threshold: u32 = 2,
    options: Options = .{},
    /// The caller guarantees that the hash it presents is a collision-resistant
    /// digest of the code (the EVM stores code under its keccak256). A compiled
    /// hit then checks the length only instead of comparing every byte.
    content_addressed: bool = false,
};

/// Largest supported `capacity`: entry numbers and slot counts stay in u32.
pub const max_capacity = 1 << 30;

/// Compiles to mapped native code. Available on AArch64 hosts only.
pub const NativeBackend = struct {
    pub const Program = compiler.Program;
    pub const Error = compiler.CompileError;
    pub const available = compiler.native_supported;
    pub const compile = compiler.compile;
    /// A program owns mapped memory only, so compilation may use the cache's
    /// scratch arena for all of its temporary buffers.
    pub const scratch_compiles = true;

    pub fn destroy(program: *compiler.Program, allocator: std.mem.Allocator) void {
        _ = allocator;
        program.deinit();
    }
};

/// Compiles to unmapped machine code. Available on every host.
pub const AssemblyBackend = struct {
    pub const Program = compiler.Assembly;
    pub const Error = compiler.AssembleError;
    pub const available = true;
    pub const compile = compiler.assemble;
    /// The assembly owns its words, which must outlive the compilation.
    pub const scratch_compiles = false;

    pub fn destroy(program: *compiler.Assembly, allocator: std.mem.Allocator) void {
        program.deinit(allocator);
    }
};

pub const JitCache = Cache(NativeBackend);
pub const AssemblyCache = Cache(AssemblyBackend);

const State = enum { counting, compiled, ineligible };
const none = std.math.maxInt(u32);
/// Per entry: its neighbours in the recency list and its slot in the index.
const Link = struct { newer: u32, older: u32, slot: u32 };

pub fn Cache(comptime Backend: type) type {
    return struct {
        allocator: std.mem.Allocator,
        config: Config,
        /// Per slot: the key tag. Meaningful only where `slots` is nonzero.
        tags: []u64,
        /// Per slot: entry number + 1, or 0 when the slot is empty.
        slots: []u32,
        /// Entries `[0..count)` are live. An evicted entry's number is reused
        /// by the insert that evicted it.
        entries: []Entry,
        /// Recency list threaded through the entries, and each entry's slot.
        links: []Link,
        /// 64 minus log2 of the slot count.
        home_shift: u6,
        /// Temporary buffers of one compilation. Reset, with its memory kept,
        /// after each one, so later compilations allocate nothing.
        scratch: std.heap.ArenaAllocator,
        /// Shared executable slab pool for native code allocations.
        exec_pool: jit_mem.ExecPool,
        count: u32 = 0,
        newest: u32 = none,
        oldest: u32 = none,
        compiled_count: usize = 0,

        const Self = @This();

        const Entry = struct {
            hash: [32]u8,
            options_bits: u64,
            hits: u32,
            state: State,
            /// Valid only in state `.compiled`.
            program: Backend.Program,
            /// The bytes `program` was compiled from; owned when `!config.content_addressed`,
            /// empty when `config.content_addressed` (only `code_len` is checked).
            code: []const u8,
            code_len: usize = 0,
            /// Runs of `program` in progress (`pin`). A pinned entry is never
            /// evicted, so its code stays mapped while it executes.
            pins: u32 = 0,
        };

        pub fn init(allocator: std.mem.Allocator, config: Config) error{ InvalidConfig, OutOfMemory }!Self {
            if (config.capacity == 0 or config.capacity > max_capacity) return error.InvalidConfig;
            if (config.hot_threshold == 0) return error.InvalidConfig;
            const slot_count = @max(4, std.math.ceilPowerOfTwo(usize, config.capacity * 2) catch
                return error.InvalidConfig);
            const tags = try allocator.alloc(u64, slot_count);
            errdefer allocator.free(tags);
            const slots = try allocator.alloc(u32, slot_count);
            errdefer allocator.free(slots);
            @memset(slots, 0);
            const entries = try allocator.alloc(Entry, config.capacity);
            errdefer allocator.free(entries);
            const links = try allocator.alloc(Link, config.capacity);
            return .{
                .allocator = allocator,
                .config = config,
                .tags = tags,
                .slots = slots,
                .entries = entries,
                .links = links,
                .scratch = std.heap.ArenaAllocator.init(allocator),
                .exec_pool = jit_mem.ExecPool.init(allocator),
                .home_shift = @intCast(64 - @as(u7, std.math.log2_int(usize, slot_count))),
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.entries[0..self.count]) |*entry| self.release(entry);
            self.exec_pool.deinit();
            self.scratch.deinit();
            self.allocator.free(self.tags);
            self.allocator.free(self.slots);
            self.allocator.free(self.entries);
            self.allocator.free(self.links);
            self.count = 0;
        }

        fn release(self: *Self, entry: *Entry) void {
            if (entry.state != .compiled) return;
            Backend.destroy(&entry.program, self.allocator);
            if (entry.code.len != 0) self.allocator.free(entry.code);
            entry.code = &.{};
            entry.code_len = 0;
            entry.state = .counting;
            self.compiled_count -= 1;
        }

        /// Mixes the first 8 hash bytes with the options. Equal keys have
        /// equal tags; unequal keys may too.
        fn makeTag(hash: *const [32]u8, options_bits: u64) u64 {
            return std.mem.readInt(u64, hash[0..8], .little) ^ (options_bits *% 0x9E37_79B9_7F4A_7C15);
        }

        /// The slot a tag probes first: the top bits of a multiplicative mix,
        /// so hashes that differ only in their low or high bytes still spread.
        fn home(self: *const Self, tag: u64) usize {
            return @intCast((tag *% 0xD6E8_FEB8_6659_FD93) >> self.home_shift);
        }

        fn findSlot(self: *const Self, tag: u64, hash: *const [32]u8, options_bits: u64) ?usize {
            const mask = self.slots.len - 1;
            var slot = self.home(tag);
            while (self.slots[slot] != 0) : (slot = (slot + 1) & mask) {
                if (self.tags[slot] != tag) continue;
                const entry = &self.entries[self.slots[slot] - 1];
                if (entry.options_bits == options_bits and std.mem.eql(u8, &entry.hash, hash)) return slot;
            }
            return null;
        }

        fn insertSlot(self: *Self, tag: u64, number: u32) void {
            const mask = self.slots.len - 1;
            var slot = self.home(tag);
            while (self.slots[slot] != 0) slot = (slot + 1) & mask;
            self.slots[slot] = number + 1;
            self.tags[slot] = tag;
            self.links[number].slot = @intCast(slot);
        }

        /// Empties `slot` and moves back every later slot of the same probe
        /// run that would otherwise be cut off from its home.
        fn removeSlot(self: *Self, slot: usize) void {
            const mask = self.slots.len - 1;
            var hole = slot;
            var next = slot;
            while (true) {
                next = (next + 1) & mask;
                if (self.slots[next] == 0) break;
                const origin = self.home(self.tags[next]);
                // `next` may stay when its home lies cyclically in (hole, next].
                const stays = if (hole <= next) hole < origin and origin <= next else hole < origin or origin <= next;
                if (stays) continue;
                self.slots[hole] = self.slots[next];
                self.tags[hole] = self.tags[next];
                self.links[self.slots[hole] - 1].slot = @intCast(hole);
                hole = next;
            }
            self.slots[hole] = 0;
        }

        fn unlink(self: *Self, number: u32) void {
            const link = self.links[number];
            if (link.newer == none) self.newest = link.older else self.links[link.newer].older = link.older;
            if (link.older == none) self.oldest = link.newer else self.links[link.older].newer = link.newer;
        }

        fn linkNewest(self: *Self, number: u32) void {
            self.links[number].newer = none;
            self.links[number].older = self.newest;
            if (self.newest != none) self.links[self.newest].newer = number;
            self.newest = number;
            if (self.oldest == none) self.oldest = number;
        }

        /// Removes the least recently used entry that is not pinned and
        /// returns its number. Null when every entry is pinned.
        fn evictOldest(self: *Self) ?u32 {
            var number = self.oldest;
            while (number != none and self.entries[number].pins != 0) number = self.links[number].newer;
            if (number == none) return null;
            self.removeSlot(self.links[number].slot);
            self.unlink(number);
            self.release(&self.entries[number]);
            return number;
        }

        /// Keeps `program`, a result of `lookup`, alive across later lookups
        /// until the matching `unpin`. A host pins a program for as long as it
        /// runs: a nested call looks up other code, which may evict.
        pub fn pin(self: *Self, program: *const Backend.Program) void {
            _ = self;
            const entry: *Entry = @fieldParentPtr("program", @constCast(program));
            entry.pins += 1;
        }

        pub fn unpin(self: *Self, program: *const Backend.Program) void {
            _ = self;
            const entry: *Entry = @fieldParentPtr("program", @constCast(program));
            entry.pins -|= 1;
        }

        /// Finds or creates the entry for a key and makes it the newest. Null
        /// when the key is new and every entry is pinned.
        fn touch(self: *Self, hash: *const [32]u8, options_bits: u64) ?*Entry {
            const tag = makeTag(hash, options_bits);
            if (self.findSlot(tag, hash, options_bits)) |slot| {
                const number = self.slots[slot] - 1;
                if (self.newest != number) {
                    self.unlink(number);
                    self.linkNewest(number);
                }
                return &self.entries[number];
            }
            var number = self.count;
            if (self.count == self.entries.len) {
                number = self.evictOldest() orelse return null;
            } else {
                self.count += 1;
            }
            self.entries[number] = .{
                .hash = hash.*,
                .options_bits = options_bits,
                .hits = 0,
                .state = .counting,
                .program = undefined,
                .code = &.{},
            };
            self.insertSlot(tag, number);
            self.linkNewest(number);
            return &self.entries[number];
        }

        /// `lookupWith` under the cache's configured options.
        pub fn lookup(self: *Self, hash: *const [32]u8, code: []const u8) Backend.Error!?*const Backend.Program {
            return self.lookupWith(hash, code, self.config.options);
        }

        /// Records a hit for `(hash, options)` and returns the compiled
        /// program once the code is hot and eligible. A compiled hit also
        /// requires identical bytes. The returned pointer is valid until the
        /// next `lookup`, `lookupWith` or `deinit`.
        pub fn lookupWith(
            self: *Self,
            hash: *const [32]u8,
            code: []const u8,
            options: Options,
        ) Backend.Error!?*const Backend.Program {
            if (comptime !Backend.available) return null;
            const entry = self.touch(hash, options.bits()) orelse return null;
            entry.hits +|= 1;
            switch (entry.state) {
                .ineligible => return null,
                .compiled => return if (self.sameCode(entry, code)) &entry.program else null,
                .counting => {},
            }
            if (entry.hits < self.config.hot_threshold) return null;
            var program = (try self.compile(code, options)) orelse {
                entry.state = .ineligible;
                return null;
            };
            errdefer Backend.destroy(&program, self.allocator);
            entry.code = if (self.config.content_addressed) &.{} else try self.allocator.dupe(u8, code);
            entry.code_len = code.len;
            entry.program = program;
            entry.state = .compiled;
            self.compiled_count += 1;
            return &entry.program;
        }

        fn compile(self: *Self, code: []const u8, options: Options) Backend.Error!?Backend.Program {
            if (comptime !Backend.scratch_compiles) return Backend.compile(self.allocator, code, options);
            defer _ = self.scratch.reset(.retain_capacity);
            if (comptime Backend == NativeBackend) {
                return compiler.compileInPool(self.scratch.allocator(), code, options, &self.exec_pool);
            }
            return Backend.compile(self.scratch.allocator(), code, options);
        }

        fn sameCode(self: *const Self, entry: *const Entry, presented: []const u8) bool {
            if (self.config.content_addressed) return entry.code_len == presented.len;
            return std.mem.eql(u8, entry.code, presented);
        }

        pub fn len(self: *const Self) usize {
            return self.count;
        }

        /// True when the index and the recency list describe exactly the live
        /// entries. For tests.
        pub fn isConsistent(self: *const Self) bool {
            var occupied: usize = 0;
            for (self.slots) |slot| occupied += @intFromBool(slot != 0);
            if (occupied != self.count) return false;
            var compiled: usize = 0;
            for (self.entries[0..self.count], 0..) |*entry, number| {
                const tag = makeTag(&entry.hash, entry.options_bits);
                const slot = self.findSlot(tag, &entry.hash, entry.options_bits) orelse return false;
                if (self.slots[slot] - 1 != number or self.links[number].slot != slot) return false;
                compiled += @intFromBool(entry.state == .compiled);
            }
            if (compiled != self.compiled_count) return false;
            var listed: usize = 0;
            var newer: u32 = none;
            var number = self.newest;
            while (number != none) : (number = self.links[number].older) {
                if (listed == self.count or self.links[number].newer != newer) return false;
                newer = number;
                listed += 1;
            }
            return listed == self.count and newer == self.oldest;
        }
    };
}

const testing = std.testing;

fn key(first: u64, tail: u8) [32]u8 {
    var hash = @as([32]u8, @splat(tail));
    std.mem.writeInt(u64, hash[0..8], first, .little);
    return hash;
}

test "cache compiles at the hot threshold and evicts the least recently used" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{ .capacity = 2, .hot_threshold = 2 });
    defer cache.deinit();

    const stop = [_]u8{0x00};
    const add = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    const sload = [_]u8{ 0x60, 0x00, 0x54, 0x00 };
    const h1 = @as([32]u8, @splat(1));
    const h2 = @as([32]u8, @splat(2));
    const h3 = @as([32]u8, @splat(3));

    try testing.expect((try cache.lookup(&h1, &stop)) == null);
    try testing.expect((try cache.lookup(&h1, &stop)) != null);
    try testing.expectEqual(@as(usize, 1), cache.compiled_count);

    try testing.expect((try cache.lookup(&h3, &sload)) == null);
    try testing.expect((try cache.lookup(&h3, &sload)) == null);
    try testing.expect((try cache.lookup(&h3, &sload)) == null);

    // h1 is least recently used and gets evicted (and freed) for h2.
    try testing.expect((try cache.lookup(&h2, &add)) == null);
    try testing.expectEqual(@as(usize, 2), cache.len());
    try testing.expectEqual(@as(usize, 0), cache.compiled_count);
    try testing.expect((try cache.lookup(&h2, &add)) != null);
    try testing.expectEqual(@as(usize, 1), cache.compiled_count);
    // h1 starts counting again from zero.
    try testing.expect((try cache.lookup(&h1, &stop)) == null);
    try testing.expect(cache.isConsistent());
}

test "a pinned program survives eviction pressure and blocks insertion only when all are pinned" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{ .capacity = 2, .hot_threshold = 1 });
    defer cache.deinit();
    const stop = [_]u8{0x00};
    const h1 = @as([32]u8, @splat(1));
    const h2 = @as([32]u8, @splat(2));
    const h3 = @as([32]u8, @splat(3));
    const h4 = @as([32]u8, @splat(4));

    const first = (try cache.lookup(&h1, &stop)).?;
    cache.pin(first);
    try testing.expect((try cache.lookup(&h2, &stop)) != null);
    // h1 is the least recently used, but it is running: h2 goes instead.
    const third = (try cache.lookup(&h3, &stop)).?;
    try testing.expectEqual(@as(usize, 2), cache.len());
    try testing.expectEqual(first, (try cache.lookup(&h1, &stop)).?);
    try testing.expect(first.words.len > 0);

    // With every entry pinned a new key is refused and nothing changes.
    cache.pin(third);
    try testing.expect((try cache.lookup(&h4, &stop)) == null);
    try testing.expectEqual(@as(usize, 2), cache.compiled_count);
    try testing.expect(cache.isConsistent());

    // Pins nest; the last unpin makes the entry evictable again.
    cache.pin(first);
    cache.unpin(first);
    cache.unpin(first);
    cache.unpin(third);
    try testing.expect((try cache.lookup(&h4, &stop)) != null);
    try testing.expectEqual(@as(usize, 2), cache.len());
    try testing.expect(cache.isConsistent());
}

test "cache rejects a zero threshold and impossible capacities" {
    const allocator = testing.allocator;
    try testing.expectError(error.InvalidConfig, AssemblyCache.init(allocator, .{ .hot_threshold = 0 }));
    try testing.expectError(error.InvalidConfig, AssemblyCache.init(allocator, .{ .capacity = 0 }));
    try testing.expectError(error.InvalidConfig, AssemblyCache.init(allocator, .{ .capacity = max_capacity + 1 }));
    try testing.expectError(error.InvalidConfig, JitCache.init(allocator, .{ .hot_threshold = 0 }));
}

test "a hash hit never returns code compiled from different bytes" {
    var cache = try AssemblyCache.init(testing.allocator, .{});
    defer cache.deinit();
    const hash = @as([32]u8, @splat(3));
    try testing.expectEqual(null, try cache.lookup(&hash, &.{0x00}));
    const first = (try cache.lookup(&hash, &.{0x00})).?;
    try testing.expect((try cache.lookup(&hash, &.{0xfe})) == null);
    try testing.expect((try cache.lookup(&hash, &.{ 0x00, 0x00 })) == null);
    try testing.expect((try cache.lookup(&hash, &.{})) == null);
    try testing.expectEqual(first, (try cache.lookup(&hash, &.{0x00})).?);
    try testing.expectEqual(@as(usize, 1), cache.len());
}

test "keys with a fully equal 64-bit tag stay distinct entries" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{ .capacity = 3, .hot_threshold = 1 });
    defer cache.deinit();
    // Same first 8 bytes and same options: the tags are identical.
    const a = key(0xDEAD_BEEF, 1);
    const b = key(0xDEAD_BEEF, 2);
    const c = key(0xDEAD_BEEF, 3);
    const d = key(0xDEAD_BEEF, 4);
    const code_a = [_]u8{ 0x60, 0x0A, 0x00 };
    const code_b = [_]u8{ 0x60, 0x0B, 0x00 };
    const code_c = [_]u8{ 0x60, 0x0C, 0x00 };
    const code_d = [_]u8{ 0x60, 0x0D, 0x00 };

    const program_a = (try cache.lookup(&a, &code_a)).?;
    const words_a = try allocator.dupe(u32, program_a.words);
    defer allocator.free(words_a);
    const program_b = (try cache.lookup(&b, &code_b)).?;
    try testing.expect(!std.mem.eql(u32, words_a, program_b.words));
    _ = (try cache.lookup(&c, &code_c)).?;
    try testing.expectEqual(@as(usize, 3), cache.len());
    try testing.expectEqual(@as(usize, 3), cache.compiled_count);
    // Each key still resolves to the program for its own bytes.
    try testing.expectEqualSlices(u32, words_a, (try cache.lookup(&a, &code_a)).?.words);
    try testing.expect((try cache.lookup(&a, &code_b)) == null);
    try testing.expect(cache.isConsistent());

    // A fourth colliding key evicts b, the least recently used. The other
    // keys of the same probe run stay reachable.
    _ = (try cache.lookup(&c, &code_c)).?;
    _ = (try cache.lookup(&d, &code_d)).?;
    try testing.expectEqual(@as(usize, 3), cache.len());
    try testing.expect(cache.isConsistent());
    try testing.expectEqualSlices(u32, words_a, (try cache.lookup(&a, &code_a)).?.words);
    _ = (try cache.lookup(&c, &code_c)).?;
    _ = (try cache.lookup(&d, &code_d)).?;
    try testing.expectEqual(@as(usize, 3), cache.compiled_count);
    // b was evicted: its hit count restarted, so with threshold 1 it
    // recompiles and evicts a, now the least recently used.
    _ = (try cache.lookup(&b, &code_b)).?;
    try testing.expectEqual(@as(usize, 3), cache.len());
    try testing.expect(cache.isConsistent());
}

test "the same bytecode under two gas schedules is two programs" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{ .hot_threshold = 1 });
    defer cache.deinit();
    // PUSH1 0xFF PUSH1 2 EXP STOP
    const code = [_]u8{ 0x60, 0xFF, 0x60, 0x02, 0x0A, 0x00 };
    const hash = @as([32]u8, @splat(9));
    const old = Options.forFork(.tangerine_whistle);
    const new = Options.forFork(.spurious_dragon);

    const before = (try cache.lookupWith(&hash, &code, old)).?;
    const before_words = try allocator.dupe(u32, before.words);
    defer allocator.free(before_words);
    const after = (try cache.lookupWith(&hash, &code, new)).?;
    try testing.expectEqual(@as(usize, 2), cache.len());
    try testing.expectEqual(before_words.len, after.words.len);
    // The only difference is the EXP byte gas constant: subs R.gas, R.gas, #10 / #50.
    var differing: usize = 0;
    for (before_words, after.words) |x, y| {
        if (x == y) continue;
        differing += 1;
        try testing.expectEqual(@as(u32, 0xF1002AB5), x);
        try testing.expectEqual(@as(u32, 0xF100CAB5), y);
    }
    try testing.expectEqual(@as(usize, 1), differing);
    try testing.expectEqualSlices(u32, before_words, (try cache.lookupWith(&hash, &code, old)).?.words);
    try testing.expect(cache.isConsistent());
}

test "random lookups match a list-based LRU model" {
    const allocator = testing.allocator;
    const capacity = 5;
    var cache = try AssemblyCache.init(allocator, .{ .capacity = capacity, .hot_threshold = 3 });
    defer cache.deinit();
    const Model = struct { id: u8, hits: u32 };
    // Most recently used first.
    var model: std.ArrayList(Model) = .empty;
    defer model.deinit(allocator);

    var prng = std.Random.DefaultPrng.init(0x1CACE);
    const random = prng.random();
    for (0..4000) |_| {
        // 12 keys over 3 distinct tags; odd ids are ineligible code.
        const id = random.uintLessThan(u8, 12);
        const hash = key(id % 3, id);
        const code = [_]u8{ 0x60, id, if (id % 2 == 1) 0x54 else 0x50, 0x00 };

        var hits: u32 = 0;
        for (model.items, 0..) |item, at| {
            if (item.id != id) continue;
            hits = item.hits;
            _ = model.orderedRemove(at);
            break;
        }
        if (model.items.len == capacity) _ = model.pop();
        hits += 1;
        try model.insert(allocator, 0, .{ .id = id, .hits = hits });

        const got = try cache.lookup(&hash, &code);
        const want_program = hits >= 3 and id % 2 == 0;
        try testing.expectEqual(want_program, got != null);
        try testing.expectEqual(model.items.len, cache.len());
        if (!cache.isConsistent()) return error.TestUnexpectedResult;
    }
    var expected_compiled: usize = 0;
    for (model.items) |item| expected_compiled += @intFromBool(item.hits >= 3 and item.id % 2 == 0);
    try testing.expectEqual(expected_compiled, cache.compiled_count);
}

test "the native cache reports no program where native code cannot run" {
    if (comptime compiler.native_supported) return;
    var cache = try JitCache.init(testing.allocator, .{ .hot_threshold = 1 });
    defer cache.deinit();
    const hash = @as([32]u8, @splat(1));
    try testing.expect((try cache.lookup(&hash, &.{0x00})) == null);
    try testing.expectEqual(@as(usize, 0), cache.len());
}
