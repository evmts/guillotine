//! Fuzz targets for JumpTable (Fibonacci open-addressed hash table),
//! UndoLog (tagged multi-stream journal log), and inline-fast AccessList
//! (inline-to-spilled transitions and checkpoint/revert across spill boundaries).

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const fuzz_alloc = @import("fuzz_alloc.zig");

const Address = primitives.Address.Address;
const JumpTable = evm.dispatch_jump_table.JumpTable;
const undo_log = evm.undo_log;
const UndoLog = undo_log.UndoLog;
const SlotKey = evm.SlotKey;
const Account = evm.Account;
const InlineAccessList = evm.access_list.createAccessList(.{ .inline_fast_addresses = true });

const MockFrame = struct {
    pub const PcType = u32;
};
const MockDispatch = struct {
    cursor: [*]const u64,
};
const TestJumpTable = JumpTable(MockFrame, MockDispatch);

/// Fuzz JumpTable insert, lookup, duplicate rejection, out-of-range rejection,
/// findJumpTarget, and findPc against a reference AutoHashMap.
pub fn fuzzJumpTableOpenAddressed(_: void, input: []const u8) !void {
    if (input.len < 2) return;
    const allocator = fuzz_alloc.get();

    const max_entries: usize = @as(usize, input[0] % 64);
    const schedule_len: usize = @max(max_entries * 2 + 4, 8);
    const schedule = try allocator.alloc(u64, schedule_len);
    defer allocator.free(schedule);
    @memset(schedule, 0);

    var table = try TestJumpTable.create(allocator, max_entries, schedule.ptr);
    defer table.deinit(allocator);

    var ref = std.AutoHashMap(u32, u32).init(allocator);
    defer ref.deinit();

    var i: usize = 1;
    var next_offset: u32 = 0;
    while (i + 5 <= input.len) : (i += 5) {
        const op = input[i] % 4;
        const raw_pc = std.mem.readInt(u32, input[i + 1 ..][0..4], .little);
        // Bias half the keys to small dense ranges and keep half as extreme u32 values.
        const pc: u32 = switch (input[i] & 0x0c) {
            0x00 => raw_pc & 0x3f,
            0x04 => raw_pc & 0x3ff,
            0x08 => if (raw_pc & 1 == 0) TestJumpTable.EMPTY_PC else TestJumpTable.EMPTY_PC - 1,
            else => raw_pc,
        };

        switch (op) {
            0, 1 => { // insert
                const offset: usize = next_offset % schedule_len;
                next_offset +%= 1;
                if (pc >= TestJumpTable.EMPTY_PC) {
                    try std.testing.expectError(TestJumpTable.Error.JumpDestOutOfRange, table.insert(pc, offset));
                } else if (table.count() + 1 >= table.buckets.len) {
                    try std.testing.expectError(TestJumpTable.Error.JumpTableFull, table.insert(pc, offset));
                } else if (ref.contains(pc)) {
                    try std.testing.expectError(TestJumpTable.Error.DuplicateJumpDest, table.insert(pc, offset));
                } else {
                    try table.insert(pc, offset);
                    try ref.put(pc, @intCast(offset));
                }
            },
            2 => { // findOffset + findJumpTarget
                const expected = ref.get(pc);
                try std.testing.expectEqual(expected, table.findOffset(pc));
                const target = table.findJumpTarget(pc);
                if (expected) |off| {
                    try std.testing.expect(target != null);
                    try std.testing.expectEqual(@intFromPtr(schedule.ptr + off), @intFromPtr(target.?.cursor));
                } else {
                    try std.testing.expect(target == null);
                }
            },
            else => { // findPc consistency for an existing entry
                if (ref.get(pc)) |off| {
                    const found = table.findPc(.{ .cursor = schedule.ptr + off });
                    try std.testing.expect(found != null);
                    try std.testing.expectEqual(@as(?u32, off), ref.get(found.?));
                }
            },
        }
    }

    try std.testing.expectEqual(ref.count(), table.count());
    var it = ref.iterator();
    while (it.next()) |entry| {
        try std.testing.expectEqual(@as(?u32, entry.value_ptr.*), table.findOffset(entry.key_ptr.*));
    }
}

/// Fuzz UndoLog push/pop/isTopLiveSlot/discardLayer/discardTransient against a naive ArrayList oracle.
pub fn fuzzUndoLogModel(_: void, input: []const u8) !void {
    const allocator = fuzz_alloc.get();
    var log: UndoLog = .empty;
    defer log.deinit(allocator);

    const ModelEntry = struct {
        live: bool = true,
        kind: undo_log.Kind,
        layer: undo_log.Layer,
        addr: [20]u8 = @splat(0),
        slot: u256 = 0,
        prev_slot: ?u256 = null,
        code_hash: [32]u8 = @splat(0),
        acct_present: bool = false,
        acct_balance: u256 = 0,
    };
    var model: std.ArrayList(ModelEntry) = .empty;
    defer model.deinit(allocator);

    var i: usize = 0;
    while (i + 4 <= input.len) : (i += 4) {
        const op = input[i] % 9;
        const layer: undo_log.Layer = if (input[i + 1] & 1 == 0) .base else .overlay;
        var addr: [20]u8 = @splat(0);
        addr[19] = input[i + 2] % 6;
        const slot: u256 = input[i + 3] % 8;

        switch (op) {
            0, 1 => { // pushSlot storage
                const key = SlotKey.init(addr, slot);
                const prev: ?u256 = if (input[i + 1] & 2 == 0) null else @as(u256, input[i + 3]);
                try log.reserve(allocator, .storage);
                log.pushSlot(.storage, layer, key, prev);
                try model.append(allocator, .{ .kind = .storage, .layer = layer, .addr = addr, .slot = slot, .prev_slot = prev });
            },
            2 => { // pushSlot transient
                const key = SlotKey.init(addr, slot);
                const prev: ?u256 = if (input[i + 1] & 2 == 0) null else @as(u256, input[i + 3]);
                try log.reserve(allocator, .transient);
                log.pushSlot(.transient, layer, key, prev);
                try model.append(allocator, .{ .kind = .transient, .layer = layer, .addr = addr, .slot = slot, .prev_slot = prev });
            },
            3 => { // pushAccount
                try log.reserve(allocator, .account);
                const present = (input[i + 1] & 2) != 0;
                var acc = Account.zero();
                acc.balance = @as(u256, input[i + 3]) * 100;
                log.pushAccount(layer, addr, if (present) .{ .present = acc } else .absent);
                try model.append(allocator, .{
                    .kind = .account,
                    .layer = layer,
                    .addr = addr,
                    .acct_present = present,
                    .acct_balance = acc.balance,
                });
            },
            4 => { // pushCode
                var hash: [32]u8 = @splat(0);
                hash[0] = input[i + 2];
                hash[31] = input[i + 3];
                try log.reserve(allocator, .code);
                log.pushCode(layer, hash);
                try model.append(allocator, .{ .kind = .code, .layer = layer, .code_hash = hash });
            },
            5 => { // pop
                if (model.items.len > 0) {
                    const exp = model.pop().?;
                    const got = log.pop();
                    if (!exp.live) {
                        try std.testing.expectEqual(@as(?undo_log.Record, null), got);
                    } else {
                        try std.testing.expect(got != null);
                        switch (got.?) {
                            .storage => |r| {
                                try std.testing.expectEqual(undo_log.Kind.storage, exp.kind);
                                try std.testing.expectEqual(exp.layer, r.layer);
                                try std.testing.expectEqual(exp.slot, r.key.key);
                                try std.testing.expectEqual(exp.prev_slot, r.previous);
                            },
                            .transient => |r| {
                                try std.testing.expectEqual(undo_log.Kind.transient, exp.kind);
                                try std.testing.expectEqual(exp.layer, r.layer);
                                try std.testing.expectEqual(exp.slot, r.key.key);
                                try std.testing.expectEqual(exp.prev_slot, r.previous);
                            },
                            .account => |r| {
                                try std.testing.expectEqual(undo_log.Kind.account, exp.kind);
                                try std.testing.expectEqual(exp.layer, r.layer);
                                try std.testing.expectEqualSlices(u8, &exp.addr, &r.address);
                                if (exp.acct_present) {
                                    try std.testing.expectEqual(exp.acct_balance, r.previous.present.balance);
                                } else {
                                    try std.testing.expect(r.previous == .absent);
                                }
                            },
                            .code => |r| {
                                try std.testing.expectEqual(undo_log.Kind.code, exp.kind);
                                try std.testing.expectEqual(exp.layer, r.layer);
                                try std.testing.expectEqualSlices(u8, &exp.code_hash, &r.hash);
                            },
                        }
                    }
                }
            },
            6 => { // discardLayer
                log.discardLayer(layer);
                for (model.items) |*e| {
                    if (e.layer == layer) e.live = false;
                }
            },
            7 => { // discardTransient
                const start = if (model.items.len == 0) 0 else @as(usize, input[i + 2]) % model.items.len;
                log.discardTransient(layer, start);
                for (model.items[start..]) |*e| {
                    if (e.kind == .transient and e.layer == layer) e.live = false;
                }
            },
            else => { // isTopLiveSlot consistency check
                const min_len = if (model.items.len == 0) 0 else @as(usize, input[i + 2]) % model.items.len;
                const key = SlotKey.init(addr, slot);
                const got = log.isTopLiveSlot(min_len, .storage, layer, key);
                var expected = false;
                var idx = model.items.len;
                var checked: usize = 0;
                while (idx > min_len and checked < 4) : (checked += 1) {
                    idx -= 1;
                    const e = model.items[idx];
                    if (e.kind != .storage) break;
                    if (e.live and e.layer == layer and e.slot == slot and std.mem.eql(u8, &e.addr, &addr)) {
                        expected = true;
                        break;
                    }
                }
                try std.testing.expectEqual(expected, got);
            },
        }
        try std.testing.expectEqual(model.items.len, log.len());
    }

    // Drain remainder and verify exact parity.
    while (model.items.len > 0) {
        const exp = model.pop().?;
        const got = log.pop();
        try std.testing.expectEqual(exp.live, got != null);
    }
    try std.testing.expectEqual(@as(usize, 0), log.len());
}

/// Fuzz AccessList with `inline_fast_addresses = true` across the 8-entry
/// inline-to-spilled boundary, nested checkpoints/reverts, pre_warm_addresses,
/// and clearKeepingAddresses against a reference boolean matrix.
pub fn fuzzInlineAccessListSpillAndRevert(_: void, input: []const u8) !void {
    const allocator = fuzz_alloc.get();
    var al = InlineAccessList.init(allocator);
    defer al.deinit();

    const N_ADDR = 16;
    const N_SLOT = 16;
    const State = struct {
        addrs: [N_ADDR]bool = @splat(false),
        slots: [N_ADDR][N_SLOT]bool = @splat(@as([N_SLOT]bool, @splat(false))),
    };
    var cur: State = .{};
    var snaps: [6]struct { mark: InlineAccessList.Checkpoint, state: State } = undefined;
    var depth: usize = 0;

    var i: usize = 0;
    while (i + 3 <= input.len) : (i += 3) {
        const op = input[i] % 6;
        const a_idx = input[i + 1] % N_ADDR;
        const s_idx = input[i + 2] % N_SLOT;
        var addr_bytes: [20]u8 = @splat(0);
        addr_bytes[19] = a_idx + 1;
        const addr = Address{ .bytes = addr_bytes };

        switch (op) {
            0, 1 => { // access_address
                const cost = try al.access_address(addr);
                const expected = if (cur.addrs[a_idx]) InlineAccessList.WARM_ACCOUNT_ACCESS_COST else InlineAccessList.COLD_ACCOUNT_ACCESS_COST;
                try std.testing.expectEqual(expected, cost);
                cur.addrs[a_idx] = true;
                try std.testing.expect(al.is_address_warm(addr));
            },
            2, 3 => { // access_storage_slot
                const cost = try al.access_storage_slot(addr, s_idx);
                const expected = if (cur.slots[a_idx][s_idx]) InlineAccessList.WARM_SLOAD_COST else InlineAccessList.COLD_SLOAD_COST;
                try std.testing.expectEqual(expected, cost);
                cur.slots[a_idx][s_idx] = true;
                try std.testing.expect(al.is_storage_slot_warm(addr, s_idx));
            },
            4 => { // checkpoint
                if (depth < snaps.len) {
                    snaps[depth] = .{ .mark = al.checkpoint(), .state = cur };
                    depth += 1;
                }
            },
            else => { // revert or clear
                if (depth > 0 and (input[i + 2] & 1) == 0) {
                    depth -= 1;
                    al.revert(snaps[depth].mark);
                    cur = snaps[depth].state;
                } else if (depth == 0) {
                    al.clear();
                    cur = .{};
                }
            },
        }
    }

    for (0..N_ADDR) |ai| {
        var bytes: [20]u8 = @splat(0);
        bytes[19] = @intCast(ai + 1);
        const addr = Address{ .bytes = bytes };
        try std.testing.expectEqual(cur.addrs[ai], al.is_address_warm(addr));
        for (0..N_SLOT) |si| {
            try std.testing.expectEqual(cur.slots[ai][si], al.is_storage_slot_warm(addr, si));
        }
    }
}

const seed_corpus = &[_][]const u8{
    "\x08\x00\x01\x00\x00\x00\x00\x02\x00\x00\x00\x02\x01\x00\x00\x00\x03\x02\x00\x00\x00",
    "\x00\x00\xff\xff\xff\xff\x01\xfe\xff\xff\xff\x02\xfe\xff\xff\xff",
    "\x10\x00\x05\x00\x00\x00\x01\x05\x00\x00\x00\x02\x05\x00\x00\x00\x03\x05\x00\x00\x00",
    "\x04\x00\x01\x02\x03\x01\x02\x03\x04\x02\x03\x04\x05\x05\x00\x00\x00\x06\x01\x00\x00\x07\x00\x01\x02\x08\x00\x00\x01",
};

test "fuzz JumpTable open-addressed hash table against reference map" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJumpTableOpenAddressed), .{ .corpus = seed_corpus });
}

test "fuzz UndoLog multi-stream push/pop/discard against reference model" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzUndoLogModel), .{ .corpus = seed_corpus });
}

test "jump_table_undo: pseudo-random stress across dense, sparse, and extreme keys" {
    var prng = std.Random.DefaultPrng.init(0x4a54554c);
    const rng = prng.random();
    var buf: [256]u8 = undefined;
    for (0..32) |_| {
        rng.bytes(&buf);
        try fuzzJumpTableOpenAddressed({}, &buf);
        try fuzzUndoLogModel({}, &buf);
        try fuzzInlineAccessListSpillAndRevert({}, &buf);
    }
}

test "fuzz inline-fast AccessList spill and checkpoint/revert model" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzInlineAccessListSpillAndRevert), .{ .corpus = seed_corpus });
}
