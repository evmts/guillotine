//! Extended Storage, Caching, Lifecycle, and Trie Fuzz Tests
//!
//! Covers:
//! 1. `fuzzStateRootCanonicalAndOrderIndependence`: `state_root.trieRoot` & `state_root.stateRoot`
//!    permutation order independence, zero-slot invariance, and EIP-7702 code hash equivalence.
//! 2. `fuzzLruCacheModel`: Stateful model checker for `LruCache` across capacities {1, 2, 3, 7, 16}
//!    verifying exact values, evictions, doubly-linked list integrity, and stats.
//! 3. `fuzzSelfDestructAndCreatedContracts`: Stateful model checkers for `SelfDestruct` (repeated
//!    overwrites across nested checkpoints, `unmark`, `toOwnedSlice`) and `CreatedContracts`
//!    (nested checkpoints, zero-alloc revert, `clear`).
//! 4. `fuzzMemoryDatabaseAndProxyModel`: Stateful model checkers for `MemoryDatabase` (snapshots,
//!    `begin_batch`/`commit_batch`/`rollback_batch`, `delete_account`) and `DatabaseProxy`
//!    (`.pass_through`, `.static` write rejection, `.lru` buffered reads + `flush`/`discard`).
//! 5. `fuzzDatabaseEphemeralSpillAndTransientCache`: `Database` inline ephemeral single-account
//!    -> tombstone -> spill to 2nd account -> snapshot revert + 16-entry `transient_cache`
//!    hash-index collisions (`(key ^ addr[19]) & 15`) + `hot_code` cache against naive model.
//! 6. `fuzzTrieProofsAndPathCodecAndCompactBranch`: `MerkleTrie.prove`/`verify_proof` inclusion
//!    & exclusion roundtrips, adversarial mutated RLP into `ProofNodes.verify`, `encode_path`/
//!    `decode_path` roundtrip & malformed bytes, `TrieIterator` exact sorted KV parity, and
//!    `CompactBranchNode` vs `BranchNode` + `NodeCache`.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const fuzz_alloc = @import("fuzz_alloc.zig");

const Address = primitives.Address.Address;
const Database = evm.Database;
const MemoryDatabase = evm.MemoryDatabase;
const Account = evm.Account;
const SelfDestruct = evm.SelfDestruct;
const CreatedContracts = evm.CreatedContracts;
const state_root = evm.state_root;
const LruCache = evm.LruCache;
const DatabaseProxy = evm.DatabaseProxy;
const MerkleTrie = evm.trie.MerkleTrie;
const ProofNodes = evm.trie.ProofNodes;
const CompactBranchNode = evm.trie.CompactBranchNode;
const NodeCache = evm.trie.NodeCache;
const trie_mod = evm.trie.trie;

fn makeAddr(idx: usize) [20]u8 {
    var out: [20]u8 = @splat(0);
    out[19] = @intCast((idx % 16) + 1);
    return out;
}

// ============================================================================
// 1. State Root Canonical & Order-Independence Fuzzer
// ============================================================================

pub fn fuzzStateRootCanonicalAndOrderIndependence(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    // Part A: `trieRoot` permutation order independence with distinct 32-byte keys.
    {
        const n: usize = @min((input[0] % 12) + 1, 12);
        var entries_a = try allocator.alloc(state_root.TrieEntry, n);
        defer allocator.free(entries_a);
        var entries_b = try allocator.alloc(state_root.TrieEntry, n);
        defer allocator.free(entries_b);

        var vals: [12][8]u8 = undefined;
        for (0..n) |k| {
            var key_seed: [4]u8 = .{
                @truncate(k),
                input[k % input.len],
                input[(k * 3 + 1) % input.len],
                0x5a,
            };
            const h = state_root.keccak(&key_seed);
            const vlen: usize = (input[(k + 1) % input.len] % 8) + 1;
            for (0..vlen) |j| vals[k][j] = input[(k + j) % input.len];
            entries_a[k] = .{ .key = h, .value = vals[k][0..vlen] };
            entries_b[n - 1 - k] = entries_a[k];
        }

        var arena_a = std.heap.ArenaAllocator.init(allocator);
        defer arena_a.deinit();
        var arena_b = std.heap.ArenaAllocator.init(allocator);
        defer arena_b.deinit();

        const root_a = try state_root.trieRoot(arena_a.allocator(), entries_a);
        const root_b = try state_root.trieRoot(arena_b.allocator(), entries_b);
        try std.testing.expectEqualSlices(u8, &root_a, &root_b);
    }

    // Part B: `stateRoot` order independence, zero-slot invariance, and EIP-7702 equivalence.
    var db_fwd = Database.init(allocator);
    defer db_fwd.deinit();
    var db_rev = Database.init(allocator);
    defer db_rev.deinit();

    const num_accs: usize = @min((input[1] % 6) + 1, 6);
    const AccSpec = struct {
        addr: [20]u8,
        balance: u256,
        nonce: u64,
        has_delegation: bool,
        delegate_target: Address,
        slot0: u256,
        slot1: u256,
    };
    var specs: [6]AccSpec = undefined;
    for (0..num_accs) |k| {
        const b0 = input[(2 + k * 2) % input.len];
        const b1 = input[(3 + k * 2) % input.len];
        var target_bytes: [20]u8 = @splat(0);
        target_bytes[19] = (b1 % 20) + 0x40;
        specs[k] = .{
            .addr = makeAddr(k),
            .balance = @as(u256, b0) * 1000,
            .nonce = b1 & 0x0f,
            .has_delegation = (b0 & 1) != 0,
            .delegate_target = .{ .bytes = target_bytes },
            .slot0 = if ((b1 & 2) != 0) @as(u256, b0) + 1 else 0,
            .slot1 = if ((b1 & 4) != 0) (@as(u256, b1) << 16) | 1 else 0,
        };
    }

    // Forward insertion order + explicit zero slots written.
    for (0..num_accs) |k| {
        const sp = specs[k];
        var acc = Account.zero();
        acc.balance = sp.balance;
        acc.nonce = sp.nonce;
        if (sp.has_delegation) {
            acc.delegated_address = sp.delegate_target;
        }
        try db_fwd.set_account(sp.addr, acc);
        try db_fwd.set_storage(sp.addr, 0, sp.slot0);
        try db_fwd.set_storage(sp.addr, 1, sp.slot1);
        // Zero-slot invariance: writing 0 to an unused slot must not alter state root.
        try db_fwd.set_storage(sp.addr, 99, 0);
    }

    // Reverse insertion order + EIP-7702 code hash equivalence (`0xef0100 ++ target`).
    var k: usize = num_accs;
    while (k > 0) {
        k -= 1;
        const sp = specs[k];
        var acc = Account.zero();
        acc.balance = sp.balance;
        acc.nonce = sp.nonce;
        if (sp.has_delegation) {
            // Represent the same EIP-7702 delegation via explicit code hash keccak256(0xef0100 ++ target).
            var designator: [23]u8 = undefined;
            designator[0] = 0xef;
            designator[1] = 0x01;
            designator[2] = 0x00;
            @memcpy(designator[3..23], &sp.delegate_target.bytes);
            acc.code_hash = state_root.keccak(&designator);
        }
        try db_rev.set_account(sp.addr, acc);
        if (sp.slot1 != 0) try db_rev.set_storage(sp.addr, 1, sp.slot1);
        if (sp.slot0 != 0) try db_rev.set_storage(sp.addr, 0, sp.slot0);
    }

    const sr_fwd = try state_root.stateRoot(allocator, &db_fwd);
    const sr_rev = try state_root.stateRoot(allocator, &db_rev);
    try std.testing.expectEqualSlices(u8, &sr_fwd, &sr_rev);
}

// ============================================================================
// 2. LruCache Stateful Model Checker
// ============================================================================

fn runLruModelForCap(comptime cap: usize, allocator: std.mem.Allocator, ops: []const u8) !void {
    const Cache = LruCache(u8, u16, .{ .capacity = cap });
    var cache = try Cache.init(allocator);
    defer cache.deinit();

    // Reference model: ordered slice from MRU (index 0) to LRU (index len-1).
    const Entry = struct { k: u8, v: u16 };
    var ref: [cap]Entry = undefined;
    var ref_len: usize = 0;
    var expected_hits: u64 = 0;
    var expected_misses: u64 = 0;
    var expected_evictions: u64 = 0;

    var i: usize = 0;
    while (i + 3 <= ops.len) : (i += 3) {
        const op = ops[i];
        const key: u8 = ops[i + 1] % @as(u8, @intCast(cap * 2 + 2));
        const val: u16 = (@as(u16, ops[i + 2]) << 4) | (op & 0x0f);

        switch (op % 5) {
            0, 1 => { // put
                const evicted = try cache.put(key, val);
                // Find in ref
                var found: ?usize = null;
                for (0..ref_len) |idx| {
                    if (ref[idx].k == key) {
                        found = idx;
                        break;
                    }
                }
                if (found) |pos| {
                    try std.testing.expect(evicted == null);
                    // Move to front and update value
                    var j = pos;
                    while (j > 0) : (j -= 1) ref[j] = ref[j - 1];
                    ref[0] = .{ .k = key, .v = val };
                } else {
                    if (ref_len == cap) {
                        const exp_ev = ref[cap - 1];
                        try std.testing.expect(evicted != null);
                        try std.testing.expectEqual(exp_ev.k, evicted.?.key);
                        try std.testing.expectEqual(exp_ev.v, evicted.?.value);
                        expected_evictions += 1;
                    } else {
                        try std.testing.expect(evicted == null);
                        ref_len += 1;
                    }
                    var j = ref_len - 1;
                    while (j > 0) : (j -= 1) ref[j] = ref[j - 1];
                    ref[0] = .{ .k = key, .v = val };
                }
            },
            2 => { // get
                const got = cache.get(key);
                var found: ?usize = null;
                for (0..ref_len) |idx| {
                    if (ref[idx].k == key) {
                        found = idx;
                        break;
                    }
                }
                if (found) |pos| {
                    expected_hits += 1;
                    try std.testing.expectEqual(@as(?u16, ref[pos].v), got);
                    const e = ref[pos];
                    var j = pos;
                    while (j > 0) : (j -= 1) ref[j] = ref[j - 1];
                    ref[0] = e;
                } else {
                    expected_misses += 1;
                    try std.testing.expect(got == null);
                }
            },
            3 => { // remove
                const removed = cache.remove(key);
                var found: ?usize = null;
                for (0..ref_len) |idx| {
                    if (ref[idx].k == key) {
                        found = idx;
                        break;
                    }
                }
                if (found) |pos| {
                    try std.testing.expectEqual(@as(?u16, ref[pos].v), removed);
                    var j = pos;
                    while (j + 1 < ref_len) : (j += 1) ref[j] = ref[j + 1];
                    ref_len -= 1;
                } else {
                    try std.testing.expect(removed == null);
                }
            },
            else => { // clear
                cache.clear();
                ref_len = 0;
            },
        }

        // Verify size, stats, and doubly-linked list integrity (forward & backward).
        const stats = cache.getStats();
        try std.testing.expectEqual(ref_len, stats.size);
        try std.testing.expectEqual(expected_hits, stats.hits);
        try std.testing.expectEqual(expected_misses, stats.misses);
        try std.testing.expectEqual(expected_evictions, stats.evictions);
        try std.testing.expectEqual(ref_len, cache.map.count());

        // Forward walk from head -> tail must match ref[0..ref_len].
        const INVALID: usize = std.math.maxInt(usize);
        var cur = cache.head;
        var prev: usize = INVALID;
        for (0..ref_len) |idx| {
            try std.testing.expect(cur != INVALID);
            const node = cache.nodes[cur];
            try std.testing.expect(node.in_use);
            try std.testing.expectEqual(prev, node.prev);
            try std.testing.expectEqual(ref[idx].k, node.key);
            try std.testing.expectEqual(ref[idx].v, node.value);
            prev = cur;
            cur = node.next;
        }
        try std.testing.expectEqual(INVALID, cur);
        try std.testing.expectEqual(prev, cache.tail);
    }
}

pub fn fuzzLruCacheModel(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();
    switch (input[0] % 5) {
        0 => try runLruModelForCap(1, allocator, input[1..]),
        1 => try runLruModelForCap(2, allocator, input[1..]),
        2 => try runLruModelForCap(3, allocator, input[1..]),
        3 => try runLruModelForCap(7, allocator, input[1..]),
        else => try runLruModelForCap(16, allocator, input[1..]),
    }
}

// ============================================================================
// 3. SelfDestruct & CreatedContracts Stateful Model Checkers
// ============================================================================

const SD_NUM = 8;

pub fn fuzzSelfDestructAndCreatedContracts(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();

    // Part A: SelfDestruct stateful model with nested checkpoints, overwrites, unmark, toOwnedSlice.
    {
        var sd = SelfDestruct.init(allocator);
        defer sd.deinit();

        const RefSd = struct { recipient: [SD_NUM]?Address = @splat(null) };
        var ref = RefSd{};

        const Snap = struct { cp: SelfDestruct.Checkpoint, state: RefSd };
        var snaps = std.ArrayList(Snap).empty;
        defer snaps.deinit(allocator);

        var i: usize = 0;
        while (i + 3 <= input.len) : (i += 3) {
            const op = input[i];
            const c_idx: usize = input[i + 1] % SD_NUM;
            const r_idx: usize = input[i + 2] % SD_NUM;
            const contract = Address{ .bytes = makeAddr(c_idx) };
            const recipient = Address{ .bytes = makeAddr(r_idx + 8) };

            switch (op % 7) {
                0, 1 => { // mark_for_destruction (including repeated overwrites!)
                    try sd.mark_for_destruction(contract, recipient);
                    ref.recipient[c_idx] = recipient;
                },
                2 => { // checkpoint
                    if (snaps.items.len < 6) {
                        try snaps.append(allocator, .{ .cp = sd.checkpoint(), .state = ref });
                    }
                },
                3 => { // revert
                    if (snaps.items.len > 0) {
                        const pos = input[i + 2] % snaps.items.len;
                        const s = snaps.items[pos];
                        sd.revert(s.cp);
                        ref = s.state;
                        snaps.items.len = pos;
                    }
                },
                4 => { // unmark (invalidates prior checkpoints per contract)
                    const removed = sd.unmark(contract);
                    try std.testing.expectEqual(ref.recipient[c_idx] != null, removed);
                    ref.recipient[c_idx] = null;
                    snaps.clearRetainingCapacity();
                },
                5 => { // toOwnedSlice parity check
                    const slice = try sd.toOwnedSlice(allocator);
                    defer if (slice.len > 0) allocator.free(slice);
                    try std.testing.expectEqual(@as(usize, sd.count()), slice.len);
                    for (slice) |rec| {
                        const got = sd.get_recipient(rec.contract);
                        try std.testing.expect(got != null);
                        try std.testing.expectEqualSlices(u8, &rec.beneficiary.bytes, &got.?.bytes);
                    }
                },
                else => { // clear
                    sd.clear();
                    ref = .{};
                    snaps.clearRetainingCapacity();
                },
            }

            var expected_count: u32 = 0;
            for (0..SD_NUM) |idx| {
                const c = Address{ .bytes = makeAddr(idx) };
                if (ref.recipient[idx]) |exp_r| {
                    expected_count += 1;
                    try std.testing.expect(sd.is_marked_for_destruction(c));
                    const got = sd.get_recipient(c);
                    try std.testing.expect(got != null);
                    try std.testing.expectEqualSlices(u8, &exp_r.bytes, &got.?.bytes);
                } else {
                    try std.testing.expect(!sd.is_marked_for_destruction(c));
                    try std.testing.expect(sd.get_recipient(c) == null);
                }
            }
            try std.testing.expectEqual(expected_count, sd.count());
        }
    }

    // Part B: CreatedContracts stateful model with nested checkpoints & zero-alloc revert.
    {
        var cc = CreatedContracts.init(allocator);
        defer cc.deinit();

        const RefCc = struct { created: [SD_NUM]bool = @splat(false) };
        var ref = RefCc{};

        const Snap = struct { cp: CreatedContracts.Checkpoint, state: RefCc };
        var snaps = std.ArrayList(Snap).empty;
        defer snaps.deinit(allocator);

        var i: usize = 0;
        while (i + 2 <= input.len) : (i += 2) {
            const op = input[i];
            const idx: usize = input[i + 1] % SD_NUM;
            const addr = Address{ .bytes = makeAddr(idx) };

            switch (op % 5) {
                0, 1 => { // mark_created
                    try cc.mark_created(addr);
                    ref.created[idx] = true;
                },
                2 => { // checkpoint
                    if (snaps.items.len < 6) {
                        try snaps.append(allocator, .{ .cp = cc.checkpoint(), .state = ref });
                    }
                },
                3 => { // revert
                    if (snaps.items.len > 0) {
                        const pos = input[i + 1] % snaps.items.len;
                        const s = snaps.items[pos];
                        cc.revert(s.cp);
                        ref = s.state;
                        snaps.items.len = pos;
                    } else {
                        // Reverting with a mark above count is a safe no-op.
                        cc.revert(100);
                    }
                },
                else => { // clear
                    cc.clear();
                    ref = .{};
                    snaps.clearRetainingCapacity();
                },
            }

            var expected_count: u32 = 0;
            for (0..SD_NUM) |k| {
                const a = Address{ .bytes = makeAddr(k) };
                if (ref.created[k]) expected_count += 1;
                try std.testing.expectEqual(ref.created[k], cc.was_created_in_tx(a));
            }
            try std.testing.expectEqual(expected_count, cc.count());
        }
    }
}

// ============================================================================
// 4. MemoryDatabase & DatabaseProxy Stateful Model Checkers
// ============================================================================

const MEM_ADDRS = 4;
const MEM_SLOTS = 4;

const SimpleState = struct {
    exists: [MEM_ADDRS]bool = @splat(false),
    balance: [MEM_ADDRS]u256 = @splat(0),
    nonce: [MEM_ADDRS]u64 = @splat(0),
    storage: [MEM_ADDRS][MEM_SLOTS]u256 = @splat(@splat(0)),
};

fn verifyMemoryDb(db: *MemoryDatabase, ref: *const SimpleState) !void {
    for (0..MEM_ADDRS) |a| {
        const addr = makeAddr(a);
        const got = try db.get_account(addr);
        try std.testing.expectEqual(ref.exists[a], db.account_exists(addr));
        if (!ref.exists[a]) {
            try std.testing.expect(got == null);
            try std.testing.expectEqual(@as(u256, 0), try db.get_balance(addr));
        } else {
            try std.testing.expect(got != null);
            try std.testing.expectEqual(ref.balance[a], got.?.balance);
            try std.testing.expectEqual(ref.nonce[a], got.?.nonce);
        }
        for (0..MEM_SLOTS) |s| {
            try std.testing.expectEqual(ref.storage[a][s], try db.get_storage(addr, s));
        }
    }
}

pub fn fuzzMemoryDatabaseAndProxyModel(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();

    // Part A: MemoryDatabase with snapshots + begin_batch/commit_batch/rollback_batch + delete_account.
    {
        var db = MemoryDatabase.init(allocator);
        defer db.deinit();

        var base_ref = SimpleState{};
        var live_ref = SimpleState{};
        var in_batch = false;

        const Snap = struct { id: u64, state: SimpleState };
        var snaps = std.ArrayList(Snap).empty;
        defer snaps.deinit(allocator);

        var i: usize = 0;
        while (i + 3 <= input.len) : (i += 3) {
            const op = input[i];
            const a: usize = input[i + 1] % MEM_ADDRS;
            const s: usize = (input[i + 1] >> 4) % MEM_SLOTS;
            const val_b = input[i + 2];
            const addr = makeAddr(a);

            switch (op % 9) {
                0 => { // set_account
                    var acc = Account.zero();
                    acc.balance = @as(u256, val_b) * 10;
                    acc.nonce = val_b;
                    try db.set_account(addr, acc);
                    live_ref.exists[a] = true;
                    live_ref.balance[a] = acc.balance;
                    live_ref.nonce[a] = acc.nonce;
                    if (!in_batch) base_ref = live_ref;
                },
                1 => { // delete_account
                    try db.delete_account(addr);
                    live_ref.exists[a] = false;
                    live_ref.balance[a] = 0;
                    live_ref.nonce[a] = 0;
                    live_ref.storage[a] = @splat(0);
                    if (!in_batch) base_ref = live_ref;
                },
                2 => { // set_storage
                    const v: u256 = if (val_b < 24) 0 else @as(u256, val_b);
                    try db.set_storage(addr, s, v);
                    live_ref.storage[a][s] = v;
                    if (!in_batch) base_ref = live_ref;
                },
                3 => { // create_snapshot (only when not in batch, since snapshots capture base maps)
                    if (!in_batch and snaps.items.len < 5) {
                        const id = try db.create_snapshot();
                        try snaps.append(allocator, .{ .id = id, .state = base_ref });
                    }
                },
                4 => { // revert_to_snapshot
                    if (!in_batch and snaps.items.len > 0) {
                        const pos = val_b % snaps.items.len;
                        const snap = snaps.items[pos];
                        try db.revert_to_snapshot(snap.id);
                        base_ref = snap.state;
                        live_ref = snap.state;
                        snaps.items.len = pos;
                    }
                },
                5 => { // commit_snapshot
                    if (!in_batch and snaps.items.len > 0) {
                        const snap = snaps.pop().?;
                        try db.commit_snapshot(snap.id);
                    }
                },
                6 => { // begin_batch
                    if (!in_batch) {
                        try db.begin_batch();
                        in_batch = true;
                    } else {
                        try std.testing.expectError(Database.Error.NoBatchInProgress, db.begin_batch());
                    }
                },
                7 => { // commit_batch
                    if (in_batch) {
                        try db.commit_batch();
                        in_batch = false;
                        base_ref = live_ref;
                    } else {
                        try std.testing.expectError(Database.Error.NoBatchInProgress, db.commit_batch());
                    }
                },
                else => { // rollback_batch
                    if (in_batch) {
                        try db.rollback_batch();
                        in_batch = false;
                        live_ref = base_ref;
                    } else {
                        try std.testing.expectError(Database.Error.NoBatchInProgress, db.rollback_batch());
                    }
                },
            }

            try verifyMemoryDb(&db, &live_ref);
        }
    }

    // Part B: DatabaseProxy across `.pass_through`, `.static`, and `.lru` (+ `flush`/`discard`).
    {
        var base = Database.init(allocator);
        defer base.deinit();

        // 1. pass_through forwards writes directly.
        var pt = DatabaseProxy(.pass_through, Database).init(&base);
        defer pt.deinit();
        var acc0 = Account.zero();
        acc0.balance = 500;
        acc0.nonce = 1;
        try pt.set_account(makeAddr(0), acc0);
        try pt.set_storage(makeAddr(0), 0, 123);
        try std.testing.expectEqual(@as(u256, 500), try base.get_balance(makeAddr(0)));
        try std.testing.expectEqual(@as(u256, 123), try base.get_storage(makeAddr(0), 0));

        // 2. static rejects every write with PermissionDenied while allowing reads.
        var st = DatabaseProxy(.static, Database).init(&base);
        defer st.deinit();
        try std.testing.expectEqual(@as(u256, 500), try st.get_balance(makeAddr(0)));
        try std.testing.expectEqual(@as(u256, 123), try st.get_storage(makeAddr(0), 0));
        try std.testing.expectError(Database.Error.PermissionDenied, st.set_account(makeAddr(0), acc0));
        try std.testing.expectError(Database.Error.PermissionDenied, st.delete_account(makeAddr(0)));
        try std.testing.expectError(Database.Error.PermissionDenied, st.set_balance(makeAddr(0), 1));
        try std.testing.expectError(Database.Error.PermissionDenied, st.set_nonce(makeAddr(0), 2));
        try std.testing.expectError(Database.Error.PermissionDenied, st.set_storage(makeAddr(0), 0, 1));
        try std.testing.expectError(Database.Error.PermissionDenied, st.set_transient_storage(makeAddr(0), 0, 1));
        try std.testing.expectError(Database.Error.PermissionDenied, st.set_code(&.{0x00}));

        // 3. lru stateful model checker: buffered reads + flush + discard.
        var lru = DatabaseProxy(.lru, Database).init(&base, allocator);
        defer lru.deinit();

        var base_ref = SimpleState{};
        base_ref.exists[0] = true;
        base_ref.balance[0] = 500;
        base_ref.nonce[0] = 1;
        base_ref.storage[0][0] = 123;
        var lru_ref = base_ref;

        var i: usize = 0;
        while (i + 3 <= input.len) : (i += 3) {
            const op = input[i];
            const a: usize = input[i + 1] % MEM_ADDRS;
            const s: usize = (input[i + 1] >> 4) % MEM_SLOTS;
            const val_b = input[i + 2];
            const addr = makeAddr(a);

            switch (op % 7) {
                0 => { // set_account
                    var acc = Account.zero();
                    acc.balance = @as(u256, val_b) * 100;
                    acc.nonce = val_b;
                    try lru.set_account(addr, acc);
                    lru_ref.exists[a] = true;
                    lru_ref.balance[a] = acc.balance;
                    lru_ref.nonce[a] = acc.nonce;
                },
                1 => { // set_balance
                    const bal: u256 = @as(u256, val_b) * 7;
                    try lru.set_balance(addr, bal);
                    lru_ref.exists[a] = true;
                    lru_ref.balance[a] = bal;
                },
                2 => { // set_nonce
                    try lru.set_nonce(addr, val_b);
                    lru_ref.exists[a] = true;
                    lru_ref.nonce[a] = val_b;
                },
                3 => { // delete_account
                    try lru.delete_account(addr);
                    lru_ref.exists[a] = false;
                    lru_ref.balance[a] = 0;
                    lru_ref.nonce[a] = 0;
                    lru_ref.storage[a] = @splat(0);
                },
                4 => { // set_storage
                    const v: u256 = if (val_b < 20) 0 else @as(u256, val_b);
                    try lru.set_storage(addr, s, v);
                    lru_ref.storage[a][s] = v;
                },
                5 => { // flush -> inner must match lru_ref
                    var changes = try lru.flush();
                    changes.deinit(allocator);
                    base_ref = lru_ref;
                },
                else => { // discard -> lru reverts to base_ref
                    lru.discard();
                    lru_ref = base_ref;
                },
            }

            // Verify both lru view and inner base DB!
            for (0..MEM_ADDRS) |aa| {
                const ad = makeAddr(aa);
                try std.testing.expectEqual(lru_ref.exists[aa], lru.account_exists(ad));
                try std.testing.expectEqual(lru_ref.balance[aa], try lru.get_balance(ad));
                try std.testing.expectEqual(lru_ref.nonce[aa], try lru.get_nonce(ad));
                try std.testing.expectEqual(base_ref.exists[aa], base.account_exists(ad));
                try std.testing.expectEqual(base_ref.balance[aa], try base.get_balance(ad));
                for (0..MEM_SLOTS) |ss| {
                    try std.testing.expectEqual(lru_ref.storage[aa][ss], try lru.get_storage(ad, ss));
                    try std.testing.expectEqual(base_ref.storage[aa][ss], try base.get_storage(ad, ss));
                }
            }
        }
    }
}

// ============================================================================
// 5. Database Inline Ephemeral Spill, Transient Cache Collisions & Hot Code
// ============================================================================

pub fn fuzzDatabaseEphemeralSpillAndTransientCache(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    var db = Database.init(allocator);
    defer db.deinit();

    // Seed 3 accounts with distinct code so `hot_code` cache is populated and invalidated.
    const addr0 = makeAddr(0);
    const addr1 = makeAddr(1);
    const addr2 = makeAddr(2);
    const code_a = [_]u8{ 0x60, 0x01, 0x00 };
    const code_b = [_]u8{ 0x60, 0x02, 0x60, 0x03, 0x01, 0x00 };
    const hash_a = try db.set_code(&code_a);
    const hash_b = try db.set_code(&code_b);

    var acc0 = Account.zero();
    acc0.balance = 1000;
    acc0.code_hash = hash_a;
    try db.set_account(addr0, acc0);

    var acc1 = Account.zero();
    acc1.balance = 2000;
    acc1.code_hash = hash_b;
    try db.set_account(addr1, acc1);

    // Prime hot_code cache.
    try std.testing.expectEqualSlices(u8, &code_a, try db.get_code_by_address(addr0));
    try std.testing.expectEqualSlices(u8, &code_b, try db.get_code_by_address(addr1));

    // Part A: Inline ephemeral single-account -> tombstone -> spill to 2nd account -> snapshot revert.
    {
        try db.begin_ephemeral_view();
        defer db.discard_ephemeral_view();

        const snap0 = try db.create_snapshot();
        // Touch single account (stays in inline fast-path slot).
        try db.set_balance(addr0, 7777);
        try std.testing.expectEqual(@as(u256, 7777), try db.get_balance(addr0));

        if ((input[0] & 1) != 0) {
            // Tombstone that same single account while still inline.
            try db.delete_account(addr0);
            try std.testing.expect((try db.get_account(addr0)) == null);
            try std.testing.expectError(Database.Error.AccountNotFound, db.get_code_by_address(addr0));
        }

        const snap1 = try db.create_snapshot();
        // Spill to 2nd account (forces migration from inline single-account slot to HashMap).
        try db.set_balance(addr1, 8888);
        try db.set_balance(addr2, 9999);
        try std.testing.expectEqual(@as(u256, 8888), try db.get_balance(addr1));
        try std.testing.expectEqual(@as(u256, 9999), try db.get_balance(addr2));

        // Update code on addr1 inside ephemeral view -> must invalidate hot_code!
        var new_acc1 = (try db.get_account(addr1)).?;
        new_acc1.code_hash = hash_a;
        try db.set_account(addr1, new_acc1);
        try std.testing.expectEqualSlices(u8, &code_a, try db.get_code_by_address(addr1));

        // Revert to snap1 -> addr1 & addr2 writes undone, addr1 code back to code_b.
        try db.revert_to_snapshot(snap1);
        try std.testing.expectEqual(@as(u256, 2000), try db.get_balance(addr1));
        try std.testing.expect((try db.get_account(addr2)) == null);
        try std.testing.expectEqualSlices(u8, &code_b, try db.get_code_by_address(addr1));

        // Revert to snap0 -> addr0 restored to base 1000 & code_a.
        try db.revert_to_snapshot(snap0);
        try std.testing.expectEqual(@as(u256, 1000), try db.get_balance(addr0));
        try std.testing.expectEqualSlices(u8, &code_a, try db.get_code_by_address(addr0));
    }

    // Base state must be untouched after discard_ephemeral_view.
    try std.testing.expectEqual(@as(u256, 1000), try db.get_balance(addr0));
    try std.testing.expectEqualSlices(u8, &code_a, try db.get_code_by_address(addr0));
    try std.testing.expectEqualSlices(u8, &code_b, try db.get_code_by_address(addr1));

    // Part B: 16-entry `transient_cache` hash-index collision fuzzer (`(key ^ addr[19]) & 15`).
    // Use 4 addresses with colliding `(key ^ addr[19]) & 15` indices across snapshots & clears.
    const TrKey = struct { a: usize, k: usize };
    const NUM_TR_KEYS = 8;
    // Construct keys that intentionally collide in `(key ^ addr[19]) & 15`:
    // addr[19] = a + 1, so keys k_vals[j] = (j * 16) | ((a + 1) ^ target_bucket) all hit the same bucket!
    var ref_tr: [4][NUM_TR_KEYS]u256 = @splat(@splat(0));
    const SnapTr = struct { id: u64, state: [4][NUM_TR_KEYS]u256 };
    var tr_snaps = std.ArrayList(SnapTr).empty;
    defer tr_snaps.deinit(allocator);

    const target_bucket: u256 = input[1] & 15;
    var i: usize = 2;
    while (i + 3 <= input.len) : (i += 3) {
        const op = input[i];
        const a: usize = input[i + 1] % 4;
        const k_idx: usize = (input[i + 1] >> 4) % NUM_TR_KEYS;
        const addr = makeAddr(a);
        const key: u256 = (@as(u256, k_idx) * 16) | ((@as(u256, addr[19]) ^ target_bucket) & 15);
        const val: u256 = if (input[i + 2] < 20) 0 else (@as(u256, input[i + 2]) << 8) | k_idx;

        switch (op % 5) {
            0, 1 => { // set_transient_storage
                try db.set_transient_storage(addr, key, val);
                ref_tr[a][k_idx] = val;
            },
            2 => { // create_snapshot
                if (tr_snaps.items.len < 5) {
                    const id = try db.create_snapshot();
                    try tr_snaps.append(allocator, .{ .id = id, .state = ref_tr });
                }
            },
            3 => { // revert_to_snapshot
                if (tr_snaps.items.len > 0) {
                    const pos = input[i + 2] % tr_snaps.items.len;
                    const snap = tr_snaps.items[pos];
                    try db.revert_to_snapshot(snap.id);
                    ref_tr = snap.state;
                    tr_snaps.items.len = pos;
                }
            },
            else => { // clear_transient_storage (only when no active snapshots, as at tx end)
                if (tr_snaps.items.len == 0) {
                    db.clear_transient_storage();
                    ref_tr = @splat(@splat(0));
                }
            },
        }

        // Verify every colliding (addr, key) pair matches naive model.
        _ = TrKey{ .a = a, .k = k_idx };
        for (0..4) |aa| {
            const ad = makeAddr(aa);
            for (0..NUM_TR_KEYS) |kk| {
                const tk: u256 = (@as(u256, kk) * 16) | ((@as(u256, ad[19]) ^ target_bucket) & 15);
                try std.testing.expectEqual(ref_tr[aa][kk], try db.get_transient_storage(ad, tk));
            }
        }
    }
}

// ============================================================================
// 6. Trie Proofs, Path Codec, TrieIterator, CompactBranchNode & NodeCache
// ============================================================================

const TRIE_KEYS = [_][]const u8{
    "a", "ab", "abc", "abd", "b", "ba", "do", "dog", "doge", "horse", "\x00", "\x00\x01",
};

pub fn fuzzTrieProofsAndPathCodecAndCompactBranch(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    // Part A: `encode_path` / `decode_path` roundtrip + malformed bytes.
    {
        const nib_len = @min(input[0] % 32, input.len);
        const nibbles = try allocator.alloc(u8, nib_len);
        defer allocator.free(nibbles);
        for (0..nib_len) |k| nibbles[k] = input[k] & 0x0f;
        const is_leaf = (input[1] & 1) != 0;

        const encoded = try trie_mod.encode_path(allocator, nibbles, is_leaf);
        defer allocator.free(encoded);
        const decoded = try trie_mod.decode_path(allocator, encoded);
        defer allocator.free(decoded.nibbles);

        try std.testing.expectEqual(is_leaf, decoded.is_leaf);
        try std.testing.expectEqualSlices(u8, nibbles, decoded.nibbles);

        // Malformed arbitrary bytes into `decode_path` must return cleanly or error without leaking.
        const raw_slice = input[0..@min(input.len, 24)];
        if (trie_mod.decode_path(allocator, raw_slice)) |res| {
            allocator.free(res.nibbles);
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        }
    }

    // Part B: MerkleTrie `prove`/`verify_proof` inclusion & exclusion + `TrieIterator` sorted parity.
    {
        var mt = MerkleTrie.init(allocator);
        defer mt.deinit();

        var ref = std.StringHashMap([]const u8).init(allocator);
        defer ref.deinit();

        const vals = [_][]const u8{ "v1", "val_two", "value_three_long_enough_to_hash_32b!", "x", "\x01\x02\x03" };
        var i: usize = 0;
        while (i + 2 <= input.len and i < 24) : (i += 2) {
            const k = TRIE_KEYS[input[i] % TRIE_KEYS.len];
            const v = vals[input[i + 1] % vals.len];
            if ((input[i + 1] & 0x80) != 0) {
                try mt.delete(k);
                _ = ref.remove(k);
            } else {
                try mt.put(k, v);
                try ref.put(k, v);
            }
        }

        if (mt.root_hash()) |root| {
            // Inclusion & exclusion proofs for every key in TRIE_KEYS.
            for (TRIE_KEYS) |k| {
                const proof_list = try mt.prove(k);
                defer {
                    for (proof_list) |item| allocator.free(item);
                    allocator.free(proof_list);
                }
                const expected = ref.get(k);
                const valid = try mt.verify_proof(root, k, proof_list, expected);
                try std.testing.expect(valid);
                // Wrong value must NOT verify!
                const wrong: ?[]const u8 = if (expected == null) "unexpected" else null;
                const invalid = try mt.verify_proof(root, k, proof_list, wrong);
                try std.testing.expect(!invalid);

                // Tampering any byte of a proof node MUST fail verification against `root`.
                if (proof_list.len > 0 and proof_list[0].len > 0) {
                    const tampered = try allocator.alloc([]const u8, proof_list.len);
                    defer allocator.free(tampered);
                    @memcpy(tampered, proof_list);
                    const mutated_first = try allocator.dupe(u8, proof_list[0]);
                    defer allocator.free(mutated_first);
                    mutated_first[mutated_first.len - 1] ^= 0x01;
                    tampered[0] = mutated_first;
                    const forged_ok = mt.verify_proof(root, k, tampered, expected) catch false;
                    try std.testing.expect(!forged_ok);
                }
            }

            // Adversarial mutated RLP into `ProofNodes.verify`: bounded termination, zero leaks.
            var adv = ProofNodes.init(allocator);
            defer adv.deinit();
            const raw_node = input[0..@min(input.len, 128)];
            const raw_hash = state_root.keccak(raw_node);
            try adv.add_node(raw_hash, raw_node);
            if (adv.verify(allocator, raw_hash, "dog", "v1")) |_| {} else |err| switch (err) {
                error.OutOfMemory => return err,
                else => {},
            }

            // TrieIterator exact sorted KV parity against ref.
            var iter = try mt.builder.iterator(allocator);
            defer iter.deinit();
            var seen: usize = 0;
            var prev_key: ?[]u8 = null;
            defer if (prev_key) |pk| allocator.free(pk);
            while (try iter.next()) |kv| {
                defer allocator.free(kv.value);
                const exp = ref.get(kv.key);
                try std.testing.expect(exp != null);
                try std.testing.expectEqualSlices(u8, exp.?, kv.value);
                if (prev_key) |pk| {
                    try std.testing.expect(std.mem.order(u8, pk, kv.key) == .lt);
                    allocator.free(pk);
                }
                prev_key = kv.key;
                seen += 1;
            }
            try std.testing.expectEqual(ref.count(), seen);
        }
    }

    // Part C: `CompactBranchNode` vs `BranchNode` encoding parity + `NodeCache`.
    {
        var compact = CompactBranchNode.init(allocator);
        defer compact.deinit();

        var i: usize = 0;
        while (i + 2 <= input.len and i < 32) : (i += 2) {
            const nibble: u4 = @truncate(input[i]);
            const mode = input[i + 1];
            if ((mode & 0x03) == 0) {
                try compact.remove_child(nibble);
            } else if ((mode & 0x03) == 1) {
                const raw = try allocator.dupe(u8, &[_]u8{ mode, @as(u8, nibble) });
                try compact.add_child(nibble, .{ .Raw = raw }, false, false);
            } else {
                const h = state_root.keccak(&[_]u8{ mode, @as(u8, nibble) });
                try compact.add_child(nibble, .{ .Hash = h }, true, true);
            }
        }
        // Also exercise branch-node terminator `.value` (both Raw and Hash variants).
        if (input.len >= 2 and (input[0] & 0x03) != 0) {
            if ((input[0] & 1) == 0) {
                compact.value = .{ .Raw = try allocator.dupe(u8, &[_]u8{ input[1], 0x42 }) };
            } else {
                compact.value = .{ .Hash = state_root.keccak(&[_]u8{ input[1], 0x99 }) };
            }
        }

        var branch = try compact.to_branch_node(allocator);
        defer branch.deinit(allocator);

        const enc_compact = try compact.encode(allocator);
        defer allocator.free(enc_compact);
        const enc_branch = try branch.encode(allocator);
        defer allocator.free(enc_branch);
        try std.testing.expectEqualSlices(u8, enc_branch, enc_compact);

        // NodeCache lifecycle: cache_hash -> get_cached_hash -> mark_dirty -> update_hash -> clear.
        var nc = NodeCache.init(allocator);
        defer nc.deinit();
        const h1 = state_root.keccak(enc_compact);
        const h2 = state_root.keccak(input);
        try nc.cache_hash("node_a", h1);
        try std.testing.expectEqualSlices(u8, &h1, &nc.get_cached_hash("node_a").?);
        nc.mark_dirty("node_a");
        try std.testing.expect(nc.get_cached_hash("node_a") == null);
        try nc.update_hash("node_a", h2);
        try std.testing.expectEqualSlices(u8, &h2, &nc.get_cached_hash("node_a").?);
        nc.reset_hex_arena();
        nc.clear();
        try std.testing.expect(nc.get_cached_hash("node_a") == null);
    }
}

// ============================================================================
// Seed Corpora & std.testing.fuzz Registration
// ============================================================================

const state_root_corpus: []const []const u8 = &.{
    &.{ 4, 3, 1, 2, 3, 4, 5, 6, 7, 8 },
    &.{ 8, 5, 0xff, 0x07, 0x00, 0x06, 0x11, 0x22, 0x33, 0x44 },
};

const lru_corpus: []const []const u8 = &.{
    &.{ 0, 0, 1, 10, 0, 2, 20, 2, 1, 0, 3, 2, 0, 4, 0, 0 },
    &.{ 2, 0, 0, 1, 0, 1, 2, 0, 2, 3, 0, 3, 4, 2, 1, 0, 3, 2, 0 },
    &.{ 4, 1, 5, 99, 1, 6, 88, 2, 5, 0, 1, 7, 77, 3, 6, 0 },
};

const sd_cc_corpus: []const []const u8 = &.{
    &.{ 0, 0, 1, 2, 0, 0, 0, 0, 2, 1, 1, 3, 5, 0, 0, 3, 0, 0, 4, 0, 0 },
    &.{ 1, 2, 3, 2, 0, 0, 0, 2, 4, 2, 0, 0, 0, 2, 5, 3, 0, 1, 6, 0, 0 },
};

const mem_proxy_corpus: []const []const u8 = &.{
    &.{ 0, 0, 10, 2, 0, 55, 6, 0, 0, 1, 0, 0, 2, 0, 77, 8, 0, 0, 3, 0, 0, 0, 1, 20, 4, 0, 0 },
    &.{ 6, 0, 0, 0, 0, 15, 2, 0x10, 99, 7, 0, 0, 5, 0, 0, 1, 0, 0 },
};

const eph_tr_corpus: []const []const u8 = &.{
    &.{ 1, 5, 0, 0x00, 42, 0, 0x11, 77, 2, 0, 0, 0, 0x00, 99, 3, 0, 0, 4, 0, 0 },
    &.{ 0, 12, 1, 0x22, 33, 2, 0, 0, 1, 0x33, 44, 0, 0x22, 0, 3, 0, 0 },
};

const trie_ext_corpus: []const []const u8 = &.{
    &.{ 6, 1, 0, 1, 1, 2, 2, 3, 6, 4, 7, 1, 8, 2, 9, 3 },
    &.{ 10, 0, 6, 0, 7, 1, 8, 2, 7, 0x80, 10, 3, 11, 4 },
    // Regression: inline < 32-byte child node in MerkleTrie.prove/verify_proof
    &.{ 0x11, 0xb5, 0x72, 0xd3, 0x7e, 0xde, 0x7f, 0x55, 0xbb, 0xc4, 0x68, 0xca, 0x70, 0x56, 0x5a, 0x21, 0xb5, 0xd2, 0x24, 0x71, 0x35, 0xc6, 0xb4, 0x66, 0x33, 0x38, 0x46 },
    // Regression: iter79 CorruptedNode in MerkleTrie.prove/verify_proof
    &.{ 0xac, 0x0a, 0x42, 0xed, 0x92, 0xca, 0x7b, 0xd3, 0x54, 0x33, 0x29, 0xf1, 0x56, 0x56, 0x8b, 0x3a, 0xd3, 0xdf, 0x1b, 0x5a, 0x22, 0x02, 0xab, 0xed, 0x44, 0xef, 0x16, 0xd7, 0x7d, 0x61, 0xac, 0x58, 0xfc, 0xbd, 0x9f, 0x2b, 0x51, 0xc9, 0x71, 0xdf, 0x59, 0x87, 0xf0, 0x4b, 0x09, 0x8e, 0x2d, 0xa2, 0x1f, 0x16, 0x5d, 0x8a, 0x2d, 0x45, 0x49, 0x0e, 0xe0, 0x30, 0xb5, 0x1d },
};

test "fuzz state_root canonical trieRoot, stateRoot order independence, and EIP-7702" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzStateRootCanonicalAndOrderIndependence), .{ .corpus = state_root_corpus });
}

test "fuzz LruCache stateful model across capacities 1, 2, 3, 7, 16" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzLruCacheModel), .{ .corpus = lru_corpus });
}

test "fuzz SelfDestruct and CreatedContracts nested checkpoints and zero-alloc revert" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzSelfDestructAndCreatedContracts), .{ .corpus = sd_cc_corpus });
}

test "fuzz MemoryDatabase batch/snapshots and DatabaseProxy pass_through/static/lru" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzMemoryDatabaseAndProxyModel), .{ .corpus = mem_proxy_corpus });
}

test "fuzz Database inline ephemeral spill, transient_cache collisions, and hot_code" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzDatabaseEphemeralSpillAndTransientCache), .{ .corpus = eph_tr_corpus });
}

test "fuzz MerkleTrie proofs, adversarial RLP, path codec, TrieIterator, CompactBranchNode, NodeCache" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzTrieProofsAndPathCodecAndCompactBranch), .{ .corpus = trie_ext_corpus });
}
