//! The rounds of a batch. Normally a batch is one part, one round and one command buffer. Groups that
//! conflict merge and run again, a transaction that observes the coinbase account splits the batch into
//! parts that commit one after the other, and a refusal restores the state before the first part
//! (DESIGN.md, correctness rules).
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const state = @import("state.zig");
const schedule = @import("schedule.zig");
const kernels = @import("engine_kernels.zig");
const lanes = @import("engine_lanes.zig");
const launching = @import("engine_launch.zig");
const regroup = @import("engine_regroup.zig");
const undo = @import("engine_undo.zig");
const flights = @import("engine_flight.zig");
const jit = @import("jit.zig");

const Flight = flights.Flight;
const Part = flights.Part;
const How = schedule.How;

/// From this round on everything that conflicts becomes one group.
const merge_all: u32 = 6;
/// From this round on the whole part becomes one group.
const merge_part: u32 = 12;
/// Transactions between two that observe the coinbase account which run with them one by one.
const serial_gap: u32 = 8;
/// Largest part that runs one by one.
const serial_most: u32 = 1024;
/// Largest part that may run as one group.
const single_most: u32 = 1 << 16;
const max_repairs: u32 = 48;

pub const Refusal = struct { tx: u32, status: types.Status, detail: u32 };

/// What follows a finished command buffer.
pub const Step = union(enum) {
    /// `launch` the flight again.
    again,
    /// All parts are committed.
    done,
    refused: Refusal,
};

/// A group that stopped early, or a transaction that observed the coinbase account.
const Event = struct { group: u32, tx: u32, status: u32 = 0, detail: u32 = 0 };

/// Memory for the batch that is judged. Only the oldest batch in progress needs it.
pub const Rounds = struct {
    allocator: std.mem.Allocator,
    world: *state.State,
    scheduler: *schedule.Scheduler,
    launcher: *launching.Launcher,
    /// Compiled units for dispatching runs with `how.unit != 0`.
    units: ?*const jit.Compiler = null,
    work: regroup.Regroup,
    /// Class and kernel of every group id.
    hows: std.ArrayList(How) = .empty,
    /// Live groups with an unsupported transaction.
    held: std.ArrayList(Event) = .empty,
    /// Transactions of live groups that observed the coinbase account.
    marks: std.ArrayList(Event) = .empty,
    /// Groups of the last round that hit a limit.
    retries: std.ArrayList(Event) = .empty,
    /// Parts that follow, the next one last.
    parts: std.ArrayList(Part) = .empty,
    old: undo.Log,
    /// Size of the code tables before the batch.
    code: @FieldType(@FieldType(state.State, "code"), "used") = .{},

    pub fn init(
        allocator: std.mem.Allocator,
        world: *state.State,
        scheduler: *schedule.Scheduler,
        launcher: *launching.Launcher,
    ) Rounds {
        return .{
            .allocator = allocator,
            .world = world,
            .scheduler = scheduler,
            .launcher = launcher,
            .work = .{ .allocator = allocator },
            .old = .{ .allocator = allocator },
        };
    }

    pub fn deinit(self: *Rounds) void {
        self.work.deinit();
        self.old.deinit();
        self.hows.deinit(self.allocator);
        self.held.deinit(self.allocator);
        self.marks.deinit(self.allocator);
        self.retries.deinit(self.allocator);
        self.parts.deinit(self.allocator);
        self.* = undefined;
    }

    /// Schedules a part. Other batches may be in progress.
    pub fn prepare(self: *Rounds, f: *Flight, part: Part) !void {
        const begin = schedule.threads.now();
        const p = &f.progress;
        p.* = .{ .part = part, .round = 1 };
        const to: schedule.Target = .{ .groups = f.groups.slice(abi.Group), .order = f.order.slice(u32) };
        const count = part.range.count;
        const allow_xfer = part.mode == .parallel and count > 0 and count <= f.caps.access and f.input.all_plain_xfer and self.parts.items.len == 0;
        p.plan = switch (part.mode) {
            .parallel => if (allow_xfer)
                self.scheduler.planXferDirect(part.range, to)
            else
                try self.scheduler.planInput(self.world, f.txs.slice(abi.Tx), part.range, to, &f.input, &f.identity_len),
            .single, .serial => blk: {
                f.identity_len = 0;
                break :blk schedule.Scheduler.whole(part.range, to, .{ .class = schedule.classFor(count) });
            },
        };
        p.xfer = p.plan.xfer;
        p.groups_used = p.plan.groups;
        p.live = p.plan.groups;
        p.order_used = count;
        f.clearCounters();
        f.stats.rounds += 1;
        f.stats.parts += 1;
        f.stats.serial = f.stats.serial or part.mode == .serial;
        if (!p.xfer) {
            f.stats.bytes_in += @as(u64, p.plan.groups) * @sizeOf(abi.Group) + @as(u64, count) * 4;
        }
        f.stats.group_ns += schedule.threads.now() - begin;
    }

    /// The oldest batch is about to be judged.
    pub fn adopt(self: *Rounds) void {
        self.code = self.world.code.used;
    }

    /// Forgets the batch that was judged. `launch` of the next one must not see its groups.
    pub fn release(self: *Rounds) void {
        self.held.clearRetainingCapacity();
        self.marks.clearRetainingCapacity();
        self.retries.clearRetainingCapacity();
        self.parts.clearRetainingCapacity();
        self.old.clear();
    }

    /// Queues the next command buffer of a flight, behind `after` when that batch still runs.
    pub fn launch(self: *Rounds, f: *Flight, after: ?*const Flight) !void {
        return self.launchQuote(f, after, null);
    }

    /// `null` specializes the ordinary path without reduction state or runtime checks.
    pub fn launchQuote(self: *Rounds, f: *Flight, after: ?*const Flight, quote: anytype) !void {
        const p = &f.progress;
        var flags: u32 = 0;
        if (p.round > 1) flags |= kernels.stale;
        if (p.part.mode == .serial) flags |= kernels.serial;
        if (after == null) {
            // Only the oldest batch has parts and groups that wait.
            if (self.held.items.len + self.marks.items.len != 0) flags |= kernels.hold;
            if (self.parts.items.len != 0) flags |= kernels.undo;
            f.syncTables(self.world);
            if (p.round == 1 and !p.resumed and !p.settle_only) f.syncCode(self.world);
        }
        if (p.xfer and flags != 0) {
            try self.rebuildFromXfer(f);
        }
        const runs = p.plan.list()[p.at..];
        for (runs) |run| f.stats.lane_class = @max(f.stats.lane_class, run.how.class);
        f.commands = try self.launcher.launchQuote(self.world, f, .{
            .runs = if (p.settle_only or p.xfer) &.{} else runs,
            .range = p.part.range,
            .flags = flags,
            .resumed = p.resumed,
            .xfer = p.xfer,
            .after = after,
            .units = self.units,
        }, quote);
        f.stats.launches += 1;
    }

    /// Judges a finished command buffer of the oldest batch.
    pub fn step(self: *Rounds, f: *Flight) !Step {
        const c = f.ctl();
        const n = f.count();
        if (c.overflow != 0) return self.enlarge(f);
        if (c.stalled != 0) {
            f.progress.at += c.run;
            f.progress.resumed = true;
            n.suspended = 0;
            return .again;
        }
        if (n.fault & kernels.fault_record != 0) return error.CorruptRecord;
        if (n.fault != 0) return self.repair(f);
        if (f.progress.xfer and c.xfer_fallback != 0) return try self.fallbackXfer(f);
        self.world.accts.count = n.accts;
        self.world.slots.count = n.slots;
        f.stats.conflicts += n.conflicts;
        f.stats.bytes_out += @sizeOf(abi.Counters) + @sizeOf(kernels.Control);
        if (n.committed != 0) return self.committed(f);
        return self.review(f);
    }

    fn rebuildFromXfer(self: *Rounds, f: *Flight) !void {
        const p = &f.progress;
        const range = p.part.range;
        const to: schedule.Target = .{ .groups = f.groups.slice(abi.Group), .order = f.order.slice(u32) };
        f.identity_len = 0;
        p.plan = try self.scheduler.plan(self.world, f.txs.slice(abi.Tx), range, to);
        p.xfer = false;
        p.groups_used = p.plan.groups;
        p.live = p.plan.groups;
        p.order_used = range.count;
        f.stats.bytes_in += @as(u64, p.plan.groups) * @sizeOf(abi.Group) + @as(u64, range.count) * 4;
    }

    /// Native-transfer fast path rejected at least one tx (e.g., duplicate sender, contract callee,
    /// precompile, invalid tx, or balance >= 2^255). Cleans pending index slots and schedules full EVM.
    fn fallbackXfer(self: *Rounds, f: *Flight) !Step {
        const fresh = f.ctl().fresh_accts;
        if (fresh != 0) {
            const index = self.world.accts.index.slice(u32);
            const pairs = f.pairs.slice(u32);
            const ids = f.fresh.slice(u32)[0..@min(fresh, f.caps.access)];
            for (ids) |i| {
                if (2 * i + 1 >= pairs.len) continue;
                const slot = pairs[2 * i + 1];
                if (slot & 0x8000_0000 == 0) continue;
                const at = slot & 0x7fff_ffff;
                if (at < index.len and (index[at] & abi.ix_pending) != 0) index[at] = 0;
            }
        }
        try self.rebuildFromXfer(f);
        f.clearCounters();
        return .again;
    }

    /// Credits the fees of the last part and starts the next one.
    fn committed(self: *Rounds, f: *Flight) !Step {
        const p = &f.progress;
        const n = f.count();
        const total = f.ctl().total;
        const sum = try f.sum();
        if (p.xfer) f.stats.native_transfers += p.part.range.count;
        try self.countTiers(f);
        f.stats.gas += sum.gas;
        f.stats.steps += sum.steps;
        f.stats.groups += p.live;
        f.stats.bytes_out += @as(u64, Flight.feeChunks(p.part.range.count)) * @sizeOf(kernels.FeePart);
        self.world.code.used = .{ .codes = n.codes, .bytes = n.code_bytes, .words = n.jump_words };
        const last = self.parts.items.len == 0;
        if (!last) {
            const live = if (p.round > 1) f.liveWords() else null;
            try self.old.keep(f.access.slice(abi.Access)[0..total], live);
        }
        if (p.part.mode != .serial) f.due = sum.fee;
        f.log_at = n.log;
        f.out_at = n.out;
        if (last) return .done;
        try self.credit(f);
        return self.next(f);
    }

    /// Attributes committed transactions of the finished part to compiled vs interpreted tiers.
    fn countTiers(self: *Rounds, f: *Flight) !void {
        const p = &f.progress;
        const count = p.part.range.count;
        if (count == 0) return;
        if (p.xfer) {
            f.stats.interpreted += count;
            return;
        }
        const runs = p.plan.list();
        if (p.round == 1) {
            if (runs.len == 1) {
                if (runs[0].how.unit != 0) f.stats.compiled += count else f.stats.interpreted += count;
                return;
            }
            const groups = f.groups.slice(abi.Group);
            var compiled: u32 = 0;
            for (runs) |run| {
                if (run.how.unit == 0) continue;
                for (groups[run.first..][0..run.count]) |group| compiled += group.count;
            }
            f.stats.compiled += compiled;
            f.stats.interpreted += count - compiled;
            return;
        }
        try self.hows.resize(self.allocator, p.groups_used);
        for (runs) |run| @memset(self.hows.items[run.first..][0..run.count], run.how);
        const groups = f.groups.slice(abi.Group);
        const live = f.liveWords();
        var compiled: u32 = 0;
        for (groups[0..p.groups_used], self.hows.items[0..p.groups_used], live[0..p.groups_used]) |group, how, is_live| {
            if (is_live != 0 and how.unit != 0) compiled += group.count;
        }
        f.stats.compiled += compiled;
        f.stats.interpreted += count - compiled;
    }

    /// Adds the fees of a part to the coinbase account before the next part runs.
    fn credit(self: *Rounds, f: *Flight) !void {
        const amount = f.due;
        f.due = 0;
        if (amount == 0) return;
        const addr: abi.Addr = .from(f.coinbase);
        try self.world.credit(addr, amount);
        const id = self.world.accts.find(self.world.seed, &.{ .addr = addr }) orelse return error.CorruptIndex;
        try self.old.credited(id, addr, amount);
    }

    fn next(self: *Rounds, f: *Flight) !Step {
        const part = self.parts.pop() orelse return error.NoPart;
        self.held.clearRetainingCapacity();
        self.marks.clearRetainingCapacity();
        try self.prepare(f, part);
        return .again;
    }

    /// An arena was too small. Records may be missing, so the part starts again with larger ones.
    fn enlarge(self: *Rounds, f: *Flight) !Step {
        const n = f.count();
        const used = self.world.code.used;
        if (n.suspended != 0) self.launcher.lanes.forget();
        const codes = n.codes -| used.codes;
        const bytes = n.code_bytes -| used.bytes;
        const words = n.jump_words -| used.words;
        self.world.code.reserve(codes, bytes, words) catch |err| {
            if (err != error.TableFull) return err;
            return self.cut(f, .{ .group = 0, .tx = 0, .status = @backingInt(lanes.Retry.code) }, false);
        };
        if (!try f.reserveOutput()) {
            return self.cut(f, .{ .group = 0, .tx = 0, .status = @backingInt(lanes.Retry.access) }, false);
        }
        try self.parts.append(self.allocator, f.progress.part);
        return self.next(f);
    }

    /// The tables had no place for the new keys. The indexes hold entries that name records, so they
    /// are built again, and the settle kernels start over with the same records.
    fn repair(self: *Rounds, f: *Flight) !Step {
        const n = f.count();
        const c = f.ctl();
        f.progress.repairs += 1;
        if (f.progress.repairs > max_repairs) return error.ProbeLimit;
        try repairTables(self.world, n.fault, c);
        if (!f.progress.xfer) f.progress.settle_only = true;
        n.conflicts = 0;
        n.fault = 0;
        n.committed = 0;
        return .again;
    }

    /// Makes room for the new keys of a failed settle pass and removes its index entries.
    pub fn repairTables(world: *state.State, fault: u32, c: *const kernels.Control) !void {
        const caps = .{ world.accts.cap, world.slots.cap };
        // A crowded index fails before the kernels compare the number of new keys with the room.
        try world.reserve(c.fresh_accts, c.fresh_slots);
        if (world.accts.cap != caps[0] or world.slots.cap != caps[1]) return;
        if (fault & kernels.fault_probe != 0) try world.relax() else try world.reindex();
    }

    /// The round did not commit: merge, retry, split or refuse.
    fn review(self: *Rounds, f: *Flight) !Step {
        const begin = schedule.threads.now();
        defer f.stats.group_ns += schedule.threads.now() - begin;
        const p = &f.progress;
        const n = f.count();
        const live = f.liveWords();
        if (p.round == 1) @memset(live[0..p.groups_used], 1);
        try self.hows.resize(self.allocator, p.groups_used);
        for (p.plan.list()) |run| @memset(self.hows.items[run.first..][0..run.count], run.how);
        try self.scan(f);
        const pairs = f.pairs.slice([2]u32)[0..@min(n.conflicts, f.caps.access)];
        f.stats.bytes_out += pairs.len * 8;
        if (pairs.len == 0 and self.retries.items.len == 0) return self.conclude(f);
        f.stats.retries += @intCast(self.retries.items.len);
        if (p.round >= merge_part) return self.together(f);

        try self.work.begin(p.fresh, p.groups_used);
        for (self.retries.items) |retry| {
            const how = self.larger(f, retry) orelse return self.cut(f, retry, true);
            try self.work.again(retry.group, how);
        }
        for (pairs) |pair| {
            if (pair[0] >= p.groups_used or pair[1] >= p.groups_used) return error.CorruptPair;
            for (pair) |group| try self.work.again(group, self.hows.items[group]);
            self.work.link(pair[0], pair[1]);
        }
        if (p.round >= merge_all) self.work.linkAll();
        return self.regrouped(f);
    }

    fn regrouped(self: *Rounds, f: *Flight) !Step {
        const p = &f.progress;
        f.identity_len = 0;
        var tables: regroup.Tables = .{
            .groups = f.groups.slice(abi.Group),
            .order = f.order.slice(u32),
            .live = f.liveWords(),
            .groups_used = p.groups_used,
            .order_used = p.order_used,
        };
        const plan = self.work.build(&tables) catch |err| {
            return if (err == error.NoRoom) self.together(f) else err;
        };
        f.stats.bytes_in += @as(u64, tables.groups_used - p.groups_used) * @sizeOf(abi.Group);
        f.stats.bytes_in += @as(u64, tables.order_used - p.order_used) * 4;
        // What a replaced group saw does not count any more, or the next round could not commit.
        drop(&self.held, tables.live);
        drop(&self.marks, tables.live);
        p.live = p.live - @as(u32, @intCast(self.work.members.items.len)) + plan.groups;
        p.fresh = p.groups_used;
        p.groups_used = tables.groups_used;
        p.order_used = tables.order_used;
        p.plan = plan;
        p.at = 0;
        p.resumed = false;
        p.settle_only = false;
        p.round += 1;
        f.stats.rounds += 1;
        const n = f.count();
        n.conflicts = 0;
        n.unsupported = 0;
        n.retry = 0;
        n.coinbase = 0;
        n.next = 0;
        n.suspended = 0;
        return .again;
    }

    /// Starts the part again as one group in block order, which cannot conflict.
    fn together(self: *Rounds, f: *Flight) !Step {
        const part = f.progress.part;
        if (part.mode != .parallel) return error.SingleGroupConflict;
        if (part.range.count > single_most) return self.cut(f, .{ .group = 0, .tx = 0 }, false);
        try self.parts.append(self.allocator, .{ .range = part.range, .mode = .single });
        return self.next(f);
    }

    /// Removes the events of groups that were replaced.
    fn drop(list: *std.ArrayList(Event), live: []const u32) void {
        var kept: usize = 0;
        for (list.items) |event| {
            if (live[event.group] == 0) continue;
            list.items[kept] = event;
            kept += 1;
        }
        list.shrinkRetainingCapacity(kept);
    }

    /// Looks for faults and coinbase marks in the receipts of the groups that just ran. A group stops at
    /// its first fault; the receipts of its later transactions are from another run.
    fn scan(self: *Rounds, f: *Flight) !void {
        self.retries.clearRetainingCapacity();
        const n = f.count();
        if (n.unsupported | n.retry | n.coinbase == 0) return;
        const p = &f.progress;
        const order = f.order.slice(u32);
        const receipts = f.receipts.slice(abi.Receipt);
        for (f.groups.slice(abi.Group)[p.fresh..p.groups_used], p.fresh..) |group, id| {
            for (order[group.first..][0..group.count]) |tx| {
                const receipt = &receipts[tx];
                const event: Event = .{
                    .group = @intCast(id),
                    .tx = tx,
                    .status = receipt.status,
                    .detail = receipt.detail,
                };
                if (receipt.group & abi.rc_coinbase != 0) try self.marks.append(self.allocator, event);
                if (event.status < unsupported_first) continue;
                const list = if (event.status < lanes.Retry.first) &self.held else &self.retries;
                try list.append(self.allocator, event);
                break;
            }
        }
    }

    /// The next variant for a group that hit a limit, or null when there is none.
    fn larger(self: *Rounds, f: *Flight, retry: Event) ?How {
        var how = self.hows.items[retry.group];
        switch (@as(lanes.Retry, @fromBackingInt(retry.status))) {
            .precompile => if (how.heavy) return null else {
                how.heavy = true;
            },
            .jit => if (how.unit == 0) return null else {
                how.unit = 0;
            },
            else => |limit| {
                how.class = @intCast(lanes.above(&self.launcher.lanes.classes, how.class, limit) orelse return null);
            },
        }
        // The size of a merged group says nothing about the program.
        const single = f.groups.slice(abi.Group)[retry.group].count == 1;
        if (single) self.scheduler.known.raise(self.scheduler.kindOf(&f.txs.slice(abi.Tx)[retry.tx]), how);
        return how;
    }

    /// A round without conflicts and without groups that hit a limit: what it says is true for block
    /// order, up to the first transaction that observed the coinbase account.
    fn conclude(self: *Rounds, f: *Flight) !Step {
        const stop = smallest(self.held.items);
        const mark = smallest(self.marks.items);
        if (stop) |event| {
            if (mark == null or event.tx < mark.?.tx) return self.refuse(f, event);
        }
        if (mark == null) return error.GateWithoutReason;
        const range = f.progress.part.range;
        std.sort.pdq(Event, self.marks.items, {}, before);
        const base = self.parts.items.len;
        var at = range.first;
        var i: usize = 0;
        while (i < self.marks.items.len) {
            const first = self.marks.items[i].tx;
            var end = first + 1;
            i += 1;
            while (i < self.marks.items.len) : (i += 1) {
                const tx = self.marks.items[i].tx;
                if (tx - end > serial_gap or tx - first >= serial_most) break;
                end = tx + 1;
            }
            try self.push(.{ .range = .{ .first = at, .count = first - at } });
            try self.push(.{ .range = .{ .first = first, .count = end - first }, .mode = .serial });
            at = end;
        }
        try self.push(.{ .range = .{ .first = at, .count = range.first + range.count - at } });
        std.mem.reverse(Part, self.parts.items[base..]);
        return self.next(f);
    }

    fn push(self: *Rounds, part: Part) !void {
        if (part.range.count != 0) try self.parts.append(self.allocator, part);
    }

    fn before(_: void, a: Event, b: Event) bool {
        return a.tx < b.tx;
    }

    fn smallest(events: []const Event) ?Event {
        var best: ?Event = null;
        for (events) |event| {
            if (best == null or event.tx < best.?.tx) best = event;
        }
        return best;
    }

    /// The part needs more than the engine has. Smaller parts need less: `alone` isolates the
    /// transaction that hit the limit, otherwise the part is halved. One transaction cannot be split.
    fn cut(self: *Rounds, f: *Flight, event: Event, alone: bool) !Step {
        const part = f.progress.part;
        const first = part.range.first;
        const end = first + part.range.count;
        if (part.range.count == 1) {
            return self.refuse(f, .{ .group = 0, .tx = first, .status = event.status, .detail = event.detail });
        }
        const at = if (alone) event.tx else first + part.range.count / 2;
        const rest = if (alone) at + 1 else at;
        try self.push(.{ .range = .{ .first = rest, .count = end - rest }, .mode = part.mode });
        if (alone) try self.push(.{ .range = .{ .first = at, .count = 1 }, .mode = part.mode });
        try self.push(.{ .range = .{ .first = first, .count = at - first }, .mode = part.mode });
        return self.next(f);
    }

    fn refuse(self: *Rounds, f: *Flight, event: Event) !Step {
        _ = f;
        self.restore();
        return .{ .refused = .{ .tx = event.tx, .status = @fromBackingInt(event.status), .detail = event.detail } };
    }

    /// Puts the state back to where it was before the batch.
    pub fn restore(self: *Rounds) void {
        self.old.restore(self.world);
        self.world.code.used = self.code;
    }
};

/// GE_ST_UNSUPPORTED_FIRST in shaders/abi.h.
const unsupported_first: u32 = 64;
