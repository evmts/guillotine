//! Kernels of the engine and the structures they share with the host besides abi.h.
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const device = @import("device.zig");

/// Text of abi.h for programs that compile kernels at run time.
pub const abi_source = @embedFile("shaders/abi.h");

/// `Settle` in shaders/settle.metal: buffer(1) of every settle kernel.
pub const Settle = extern struct {
    seed: u32 = 0,
    acct_mask: u32 = 0,
    slot_mask: u32 = 0,
    acct_cap: u32 = 0,
    slot_cap: u32 = 0,
    /// Epoch << abi.cell_shift.
    epoch: u32 = 0,
    access_cap: u32 = 0,
    log_cap: u32 = 0,
    out_cap: u32 = 0,
    code_cap: u32 = 0,
    code_bytes_cap: u32 = 0,
    jump_words_cap: u32 = 0,
    pair_cap: u32 = 0,
    flags: u32 = 0,
    tx_first: u32 = 0,
    tx_count: u32 = 0,
    group_count: u32 = 0,
    next_groups: u32 = 0,
    width: u32 = settle_width,
    base_fee: [4]u32 = @splat(0),
    fork: u32 = 2,
    coinbase: abi.Addr = .{},
};
/// Some groups are dead: the kernels look at the live words.
pub const stale: u32 = 1;
/// Detect conflicts but do not commit.
pub const hold: u32 = 2;
/// The commit leaves the old values in the records.
pub const undo: u32 = 4;
/// Coinbase access is allowed.
pub const serial: u32 = 8;

/// `Control` in shaders/settle.metal, spare[2].
pub const Control = extern struct {
    exec: [3]u32 = .{ 0, 1, 1 },
    stalled: u32 = 0,
    records: [3]u32 = .{ 0, 1, 1 },
    total: u32 = 0,
    fresh: [3]u32 = .{ 0, 1, 1 },
    run: u32 = 0,
    commit: [3]u32 = .{ 0, 1, 1 },
    overflow: u32 = 0,
    accts: u32 = 0,
    slots: u32 = 0,
    fresh_accts: u32 = 0,
    fresh_slots: u32 = 0,
    /// 1 when the batch before this one was not committed, so this one did not run.
    broken: u32 = 0,
    first_groups: u32 = 0,
    /// GPU address of the counters of the batch before this one.
    previous: u64 = 0,
    payees_used: u32 = 0,
    xfer_fallback: u32 = 0,
    in_stalled: u32 = 0,
    fresh_count: u32 = 0,
    fresh_ids: u64 = 0,
    block_gas: [2]u32 = @splat(0),
};

/// `Payee` in shaders/settle.metal. The table follows `Control` in the same buffer and starts every
/// launch with zeros.
pub const Payee = extern struct { account: u32 = 0, sum: u32 = 0, over: u32 = 0, last: u32 = 0 };
pub const payees: u32 = 512;
pub const control_bytes: usize = @sizeOf(Control) + payees * @sizeOf(Payee);

/// `FeePart` in shaders/settle.metal, spare[3], one per 256-tx chunk.
pub const FeePart = extern struct {
    fee: [5]u64 = @splat(0),
    gas: u64 = 0,
    steps: u64 = 0,
    logs: u32 = 0,
    topics: u32 = 0,
    bytes: u32 = 0,
    corrupt: u32 = 0,
    executed: u32 = 0,
    reserved: u32 = 0,
};
pub const max_parts: u32 = 4096;
pub const fee_chunk: u32 = 256;

/// Bits of `abi.Counters.fault`.
pub const fault_probe: u32 = 1;
pub const fault_full: u32 = 2;
pub const fault_record: u32 = 4;

/// Threads per threadgroup of the kernels that visit the records.
pub const settle_width: u32 = 256;

comptime {
    if (@sizeOf(Settle) != 116 or @offsetOf(Settle, "coinbase") != 96) @compileError("Settle ABI mismatch");
    std.debug.assert(@sizeOf(Control) == 128);
    std.debug.assert(@sizeOf(FeePart) == 80);
}

/// The settle and native-transfer fast-path pipelines.
pub const Settlers = struct {
    chain: device.Pipeline,
    turn: device.Pipeline,
    claim: device.Pipeline,
    mark: device.Pipeline,
    check: device.Pipeline,
    commit: device.Pipeline,
    xfer_prepare: device.Pipeline,
    xfer_commit: device.Pipeline,

    const wide = [_][]const u8{
        "claim",  "mark",         "check",
        "commit", "xfer_prepare", "xfer_commit",
    };

    pub fn init(dev: *device.Device, library: device.Library) !Settlers {
        var self: Settlers = undefined;
        const names = comptime std.meta.fieldNames(Settlers);
        var made: usize = 0;
        errdefer inline for (names, 0..) |name, i| {
            if (i < made) @field(self, name).deinit();
        };
        inline for (names) |name| {
            var pipeline = try dev.pipeline(library, name ++ "", &.{});
            pipeline.group = device.default_group;
            for (wide) |w| {
                if (std.mem.eql(u8, w, name)) pipeline.group = settle_width;
            }
            @field(self, name) = pipeline;
            made += 1;
        }
        return self;
    }

    pub fn deinit(self: *Settlers) void {
        inline for (comptime std.meta.fieldNames(Settlers)) |name| @field(self, name).deinit();
        self.* = undefined;
    }
};

/// The execution pipelines of the interpreter. The variant with the large precompiles takes long to
/// build, so it is built when a transaction needs it for the first time.
pub const Executors = struct {
    dev: device.Device,
    library: device.Library,
    fork: types.Fork,
    light: device.Pipeline,
    heavy: ?device.Pipeline = null,
    sizes: device.Pipeline,

    pub fn init(dev: device.Device, library: device.Library, fork: types.Fork) !Executors {
        var handle = dev;
        const constants = [_]u32{ @backingInt(fork), 0 };
        var light = try handle.pipeline(library, "exec", &constants);
        errdefer light.deinit();
        const sizes = try handle.pipeline(library, "exec_sizes", &constants);
        return .{ .dev = dev, .library = library, .fork = fork, .light = light, .sizes = sizes };
    }

    pub fn deinit(self: *Executors) void {
        self.light.deinit();
        self.sizes.deinit();
        if (self.heavy) |*heavy| heavy.deinit();
        self.* = undefined;
    }

    pub fn get(self: *Executors, heavy: bool) !device.Pipeline {
        if (!heavy) return self.light;
        if (self.heavy) |pipeline| return pipeline;
        const pipeline = try self.dev.pipeline(self.library, "exec", &.{ @backingInt(self.fork), 1 });
        self.heavy = pipeline;
        return pipeline;
    }
};
