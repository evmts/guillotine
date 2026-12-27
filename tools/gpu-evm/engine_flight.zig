//! Buffers of one batch: input, schedule, results and the working words of the settle kernels. An
//! engine keeps one flight per batch in progress, so the next batch can be prepared and queued
//! while the device runs the last one.
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const device = @import("device.zig");
const batch = @import("batch.zig");
const state = @import("state.zig");
const mem = @import("engine_mem.zig");
const lanes = @import("engine_lanes.zig");
const kernels = @import("engine_kernels.zig");
const schedule = @import("schedule.zig");

/// Group ids have 20 bits in a settle cell.
pub const max_groups: u32 = abi.cell_mask;
/// Record numbers + 1 have 24 bits in an index entry.
pub const max_access: u32 = abi.ix_id_mask - 1;

pub const Options = struct {
    max_txs: u32,
    /// Calldata bytes without padding.
    data_bytes: u32,
};

/// Arena sizes: records, words, words.
pub const Caps = struct { access: u32, logs: u32, out: u32 };

/// What `execute` reports about a committed batch.
pub const Stats = struct {
    /// Execution rounds, all parts of the batch together.
    rounds: u32 = 0,
    /// Groups of the schedule that was committed.
    groups: u32 = 0,
    /// Conflicting records of all rounds.
    conflicts: u32 = 0,
    /// Some transactions ran one after the other because they observe the coinbase account.
    serial: bool = false,
    /// Transactions per tier.
    interpreted: u32 = 0,
    compiled: u32 = 0,
    /// Subset of the interpreter tier committed by the native transfer kernels.
    native_transfers: u32 = 0,
    gas: u64 = 0,
    /// Opcodes of the final receipts.
    steps: u64 = 0,
    /// Device time, summed over command buffers.
    gpu_ns: u64 = 0,
    /// From the call that submitted the batch to the result.
    wall_ns: u64 = 0,
    /// Bytes the host wrote for the device and bytes the device wrote for the host.
    bytes_in: u64 = 0,
    bytes_out: u64 = 0,
    /// Host time: grouping and regrouping, waiting for the device, everything after the last wait.
    group_ns: u64 = 0,
    wait_ns: u64 = 0,
    settle_ns: u64 = 0,
    /// Device time of the execution kernels. 0 unless `Options.profile` is set.
    exec_ns: u64 = 0,
    /// Groups that ran again in a larger lane class or another kernel.
    retries: u32 = 0,
    /// Largest lane class in use.
    lane_class: u32 = 0,
    /// Parts that were committed one after the other.
    parts: u32 = 0,
    /// Command buffers.
    launches: u32 = 0,
    /// Names the batch, see `Engine.receipts`.
    flight: u32 = 0,
    serial_number: u64 = 0,
};

pub const Mode = enum {
    parallel,
    /// One group in block order.
    single,
    /// One group in block order that also sees the fees of the coinbase account.
    serial,
};

/// Consecutive transactions that commit together.
pub const Part = struct { range: schedule.Range, mode: Mode = .parallel };

/// The part that runs now.
pub const Progress = struct {
    part: Part = .{ .range = .{ .first = 0, .count = 0 } },
    /// Runs of the current round.
    plan: schedule.Plan = .{},
    /// First run that has not finished.
    at: u32 = 0,
    /// That run stopped halfway.
    resumed: bool = false,
    /// Only the settle kernels have to run again.
    settle_only: bool = false,
    /// Eligible round-1 parallel batch running on the GPU native-transfer fast path.
    xfer: bool = false,
    round: u32 = 0,
    groups_used: u32 = 0,
    order_used: u32 = 0,
    /// First group of the current round.
    fresh: u32 = 0,
    /// Groups that count.
    live: u32 = 0,
    repairs: u32 = 0,
};

pub const Phase = enum { free, encoded, queued, finished };

/// Sums of the fee parts written during commit.
pub const Sum = struct { fee: u256 = 0, gas: u64 = 0, steps: u64 = 0 };

pub const Flight = struct {
    dev: device.Device,
    max_txs: u32,
    caps: Caps,
    // Input
    txs: device.Buffer,
    data: device.Buffer,
    aux: device.Buffer,
    hashes: device.Buffer,
    // Schedule
    groups: device.Buffer,
    order: device.Buffer,
    live: device.Buffer,
    // Results
    receipts: device.Buffer,
    access: device.Buffer,
    logs: device.Buffer,
    out: device.Buffer,
    counters: device.Buffer,
    // Settle
    pairs: device.Buffer,
    fresh: device.Buffer,
    control: device.Buffer,
    parts: device.Buffer,
    /// One address table per lane class and one without scratch for the settle kernels.
    tables: [lanes.count + 1]device.Buffer,
    // The batch
    phase: Phase = .free,
    number: u64 = 0,
    input: batch.Encoded = .{},
    params: abi.Params = .{},
    coinbase: types.Address = @splat(0),
    /// A refusal that is known before anything runs.
    reject: ?batch.Reject = null,
    commands: ?Launched = null,
    progress: Progress = .{},
    /// Where the next part starts in the log and output arenas.
    log_at: u32 = 0,
    out_at: u32 = 0,
    /// Fees of the last part that the coinbase account has not received yet.
    due: u256 = 0,
    /// True until `hashes` has been explicitly cleared or after non-empty block hashes were written.
    hashes_dirty: bool = true,
    /// True until the `Payee` table behind `Control` has been explicitly cleared on this flight.
    payees_dirty: bool = true,
    /// Prefix of `groups`/`order` currently holding identity singletons `{i, 1}` / `i`.
    identity_len: u32 = 0,
    /// Bumped whenever any flight buffer is reallocated.
    layout_gen: u64 = 1,
    bound_gen: [lanes.count + 1]BoundGen = @splat(.{}),
    started: u64 = 0,
    stats: Stats = .{},

    const BoundGen = struct {
        accts_addr: u64 = 0,
        world: u64 = 0,
        code: u64 = 0,
        flight: u64 = 0,
        scratch: u64 = 0,
    };

    /// Command buffers of one launch. `exec` is separate only for a profile.
    pub const Launched = struct { exec: ?device.Commands = null, main: device.Commands };

    const buffer_names = [_][]const u8{
        "txs",      "data",   "aux",  "hashes", "groups",   "order", "live",
        "receipts", "access", "logs", "out",    "counters", "pairs", "fresh",
        "control",  "parts",
    };

    pub fn init(dev: device.Device, options: Options) !Flight {
        const n: usize = options.max_txs;
        const caps: Caps = .{
            .access = @intCast(@min(@max(6 * n, 4096), max_access)),
            .logs = @intCast(@max(24 * n, 16 << 10)),
            .out = @intCast(@max(8 * n, 16 << 10)),
        };
        // The type matters: @min with a constant returns the smallest integer that holds the constant.
        const groups: usize = @min(4 * n + 1024, max_groups);
        const sizes = [buffer_names.len]usize{
            n * @sizeOf(abi.Tx),
            batch.data_start + options.data_bytes + n * (batch.pad + 4) + batch.pad,
            4 * @max(n / 4, 4096),
            256 * @sizeOf(abi.U256),
            groups * @sizeOf(abi.Group),
            4 * (8 * n + 1024),
            4 * (groups + 1),
            n * @sizeOf(abi.Receipt),
            @as(usize, caps.access) * @sizeOf(abi.Access),
            4 * @as(usize, caps.logs),
            4 * @as(usize, caps.out),
            @sizeOf(abi.Counters),
            8 * @as(usize, caps.access),
            8 * @as(usize, caps.access),
            kernels.control_bytes,
            kernels.max_parts * @sizeOf(kernels.FeePart),
        };
        var self: Flight = .{
            .dev = dev,
            .max_txs = options.max_txs,
            .caps = caps,
            .txs = undefined,
            .data = undefined,
            .aux = undefined,
            .hashes = undefined,
            .groups = undefined,
            .order = undefined,
            .live = undefined,
            .receipts = undefined,
            .access = undefined,
            .logs = undefined,
            .out = undefined,
            .counters = undefined,
            .pairs = undefined,
            .fresh = undefined,
            .control = undefined,
            .parts = undefined,
            .tables = undefined,
        };
        var made: usize = 0;
        errdefer inline for (buffer_names, 0..) |name, i| {
            if (i < made) @field(self, name).deinit();
        };
        inline for (buffer_names, sizes) |name, size| {
            @field(self, name) = try self.dev.buffer(size);
            made += 1;
        }
        var tables: usize = 0;
        errdefer for (self.tables[0..tables]) |*table| table.deinit();
        for (&self.tables) |*table| {
            table.* = try self.dev.buffer(@sizeOf(abi.Gpu));
            tables += 1;
        }
        return self;
    }

    pub fn deinit(self: *Flight) void {
        inline for (buffer_names) |name| @field(self, name).deinit();
        for (&self.tables) |*table| table.deinit();
        self.* = undefined;
    }

    pub fn arrays(self: *const Flight) batch.Arrays {
        return .{
            .txs = self.txs.slice(abi.Tx),
            // The zero bytes behind the last payload stay inside the buffer.
            .data = self.data.ptr[0 .. self.data.len - batch.pad],
            .aux = self.aux.slice(u32),
        };
    }

    pub fn count(self: *const Flight) *abi.Counters {
        return &self.counters.slice(abi.Counters)[0];
    }

    pub fn ctl(self: *const Flight) *kernels.Control {
        return &self.control.slice(kernels.Control)[0];
    }

    /// Makes room for more input.
    pub fn reserveInput(self: *Flight, data: u64, aux: u64) !void {
        const bytes = data + batch.pad;
        if (bytes > std.math.maxInt(u32) or aux > std.math.maxInt(u32) / 4) return error.InputTooLarge;
        if (bytes > self.data.len) {
            try mem.resize(&self.dev, &self.data, 0, @intCast(bytes + bytes / 4));
            self.layout_gen += 1;
        }
        if (aux * 4 > self.aux.len) {
            try mem.resize(&self.dev, &self.aux, 0, @intCast((aux + aux / 4) * 4));
            self.layout_gen += 1;
        }
    }

    /// Grows the arenas that the counters say were too small. The contents are lost.
    /// Returns false when an arena cannot grow any more.
    pub fn reserveOutput(self: *Flight) !bool {
        const used = self.count();
        const access = grown(self.caps.access, used.access, max_access) orelse return false;
        const logs = grown(self.caps.logs, used.log, 1 << 29) orelse return false;
        const out = grown(self.caps.out, used.out, 1 << 29) orelse return false;
        if (access != self.caps.access) {
            try mem.resize(&self.dev, &self.access, 0, @as(usize, access) * @sizeOf(abi.Access));
            // Invalidate bindings now. A later allocation can fail before reload.
            self.layout_gen += 1;
            try mem.resize(&self.dev, &self.pairs, 0, @as(usize, access) * 8);
            try mem.resize(&self.dev, &self.fresh, 0, @as(usize, access) * 8);
            self.caps.access = access;
        }
        if (logs != self.caps.logs) {
            try mem.resize(&self.dev, &self.logs, @as(usize, self.caps.logs) * 4, @as(usize, logs) * 4);
            self.caps.logs = logs;
            self.layout_gen += 1;
        }
        if (out != self.caps.out) {
            try mem.resize(&self.dev, &self.out, @as(usize, self.caps.out) * 4, @as(usize, out) * 4);
            self.caps.out = out;
            self.layout_gen += 1;
        }
        return true;
    }

    fn grown(cap: u32, used: u32, limit: u32) ?u32 {
        if (used <= cap) return cap;
        if (cap >= limit) return null;
        const want = @max(@as(u64, cap) * 2, @as(u64, used) + used / 4);
        return @intCast(@min(want, limit));
    }

    /// Writes the address table of a lane class when any buffer address may have changed.
    /// The table `lanes.count` has no scratch.
    pub fn bind(self: *Flight, world: *const state.State, class: u32, scratch: ?*const lanes.Scratch) void {
        const want: BoundGen = .{
            .accts_addr = world.accts.records.address,
            .world = world.layout_gen,
            .code = world.code.layout_gen,
            .flight = self.layout_gen,
            .scratch = if (scratch) |s| s.buffers[0].address else 0,
        };
        if (std.meta.eql(self.bound_gen[class], want)) return;
        var table: abi.Gpu = .{
            .txs = self.txs.address,
            .data = self.data.address,
            .aux = self.aux.address,
            .groups = self.groups.address,
            .order = self.order.address,
            .blockhashes = self.hashes.address,
            .receipts = self.receipts.address,
            .access = self.access.address,
            .logs = self.logs.address,
            .out = self.out.address,
            .counters = self.counters.address,
            .spare = .{ self.live.address, self.pairs.address, self.control.address, self.parts.address },
        };
        world.bind(&table);
        if (scratch) |s| s.bind(&table);
        self.tables[class].slice(abi.Gpu)[0] = table;
        self.bound_gen[class] = want;
    }

    /// Zeroes the counters for a new part. The arenas start after the parts before it.
    pub fn clearCounters(self: *const Flight) void {
        self.count().* = .{ .log = self.log_at, .out = self.out_at };
    }

    /// Takes the sizes of the state tables from the host.
    pub fn syncTables(self: *const Flight, world: *const state.State) void {
        const n = self.count();
        n.accts = world.accts.count;
        n.slots = world.slots.count;
    }

    /// Takes the sizes of the code tables from the host. Within a part the counters of the last round
    /// stay, because groups that are kept have installed code.
    pub fn syncCode(self: *const Flight, world: *const state.State) void {
        const n = self.count();
        n.codes = world.code.used.codes;
        n.code_bytes = world.code.used.bytes;
        n.jump_words = world.code.used.words;
    }

    /// Contiguous 256-tx chunks of `FeePart` written by `commit` and `xfer_commit`.
    pub fn feeChunks(txs: u32) u32 {
        return (txs + kernels.fee_chunk - 1) / kernels.fee_chunk;
    }

    pub fn feeThreads(txs: u32) u32 {
        return feeChunks(txs);
    }

    /// Adds the fee parts of the current part.
    pub fn sum(self: *const Flight) error{BalanceOverflow}!Sum {
        var limbs: [5]u128 = @splat(0);
        var out: Sum = .{};
        for (self.parts.slice(kernels.FeePart)[0..feeChunks(self.progress.part.range.count)]) |part| {
            for (&limbs, part.fee) |*limb, value| limb.* += value;
            out.gas += part.gas;
            out.steps += part.steps;
        }
        for (limbs, 0..) |limb, i| {
            const shifted = @as(u256, limb) << @intCast(32 * i);
            out.fee = std.math.add(u256, out.fee, shifted) catch return error.BalanceOverflow;
        }
        return out;
    }

    /// The live words, one per group id.
    pub fn liveWords(self: *const Flight) []u32 {
        return self.live.slice(u32);
    }

    /// Stores the hashes of the last blocks at (number % 256), zero where none is known.
    pub fn setHashes(self: *Flight, block: types.Block) void {
        if (block.hashes.len == 0 and !self.hashes_dirty) return;
        const table = self.hashes.slice(abi.U256)[0..256];
        if (self.hashes_dirty) @memset(table, .{});
        self.hashes_dirty = block.hashes.len != 0;
        for (block.hashes, 1..) |hash, back| {
            if (back > 256 or back > block.number) return;
            table[@intCast((block.number - back) % 256)] = .from(std.mem.readInt(u256, &hash, .big));
        }
    }
};

/// The parameters that stay the same for all dispatches of a batch.
pub fn blockParams(block: types.Block, fork: types.Fork, tx_count: u32) abi.Params {
    return .{
        .coinbase = .from(block.coinbase),
        .fork = @backingInt(fork),
        .number = @bitCast(block.number),
        .timestamp = @bitCast(block.timestamp),
        .block_gas = @bitCast(block.gas_limit),
        .chain_id = @bitCast(block.chain_id),
        .base_fee = @bitCast(block.base_fee),
        .blob_fee = @bitCast(block.blob_base_fee),
        .prevrandao = .from(block.prevrandao),
        .tx_count = tx_count,
    };
}
