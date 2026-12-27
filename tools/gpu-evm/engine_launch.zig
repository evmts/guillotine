//! Command buffers of a batch: the execution runs of a round, then the settle kernels that turn their
//! records into a commit or a report.
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const device = @import("device.zig");
const state = @import("state.zig");
const schedule = @import("schedule.zig");
const kernels = @import("engine_kernels.zig");
const lanes = @import("engine_lanes.zig");
const jit = @import("jit.zig");
const Flight = @import("engine_flight.zig").Flight;

const asBytes = std.mem.asBytes;

/// What one launch does.
pub const Order = struct {
    /// Execution runs. None when only the settle kernels have to run again.
    runs: []const schedule.Run,
    /// Transactions whose fees are summed after the commit.
    range: schedule.Range,
    /// `stale`, `hold`, `undo` and `serial` of engine_kernels.zig.
    flags: u32 = 0,
    /// The first run goes on where it stopped.
    resumed: bool = false,
    /// Run on the GPU native-transfer fast path instead of the interpreter + full settle.
    xfer: bool = false,
    /// The batch before this one. It is queued, its result is not known yet.
    after: ?*const Flight = null,
    /// Compiled contract units for runs with `how.unit != 0`.
    units: ?*const jit.Compiler = null,
};

/// Epochs are 1..max_epoch.
pub const max_epoch: u32 = std.math.maxInt(u32) >> abi.cell_shift;
/// The address table of the settle kernels.
const plain: u32 = lanes.count;

pub const Launcher = struct {
    dev: device.Device,
    settlers: kernels.Settlers,
    executors: kernels.Executors,
    lanes: lanes.Lanes,
    /// Put the execution runs into their own command buffer and time them.
    profile: bool,
    /// Epoch of the last launch.
    epoch: u32,

    pub const Options = struct {
        fork: types.Fork,
        classes: [lanes.count]lanes.Class,
        profile: bool = false,
        epoch: u32 = 0,
    };

    pub fn init(dev: device.Device, library: device.Library, options: Options) !Launcher {
        var handle = dev;
        var settlers = try kernels.Settlers.init(&handle, library);
        errdefer settlers.deinit();
        var executors = try kernels.Executors.init(dev, library, options.fork);
        errdefer executors.deinit();
        return .{
            .dev = dev,
            .settlers = settlers,
            .executors = executors,
            .lanes = try .init(dev, executors.sizes, options.classes),
            .profile = options.profile,
            .epoch = @min(options.epoch, max_epoch),
        };
    }

    pub fn deinit(self: *Launcher) void {
        self.lanes.deinit();
        self.executors.deinit();
        self.settlers.deinit();
        self.* = undefined;
    }

    /// True when the next launch starts the epochs again. That needs an idle device.
    pub fn wraps(self: *const Launcher) bool {
        return self.epoch == max_epoch;
    }

    /// Threads that work on a run: one per group until every lane of the class has one.
    fn threadsOf(self: *const Launcher, run: schedule.Run) u32 {
        const most = self.lanes.classes[run.how.class].lanes;
        return if (run.count >= most) most else std.mem.alignForward(u32, run.count, 32);
    }

    /// Queues one round. The counters of the flight say where the arenas and tables continue.
    pub fn launch(self: *Launcher, world: *state.State, flight: *Flight, order: Order) !Flight.Launched {
        return self.launchQuote(world, flight, order, null);
    }

    pub fn launchQuote(
        self: *Launcher,
        world: *state.State,
        flight: *Flight,
        order: Order,
        quote: anytype,
    ) !Flight.Launched {
        std.debug.assert(order.runs.len <= schedule.max_runs);
        if (self.wraps()) {
            if (order.after != null) return error.EpochsUsedUp;
            world.clearCells();
            self.epoch = 0;
        }
        self.epoch += 1;
        var pipelines: [schedule.max_runs]device.Pipeline = undefined;
        if (!order.xfer) {
            for (order.runs, pipelines[0..order.runs.len]) |run, *pipeline| {
                pipeline.* = if (run.how.unit != 0) blk: {
                    const units = order.units orelse return error.MissingUnit;
                    const unit = units.find(run.how.unit) orelse return error.MissingUnit;
                    break :blk unit.pipeline orelse return error.MissingUnit;
                } else try self.executors.get(run.how.heavy);
                flight.bind(world, run.how.class, try self.lanes.get(run.how.class));
            }
        }
        if (order.xfer or order.runs.len == 0) flight.bind(world, plain, null);
        // Zero the 8 KiB Payee table on first use of the flight or whenever a previous launch touched Payee.
        if (!flight.payees_dirty and flight.ctl().payees_used != 0) flight.payees_dirty = true;
        if (!order.xfer and flight.payees_dirty) {
            @memset(flight.control.ptr[@sizeOf(kernels.Control)..flight.control.len], 0);
            flight.payees_dirty = false;
        }
        const first_groups: u32 = if (order.xfer)
            Flight.feeChunks(order.range.count)
        else if (order.runs.len == 0)
            0
        else
            self.threadsOf(order.runs[0]) / 32;
        flight.ctl().* = .{
            .accts = world.accts.count,
            .slots = world.slots.count,
            .first_groups = first_groups,
            .previous = if (order.after) |before| before.counters.address else 0,
            .fresh_ids = flight.fresh.address,
            .block_gas = flight.params.block_gas,
        };
        var settle = self.settings(world, flight, order);
        // Lifetime proof: Engine waits for every queued command buffer (`settleAll`/`wait`) before
        // releasing or resizing any flight, lane scratch, world table, pipeline, or device object.
        var out: Flight.Launched = .{ .main = try self.dev.beginUnretained() };
        if (order.xfer) {
            try self.launchXfer(&out, flight, order, &settle);
            out.main.commit();
            return out;
        }
        self.execute(&out.main, world, flight, order, pipelines[0..order.runs.len], &settle);
        if (self.profile) {
            const next = self.dev.beginUnretained() catch |err| {
                out.main.commit();
                _ = try out.main.wait();
                return err;
            };
            out.main.commit();
            out = .{ .exec = out.main, .main = next };
        }
        self.conclude(&out.main, flight, order, &settle);
        if (comptime @TypeOf(quote) != @TypeOf(null)) {
            const request: *@import("mev_reduce.zig").Request = quote;
            request.append(&out.main, flight, order, self.profile);
        }
        out.main.commit();
        return out;
    }

    fn launchXfer(
        self: *Launcher,
        out: *Flight.Launched,
        flight: *const Flight,
        order: Order,
        settle: *const kernels.Settle,
    ) !void {
        const table = flight.tables[plain];
        const params = asBytes(settle);
        const s = &self.settlers;
        const n_aligned = std.mem.alignForward(u32, order.range.count, kernels.settle_width);
        if (order.after != null) {
            out.main.dispatch(s.chain, table, params, 1);
            out.main.dispatchIndirect(s.xfer_prepare, table, params, flight.control, 0);
        } else {
            out.main.dispatch(s.xfer_prepare, table, params, n_aligned);
        }
        if (self.profile) {
            const next = self.dev.beginUnretained() catch |err| {
                out.main.commit();
                _ = try out.main.wait();
                return err;
            };
            out.main.commit();
            out.* = .{ .exec = out.main, .main = next };
        }
        if (order.after != null) {
            out.main.dispatchIndirect(s.xfer_commit, table, params, flight.control, 0);
        } else {
            out.main.dispatch(s.xfer_commit, table, params, n_aligned);
        }
    }

    fn settings(self: *const Launcher, world: *const state.State, flight: *const Flight, order: Order) kernels.Settle {
        return .{
            .seed = world.seed,
            .acct_mask = world.accts.mask,
            .slot_mask = world.slots.mask,
            .acct_cap = world.accts.cap,
            .slot_cap = world.slots.cap,
            .epoch = self.epoch << abi.cell_shift,
            .access_cap = flight.caps.access,
            .log_cap = flight.caps.logs,
            .out_cap = flight.caps.out,
            .code_cap = world.code.caps.codes,
            .code_bytes_cap = world.code.caps.bytes,
            .jump_words_cap = world.code.caps.words,
            .pair_cap = flight.caps.access,
            .flags = order.flags,
            .tx_first = order.range.first,
            .tx_count = order.range.count,
            .base_fee = flight.params.base_fee,
            .fork = @backingInt(self.executors.fork),
            .coinbase = flight.params.coinbase,
        };
    }

    /// The execution runs. Each one starts only when the run before it has finished its groups.
    fn execute(
        self: *const Launcher,
        commands: *device.Commands,
        world: *const state.State,
        flight: *const Flight,
        order: Order,
        pipelines: []const device.Pipeline,
        settle: *kernels.Settle,
    ) void {
        if (order.after != null) {
            const first = if (order.runs.len == 0) plain else order.runs[0].how.class;
            commands.dispatch(self.settlers.chain, flight.tables[first], asBytes(settle), 1);
        }
        var params = flight.params;
        world.limits(&params);
        params.epoch = self.epoch;
        params.access_cap = flight.caps.access;
        params.log_cap = flight.caps.logs;
        params.out_cap = flight.caps.out;
        const serial: u32 = if (order.flags & kernels.serial != 0) abi.pf_serial else 0;
        for (order.runs, pipelines, 0..) |run, pipeline, i| {
            lanes.limits(self.lanes.classes[run.how.class], &params);
            params.group_base = run.first;
            params.group_count = run.count;
            params.flags = abi.pf_suspend | serial;
            if (i == 0 and order.resumed) params.flags |= abi.pf_resume;
            const scratch = flight.tables[run.how.class];
            if (i == 0 and order.after == null) {
                commands.dispatch(pipeline, scratch, asBytes(&params), self.threadsOf(run));
            } else {
                commands.dispatchIndirect(pipeline, scratch, asBytes(&params), flight.control, 0);
            }
            settle.group_count = run.count;
            if (i + 1 == order.runs.len) break;
            settle.next_groups = self.threadsOf(order.runs[i + 1]) / 32;
            commands.dispatch(self.settlers.turn, scratch, asBytes(settle), 1);
        }
    }

    fn conclude(
        self: *const Launcher,
        commands: *device.Commands,
        flight: *const Flight,
        order: Order,
        settle: *const kernels.Settle,
    ) void {
        // Only lane scratch differs across tables. Settle never reads it,
        // so leave the last execution table bound through all four kernels.
        const last = if (order.runs.len == 0) plain else order.runs[order.runs.len - 1].how.class;
        const table = flight.tables[last];
        const params = asBytes(settle);
        const s = &self.settlers;
        const records = @offsetOf(kernels.Control, "records");
        const fresh = @offsetOf(kernels.Control, "fresh");
        const claim_threads = std.math.clamp(
            std.mem.alignForward(u32, @max(order.range.count *| 4, 2048), kernels.settle_width),
            kernels.settle_width,
            32768,
        );
        commands.dispatch(s.claim, table, params, claim_threads);
        commands.dispatchIndirect(s.mark, table, params, flight.control, fresh);
        commands.dispatchIndirect(s.check, table, params, flight.control, records);
        commands.dispatchIndirect(s.commit, table, params, flight.control, @offsetOf(kernels.Control, "commit"));
    }
};
