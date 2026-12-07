//! Comptime-gated dynamic Tier 1 basic-block execution census for fusion optimization.
//!
//! Active only when `EvmConfig.fusion_trace == true` (`-Devm-fusion-trace=true`).
//! Production builds compile out every call site and emit zero instrumentation.
//!
//! Records deduplicated contract bytecodes and per-block `(code_id, entry_pc, end_pc,
//! emits, tier1_entries)` in fixed-address slabs so pointers embedded in `BlockSchedule`
//! trace hooks remain stable for the entire replay without invalidation.
const std = @import("std");

pub const BlockEntry = struct {
    code_id: u32,
    entry_pc: u32,
    end_pc: u32,
    emits: u64,
    tier1_entries: u64,
};

const slab_cap = 1024;

const Slab = struct {
    next: ?*Slab = null,
    len: usize = 0,
    entries: [slab_cap]BlockEntry = undefined,
};

const BlockKey = struct {
    code_id: u32,
    entry_pc: u32,
};

pub const Collector = struct {
    allocator: std.mem.Allocator = std.heap.c_allocator,
    code_by_hash: std.AutoHashMapUnmanaged([32]u8, u32) = .empty,
    codes: std.ArrayListUnmanaged([]u8) = .empty,
    blocks: std.AutoHashMapUnmanaged(BlockKey, *BlockEntry) = .empty,
    slab_head: ?*Slab = null,
    total_blocks: u32 = 0,
    /// Enabled only during the timed replay pass (disabled during discovery/oracle).
    active: bool = false,

    pub fn reset(self: *Collector) void {
        for (self.codes.items) |buf| self.allocator.free(buf);
        self.codes.clearRetainingCapacity();
        self.code_by_hash.clearRetainingCapacity();
        self.blocks.clearRetainingCapacity();
        var cur = self.slab_head;
        while (cur) |slab| {
            const next = slab.next;
            self.allocator.destroy(slab);
            cur = next;
        }
        self.slab_head = null;
        self.total_blocks = 0;
    }

    pub fn deinit(self: *Collector) void {
        self.reset();
        self.codes.deinit(self.allocator);
        self.code_by_hash.deinit(self.allocator);
        self.blocks.deinit(self.allocator);
    }

    pub fn recordBlockPublish(self: *Collector, code: []const u8, entry_pc: u32, end_pc: u32) ?*u64 {
        if (!self.active) return null;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(code, &hash, .{});

        const code_id = self.code_by_hash.get(hash) orelse blk: {
            const copy = self.allocator.dupe(u8, code) catch return null;
            const id: u32 = @intCast(self.codes.items.len);
            self.codes.append(self.allocator, copy) catch {
                self.allocator.free(copy);
                return null;
            };
            self.code_by_hash.put(self.allocator, hash, id) catch return null;
            break :blk id;
        };

        const key = BlockKey{ .code_id = code_id, .entry_pc = entry_pc };
        if (self.blocks.get(key)) |entry| {
            entry.emits += 1;
            if (end_pc > entry.end_pc) entry.end_pc = end_pc;
            return &entry.tier1_entries;
        }

        const slab = blk: {
            if (self.slab_head) |head| {
                if (head.len < slab_cap) break :blk head;
            }
            const fresh = self.allocator.create(Slab) catch return null;
            fresh.* = .{ .next = self.slab_head };
            self.slab_head = fresh;
            break :blk fresh;
        };

        const entry = &slab.entries[slab.len];
        slab.len += 1;
        entry.* = .{
            .code_id = code_id,
            .entry_pc = entry_pc,
            .end_pc = end_pc,
            .emits = 1,
            .tier1_entries = 0,
        };
        self.blocks.put(self.allocator, key, entry) catch return null;
        self.total_blocks += 1;
        return &entry.tier1_entries;
    }

    /// Write compact binary census (`FT01`) for `zig build fusion-sim`.
    pub fn dumpFile(self: *const Collector, io: std.Io, path: []const u8) !void {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(self.allocator);

        var code_bytes_total: usize = 0;
        for (self.codes.items) |c| code_bytes_total += 4 + c.len;
        const est = 12 + code_bytes_total + @as(usize, self.total_blocks) * 28;
        try out.ensureTotalCapacity(self.allocator, est);

        try out.appendSlice(self.allocator, "FT01");
        try appendInt(self.allocator, &out, u32, @intCast(self.codes.items.len));
        try appendInt(self.allocator, &out, u32, self.total_blocks);

        for (self.codes.items) |code| {
            try appendInt(self.allocator, &out, u32, @intCast(code.len));
            try out.appendSlice(self.allocator, code);
        }

        var cur = self.slab_head;
        while (cur) |slab| {
            for (slab.entries[0..slab.len]) |entry| {
                try appendInt(self.allocator, &out, u32, entry.code_id);
                try appendInt(self.allocator, &out, u32, entry.entry_pc);
                try appendInt(self.allocator, &out, u32, entry.end_pc);
                try appendInt(self.allocator, &out, u64, entry.emits);
                try appendInt(self.allocator, &out, u64, entry.tier1_entries);
            }
            cur = slab.next;
        }

        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
    }
};

fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(allocator, &bytes);
}

pub var global: Collector = .{};

/// Dummy sink when tracing is inactive during discovery/oracle runs.
pub var inactive_sink: u64 = 0;

pub fn recordBlockPublish(code: []const u8, entry_pc: u32, end_pc: u32) *u64 {
    return global.recordBlockPublish(code, entry_pc, end_pc) orelse &inactive_sink;
}

test "fusion trace records deduplicated codes and stable block counters" {
    var c = Collector{ .allocator = std.testing.allocator, .active = true };
    defer c.deinit();

    const code = &[_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    const p1 = c.recordBlockPublish(code, 0, 6).?;
    p1.* += 5;
    const p2 = c.recordBlockPublish(code, 0, 6).?;
    p2.* += 3;
    try std.testing.expectEqual(p1, p2);
    try std.testing.expectEqual(@as(u64, 8), p1.*);
    try std.testing.expectEqual(@as(usize, 1), c.codes.items.len);
    try std.testing.expectEqual(@as(u32, 1), c.total_blocks);
}
