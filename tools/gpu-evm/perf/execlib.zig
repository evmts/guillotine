//! Host side of the kernel benchmarks: encodes transactions, one group each, allocates every buffer
//! and runs the execution kernel alone. The settle passes do not run and nothing is committed, so
//! repetitions see the same state.
const std = @import("std");
const gpu = @import("gpu");
const clock = @import("clock.zig");
const abi = gpu.abi;

/// Caps of the lane class.
pub const Caps = struct {
    stack: u32 = 256,
    mem: u32 = 8192,
    accts: u32 = 16,
    slots: u32 = 32,
    journal: u32 = 192,
    frames: u32 = 8,
    logs: u32 = 512,
    code: u32 = 1024,
    budget: u32 = 1 << 20,
};

/// Buffers that one address table names. `add` allocates and remembers them.
pub const Pool = struct {
    dev: *gpu.device.Device,
    list: std.ArrayList(gpu.device.Buffer) = .empty,
    allocator: std.mem.Allocator,

    pub fn add(self: *Pool, bytes: usize) !gpu.device.Buffer {
        const b = try self.dev.buffer(@max(bytes, 256));
        errdefer {
            var gone = b;
            gone.deinit();
        }
        try self.list.append(self.allocator, b);
        return b;
    }
    pub fn put(self: *Pool, comptime T: type, items: []const T) !u64 {
        const b = try self.add(items.len * @sizeOf(T));
        @memcpy(b.slice(T)[0..items.len], items);
        return b.address;
    }
    pub fn deinit(self: *Pool) void {
        for (self.list.items) |*b| b.deinit();
        self.list.deinit(self.allocator);
    }
};

pub const Encoded = struct {
    txs: []abi.Tx,
    data: std.ArrayList(u8) = .empty,
    aux: std.ArrayList(u32) = .empty,

    fn wide(value: u256) [4]u32 {
        return @bitCast(@as(u128, @intCast(value)));
    }
    fn list(self: *Encoded, a: std.mem.Allocator, access: []const gpu.types.Access) !void {
        for (access) |entry| {
            try self.aux.appendSlice(a, &abi.Addr.from(entry.address).w);
            try self.aux.append(a, @intCast(entry.keys.len));
            for (entry.keys) |key| try self.aux.appendSlice(a, &abi.U256.from(key).l);
        }
    }
};

pub fn encode(a: std.mem.Allocator, txs: []const gpu.types.Transaction) !Encoded {
    var out: Encoded = .{ .txs = try a.alloc(abi.Tx, txs.len) };
    for (txs, out.txs) |tx, *to| {
        const legacy = tx.kind == .legacy or tx.kind == .access_list;
        const aux = out.aux.items.len;
        try out.list(a, tx.access_list);
        to.* = .{
            .from = .from(tx.from),
            .to = if (tx.to) |t| .from(t) else .{},
            .flags = @backingInt(tx.kind) | if (tx.to == null) abi.tx_create else 0,
            .gas_limit = @intCast(tx.gas_limit),
            .nonce = @bitCast(tx.nonce),
            .value = .from(tx.value),
            .max_fee = Encoded.wide(tx.max_fee),
            .tip = Encoded.wide(if (legacy) tx.max_fee else tx.priority_fee),
            .data_off = @intCast(out.data.items.len),
            .data_len = @intCast(tx.data.len),
            .acl_off = @intCast(aux),
            .acl_words = @intCast(out.aux.items.len - aux),
        };
        try out.data.appendSlice(a, tx.data);
        try out.data.appendNTimes(a, 0, std.mem.alignForward(usize, tx.data.len + 36, 32) - tx.data.len);
    }
    return out;
}

fn paramsOf(o: Caps, state: *const gpu.state.State, block: gpu.types.Block, txs: usize) abi.Params {
    return .{
        .coinbase = .from(block.coinbase),
        .fork = 2,
        .number = @bitCast(block.number),
        .timestamp = @bitCast(block.timestamp),
        .block_gas = @bitCast(block.gas_limit),
        .chain_id = @bitCast(block.chain_id),
        .base_fee = @bitCast(block.base_fee),
        .blob_fee = @bitCast(block.blob_base_fee),
        .prevrandao = .from(block.prevrandao),
        .tx_count = @intCast(txs),
        .group_count = @intCast(txs),
        .epoch = 1,
        .flags = abi.pf_suspend,
        .acct_mask = state.accts.mask,
        .slot_mask = state.slots.mask,
        .acct_cap = state.accts.cap,
        .slot_cap = state.slots.cap,
        .code_cap = state.code.caps.codes,
        .code_bytes_cap = state.code.caps.bytes,
        .jump_words_cap = state.code.caps.words,
        .hash_seed = state.seed,
        .access_cap = @intCast(txs * 40),
        .log_cap = @intCast(txs * 256),
        .out_cap = @intCast(txs * 64),
        .stack_cap = o.stack,
        .mem_cap = o.mem,
        .ov_acct_cap = o.accts,
        .ov_slot_cap = o.slots,
        .journal_cap = o.journal,
        .frame_cap = o.frames,
        .lane_log_cap = o.logs,
        .lane_code_cap = o.code,
        .step_budget = o.budget,
    };
}

/// Times in nanoseconds. `clock` is the time of the reference work (perf/clock.zig) before the pass.
pub const Pass = struct { ns: u64, clock: u64, dispatches: u32 };

/// All buffers of one batch and the kernel that runs it.
pub const Bench = struct {
    dev: *gpu.device.Device,
    clock: *clock.Clock,
    exec: gpu.device.Pipeline,
    pool: Pool,
    table: gpu.device.Buffer,
    counters: gpu.device.Buffer,
    receipts: gpu.device.Buffer,
    params: abi.Params,
    used: abi.Counters,

    pub const Input = struct {
        clock: *clock.Clock,
        lib: gpu.device.Library,
        exec: gpu.device.Pipeline,
        state: *const gpu.state.State,
        block: gpu.types.Block,
        encoded: *const Encoded,
        /// Transaction indices in the order the lanes fetch them.
        order: []const u32,
        caps: Caps = .{},
        /// Highest number of lanes that `run` will use.
        lanes: u32,
    };

    pub fn init(allocator: std.mem.Allocator, dev: *gpu.device.Device, in: Input) !Bench {
        const txs = in.encoded.txs.len;
        var pool: Pool = .{ .dev = dev, .allocator = allocator };
        errdefer pool.deinit();
        const p = paramsOf(in.caps, in.state, in.block, txs);
        const table = try pool.add(@sizeOf(abi.Gpu));
        const g = &table.slice(abi.Gpu)[0];
        g.* = .{};
        in.state.bind(g);
        const groups = try pool.add(txs * @sizeOf(abi.Group));
        for (groups.slice(abi.Group)[0..txs], 0..) |*group, i| group.* = .{ .first = @intCast(i), .count = 1 };
        g.groups = groups.address;
        g.txs = try pool.put(abi.Tx, in.encoded.txs);
        g.data = try pool.put(u8, in.encoded.data.items);
        g.aux = try pool.put(u32, in.encoded.aux.items);
        g.order = try pool.put(u32, in.order);
        g.blockhashes = (try pool.add(256 * 32)).address;
        const receipts = try pool.add(txs * @sizeOf(abi.Receipt));
        const counters = try pool.add(@sizeOf(abi.Counters));
        g.receipts = receipts.address;
        g.counters = counters.address;
        g.access = (try pool.add(@as(usize, p.access_cap) * @sizeOf(abi.Access))).address;
        g.logs = (try pool.add(@as(usize, p.log_cap) * 4)).address;
        g.out = (try pool.add(@as(usize, p.out_cap) * 4)).address;
        try scratch(&pool, in.lib, table, p, in.lanes);
        const used = in.state.code.used;
        return .{
            .dev = dev,
            .clock = in.clock,
            .exec = in.exec,
            .pool = pool,
            .table = table,
            .counters = counters,
            .receipts = receipts,
            .params = p,
            .used = .{ .codes = used.codes, .code_bytes = used.bytes, .jump_words = used.words },
        };
    }

    pub fn deinit(self: *Bench) void {
        self.pool.deinit();
        self.* = undefined;
    }

    /// One pass over all groups.
    pub fn run(self: *Bench, lanes: u32) !Pass {
        const counters = &self.counters.slice(abi.Counters)[0];
        counters.* = self.used;
        var p = self.params;
        p.lanes = lanes;
        var out: Pass = .{ .ns = 0, .clock = 0, .dispatches = 0 };
        var reference = try self.clock.start(self.dev);
        for (1..200) |n| {
            counters.suspended = 0;
            var commands = try self.dev.begin();
            commands.dispatch(self.exec, self.table, std.mem.asBytes(&p), lanes);
            commands.commit();
            if (n == 1) out.clock = (try reference.wait()).gpu_ns;
            out.ns += (try commands.wait()).gpu_ns;
            out.dispatches = @intCast(n);
            if (counters.next >= p.group_count and counters.suspended == 0) return out;
            p.flags |= abi.pf_resume;
        }
        return error.NeverFinished;
    }

    /// The fastest pass at full clock among at least `reps` passes and `busy_ms` of GPU time.
    pub fn best(self: *Bench, lanes: u32, reps: u32) !Pass {
        const busy_ms = 40;
        try self.clock.ramp(self.dev);
        var samples: [400]clock.Sample = undefined;
        var busy: u64 = 0;
        var count: usize = 0;
        var last: Pass = undefined;
        while (count < samples.len and (count < reps or busy < busy_ms * std.time.ns_per_ms)) : (count += 1) {
            last = try self.run(lanes);
            busy += last.ns + last.clock;
            samples[count] = .{ .ns = last.ns, .clock = last.clock };
        }
        const top = clock.fastest(samples[0..count]);
        return .{ .ns = top.ns, .clock = top.clock, .dispatches = last.dispatches };
    }

    pub fn results(self: *const Bench) []const abi.Receipt {
        return self.receipts.slice(abi.Receipt)[0..self.params.tx_count];
    }
};

/// Totals over the receipts.
pub const Sums = struct {
    steps: u64 = 0,
    gas: u64 = 0,

    pub fn of(receipts: []const abi.Receipt) Sums {
        var out: Sums = .{};
        for (receipts) |r| {
            out.steps += r.steps;
            out.gas += r.gas_used;
        }
        return out;
    }
};

/// Allocates the lane scratch: the kernel `exec_sizes` says how many words a lane needs.
fn scratch(pool: *Pool, lib: gpu.device.Library, table: gpu.device.Buffer, p: abi.Params, lanes: u32) !void {
    var sizes = try pool.dev.pipeline(lib, "exec_sizes", &.{ p.fork, 0 });
    defer sizes.deinit();
    const words = try pool.add(64);
    const g = &table.slice(abi.Gpu)[0];
    g.spare[0] = words.address;
    var commands = try pool.dev.begin();
    commands.dispatch(sizes, table, std.mem.asBytes(&p), 1);
    commands.commit();
    _ = try commands.wait();
    const slots = [_]*u64{
        &g.lane_stack,  &g.lane_mem,  &g.lane_overlay, &g.lane_journal,
        &g.lane_frames, &g.lane_logs, &g.lane_code,    &g.lane_save,
    };
    for (slots, words.slice(u32)[0..8]) |slot, n| slot.* = (try pool.add(@as(usize, n) * lanes * 4)).address;
}
