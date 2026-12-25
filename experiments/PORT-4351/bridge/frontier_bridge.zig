//! C ABI over Guillotine for timing call sequences.
//!
//! `bench/rust-suite/guillotine_bridge.zig` ties one engine to one transaction
//! and fixes the JIT to compile on first use. Here a machine and a job are
//! separate handles, so one machine can run many different transactions with one
//! code cache, as a node does, and the compile policy is chosen at run time.
//!
//! The caller times `jf_run` alone. `jf_rewind` restores the state a job
//! starts from and belongs outside the timer.
const std = @import("std");
const evm = @import("guillotine");

pub const std_options: std.Options = .{ .log_level = .err };

const gpa = std.heap.smp_allocator;
const runner = evm.tx_runner;

const Fork = enum(u8) { cancun = 0, osaka = 1 };

/// When a contract compiles. `calls` compiles on the call given by `threshold`.
const Admission = enum(u8) { interpreter = 0, calls = 1, engine_default = 2 };

const Slot = extern struct { key: [32]u8, value: [32]u8 };

const AccountIn = extern struct {
    address: [20]u8,
    balance: [32]u8,
    nonce: u64,
    code: ?[*]const u8,
    code_len: usize,
    slots: ?[*]const Slot,
    slots_len: usize,
};

const JobIn = extern struct {
    number: u64,
    timestamp: u64,
    block_gas: u64,
    base_fee: u64,
    chain_id: u64,
    coinbase: [20]u8,
    randao: [32]u8,
    from: [20]u8,
    to: [20]u8,
    nonce: u64,
    gas: u64,
    gas_price: [32]u8,
    value: [32]u8,
    input: ?[*]const u8,
    input_len: usize,
    accounts: ?[*]const AccountIn,
    accounts_len: usize,
};

const Outcome = extern struct {
    success: u8,
    gas_used: u64,
    output: ?[*]const u8,
    output_len: usize,
};

const Counters = extern struct {
    compiles: u64,
    compile_failures: u64,
    native_frames: u64,
    interpreted_frames: u64,
    native_bytes: u64,
};

fn word(bytes: [32]u8) u256 {
    return std.mem.readInt(u256, &bytes, .big);
}

/// One transaction and the state it starts from.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    accounts: []const AccountIn,
    block: evm.BlockInfo,
    tx: runner.Transaction,
    db: evm.Database,
    output: []u8 = &.{},

    fn create(in: *const JobIn) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.arena = .init(gpa);
        errdefer job.arena.deinit();
        const a = job.arena.allocator();

        const accounts = try a.dupe(AccountIn, if (in.accounts) |p| p[0..in.accounts_len] else &.{});
        for (accounts) |*acc| {
            if (acc.code) |p| acc.code = (try a.dupe(u8, p[0..acc.code_len])).ptr;
            if (acc.slots) |p| acc.slots = (try a.dupe(Slot, p[0..acc.slots_len])).ptr;
        }
        var block = evm.BlockInfo.init();
        block.number = in.number;
        block.timestamp = in.timestamp;
        block.gas_limit = in.block_gas;
        block.base_fee = in.base_fee;
        block.chain_id = in.chain_id;
        block.difficulty = 0;
        block.coinbase = .{ .bytes = in.coinbase };
        block.prev_randao = in.randao;

        job.accounts = accounts;
        job.block = block;
        job.tx = .{
            .tx_type = 0,
            .from = .{ .bytes = in.from },
            .to = .{ .bytes = in.to },
            .nonce = in.nonce,
            .gas_limit = in.gas,
            .gas_price = word(in.gas_price),
            .value = word(in.value),
            .input = try a.dupe(u8, if (in.input) |p| p[0..in.input_len] else &.{}),
            .disable_balance_check = false,
        };
        job.output = &.{};
        job.db = evm.Database.init(gpa);
        errdefer job.db.deinit();
        try job.seed();
        return job;
    }

    fn seed(job: *Job) !void {
        const none: [32]u8 = @splat(0);
        for (job.accounts) |acc| {
            const hash = if (acc.code) |p| try job.db.set_code(p[0..acc.code_len]) else none;
            try job.db.set_account(acc.address, .{
                .balance = word(acc.balance),
                .nonce = acc.nonce,
                .code_hash = hash,
                .storage_root = none,
            });
            const slots: []const Slot = if (acc.slots) |p| p[0..acc.slots_len] else &.{};
            for (slots) |s| try job.db.set_storage(acc.address, word(s.key), word(s.value));
        }
    }

    fn rewind(job: *Job) !void {
        job.dropOutput();
        job.db.deinit();
        job.db = evm.Database.init(gpa);
        try job.seed();
    }

    fn dropOutput(job: *Job) void {
        if (job.output.len > 0) gpa.free(job.output);
        job.output = &.{};
    }

    fn destroy(job: *Job) void {
        job.dropOutput();
        job.db.deinit();
        job.arena.deinit();
        gpa.destroy(job);
    }
};

fn Engine(comptime fork: evm.Hardfork, comptime jit: bool) type {
    // Limits as in bench/rust-suite/guillotine_bridge.zig; tiers as shipped.
    return evm.Evm(.{
        .eips = .{ .hardfork = fork },
        .enable_jit = jit,
        .dispatch_cache_entries = 2048,
        .track_state_dump = false,
        .tracer_config = .disabled,
        .block_gas_limit = std.math.maxInt(i64),
        .memory_limit = 64 * 1024 * 1024,
        .loop_quota = 300_000_000,
    });
}

fn Machine(comptime fork: evm.Hardfork, comptime jit: bool) type {
    return struct {
        const Self = @This();
        const Vm = Engine(fork, jit);

        vm: Vm,
        /// Keeps `vm.database` valid between runs.
        idle: evm.Database,

        fn create(job: *const Job, admission: Admission, threshold: u32) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            self.idle = evm.Database.init(gpa);
            errdefer self.idle.deinit();
            const context: evm.TransactionContext = .{
                .gas_limit = job.tx.gas_limit,
                .coinbase = job.block.coinbase,
                .chain_id = @intCast(job.block.chain_id),
                .blob_base_fee = job.block.blob_base_fee,
            };
            try self.vm.initInPlace(gpa, &self.idle, job.block, context, job.tx.gas_price, job.tx.from);
            errdefer self.vm.deinit();
            if (comptime jit) {
                const Bridge = Vm.JitBridge;
                if (comptime !Bridge.supported) return error.JitUnsupported;
                const policy: evm.TierPolicy = if (admission == .calls) .callCount(@max(threshold, 1)) else .{};
                try policy.validate();
                var config = Bridge.jit.jit_cache.Config.fromPolicy(policy, Bridge.options);
                config.content_addressed = true;
                self.vm.jit_bridge.cache = try Bridge.jit.JitCache.init(gpa, config);
            }
            return self;
        }

        fn run(self: *Self, job: *Job, out: *Outcome) !void {
            self.vm.database = &job.db;
            defer self.vm.database = &self.idle;
            self.vm.setBlockInfo(job.block);
            var result = try runner.executeTxWithOptions(Vm, gpa, &self.vm, job.tx, .{
                .clone_output = true,
                .clone_logs = false,
            });
            defer result.deinit(gpa);
            job.output = try gpa.dupe(u8, result.output);
            out.* = .{
                .success = @intFromBool(result.success),
                .gas_used = result.gas_used,
                .output = job.output.ptr,
                .output_len = job.output.len,
            };
        }

        /// Moves the call threshold, which leaves compiled code in place.
        fn setThreshold(self: *Self, threshold: u32) !void {
            if (comptime !jit) return error.NoJit;
            const cache = if (self.vm.jit_bridge.cache) |*c| c else return error.NoJit;
            if (cache.config.admission != .call_count) return error.NotCallCounted;
            cache.config.hot_threshold = @max(threshold, 1);
        }

        fn counters(self: *Self) Counters {
            if (comptime !jit) return std.mem.zeroes(Counters);
            const stats = self.vm.jit_bridge.stats;
            const cache = if (self.vm.jit_bridge.cache) |*c| c else return std.mem.zeroes(Counters);
            return .{
                .compiles = cache.compiles,
                .compile_failures = stats.compile_failures,
                .native_frames = stats.native_frames,
                .interpreted_frames = stats.interpreted_frames,
                .native_bytes = cache.total_code_bytes,
            };
        }

        fn destroy(self: *Self) void {
            self.vm.deinit();
            self.idle.deinit();
            gpa.destroy(self);
        }
    };
}

const Any = union(enum) {
    cancun: *Machine(.CANCUN, false),
    cancun_jit: *Machine(.CANCUN, true),
    osaka: *Machine(.OSAKA, false),
    osaka_jit: *Machine(.OSAKA, true),

    fn create(fork: Fork, job: *const Job, admission: Admission, threshold: u32) !Any {
        const jit = admission != .interpreter;
        return switch (fork) {
            .cancun => if (jit)
                .{ .cancun_jit = try Machine(.CANCUN, true).create(job, admission, threshold) }
            else
                .{ .cancun = try Machine(.CANCUN, false).create(job, admission, threshold) },
            .osaka => if (jit)
                .{ .osaka_jit = try Machine(.OSAKA, true).create(job, admission, threshold) }
            else
                .{ .osaka = try Machine(.OSAKA, false).create(job, admission, threshold) },
        };
    }
};

export fn jf_job(in: *const JobIn) ?*Job {
    return Job.create(in) catch null;
}

export fn jf_rewind(job: *Job) i32 {
    job.rewind() catch return -1;
    return 0;
}

export fn jf_job_free(job: *Job) void {
    job.destroy();
}

export fn jf_machine(fork: u8, job: *const Job, admission: u8, threshold: u32) ?*Any {
    if (fork > @intFromEnum(Fork.osaka) or admission > @intFromEnum(Admission.engine_default)) return null;
    const any = gpa.create(Any) catch return null;
    any.* = Any.create(@enumFromInt(fork), job, @enumFromInt(admission), threshold) catch {
        gpa.destroy(any);
        return null;
    };
    return any;
}

export fn jf_run(any: *Any, job: *Job, out: *Outcome) i32 {
    switch (any.*) {
        inline else => |m| m.run(job, out) catch return -1,
    }
    return 0;
}

export fn jf_threshold(any: *Any, threshold: u32) i32 {
    switch (any.*) {
        inline else => |m| m.setThreshold(threshold) catch return -1,
    }
    return 0;
}

export fn jf_counters(any: *Any, out: *Counters) void {
    out.* = switch (any.*) {
        inline else => |m| m.counters(),
    };
}

export fn jf_machine_free(any: *Any) void {
    switch (any.*) {
        inline else => |m| m.destroy(),
    }
    gpa.destroy(any);
}
