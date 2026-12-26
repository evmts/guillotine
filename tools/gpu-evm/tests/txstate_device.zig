//! Runs a generated batch on the device: base tables, lane scratch, dispatch. The comparison with
//! the model is in txstate_compare.zig.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const script = @import("txstate_script.zig");
const model = @import("txstate_model.zig");
const envelope = @import("txstate_envelope.zig");
const gen = @import("txstate_gen.zig");

/// Lane class and arena sizes of a run.
pub const Caps = struct {
    lanes: u32 = 64,
    accts: u32 = 128,
    slots: u32 = 1024,
    journal: u32 = 1024,
    log: u32 = 4096,
    code: u32 = 1 << 17,
    access_arena: u32 = 1 << 18,
    log_arena: u32 = 1 << 20,
    out_arena: u32 = 1 << 18,
    code_arena: u32 = 1 << 24,
    codes: u32 = 1 << 14,
    fillers: u32 = 700,
};

fn Slice(comptime T: type) type {
    return struct { items: []T, address: u64 };
}

/// Buffers of one run.
pub const Run = struct {
    allocator: std.mem.Allocator,
    dev: *gpu.device.Device,
    buffers: std.ArrayList(gpu.device.Buffer) = .empty,
    table: abi.Gpu = .{},
    params: abi.Params = .{},
    acct_ids: std.AutoHashMapUnmanaged(model.Address, u32) = .empty,
    slot_ids: std.AutoHashMapUnmanaged(model.SlotKey, u32) = .empty,
    /// First global transaction index of each group's transactions: index[group][i].
    index: []const []const u32 = &.{},
    receipts: []abi.Receipt = &.{},
    access: []abi.Access = &.{},
    logs: []u32 = &.{},
    out: []u32 = &.{},
    outs: []script.Out = &.{},
    ranges: [][2]u32 = &.{},
    counters: *abi.Counters = undefined,
    codes: []abi.CodeRec = &.{},
    code: []u32 = &.{},
    jumps: []u32 = &.{},
    timing: ?gpu.device.Timing = null,

    pub fn deinit(self: *Run) void {
        for (self.buffers.items) |*buffer| buffer.deinit();
        self.buffers.deinit(self.allocator);
        self.acct_ids.deinit(self.allocator);
        self.slot_ids.deinit(self.allocator);
    }

    pub fn new(self: *Run, comptime T: type, count: usize) !Slice(T) {
        try self.buffers.ensureUnusedCapacity(self.allocator, 1);
        const buffer = try self.dev.buffer(@max(count, 1) * @sizeOf(T));
        self.buffers.appendAssumeCapacity(buffer);
        return .{ .items = buffer.slice(T)[0..count], .address = buffer.address };
    }
};

/// Index with linear probing at a load of 0.5 to 0.8.
fn fillIndex(cells: []u32, hash: u32, id: u32) !void {
    const mask: u32 = @intCast(cells.len - 1);
    for (0..abi.probe_max) |n| {
        const cell = &cells[(hash +% @as(u32, @intCast(n))) & mask];
        if (cell.* != 0) continue;
        cell.* = (id + 1) | ((hash >> 24) & 127) << 24;
        return;
    }
    return error.ProbeLimit;
}
fn cellCount(entries: usize) !usize {
    return std.math.ceilPowerOfTwo(usize, entries * 5 / 4 + 1);
}

pub const Harness = struct {
    dev: gpu.device.Device,
    lib: gpu.device.Library,
    forks: [3]gpu.device.Pipeline,
    sizes: gpu.device.Pipeline,

    pub fn init() !Harness {
        var dev = try gpu.device.Device.init(std.testing.allocator);
        errdefer dev.deinit();
        var lib = try dev.library(@embedFile("metallib"));
        errdefer lib.deinit();
        var self: Harness = .{ .dev = dev, .lib = lib, .forks = undefined, .sizes = undefined };
        for (&self.forks, 0..) |*p, fork| p.* = try dev.pipeline(lib, "state_script", &.{ @intCast(fork), 0 });
        self.sizes = try dev.pipeline(lib, "state_sizes", &.{ 2, 0 });
        return self;
    }
    pub fn deinit(self: *Harness) void {
        for (&self.forks) |*p| p.deinit();
        self.sizes.deinit();
        self.lib.deinit();
        self.dev.deinit();
    }

    /// Uploads the batch, runs it and returns the buffers for comparison.
    pub fn execute(self: *Harness, arena: std.mem.Allocator, batch: gen.Batch, caps: Caps, seed: u64) !Run {
        var run: Run = .{ .allocator = std.testing.allocator, .dev = &self.dev };
        errdefer run.deinit();
        var prng = std.Random.DefaultPrng.init(seed ^ 0x6465766963650000);
        const r = prng.random();
        setParams(&run.params, batch, caps, r.int(u32));
        try loadState(&run, batch, caps, r);
        try loadCodes(&run, batch, caps);
        try loadTransactions(&run, arena, batch);
        try self.scratch(&run, caps, r);
        const outputs = .{
            try run.new(abi.Receipt, run.ranges.len), try run.new(abi.Access, caps.access_arena),
            try run.new(u32, caps.log_arena),         try run.new(u32, caps.out_arena),
        };
        run.receipts, run.access, run.logs, run.out =
            .{ outputs[0].items, outputs[1].items, outputs[2].items, outputs[3].items };
        @memset(std.mem.sliceAsBytes(run.receipts), 0xee);
        run.table.receipts, run.table.access, run.table.logs, run.table.out =
            .{ outputs[0].address, outputs[1].address, outputs[2].address, outputs[3].address };
        const table = try run.new(abi.Gpu, 1);
        table.items[0] = run.table;

        var commands = try self.dev.begin();
        const threads = @min(caps.lanes, std.mem.alignForward(u32, run.params.group_count, 32));
        const last = run.buffers.items[run.buffers.items.len - 1];
        commands.dispatch(self.forks[batch.env.fork], last, std.mem.asBytes(&run.params), threads);
        commands.commit();
        run.timing = commands.wait() catch |err| {
            std.debug.print("seed {x}: {s}\n", .{ seed, self.dev.diagnostics() });
            return err;
        };
        return run;
    }

    fn scratch(self: *Harness, run: *Run, caps: Caps, r: std.Random) !void {
        const words = try run.new(u32, 4);
        run.table.spare[0] = words.address;
        const table = try run.new(abi.Gpu, 1);
        table.items[0] = run.table;
        var commands = try self.dev.begin();
        const last = run.buffers.items[run.buffers.items.len - 1];
        commands.dispatch(self.sizes, last, std.mem.asBytes(&run.params), 1);
        commands.commit();
        _ = try commands.wait();
        const t = &run.table;
        const targets = .{ &t.lane_overlay, &t.lane_journal, &t.lane_logs, &t.lane_code };
        inline for (targets, 0..) |target, i| {
            if (words.items[i] % 8 != 0) return error.UnalignedScratch;
            const memory = try run.new(u32, @as(usize, words.items[i]) * caps.lanes);
            // Dirty scratch. Small numbers look like plausible counts, ids and cells.
            r.bytes(std.mem.sliceAsBytes(memory.items));
            for (memory.items) |*w| {
                if (w.* & 1 == 0) w.* >>= 20;
            }
            target.* = memory.address;
        }
    }
};

fn setParams(p: *abi.Params, batch: gen.Batch, caps: Caps, seed: u32) void {
    p.* = .{
        .coinbase = script.toAddr(batch.env.coinbase),
        .fork = batch.env.fork,
        .block_gas = @bitCast(batch.env.block_gas),
        .base_fee = @bitCast(batch.env.base_fee),
        .group_count = @intCast(batch.groups.len),
        .lanes = caps.lanes,
        .flags = if (batch.env.serial) abi.pf_serial else 0,
        .hash_seed = seed,
        .access_cap = caps.access_arena,
        .log_cap = caps.log_arena,
        .out_cap = caps.out_arena,
        .ov_acct_cap = caps.accts,
        .ov_slot_cap = caps.slots,
        .journal_cap = caps.journal,
        .lane_log_cap = caps.log,
        .lane_code_cap = caps.code,
        .code_cap = caps.codes,
        .code_bytes_cap = caps.code_arena,
        .jump_words_cap = caps.code_arena / 32,
    };
}

fn loadState(run: *Run, batch: gen.Batch, caps: Caps, r: std.Random) !void {
    const base = &batch.world.base;
    const p = &run.params;
    const accts = try run.new(abi.AccountRec, caps.fillers + base.accounts.count());
    const slots = try run.new(abi.SlotRec, caps.fillers + base.slots.count());
    const acct_cells = try run.new(u32, try cellCount(accts.items.len));
    const slot_cells = try run.new(u32, try cellCount(slots.items.len));
    for (accts.items, 0..) |*rec, i| {
        if (i < caps.fillers) {
            rec.* = .{ .addr = script.toAddr(r.int(u160)), .balance = .from(1), .nonce = .{ 1, 2 } };
        } else {
            const addr = base.accounts.keys()[i - caps.fillers];
            const a = base.accounts.values()[i - caps.fillers];
            rec.* = .{
                .addr = script.toAddr(addr),
                .code = a.code | (if (a.storage) abi.acct_storage else 0),
                .nonce = @bitCast(a.nonce),
                .balance = .from(a.balance),
            };
            try run.acct_ids.put(run.allocator, addr, @intCast(i));
        }
        try fillIndex(acct_cells.items, abi.hashAddr(p.hash_seed, rec.addr), @intCast(i));
    }
    for (slots.items, 0..) |*rec, i| {
        if (i < caps.fillers) {
            // Fillers share addresses with real slots, so a lookup must compare the whole key.
            const near = base.slots.keys()[r.uintLessThan(usize, base.slots.count())];
            rec.* = .{ .addr = script.toAddr(near.addr), .key = .from(r.int(u256)), .value = .from(3) };
        } else {
            const key = base.slots.keys()[i - caps.fillers];
            const value = base.slots.values()[i - caps.fillers];
            rec.* = .{ .addr = script.toAddr(key.addr), .key = .from(key.key), .value = .from(value) };
            try run.slot_ids.put(run.allocator, key, @intCast(i));
        }
        try fillIndex(slot_cells.items, abi.hashSlot(p.hash_seed, rec.addr, rec.key), @intCast(i));
    }
    p.acct_cap = @intCast(accts.items.len);
    p.slot_cap = @intCast(slots.items.len);
    p.acct_mask = @intCast(acct_cells.items.len - 1);
    p.slot_mask = @intCast(slot_cells.items.len - 1);
    run.table.accts, run.table.slots = .{ accts.address, slots.address };
    run.table.acct_index, run.table.slot_index = .{ acct_cells.address, slot_cells.address };
}

fn loadCodes(run: *Run, batch: gen.Batch, caps: Caps) !void {
    const codes = try run.new(abi.CodeRec, caps.codes);
    const code = try run.new(u32, caps.code_arena / 4);
    const jumps = try run.new(u32, caps.code_arena / 32);
    const counters = try run.new(abi.Counters, 1);
    const c = &counters.items[0];
    for (batch.world.codes.items[0..batch.base_codes], codes.items[0..batch.base_codes]) |from, *to| {
        to.* = .{
            .off = c.code_bytes,
            .len = @intCast(from.bytes.len),
            .jumpdests = c.jump_words,
            .jit = 3,
            .hash = .from(from.hash),
            .flags = if (from.delegation) abi.code_delegation else 0,
        };
        for (0..(from.bytes.len + 3) / 4) |i| code.items[c.code_bytes / 4 + i] = script.wordAt(from.bytes, i);
        @memcpy(jumps.items[c.jump_words..][0..from.jumps.len], from.jumps);
        c.code_bytes += @intCast((from.bytes.len + 3) / 4 * 4 + 36);
        c.jump_words += @intCast(from.jumps.len);
    }
    c.codes = batch.base_codes;
    run.codes, run.code, run.jumps, run.counters = .{ codes.items, code.items, jumps.items, c };
    run.table.codes, run.table.code, run.table.jumpdests, run.table.counters =
        .{ codes.address, code.address, jumps.address, counters.address };
}

/// Transaction indices run round robin over the groups, so a group's list has gaps.
fn numberTransactions(arena: std.mem.Allocator, batch: gen.Batch) !struct { index: []const []const u32, count: u32 } {
    const index = try arena.alloc([]u32, batch.groups.len);
    var longest: usize = 0;
    for (index, batch.groups) |*list, group| {
        list.* = try arena.alloc(u32, group.txs.len);
        longest = @max(longest, group.txs.len);
    }
    var count: u32 = 0;
    for (0..longest) |i| {
        for (index) |list| {
            if (i >= list.len) continue;
            list[i] = count;
            count += 1;
        }
    }
    return .{ .index = index, .count = count };
}

fn encode(tx: envelope.Tx, data: *std.ArrayList(u8), aux: *std.ArrayList(u32), arena: std.mem.Allocator) !abi.Tx {
    const out: abi.Tx = .{
        .from = script.toAddr(tx.from),
        .to = script.toAddr(tx.to orelse 0),
        .flags = @as(u32, tx.kind) | (if (tx.to == null) abi.tx_create else 0),
        .gas_limit = tx.gas_limit,
        .nonce = @bitCast(tx.nonce),
        .value = .from(tx.value),
        .max_fee = @bitCast(tx.max_fee),
        .tip = @bitCast(tx.tip),
        .data_off = @intCast(data.items.len),
        .data_len = @intCast(tx.data.len),
        .acl_off = @intCast(aux.items.len),
    };
    try data.appendSlice(arena, tx.data);
    try data.appendNTimes(arena, 0, std.mem.alignForward(usize, tx.data.len, 4) - tx.data.len + 36);
    for (tx.list) |entry| {
        try aux.appendSlice(arena, &script.toAddr(entry.addr).w);
        try aux.append(arena, @intCast(entry.keys.len));
        for (entry.keys) |key| try aux.appendSlice(arena, &abi.U256.from(key).l);
    }
    var tx_words = out;
    tx_words.acl_words = @intCast(aux.items.len - out.acl_off);
    return tx_words;
}

fn loadTransactions(run: *Run, arena: std.mem.Allocator, batch: gen.Batch) !void {
    const numbers = try numberTransactions(arena, batch);
    const txs = try run.new(abi.Tx, numbers.count);
    const order = try run.new(u32, numbers.count);
    const groups = try run.new(abi.Group, batch.groups.len);
    const ranges = try run.new([2]u32, numbers.count);
    var data: std.ArrayList(u8) = .empty;
    var aux: std.ArrayList(u32) = .empty;
    var ops: std.ArrayList(script.Op) = .empty;
    var next: u32 = 0;
    for (batch.groups, numbers.index, groups.items) |group, index, *to| {
        to.* = .{ .first = next, .count = @intCast(group.txs.len) };
        for (group.txs, index) |case, at| {
            order.items[next] = at;
            next += 1;
            txs.items[at] = try encode(case.tx, &data, &aux, arena);
            ranges.items[at] = .{ @intCast(ops.items.len), @intCast(case.ops.len) };
            try ops.appendSlice(arena, case.ops);
        }
    }
    const data_words = try run.new(u8, data.items.len);
    @memcpy(data_words.items, data.items);
    const aux_words = try run.new(u32, aux.items.len);
    @memcpy(aux_words.items, aux.items);
    const op_items = try run.new(script.Op, ops.items.len);
    @memcpy(op_items.items, ops.items);
    const outs = try run.new(script.Out, ops.items.len);
    run.params.tx_count = numbers.count;
    run.index, run.ranges, run.outs = .{ numbers.index, ranges.items, outs.items };
    run.table.txs, run.table.order, run.table.groups = .{ txs.address, order.address, groups.address };
    run.table.data, run.table.aux = .{ data_words.address, aux_words.address };
    run.table.spare[1], run.table.spare[2], run.table.spare[3] = .{ ranges.address, op_items.address, outs.address };
}
