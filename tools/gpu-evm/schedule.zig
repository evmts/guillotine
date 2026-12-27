//! Groups of transactions for the first round of a batch.
//!
//! Transactions with the same sender go into one group. Everything else is optimistic: the settle
//! kernels find the conflicts that are left. A payment to an account that also sends is no conflict as
//! long as the sender has enough without it (DESIGN.md, rules 10 and 11). Groups are sorted so that a
//! SIMD group runs the same program 32 times.
const std = @import("std");
const abi = @import("abi.zig");
const batch = @import("batch.zig");
const state = @import("state.zig");
const lanes = @import("engine_lanes.zig");
pub const threads = @import("engine_pool.zig");
const sets = @import("engine_union.zig");
pub const programs = @import("engine_programs.zig");

pub const How = programs.How;

/// Consecutive groups that one execution dispatch hands out.
pub const Run = struct { first: u32, count: u32, how: How };
pub const max_runs = 32;

pub const Range = struct { first: u32, count: u32 };

/// Where the groups go: `groups[group_base..]` and `order[order_base..]`.
pub const Target = struct {
    groups: []abi.Group,
    order: []u32,
    group_base: u32 = 0,
    order_base: u32 = 0,
};

pub const Plan = struct {
    groups: u32 = 0,
    runs: [max_runs]Run = undefined,
    run_count: u32 = 0,
    /// True when every tx is an independent native-transfer candidate and `groups`/`order` were omitted.
    xfer: bool = false,

    pub fn list(self: *const Plan) []const Run {
        return self.runs[0..self.run_count];
    }
};

/// Adds groups that follow the last ones. A new run starts where the kernel or the class changes. With
/// more kinds of runs than a command buffer takes, the last run takes everything that is left.
pub fn append(plan: *Plan, first: u32, count: u32, how: How) void {
    if (plan.run_count > 0) {
        const last = &plan.runs[plan.run_count - 1];
        if (last.how == how or plan.run_count == max_runs) {
            last.count += count;
            last.how.class = @max(last.how.class, how.class);
            last.how.heavy = last.how.heavy or how.heavy;
            if (last.how.unit != how.unit) last.how.unit = 0;
            return;
        }
    }
    plan.runs[plan.run_count] = .{ .first = first, .count = count, .how = how };
    plan.run_count += 1;
}

/// Largest number of transactions of a range: a cell of the sender table has 20 bits for the number.
pub const max_txs: u32 = 1 << 20;

/// A cell of the sender table.
const Cell = packed struct(u64) { number: u20, tag: u32, generation: u12 };

const chunk: usize = 2048;

pub const Options = struct {
    max_txs: u32,
    /// Keys of the hash; random unless a test wants a fixed order.
    keys: ?[4]u64 = null,
};

pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    pool: *threads.Pool,
    keys: [4]u64,
    known: programs.Programs,
    cells: []u64,
    generation: u12 = 0,
    /// Union-find over the transactions of the range.
    parent: []u32,
    /// Program of every transaction, later the sort bucket of every group.
    kinds: []u32,
    /// Members per root, later the first position of a group in the order array.
    sizes: []u32,
    /// Sort buckets: number of groups, later the next position.
    counts: std.ArrayList(u32) = .empty,
    buckets: std.ArrayList(Bucket) = .empty,

    pub fn init(allocator: std.mem.Allocator, pool: *threads.Pool, options: Options) !Scheduler {
        if (options.max_txs > max_txs) return error.TooManyTransactions;
        const cells = try allocator.alloc(u64, @as(usize, try std.math.ceilPowerOfTwo(u32, options.max_txs + 16)) * 4);
        errdefer allocator.free(cells);
        @memset(cells, 0);
        const parent = try allocator.alloc(u32, options.max_txs);
        errdefer allocator.free(parent);
        const kinds = try allocator.alloc(u32, options.max_txs);
        errdefer allocator.free(kinds);
        const sizes = try allocator.alloc(u32, options.max_txs);
        errdefer allocator.free(sizes);
        var keys: [4]u64 = undefined;
        if (options.keys) |fixed| keys = fixed else std.c.arc4random_buf(std.mem.asBytes(&keys), @sizeOf([4]u64));
        return .{
            .allocator = allocator,
            .pool = pool,
            .keys = keys,
            .known = try .init(allocator),
            .cells = cells,
            .parent = parent,
            .kinds = kinds,
            .sizes = sizes,
        };
    }

    pub fn deinit(self: *Scheduler) void {
        self.known.deinit();
        self.counts.deinit(self.allocator);
        self.buckets.deinit(self.allocator);
        self.allocator.free(self.cells);
        self.allocator.free(self.parent);
        self.allocator.free(self.kinds);
        self.allocator.free(self.sizes);
        self.* = undefined;
    }

    /// Power-of-two sub-window of `self.cells` sized to <= 50% load so 4,096 txs fit in L1d (64 KiB).
    fn windowMask(self: *const Scheduler, count: u32) usize {
        const need = @max(count *| 2, 32);
        const cap = std.math.ceilPowerOfTwo(u32, need) catch return self.cells.len - 1;
        return @min(self.cells.len, @as(usize, cap)) - 1;
    }

    /// Borrows the sender uniqueness table for fused serial encoding in `batch.encodeWithProbe`.
    pub fn senderProbe(self: *Scheduler) batch.SenderProbe {
        return .{
            .cells = self.cells,
            .generation = &self.generation,
            .keys = &self.keys,
            .max_txs = @intCast(self.parent.len),
        };
    }

    /// Optimistic native-transfer plan that skips CPU sender hashing; GPU `xfer_prepare` enforces
    /// sender uniqueness via `acct_cells` and falls back to `plan` on any duplicate sender.
    pub fn planXferDirect(self: *Scheduler, range: Range, to: Target) Plan {
        if (range.count == 0) return .{};
        self.known.use(programs.transfer);
        var out: Plan = .{ .groups = range.count, .xfer = true };
        append(&out, to.group_base, range.count, self.known.list.items[programs.transfer].how);
        return out;
    }

    /// Schedules immutable resident input, retaining only evidence about its senders. The full
    /// CPU initial schedule has exactly one group per distinct sender. A subrange or an optimistic
    /// native-transfer plan cannot prove uniqueness for the whole input. Never learn from regrouping.
    pub fn planInput(
        self: *Scheduler,
        world: *const state.State,
        txs: []const abi.Tx,
        range: Range,
        to: Target,
        input: *batch.Encoded,
        identity_len: *u32,
    ) !Plan {
        const out = try self.planFast(world, txs, range, to, input.*, identity_len);
        if (range.first == 0 and range.count == input.count and !out.xfer and out.groups == range.count) {
            input.unique_senders = true;
        }
        return out;
    }

    /// Fast scheduling using metadata proved during encoding or a previous initial schedule, plus
    /// reuse of identity singleton `groups`/`order` buffers tracked by `identity_len`.
    pub fn planFast(
        self: *Scheduler,
        world: *const state.State,
        txs: []const abi.Tx,
        range: Range,
        to: Target,
        input: batch.Encoded,
        identity_len: *u32,
    ) !Plan {
        if (range.count > self.parent.len) return error.TooManyTransactions;
        if (range.count == 0) return .{};
        if (input.unique_senders) {
            if (input.uniform_call) {
                const kind = self.known.find(input.uniform_to, input.uniform_sel) orelse
                    self.known.add(world, input.uniform_to, input.uniform_sel);
                return self.singlesUniformCached(range, to, kind, identity_len);
            }
            const slice = txs[range.first..][0..range.count];
            var missed = false;
            var uniform = true;
            var first_kind: u32 = 0;
            var has_last = false;
            var last_to: abi.Addr = .{};
            var last_sel: u32 = 0;
            var last_kind: u32 = 0;
            for (slice, 0..) |*tx, i| {
                const kind = programOf(tx) orelse blk: {
                    const sel = tx.reserved[0];
                    if (has_last and sel == last_sel and addrEq(&tx.to, &last_to)) break :blk last_kind;
                    if (self.known.find(tx.to, sel)) |found| {
                        last_to = tx.to;
                        last_sel = sel;
                        last_kind = found;
                        has_last = true;
                        break :blk found;
                    }
                    missed = true;
                    break :blk programs.transfer;
                };
                self.kinds[i] = kind;
                if (i == 0) first_kind = kind else if (kind != first_kind) uniform = false;
            }
            if (missed) self.meet(world, slice);
            if (!missed and uniform) return self.singlesUniformCached(range, to, first_kind, identity_len);
            identity_len.* = 0;
            return self.singles(range, to);
        }
        if (!self.pool.parallelInput(range.count)) {
            self.generation +%= 1;
            if (self.generation == 0) {
                @memset(self.cells, 0);
                self.generation = 1;
            }
            const slice = txs[range.first..][0..range.count];
            const mask = self.windowMask(range.count);
            const scan = self.sendersSerial(slice, mask);
            if (scan.missed) self.meet(world, slice);
            if (!scan.joined) {
                if (!scan.missed and scan.uniform) return self.singlesUniformCached(range, to, scan.first_kind, identity_len);
                identity_len.* = 0;
                return self.singles(range, to);
            }
            identity_len.* = 0;
            return self.multiple(range, to);
        }
        identity_len.* = 0;
        return self.plan(world, txs, range, to);
    }

    /// Schedules the transactions of `range`.
    pub fn plan(self: *Scheduler, world: *const state.State, txs: []const abi.Tx, range: Range, to: Target) !Plan {
        return self.planHint(world, txs, range, to, false);
    }

    /// Schedules `range`. When `allow_xfer` is true, caller guarantees all txs in `range` are type 0..2
    /// non-creation calls with empty calldata and access list; if all senders are unique, returns
    /// `plan.xfer = true` without writing `to.groups`/`to.order`.
    pub fn planHint(
        self: *Scheduler,
        world: *const state.State,
        txs: []const abi.Tx,
        range: Range,
        to: Target,
        allow_xfer: bool,
    ) !Plan {
        if (range.count > self.parent.len) return error.TooManyTransactions;
        if (range.count == 0) return .{};
        self.generation +%= 1;
        if (self.generation == 0) {
            @memset(self.cells, 0);
            self.generation = 1;
        }
        const slice = txs[range.first..][0..range.count];
        const mask = self.windowMask(range.count);
        if (allow_xfer) {
            const joined = if (!self.pool.parallelInput(range.count))
                self.sendersPlainSerial(slice, mask)
            else blk: {
                var pass: Pass = .{ .self = self, .txs = slice, .mask = mask, .chunks = undefined };
                self.each(&pass, Pass.sendersPlain);
                break :blk pass.joined.load(.monotonic);
            };
            if (!joined) {
                self.known.use(programs.transfer);
                var out: Plan = .{ .groups = range.count, .xfer = true };
                append(&out, to.group_base, range.count, self.known.list.items[programs.transfer].how);
                return out;
            }
            @memset(self.kinds[0..range.count], programs.transfer);
            return self.multiple(range, to);
        }
        if (!self.pool.parallelInput(range.count)) {
            const scan = self.sendersSerial(slice, mask);
            if (scan.missed) self.meet(world, slice);
            if (!scan.joined) {
                if (!scan.missed and scan.uniform) return self.singlesUniform(range, to, scan.first_kind);
                return self.singles(range, to);
            }
            return self.multiple(range, to);
        }
        var pass: Pass = .{ .self = self, .txs = slice, .mask = mask, .chunks = undefined };
        self.each(&pass, Pass.senders);
        if (pass.missed.load(.monotonic)) self.meet(world, pass.txs);
        if (!pass.joined.load(.monotonic)) return self.singles(range, to);
        return self.multiple(range, to);
    }

    /// One group that holds the whole range.
    pub fn whole(range: Range, to: Target, how: How) Plan {
        for (to.order[to.order_base..][0..range.count], range.first..) |*slot, tx| slot.* = @intCast(tx);
        to.groups[to.group_base] = .{ .first = to.order_base, .count = range.count };
        var out: Plan = .{ .groups = 1, .run_count = 1 };
        out.runs[0] = .{ .first = to.group_base, .count = 1, .how = how };
        return out;
    }

    fn each(self: *Scheduler, pass: *Pass, comptime body: fn (*Pass, usize, usize) void) void {
        pass.chunks = .{ .len = pass.txs.len, .step = chunk };
        const loop = struct {
            fn work(p: *Pass, _: u32) void {
                while (p.chunks.take()) |r| body(p, r.first, r.last);
            }
        };
        if (pass.txs.len <= chunk) loop.work(pass, 0) else self.pool.run(pass, loop.work);
    }

    /// Adds the programs that the first pass did not know and looks everything up again.
    fn meet(self: *Scheduler, world: *const state.State, txs: []const abi.Tx) void {
        // The list starts again at most once per pass; two passes give every transaction a number
        // that is valid, and a wrong number would only cost speed.
        for (0..2) |_| {
            const before = self.known.list.items.len;
            for (txs, self.kinds[0..txs.len]) |*tx, *kind| {
                if (programOf(tx) == null) kind.* = self.known.add(world, tx.to, tx.reserved[0]);
            }
            if (self.known.list.items.len >= before) return;
        }
    }

    const SerialScan = struct { joined: bool, missed: bool, uniform: bool, first_kind: u32 };

    /// Ultra-lean sender uniqueness scan for batches already known to be plain transfer candidates.
    fn sendersPlainSerial(self: *Scheduler, txs: []const abi.Tx, mask: usize) bool {
        var joined = false;
        const gen = self.generation;
        for (txs, 0..) |*tx, i| {
            const idx: u32 = @intCast(i);
            self.parent[i] = idx;
            const h = hashSender(&self.keys, &tx.from);
            const tag: u32 = @truncate(h >> 32);
            const mine: Cell = .{ .number = @intCast(idx), .tag = tag, .generation = gen };
            var at: usize = @as(usize, @truncate(h)) & mask;
            while (true) {
                const cell: Cell = @fromBackingInt(self.cells[at]);
                if (cell.generation != gen) {
                    self.cells[at] = @backingInt(mine);
                    break;
                }
                if (cell.tag == tag and addrEq(&txs[cell.number].from, &tx.from)) {
                    if (joinSerial(self.parent, idx, cell.number)) joined = true;
                    break;
                }
                at = (at + 1) & mask;
            }
        }
        return joined;
    }

    /// Non-atomic single-threaded sender grouping with a 1-entry program lookup cache.
    fn sendersSerial(self: *Scheduler, txs: []const abi.Tx, mask: usize) SerialScan {
        var joined = false;
        var missed = false;
        var uniform = true;
        var first_kind: u32 = 0;
        var has_last = false;
        var last_to: abi.Addr = .{};
        var last_sel: u32 = 0;
        var last_kind: u32 = 0;
        const gen = self.generation;
        for (txs, 0..) |*tx, i| {
            const idx: u32 = @intCast(i);
            self.parent[i] = idx;
            const kind = programOf(tx) orelse blk: {
                const sel = tx.reserved[0];
                if (has_last and sel == last_sel and addrEq(&tx.to, &last_to)) break :blk last_kind;
                if (self.known.find(tx.to, sel)) |found| {
                    last_to = tx.to;
                    last_sel = sel;
                    last_kind = found;
                    has_last = true;
                    break :blk found;
                }
                missed = true;
                break :blk programs.transfer;
            };
            self.kinds[i] = kind;
            if (i == 0) {
                first_kind = kind;
            } else if (kind != first_kind) {
                uniform = false;
            }
            const h = hashSender(&self.keys, &tx.from);
            const tag: u32 = @truncate(h >> 32);
            const mine: Cell = .{ .number = @intCast(idx), .tag = tag, .generation = gen };
            var at: usize = @as(usize, @truncate(h)) & mask;
            while (true) {
                const cell: Cell = @fromBackingInt(self.cells[at]);
                if (cell.generation != gen) {
                    self.cells[at] = @backingInt(mine);
                    break;
                }
                if (cell.tag == tag and addrEq(&txs[cell.number].from, &tx.from)) {
                    if (joinSerial(self.parent, idx, cell.number)) joined = true;
                    break;
                }
                at = (at + 1) & mask;
            }
        }
        return .{ .joined = joined, .missed = missed, .uniform = uniform, .first_kind = first_kind };
    }

    /// Fast path when all transactions are independent and belong to the same known program,
    /// reusing any prefix of identity singleton `groups`/`order` already written to the flight.
    fn singlesUniformCached(self: *Scheduler, range: Range, to: Target, kind: u32, identity_len: *u32) Plan {
        const how = self.known.list.items[kind].how;
        self.known.use(kind);
        const groups = to.groups[to.group_base..][0..range.count];
        const order = to.order[to.order_base..][0..range.count];
        if (range.first == 0 and to.group_base == 0 and to.order_base == 0) {
            const ready = @min(identity_len.*, range.count);
            for (groups[ready..], order[ready..], ready..) |*group, *slot, i| {
                const idx: u32 = @intCast(i);
                group.* = .{ .first = idx, .count = 1 };
                slot.* = idx;
            }
            if (range.count > identity_len.*) identity_len.* = range.count;
        } else {
            identity_len.* = 0;
            for (groups, order, 0..) |*group, *slot, i| {
                const idx: u32 = @intCast(i);
                group.* = .{ .first = to.order_base + idx, .count = 1 };
                slot.* = range.first + idx;
            }
        }
        var out: Plan = .{ .groups = range.count };
        append(&out, to.group_base, range.count, how);
        return out;
    }

    /// Fast path when all transactions are independent and belong to the same known program.
    fn singlesUniform(self: *Scheduler, range: Range, to: Target, kind: u32) Plan {
        var none_cached: u32 = 0;
        return self.singlesUniformCached(range, to, kind, &none_cached);
    }

    /// The common case: no transaction depends on another one as far as we can see.
    fn singles(self: *Scheduler, range: Range, to: Target) !Plan {
        const kinds = self.kinds[0..range.count];
        try self.clearCounts();
        for (kinds) |*kind| {
            kind.* = bucketOf(kind.*, self.known.list.items[kind.*].how.class, 1);
            self.counts.items[kind.*] += 1;
        }
        var out = try self.sortBuckets(to.group_base);
        const groups = to.groups[to.group_base..][0..range.count];
        const order = to.order[to.order_base..][0..range.count];
        if (self.buckets.items.len == 1) {
            for (groups, order, 0..) |*group, *slot, i| {
                const idx: u32 = @intCast(i);
                group.* = .{ .first = to.order_base + idx, .count = 1 };
                slot.* = range.first + idx;
            }
        } else {
            for (kinds, 0..) |kind, i| {
                const at = self.counts.items[kind];
                self.counts.items[kind] = at + 1;
                groups[at] = .{ .first = to.order_base + at, .count = 1 };
                order[at] = range.first + @as(u32, @intCast(i));
            }
        }
        out.groups = range.count;
        return out;
    }

    /// Groups of any size. A group is named by its root, the smallest transaction in it.
    fn multiple(self: *Scheduler, range: Range, to: Target) !Plan {
        const parent = self.parent[0..range.count];
        const sizes = self.sizes[0..range.count];
        const kinds = self.kinds[0..range.count];
        @memset(sizes, 0);
        for (parent, 0..) |*root, i| {
            root.* = parent[root.*]; // smaller numbers are done, so this is the root
            sizes[root.*] += 1;
            if (root.* != i) kinds[root.*] = self.heavier(kinds[root.*], kinds[i]);
        }
        try self.clearCounts();
        var total: u32 = 0;
        for (parent, sizes, kinds, 0..) |root, size, *kind, i| {
            if (root != i) continue;
            const class = @max(self.known.list.items[kind.*].how.class, classFor(size));
            kind.* = bucketOf(kind.*, class, size);
            self.counts.items[kind.*] += 1;
            total += 1;
        }
        var out = try self.sortBuckets(to.group_base);
        self.place(range, to, total);
        out.groups = total;
        return out;
    }

    /// Writes groups in bucket order and the members of every group in block order.
    fn place(self: *Scheduler, range: Range, to: Target, total: u32) void {
        const parent = self.parent[0..range.count];
        const groups = to.groups[to.group_base..][0..total];
        for (parent, self.sizes[0..range.count], self.kinds[0..range.count], 0..) |root, *size, kind, i| {
            if (root != i) continue;
            const at = self.counts.items[kind];
            self.counts.items[kind] = at + 1;
            groups[at].count = size.*;
            size.* = at;
        }
        var next = to.order_base;
        for (groups) |*group| {
            group.first = next;
            next += group.count;
            group.count = 0;
        }
        for (parent, 0..) |root, i| {
            const group = &groups[self.sizes[root]];
            to.order[group.first + group.count] = range.first + @as(u32, @intCast(i));
            group.count += 1;
        }
    }

    fn heavier(self: *const Scheduler, a: u32, b: u32) u32 {
        const list = self.known.list.items;
        return if (list[b].how.number() > list[a].how.number()) b else a;
    }

    fn clearCounts(self: *Scheduler) !void {
        const need = self.known.list.items.len * lanes.count * size_steps;
        try self.counts.resize(self.allocator, need);
        @memset(self.counts.items, 0);
    }

    /// Orders the buckets that are in use, turns their counts into positions and cuts runs where the
    /// kernel or the lane class changes.
    fn sortBuckets(self: *Scheduler, base: u32) !Plan {
        self.buckets.clearRetainingCapacity();
        for (self.counts.items, 0..) |n, id| {
            if (n == 0) continue;
            const kind: u32 = @intCast(id / (lanes.count * size_steps));
            const program = &self.known.list.items[kind];
            var how = program.how;
            how.class = @intCast(id / size_steps % lanes.count);
            const size: u32 = size_steps - 1 - @as(u32, @intCast(id % size_steps));
            const bucket: Bucket = .{ .id = @intCast(id), .how = how, .size = size, .program = program.* };
            try self.buckets.append(self.allocator, bucket);
        }
        std.sort.pdq(Bucket, self.buckets.items, {}, Bucket.less);
        var out: Plan = .{};
        var at: u32 = 0;
        for (self.buckets.items) |bucket| {
            const n = self.counts.items[bucket.id];
            self.counts.items[bucket.id] = at;
            append(&out, base + at, n, bucket.how);
            at += n;
        }
        for (self.buckets.items) |bucket| self.known.use(bucket.id / (lanes.count * size_steps));
        return out;
    }

    /// The program of a transaction. `reserved[0]` holds the first word of the calldata (batch.zig).
    pub fn kindOf(self: *const Scheduler, tx: *const abi.Tx) u32 {
        return programOf(tx) orelse (self.known.find(tx.to, tx.reserved[0]) orelse programs.transfer);
    }
};

const size_steps = 8;

/// Larger groups come first in their run, so that a long one does not start last.
const Bucket = struct {
    id: u32,
    how: How,
    size: u32,
    program: programs.Program,

    fn less(_: void, a: Bucket, b: Bucket) bool {
        if (a.how.class != b.how.class) return a.how.class < b.how.class;
        if (a.how != b.how) return a.how.number() < b.how.number();
        if (a.size != b.size) return a.size < b.size;
        if (a.program.code != b.program.code) return a.program.code < b.program.code;
        if (a.program.selector != b.program.selector) return a.program.selector < b.program.selector;
        return a.id < b.id;
    }
};

fn bucketOf(kind: u32, class: u8, size: u32) u32 {
    const step = @min(std.math.log2_int(u32, size), size_steps - 1);
    return (kind * lanes.count + class) * size_steps + step;
}

/// The first lane class for a group of this many transactions.
pub fn classFor(size: u32) u8 {
    if (size <= 8) return 0;
    if (size <= 64) return 1;
    return if (size <= 1024) 2 else 3;
}

/// Transfers and creations have fixed programs; a call is looked up by address and selector.
fn programOf(tx: *const abi.Tx) ?u32 {
    if (tx.flags & abi.tx_create != 0) return programs.creation;
    return if (tx.data_len == 0) programs.transfer else null;
}

fn fold(a: u64, b: u64) u64 {
    const wide = @as(u128, a) * b;
    return @as(u64, @truncate(wide)) ^ @as(u64, @truncate(wide >> 64));
}

fn addrEq(a: *const abi.Addr, b: *const abi.Addr) bool {
    return ((a.w[0] ^ b.w[0]) | (a.w[1] ^ b.w[1]) | (a.w[2] ^ b.w[2]) | (a.w[3] ^ b.w[3]) | (a.w[4] ^ b.w[4])) == 0;
}

fn hashSender(keys: *const [4]u64, addr: *const abi.Addr) u64 {
    const a = @as(u64, addr.w[1]) << 32 | addr.w[0];
    const b = @as(u64, addr.w[3]) << 32 | addr.w[2];
    return fold(fold(a ^ keys[0], b ^ keys[1]) ^ addr.w[4], keys[2] ^ keys[3]);
}

fn findSerial(parent: []u32, start: u32) u32 {
    var x = start;
    while (true) {
        const p = parent[x];
        if (p == x) return x;
        const above = parent[p];
        if (above != p) parent[x] = above;
        x = above;
    }
}

fn joinSerial(parent: []u32, a: u32, b: u32) bool {
    var x = findSerial(parent, a);
    var y = findSerial(parent, b);
    if (x == y) return false;
    if (x < y) std.mem.swap(u32, &x, &y);
    parent[x] = y;
    return true;
}

const Pass = struct {
    self: *Scheduler,
    txs: []const abi.Tx,
    mask: usize,
    chunks: threads.Chunks,
    /// Some transactions share a group.
    joined: std.atomic.Value(bool) = .init(false),
    /// Some transaction calls an unknown program.
    missed: std.atomic.Value(bool) = .init(false),

    fn sendersPlain(pass: *Pass, first: usize, last: usize) void {
        const self = pass.self;
        for (first..last) |i| {
            self.parent[i] = @intCast(i);
            pass.enter(&pass.txs[i].from, @intCast(i));
        }
    }

    fn senders(pass: *Pass, first: usize, last: usize) void {
        const self = pass.self;
        var missed = false;
        var has_last = false;
        var last_to: abi.Addr = .{};
        var last_sel: u32 = 0;
        var last_kind: u32 = 0;
        for (first..last) |i| {
            const tx = &pass.txs[i];
            self.parent[i] = @intCast(i);
            self.kinds[i] = programOf(tx) orelse blk: {
                const sel = tx.reserved[0];
                if (has_last and sel == last_sel and addrEq(&tx.to, &last_to)) break :blk last_kind;
                if (self.known.find(tx.to, sel)) |found| {
                    last_to = tx.to;
                    last_sel = sel;
                    last_kind = found;
                    has_last = true;
                    break :blk found;
                }
                missed = true;
                break :blk programs.transfer;
            };
            pass.enter(&tx.from, @intCast(i));
        }
        if (missed) pass.missed.store(true, .monotonic);
    }

    fn join(pass: *Pass, a: u32, b: u32) void {
        if (sets.join(pass.self.parent, a, b)) pass.joined.store(true, .monotonic);
    }

    /// Puts an address into the table, or joins the transaction with the one that is there.
    fn enter(pass: *Pass, addr: *const abi.Addr, i: u32) void {
        const self = pass.self;
        const h = hashSender(&self.keys, addr);
        const tag: u32 = @truncate(h >> 32);
        const mine: Cell = .{ .number = @intCast(i), .tag = tag, .generation = self.generation };
        const mask = pass.mask;
        var at: usize = @as(usize, @truncate(h)) & mask;
        while (true) {
            // Acquire: the owner wrote its parent before it published the cell.
            const seen = @atomicLoad(u64, &self.cells[at], .acquire);
            const cell: Cell = @fromBackingInt(seen);
            if (cell.generation != self.generation) {
                if (@cmpxchgStrong(u64, &self.cells[at], seen, @backingInt(mine), .release, .monotonic) == null) return;
                continue;
            }
            const same = cell.tag == tag and addrEq(&pass.txs[cell.number].from, addr);
            if (same) return pass.join(i, cell.number);
            at = (at + 1) & mask;
        }
    }
};
