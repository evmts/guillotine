//! Groups of the next round: conflicting groups merge, groups that hit a limit run again in a larger
//! lane class. New groups get new ids, the ids they replace are dead.
const std = @import("std");
const abi = @import("abi.zig");
const schedule = @import("schedule.zig");
const lanes = @import("engine_lanes.zig");
const sets = @import("engine_union.zig");

const How = schedule.How;

/// The arrays of a batch as seen by the host, with the parts that are in use.
pub const Tables = struct {
    groups: []abi.Group,
    order: []u32,
    /// One word per group id, 1 while the group counts.
    live: []u32,
    groups_used: u32,
    order_used: u32,
};

const Member = struct { root: u32, group: u32, how: How };
const Merged = struct {
    first: u32,
    count: u32,
    txs: u32,
    how: How,

    fn less(_: void, a: Merged, b: Merged) bool {
        if (a.how.class != b.how.class) return a.how.class < b.how.class;
        if (a.how != b.how) return a.how.number() < b.how.number();
        return a.txs > b.txs;
    }
};

pub const Regroup = struct {
    allocator: std.mem.Allocator,
    /// Union-find over group ids.
    parent: std.ArrayList(u32) = .empty,
    /// Groups that run again, each once.
    members: std.ArrayList(Member) = .empty,
    dirty: std.bit_set.DynamicBitSetUnmanaged = .{},
    merged: std.ArrayList(Merged) = .empty,
    bitmap: std.ArrayList(u64) = .empty,

    pub fn deinit(self: *Regroup) void {
        self.parent.deinit(self.allocator);
        self.members.deinit(self.allocator);
        self.dirty.deinit(self.allocator);
        self.merged.deinit(self.allocator);
        self.bitmap.deinit(self.allocator);
        self.* = undefined;
    }

    /// Starts the work after a round. Ids from `known` on are new; 0 starts a new schedule.
    pub fn begin(self: *Regroup, known: u32, used: u32) !void {
        self.members.clearRetainingCapacity();
        try self.parent.resize(self.allocator, used);
        for (self.parent.items[known..], known..) |*parent, id| parent.* = @intCast(id);
        try self.dirty.resize(self.allocator, used, false);
        self.dirty.unsetAll();
    }

    /// The group runs again as `how` says.
    pub fn again(self: *Regroup, group: u32, how: How) !void {
        if (self.dirty.isSet(group)) return;
        self.dirty.set(group);
        try self.members.append(self.allocator, .{ .root = group, .group = group, .how = how });
    }

    pub fn isDirty(self: *const Regroup, group: u32) bool {
        return self.dirty.isSet(group);
    }

    /// Two groups conflict. Both must have been named with `again`.
    pub fn link(self: *Regroup, a: u32, b: u32) void {
        _ = sets.join(self.parent.items, a, b);
    }

    /// Joins everything that runs again into one group.
    pub fn linkAll(self: *Regroup) void {
        for (self.members.items) |member| self.link(self.members.items[0].group, member.group);
    }

    fn memberLess(_: void, a: Member, b: Member) bool {
        return if (a.root != b.root) a.root < b.root else a.group < b.group;
    }

    /// One entry of `merged` per set of groups.
    fn collect(self: *Regroup, groups: []const abi.Group) !void {
        for (self.members.items) |*member| member.root = sets.find(self.parent.items, member.group);
        std.sort.pdq(Member, self.members.items, {}, memberLess);
        self.merged.clearRetainingCapacity();
        for (self.members.items, 0..) |member, i| {
            const txs = groups[member.group].count;
            if (i > 0 and self.members.items[i - 1].root == member.root) {
                const last = &self.merged.items[self.merged.items.len - 1];
                last.count += 1;
                last.txs += txs;
                last.how.class = @max(last.how.class, member.how.class);
                last.how.heavy = last.how.heavy or member.how.heavy;
                if (last.how.unit != member.how.unit) last.how.unit = 0;
                continue;
            }
            const one: Merged = .{ .first = @intCast(i), .count = 1, .txs = txs, .how = member.how };
            try self.merged.append(self.allocator, one);
        }
        for (self.merged.items) |*m| {
            if (m.count > 1) m.how.class = @max(m.how.class, schedule.classFor(m.txs));
        }
        std.sort.pdq(Merged, self.merged.items, {}, Merged.less);
    }

    /// Writes the new groups behind the old ones, marks the old ones dead and returns the runs.
    /// error.NoRoom: ids or order entries ran out; the caller splits the batch.
    pub fn build(self: *Regroup, tables: *Tables) !schedule.Plan {
        try self.collect(tables.groups);
        var need: usize = 0;
        for (self.merged.items) |m| need += m.txs;
        if (tables.groups_used + self.merged.items.len > tables.groups.len) return error.NoRoom;
        if (tables.order_used + need > tables.order.len) return error.NoRoom;
        var plan: schedule.Plan = .{};
        for (self.merged.items) |m| {
            const list = tables.order[tables.order_used..][0..m.txs];
            var at: usize = 0;
            for (self.members.items[m.first..][0..m.count]) |member| {
                const old = tables.groups[member.group];
                @memcpy(list[at..][0..old.count], tables.order[old.first..][0..old.count]);
                at += old.count;
                tables.live[member.group] = 0;
            }
            if (m.count > 1) try self.sort(list);
            const id = tables.groups_used;
            tables.groups[id] = .{ .first = tables.order_used, .count = m.txs };
            tables.live[id] = 1;
            try self.parent.append(self.allocator, id);
            tables.groups_used += 1;
            tables.order_used += m.txs;
            schedule.append(&plan, id, 1, m.how);
        }
        plan.groups = @intCast(self.merged.items.len);
        return plan;
    }

    /// Restores the block order. Long lists go through a bitmap.
    fn sort(self: *Regroup, list: []u32) !void {
        const low = std.mem.min(u32, list);
        const span = std.mem.max(u32, list) - low + 1;
        if (list.len < 256 or span / 64 > list.len) return std.sort.pdq(u32, list, {}, std.sort.asc(u32));
        try self.bitmap.resize(self.allocator, span / 64 + 1);
        @memset(self.bitmap.items, 0);
        for (list) |tx| self.bitmap.items[(tx - low) / 64] |= @as(u64, 1) << @intCast((tx - low) % 64);
        var at: usize = 0;
        for (self.bitmap.items, 0..) |word, i| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                list[at] = low + @as(u32, @intCast(i * 64)) + @ctz(bits);
                at += 1;
            }
        }
    }
};
