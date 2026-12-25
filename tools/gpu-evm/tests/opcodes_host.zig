//! A small host for the kernel `exec`. It runs groups of transactions without the settle passes and
//! applies the Access records of a group itself, so the interpreter and the transaction code can be
//! judged without the engine.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const types = gpu.types;
const Buffer = gpu.device.Buffer;

/// Lane class of a run.
pub const Caps = struct {
    lanes: u32 = 64,
    stack: u32 = 1100,
    memory: u32 = 1 << 16,
    accounts: u32 = 32,
    slots: u32 = 64,
    journal: u32 = 512,
    frames: u32 = 16,
    logs: u32 = 1 << 12,
    code: u32 = 1 << 17,
    /// Work units per lane and dispatch.
    budget: u32 = 1 << 20,
    flags: u32 = abi.pf_suspend,

    /// The next class of the ladder, null after the largest one.
    pub fn larger(self: Caps) ?Caps {
        if (self.frames >= 1030) return null;
        var next = self;
        next.lanes = 32;
        next.stack = @min(self.stack * 8, 1 << 16);
        next.memory = @min(self.memory * 8, 1 << 22);
        next.accounts = @min(self.accounts * 8, 1 << 12);
        next.slots = @min(self.slots * 8, 1 << 13);
        next.journal = @min(self.journal * 8, 1 << 16);
        next.frames = @min(self.frames * 9, 1030);
        next.logs = @min(self.logs * 8, 1 << 18);
        next.code = @min(self.code * 4, 1 << 21);
        return next;
    }
};

/// Transactions and how many of them each group takes, in order.
pub const Job = struct {
    txs: []const types.Transaction,
    groups: []const u32,
    block: types.Block,
};

const Slot = enum {
    txs,
    data,
    aux,
    groups,
    order,
    receipts,
    access,
    logs,
    out,
    counters,
    hashes,
    table,
    sizes,
    lane_stack,
    lane_mem,
    lane_overlay,
    lane_journal,
    lane_frames,
    lane_logs,
    lane_code,
    lane_save,
};
const arena_words: u32 = 1 << 20;

pub const Host = struct {
    allocator: std.mem.Allocator,
    dev: gpu.device.Device,
    lib: gpu.device.Library,
    exec: gpu.device.Pipeline,
    sizes: gpu.device.Pipeline,
    fork: types.Fork,
    state: gpu.state.State,
    buffers: std.EnumArray(Slot, ?Buffer) = .initFill(null),
    /// Of the last run.
    counters: abi.Counters = .{},
    dispatches: u32 = 0,
    gpu_ns: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, metallib: []const u8, fork: types.Fork, heavy: u32) !Host {
        var dev = try gpu.device.Device.init(allocator);
        errdefer dev.deinit();
        var lib = try dev.library(metallib);
        errdefer lib.deinit();
        const constants = [_]u32{ @backingInt(fork), heavy };
        var exec = dev.pipeline(lib, "exec", &constants) catch |err| {
            std.debug.print("{s}\n", .{dev.diagnostics()});
            return err;
        };
        errdefer exec.deinit();
        var sizes = try dev.pipeline(lib, "exec_sizes", &constants);
        errdefer sizes.deinit();
        const state = try gpu.state.State.init(allocator, dev, .{});
        return .{
            .allocator = allocator,
            .dev = dev,
            .lib = lib,
            .exec = exec,
            .sizes = sizes,
            .fork = fork,
            .state = state,
        };
    }

    pub fn deinit(self: *Host) void {
        for (&self.buffers.values) |*entry| if (entry.*) |*b| b.deinit();
        self.state.deinit();
        self.sizes.deinit();
        self.exec.deinit();
        self.lib.deinit();
        self.dev.deinit();
        self.* = undefined;
    }

    /// A buffer that lives until a run needs a larger one. Its old content stays.
    fn need(self: *Host, slot: Slot, bytes: usize) !Buffer {
        const entry = self.buffers.getPtr(slot);
        if (entry.*) |*old| {
            if (old.len >= bytes) return old.*;
            old.deinit();
            entry.* = null;
        }
        const b = try self.dev.buffer(bytes + bytes / 2 + 4096);
        entry.* = b;
        return b;
    }

    /// Runs all groups. The state does not change, see `apply`.
    pub fn run(self: *Host, job: Job, caps: Caps) !void {
        const n = job.txs.len;
        const table = try self.need(.table, @sizeOf(abi.Gpu));
        const g = &table.slice(abi.Gpu)[0];
        g.* = .{};
        try self.encode(g, job.txs);
        try self.arrange(g, job.groups, n);
        const receipts = try self.need(.receipts, n * @sizeOf(abi.Receipt));
        @memset(receipts.slice(abi.Receipt)[0..n], .{});
        g.receipts = receipts.address;
        const records = job.groups.len * (caps.accounts + caps.slots);
        g.access = (try self.need(.access, records * @sizeOf(abi.Access))).address;
        g.logs = (try self.need(.logs, arena_words * 4)).address;
        g.out = (try self.need(.out, arena_words * 4)).address;
        g.blockhashes = try self.hashes(job.block);
        self.state.bind(g);
        var params = self.parameters(job, caps);
        params.access_cap = @intCast(records);
        try self.scratch(g, table, params);
        const counters = try self.need(.counters, @sizeOf(abi.Counters));
        g.counters = counters.address;
        const c = &counters.slice(abi.Counters)[0];
        const used = self.state.code.used;
        c.* = .{ .codes = used.codes, .code_bytes = used.bytes, .jump_words = used.words };
        try self.drive(table, &params, c);
        self.counters = c.*;
    }

    fn encode(self: *Host, g: *abi.Gpu, txs: []const types.Transaction) !void {
        var data_len: usize = 64;
        var aux_len: usize = 8;
        for (txs) |tx| {
            data_len += std.mem.alignForward(usize, tx.data.len, 4) + 36;
            for (tx.access_list) |entry| aux_len += 6 + 8 * entry.keys.len;
        }
        const out = try self.need(.txs, txs.len * @sizeOf(abi.Tx));
        const data = try self.need(.data, data_len);
        const aux = try self.need(.aux, aux_len * 4);
        g.txs = out.address;
        g.data = data.address;
        g.aux = aux.address;
        @memset(data.ptr[0..data_len], 0);
        var at: usize = 64;
        var word: usize = 0;
        for (txs, out.slice(abi.Tx)[0..txs.len]) |tx, *to| {
            const first = word;
            for (tx.access_list) |entry| {
                const w = aux.slice(u32)[word..];
                w[0..5].* = abi.Addr.from(entry.address).w;
                w[5] = @intCast(entry.keys.len);
                for (entry.keys, 0..) |key, i| w[6 + 8 * i ..][0..8].* = abi.U256.from(key).l;
                word += 6 + 8 * entry.keys.len;
            }
            to.* = convert(tx);
            to.acl_off = @intCast(first);
            to.acl_words = @intCast(word - first);
            to.data_off = @intCast(at);
            @memcpy(data.ptr[at..][0..tx.data.len], tx.data);
            at += std.mem.alignForward(usize, tx.data.len, 4) + 36;
        }
    }

    fn arrange(self: *Host, g: *abi.Gpu, counts: []const u32, txs: usize) !void {
        const groups = try self.need(.groups, counts.len * @sizeOf(abi.Group));
        const order = try self.need(.order, txs * 4);
        g.groups = groups.address;
        g.order = order.address;
        var first: u32 = 0;
        for (groups.slice(abi.Group)[0..counts.len], counts) |*group, count| {
            group.* = .{ .first = first, .count = count };
            first += count;
        }
        if (first != txs) return error.GroupsDoNotMatch;
        for (order.slice(u32)[0..txs], 0..) |*w, i| w.* = @intCast(i);
    }

    fn hashes(self: *Host, block: types.Block) !u64 {
        const ring = try self.need(.hashes, 256 * 32);
        @memset(ring.slice(abi.U256)[0..256], .{});
        for (block.hashes, 0..) |hash, i| {
            if (i >= 256 or block.number < i + 1) break;
            const at = (block.number - 1 - i) % 256;
            ring.slice(abi.U256)[at] = .from(std.mem.readInt(u256, &hash, .big));
        }
        return ring.address;
    }

    /// Allocates the lane scratch. The kernel says how many words a lane needs.
    fn scratch(self: *Host, g: *abi.Gpu, table: Buffer, params: abi.Params) !void {
        const sizes = try self.need(.sizes, 64);
        g.spare[0] = sizes.address;
        _ = try self.dispatch(self.sizes, table, params, 1);
        const lanes: *[8]u64 = @ptrCast(&g.lane_stack);
        for (lanes, 0..) |*lane, i| {
            const slot: Slot = @fromBackingInt(@intCast(@backingInt(Slot.lane_stack) + i));
            const words: usize = sizes.slice(u32)[i];
            lane.* = (try self.need(slot, words * 4 * params.lanes)).address;
        }
    }

    /// Dispatches until every group has run and no lane is suspended.
    fn drive(self: *Host, table: Buffer, params: *abi.Params, c: *abi.Counters) !void {
        self.dispatches = 0;
        self.gpu_ns = 0;
        for (0..200_000) |_| {
            c.suspended = 0;
            const needed = std.mem.alignForward(u32, params.group_count, 32);
            const threads = @min(params.lanes, needed);
            self.gpu_ns += try self.dispatch(self.exec, table, params.*, threads);
            self.dispatches += 1;
            if (c.suspended == 0 and c.next >= params.group_count) return;
            params.flags &= ~abi.pf_resume;
            if (c.suspended != 0) params.flags |= abi.pf_resume;
        }
        return error.NeverFinished;
    }

    fn dispatch(self: *Host, p: gpu.device.Pipeline, table: Buffer, params: abi.Params, threads: u32) !u64 {
        var commands = try self.dev.begin();
        commands.dispatch(p, table, std.mem.asBytes(&params), threads);
        commands.commit();
        const timing = commands.wait() catch |err| {
            std.debug.print("{s}\n", .{self.dev.diagnostics()});
            return err;
        };
        return timing.gpu_ns;
    }

    fn parameters(self: *Host, job: Job, caps: Caps) abi.Params {
        const block = &job.block;
        var p: abi.Params = .{
            .coinbase = .from(block.coinbase),
            .fork = @backingInt(self.fork),
            .number = @bitCast(block.number),
            .timestamp = @bitCast(block.timestamp),
            .block_gas = @bitCast(block.gas_limit),
            .chain_id = @bitCast(block.chain_id),
            .base_fee = @bitCast(block.base_fee),
            .blob_fee = @bitCast(block.blob_base_fee),
            .prevrandao = .from(block.prevrandao),
            .tx_count = @intCast(job.txs.len),
            .group_count = @intCast(job.groups.len),
            .lanes = caps.lanes,
            .epoch = 1,
            .flags = caps.flags,
            .log_cap = arena_words,
            .out_cap = arena_words,
            .stack_cap = caps.stack,
            .mem_cap = caps.memory,
            .ov_acct_cap = caps.accounts,
            .ov_slot_cap = caps.slots,
            .journal_cap = caps.journal,
            .frame_cap = caps.frames,
            .lane_log_cap = caps.logs,
            .lane_code_cap = caps.code,
            .step_budget = caps.budget,
        };
        self.state.limits(&p);
        return p;
    }

    // -------------------------------------------------------- results of the last run

    /// The receipt of transaction `i` as the kernel wrote it.
    pub fn raw(self: *const Host, i: usize) abi.Receipt {
        return self.buffers.get(.receipts).?.slice(abi.Receipt)[i];
    }

    /// Output bytes of transaction `i`, valid until the next run.
    pub fn output(self: *const Host, i: usize) []const u8 {
        const r = self.raw(i);
        if (r.status == 0 or r.status >= 32) return &.{};
        return self.buffers.get(.out).?.ptr[@as(usize, r.out_off) * 4 ..][0..r.out_len];
    }

    /// The receipt in host types, allocated in `arena`.
    pub fn receipt(self: *const Host, arena: std.mem.Allocator, i: usize, tx: types.Transaction) !types.Receipt {
        const r = self.raw(i);
        const words = self.buffers.get(.logs).?.slice(u32)[if (r.log_count == 0) 0 else r.log_off..];
        return .{
            .status = @fromBackingInt(r.status),
            .gas_used = r.gas_used,
            .gas_refund = r.gas_refund,
            .output = try arena.dupe(u8, self.output(i)),
            .logs = try logsOf(arena, words, r.log_count),
            .created = if (tx.to == null and r.status == 1) r.created.wire() else null,
        };
    }

    /// Applies the Access records of a group to the state, as the settle passes do.
    pub fn apply(self: *Host, group: u32) !void {
        const c = self.counters;
        self.state.code.used = .{ .codes = c.codes, .bytes = c.code_bytes, .words = c.jump_words };
        for (self.buffers.get(.access).?.slice(abi.Access)[0..c.access]) |*rec| {
            if (rec.group != group) continue;
            if (rec.kind & abi.acc_slot != 0) try self.applySlot(rec) else try self.applyAccount(rec);
        }
    }

    fn applySlot(self: *Host, rec: *const abi.Access) !void {
        if (rec.kind & abi.acc_write == 0) return;
        if (self.state.findSlot(rec.addr, rec.key)) |slot| {
            slot.value = rec.value;
        } else {
            _ = try self.state.addSlot(.{ .addr = rec.addr, .key = rec.key, .value = rec.value });
        }
    }

    fn applyAccount(self: *Host, rec: *const abi.Access) !void {
        const summed = abi.acc_add | abi.acc_spend | abi.acc_pay;
        const changes = abi.acc_write | abi.acc_code_write | summed;
        if (rec.kind & changes == 0) return;
        if (self.state.findAccount(rec.addr) == null) _ = try self.state.addAccount(.{ .addr = rec.addr });
        const account = self.state.findAccount(rec.addr) orelse return error.AccountMissing;
        if (rec.kind & (abi.acc_write | abi.acc_spend) != 0) account.nonce = rec.key.l[0..2].*;
        if (rec.kind & abi.acc_write != 0) account.balance = rec.value;
        if (rec.kind & summed != 0) {
            account.balance = .from(account.balance.int() +% rec.value.int());
        }
        if (rec.kind & abi.acc_code_write != 0) account.code = rec.key.l[2];
    }
};

fn wide(value: u256) [4]u32 {
    return @bitCast(@as(u128, @truncate(value)));
}

fn convert(tx: types.Transaction) abi.Tx {
    const flat = tx.kind == .legacy or tx.kind == .access_list;
    return .{
        .from = .from(tx.from),
        .to = if (tx.to) |to| .from(to) else .{},
        .flags = @backingInt(tx.kind) | if (tx.to == null) abi.tx_create else 0,
        .gas_limit = std.math.cast(u32, tx.gas_limit) orelse std.math.maxInt(u32),
        .nonce = @bitCast(tx.nonce),
        .value = .from(tx.value),
        .max_fee = wide(tx.max_fee),
        .tip = wide(if (flat) tx.max_fee else tx.priority_fee),
        .data_len = @intCast(tx.data.len),
    };
}

fn logsOf(arena: std.mem.Allocator, words: []const u32, count: usize) ![]types.Log {
    const out = try arena.alloc(types.Log, count);
    var at: usize = 0;
    for (out) |*log| {
        const head = words[at..][0..abi.log_header];
        const addr: abi.Addr = .{ .w = head[0..5].* };
        at += abi.log_header;
        const topics = try arena.alloc(u256, head[5]);
        for (topics) |*topic| {
            topic.* = @bitCast(words[at..][0..8].*);
            at += 8;
        }
        const data = try arena.dupe(u8, std.mem.sliceAsBytes(words[at..])[0..head[6]]);
        at += (head[6] + 3) / 4;
        log.* = .{ .address = addr.wire(), .topics = topics, .data = data };
    }
    return out;
}
