//! Block-STM entry points. A persistent `WorkerPool` runs signature recovery and
//! speculative execution; the validated incarnations are then installed serially.
const std = @import("std");
const primitives = @import("voltaire");
const Database = @import("../storage/database.zig").Database;
const SpeculativeDb = @import("speculative_db.zig").SpeculativeDb;
const scheduler = @import("scheduler.zig");
const Address = primitives.Address.Address;
const Authorization = primitives.Authorization.Authorization;
const Eips = @import("../eips_and_hardforks/eips.zig").Eips;
const AuthorizationProcessorFor = @import("../eips_and_hardforks/authorization_processor.zig").AuthorizationProcessorFor;
const crypto = @import("crypto").Crypto;
const Atomic = std.atomic.Value;

pub const ParallelExecutor = struct {
    pub const Receipt = scheduler.Receipt;
    pub const Stats = scheduler.Stats;
    pub const WorkerPool = @import("worker_pool.zig").WorkerPool;

    /// Execute one block on a temporary pool. Replaying many blocks should
    /// create one `WorkerPool` and call `runWithPool`.
    /// `allocator` must support concurrent allocations.
    pub fn run(
        allocator: std.mem.Allocator,
        io: std.Io,
        threads: usize,
        base: *Database,
        coinbase: [20]u8,
        results: []Receipt,
        ctx: anytype,
    ) !Stats {
        if (threads == 0) return error.InvalidThreadCount;
        if (results.len == 0) return .{};
        const pool = try WorkerPool.init(allocator, io, @min(threads, results.len));
        defer pool.deinit();
        return runWithPool(pool, base, coinbase, results, ctx);
    }

    /// Each worker gets its own stable database adapter address. The context
    /// may retain VM pools between blocks. Receipt logs use the pool allocator.
    /// A context may declare `hint(index) ?u32`: a lower transaction that the
    /// indexed one probably reads from, which then executes first.
    /// On success, ownership of final receipt logs transfers to the caller.
    /// On error, the caller's output slots retain their original contents.
    pub fn runWithPool(pool: *WorkerPool, base: *Database, coinbase: [20]u8, results: []Receipt, ctx: anytype) !Stats {
        if (results.len == 0) return .{};
        const count = std.math.cast(u32, results.len) orelse return error.TooManyTransactions;
        const allocator = pool.allocator;
        const workers = @min(pool.size(), results.len);
        const state = &pool.state;
        try state.begin(base, coinbase, count, workers);
        const rows = state.rows.items[0..count];
        defer for (rows) |*row| row.result.deinit(allocator);
        var plan: scheduler.Scheduler(@TypeOf(ctx)) = .{
            .allocator = allocator,
            .io = pool.io,
            .base = base,
            .memory = &state.memory,
            .coinbase = coinbase,
            .rows = rows,
            .scratch = state.scratch.items[0..workers],
            .dirty = @ptrCast(state.bits.items[0..state.memory.stride]),
            .alarms = @ptrCast(state.bits.items[state.memory.stride..][0..state.memory.stride]),
            .masks = state.bits.items[2 * state.memory.stride ..],
            .ctx = ctx,
            .spin_ns = pool.getSpinNs(),
        };
        plan.seed();
        const started = now(pool.io);
        plan.dispatched = started;
        pool.dispatch(workers, &plan, @TypeOf(plan).entry);
        const speculated = now(pool.io);
        const CtxType = if (@typeInfo(@TypeOf(ctx)) == .pointer) std.meta.Child(@TypeOf(ctx)) else @TypeOf(ctx);
        if (plan.failure) |err| {
            if (comptime @hasDecl(CtxType, "onFailure")) ctx.onFailure(plan.failure_tx);
            return err;
        }
        for (rows, 0..) |*row, idx| {
            if (!row.published) {
                if (comptime @hasDecl(CtxType, "onFailure")) ctx.onFailure(@intCast(idx));
                return error.MissingExecution;
            }
            if (row.failure) |err| {
                if (comptime @hasDecl(CtxType, "onFailure")) ctx.onFailure(@intCast(idx));
                return err;
            }
        }
        plan.work_total.join_ns = speculated -| plan.finished.load(.monotonic);
        const executions = plan.executions.load(.monotonic);
        const stats_pre: Stats = .{
            .executions = executions,
            .reexecutions = executions - count,
            .validations = plan.validations.load(.monotonic),
            .speculate_ns = speculated -| started,
            .install_ns = 0,
            .work = plan.work_total,
        };
        if (comptime @hasDecl(CtxType, "beforeInstall")) {
            try ctx.beforeInstall(rows, stats_pre);
        }
        try install(allocator, base, rows);
        for (rows, results) |*row, *result| {
            result.* = row.result;
            row.result = .{};
        }
        return .{
            .executions = stats_pre.executions,
            .reexecutions = stats_pre.reexecutions,
            .validations = stats_pre.validations,
            .speculate_ns = stats_pre.speculate_ns,
            .install_ns = now(pool.io) -| speculated,
            .work = stats_pre.work,
        };
    }

    fn now(io: std.Io) u64 {
        return @intCast(@max(std.Io.Timestamp.now(io, .awake).nanoseconds, 0));
    }

    fn install(allocator: std.mem.Allocator, base: *Database, rows: []scheduler.Row) !void {
        // Database snapshots journal bytecode but leave the designator index
        // populated. Roll back newly indexed hashes if serial commit fails.
        var targets: std.ArrayList([32]u8) = .empty;
        defer targets.deinit(allocator);
        for (rows) |*row| try row.db.collectNewTargets(allocator, base, &targets);
        errdefer for (targets.items) |hash| {
            _ = base.delegation_targets.remove(hash);
        };
        const depth = base.snapshot_depth();
        _ = try base.create_snapshot();
        errdefer base.revert_to_depth(depth);
        for (rows) |*row| try row.db.apply(base);
        try rows[rows.len - 1].db.commitTransient(base);
        base.commit_to_depth(depth);
    }

    /// Apply the matching output of recover() against the current transaction view.
    /// A recovered authority is warm even when its nonce or code makes its tuple ineligible.
    pub fn applyAuthorizations(
        vm: anytype,
        db: anytype,
        eips: Eips,
        chain: u64,
        tuples: []const Authorization,
        authorities: []const ?Address,
    ) !u64 {
        if (tuples.len != authorities.len) return error.InvalidRecoveryCount;
        if (tuples.len > 0 and !eips.is_eip_active(7702)) return error.AuthorizationsNotActive;
        var gas: i64 = std.math.maxInt(i64);
        var processor = AuthorizationProcessorFor(@TypeOf(db.*)){
            .db = db,
            .chain_id = chain,
            .gas_remaining = &gas,
            .eips = eips,
        };
        const depth = db.snapshot_depth();
        _ = try db.create_snapshot();
        errdefer db.revert_to_depth(depth);
        var refund: u64 = 0;
        for (tuples, authorities) |tuple, recovered| {
            const authority = recovered orelse continue;
            try vm.access_list.pre_warm_addresses(&.{authority});
            const existed = (try db.get_account(authority.bytes)) != null;
            processor.processAuthorization(tuple, authority) catch |err| switch (err) {
                error.NotEOA, error.NonceMismatch, error.NonceOverflow, error.InvalidChainId => continue,
                else => return err,
            };
            if (existed) refund += @intCast(eips.eip_7702_per_empty_account_cost() - eips.eip_7702_per_auth_base_cost());
        }
        db.commit_to_depth(depth);
        return refund;
    }

    /// Precheck every tuple and recover the signer once, independently of state.
    pub fn recover(
        allocator: std.mem.Allocator,
        threads: usize,
        chain_id: u64,
        tuples: []const Authorization,
        authorities: []?Address,
    ) !void {
        if (threads == 0) return error.InvalidThreadCount;
        if (tuples.len != authorities.len) return error.InvalidResultLength;
        if (tuples.len == 0) return;
        var recovery: Recovery = .{ .chain_id = chain_id, .tuples = tuples, .authorities = authorities };
        try spawn(allocator, @min(threads, tuples.len), &recovery);
        if (recovery.oom.load(.acquire)) return error.OutOfMemory;
    }

    /// `recover` on the pool's threads. A short list is recovered by the caller.
    pub fn recoverWithPool(
        pool: *WorkerPool,
        chain_id: u64,
        tuples: []const Authorization,
        authorities: []?Address,
    ) !void {
        if (tuples.len != authorities.len) return error.InvalidResultLength;
        if (tuples.len == 0) return;
        var recovery: Recovery = .{ .chain_id = chain_id, .tuples = tuples, .authorities = authorities };
        if (tuples.len < 8) Recovery.entry(&recovery, 0) else pool.dispatch(tuples.len, &recovery, Recovery.entry);
        if (recovery.oom.load(.acquire)) return error.OutOfMemory;
    }
};

fn spawn(allocator: std.mem.Allocator, count: usize, job: *Recovery) !void {
    const threads = try allocator.alloc(std.Thread, count);
    defer allocator.free(threads);
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (threads, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, Recovery.entry, .{ @as(*anyopaque, job), index });
        started += 1;
    }
}

const Recovery = struct {
    chain_id: u64,
    tuples: []const Authorization,
    authorities: []?Address,
    cursor: Atomic(usize) = .init(0),
    oom: Atomic(bool) = .init(false),

    /// RLP of an integer: the byte itself below 0x80, else a length prefix
    /// and the minimal big-endian bytes.
    fn integer(out: []u8, value: u64) usize {
        if (value == 0) {
            out[0] = 0x80;
            return 1;
        }
        if (value < 0x80) {
            out[0] = @intCast(value);
            return 1;
        }
        const size: usize = 8 - @clz(value) / 8;
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, value, .big);
        out[0] = @intCast(0x80 + size);
        @memcpy(out[1..][0..size], bytes[8 - size ..]);
        return 1 + size;
    }

    /// EIP-7702 signing hash keccak256(0x05 || rlp([chain_id, address, nonce])).
    /// The message is at most 41 bytes, so it is built without allocating:
    /// `Authorization.signingHash` maps pages for every field.
    fn signingHash(auth: Authorization) [32]u8 {
        var message: [41]u8 = undefined;
        var len: usize = 2;
        len += integer(message[len..], auth.chain_id);
        message[len] = 0x80 + 20;
        @memcpy(message[len + 1 ..][0..20], &auth.address.bytes);
        len += 21;
        len += integer(message[len..], auth.nonce);
        message[0] = 0x05;
        message[1] = @intCast(0xc0 + len - 2);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(message[0..len], &digest, .{});
        return digest;
    }

    fn signer(chain_id: u64, auth: Authorization) error{OutOfMemory}!?Address {
        const order: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        if (auth.chain_id != 0 and auth.chain_id != chain_id) return null;
        if (auth.nonce == std.math.maxInt(u64) or auth.v > 1) return null;
        const r = std.mem.readInt(u256, &auth.r, .big);
        const s = std.mem.readInt(u256, &auth.s, .big);
        if (r == 0 or r >= order or s == 0 or s > order / 2) return null;
        const signature: crypto.Signature = .{ .v = @intCast(auth.v), .r = r, .s = s };
        return crypto.unaudited_recoverAddress(signingHash(auth), signature) catch |err| {
            const cause: anyerror = err;
            // Unrecoverable signatures are skipped by EIP-7702.
            return if (cause == error.OutOfMemory) error.OutOfMemory else null;
        };
    }

    fn entry(context: *anyopaque, _: usize) void {
        const self: *Recovery = @ptrCast(@alignCast(context));
        while (true) {
            const index = self.cursor.fetchAdd(1, .monotonic);
            if (index >= self.tuples.len) return;
            self.authorities[index] = signer(self.chain_id, self.tuples[index]) catch {
                self.oom.store(true, .release);
                return;
            };
        }
    }
};

test "Block-STM transfers, contended writes and inner revert match serial state at every worker count" {
    const Context = struct {
        const Worker = struct {
            pub fn deinit(_: *@This()) void {}
        };
        fail: ?u32 = null,

        pub fn initWorker(_: *@This(), _: std.mem.Allocator, _: *SpeculativeDb, _: usize) !Worker {
            return .{};
        }

        pub fn execute(self: *@This(), _: *Worker, db: anytype, idx: u32) !ParallelExecutor.Receipt {
            if (self.fail == idx) return error.SyntheticHostFailure;
            // Interleave A->B->C chains with disjoint transfers.
            const source: u8 = if (idx % 3 == 2) @intCast(5 + idx) else @intCast(idx % 3);
            const from: [20]u8 = @splat(source);
            const to: [20]u8 = @splat(source + 1);
            const contract: [20]u8 = @splat(4);
            const amount = (try db.get_balance(from)) / 3;
            try db.set_balance(from, try db.get_balance(from) - amount);
            try db.set_balance(to, try db.get_balance(to) + amount);
            const old = try db.get_storage(contract, 0);
            try db.set_storage(contract, 0, old + 2);
            const depth = db.snapshot_depth();
            _ = try db.create_snapshot();
            try db.set_storage(contract, 0, old + 1);
            if (idx % 2 == 0) db.revert_to_depth(depth) else db.commit_to_depth(depth);
            if (self.fail != null) return ParallelExecutor.Receipt.withLogs(std.testing.allocator, true, 0, &.{.{
                .address = Address.ZERO,
                .topics = &.{old},
                .data = "discarded",
            }});
            return .{ .success = true, .gas_used = @intCast(amount + old) };
        }
    };

    const allocator = std.testing.allocator;
    var ctx: Context = .{};
    var worker: Context.Worker = .{};
    var serial = Database.init(allocator);
    defer serial.deinit();
    for (0..30) |n| try serial.set_balance(@splat(@intCast(n)), 900 + n);
    var expected: [24]ParallelExecutor.Receipt = undefined;
    for (&expected, 0..) |*receipt, idx| receipt.* = try ctx.execute(&worker, &serial, @intCast(idx));

    for ([_]usize{ 1, 2, 4, 8 }) |threads| {
        var db = Database.init(allocator);
        defer db.deinit();
        for (0..30) |n| try db.set_balance(@splat(@intCast(n)), 900 + n);
        var receipts: [expected.len]ParallelExecutor.Receipt = undefined;
        const stats = try ParallelExecutor.run(allocator, std.testing.io, threads, &db, @splat(40), &receipts, &ctx);
        try std.testing.expectEqual(expected.len + stats.reexecutions, stats.executions);
        try std.testing.expectEqualDeep(expected, receipts);
        for (0..30) |n| {
            const addr: [20]u8 = @splat(@intCast(n));
            try std.testing.expectEqualDeep(try serial.get_account(addr), try db.get_account(addr));
        }
        try std.testing.expectEqual(try serial.get_storage(@splat(4), 0), try db.get_storage(@splat(4), 0));
    }

    var aborted = Database.init(allocator);
    defer aborted.deinit();
    try aborted.set_balance(@splat(0), 900);
    ctx.fail = 2;
    var receipts: [5]ParallelExecutor.Receipt = @splat(.{ .success = false, .gas_used = 999 });
    try std.testing.expectError(error.SyntheticHostFailure, ParallelExecutor.run(
        allocator,
        std.testing.io,
        4,
        &aborted,
        @splat(40),
        &receipts,
        &ctx,
    ));
    try std.testing.expectEqual(@as(u256, 900), try aborted.get_balance(@splat(0)));
    try std.testing.expectEqual(@as(u256, 0), try aborted.get_storage(@splat(4), 0));
    for (receipts) |receipt| try std.testing.expectEqual(@as(u64, 999), receipt.gas_used);
}

test "Block-STM parallel authorization recovery applies the EIP-7702 scalar, nonce and chain checks" {
    const allocator = std.testing.allocator;
    const key: crypto.PrivateKey = @splat(0x42);
    const signer = (try crypto.unaudited_getPublicKey(key)).toAddress();
    var valid = try primitives.Authorization.createAuthorization(allocator, 0, Address.ZERO, 1, key);
    valid.v -= 27;
    var tuples: [6]Authorization = @splat(valid);
    tuples[1].chain_id = 2;
    tuples[2].nonce = std.math.maxInt(u64);
    tuples[3].v = 2;
    tuples[4].r = @splat(0);
    tuples[5].s = @splat(255);
    var results: [6]?Address = undefined;
    try ParallelExecutor.recover(allocator, 4, 1, &tuples, &results);
    try std.testing.expectEqual(signer, results[0]);
    for (results[1..]) |result| try std.testing.expectEqual(null, result);

    const pool = try ParallelExecutor.WorkerPool.init(allocator, std.testing.io, 3);
    defer pool.deinit();
    var many: [32]Authorization = @splat(valid);
    var pooled: [32]?Address = @splat(null);
    try ParallelExecutor.recoverWithPool(pool, 1, &many, &pooled);
    for (pooled) |result| try std.testing.expectEqual(signer, result);
    try ParallelExecutor.recoverWithPool(pool, 1, tuples[0..3], pooled[0..3]);
    try std.testing.expectEqualSlices(?Address, &.{ signer, null, null }, pooled[0..3]);
}

test "Block-STM allocation-free EIP-7702 signing hash equals the library encoding at every RLP length" {
    const target: Address = .{ .bytes = @splat(0xa7) };
    var auth: Authorization = .{ .chain_id = 0, .address = target, .nonce = 0, .v = 0, .r = @splat(1), .s = @splat(1) };
    const top = std.math.maxInt(u64);
    const edges = [_]u64{ 0, 1, 0x7f, 0x80, 0xff, 0x100, 0xffff, 0x1_0000, 0xff_ffff, 1 << 32, 1 << 40, 1 << 48, 1 << 56, top };
    for (edges) |chain_id| {
        for (edges) |nonce| {
            auth.chain_id = chain_id;
            auth.nonce = nonce;
            try std.testing.expectEqual(try auth.signingHash(), Recovery.signingHash(auth));
        }
    }
}

test "Block-STM pool replays many blocks with dependency hints and matches serial state every block" {
    const Context = struct {
        block: u32 = 0,
        const Worker = struct {
            pub fn deinit(_: *@This()) void {}
        };

        pub fn initWorker(_: *@This(), _: std.mem.Allocator, _: *SpeculativeDb, _: usize) !Worker {
            return .{};
        }

        /// Right for the sender chain, wrong for every fifth row.
        pub fn hint(_: *const @This(), idx: u32) ?u32 {
            if (idx % 5 == 0) return idx / 2;
            return if (idx >= 4) idx - 4 else null;
        }

        pub fn execute(self: *@This(), _: *Worker, db: anytype, idx: u32) !ParallelExecutor.Receipt {
            // Four senders pay a shared pool and bump a counter slot of their own
            // and one shared slot: nonce chains plus a hot key.
            const sender: [20]u8 = @splat(@intCast(idx % 4));
            const pool: [20]u8 = @splat(0x70);
            const nonce = try db.get_nonce(sender);
            try db.set_nonce(sender, nonce + 1);
            const amount = (try db.get_balance(sender)) / (7 + self.block % 3);
            try db.set_balance(sender, try db.get_balance(sender) - amount);
            try db.set_balance(pool, try db.get_balance(pool) + amount);
            const own = try db.get_storage(pool, idx % 4);
            try db.set_storage(pool, idx % 4, own + nonce);
            if (idx % 3 == 0) try db.set_storage(pool, 9, (try db.get_storage(pool, 9)) + 1);
            // A lock that returns to its old value never blocks the next reader.
            const lock = try db.get_storage(pool, 8);
            try db.set_storage(pool, 8, lock + 1);
            try db.set_storage(pool, 8, lock);
            return .{ .success = nonce % 2 == 0, .gas_used = @intCast((amount + own) % 1_000_000) };
        }
    };

    const allocator = std.testing.allocator;
    for ([_]usize{ 1, 3, 8 }) |threads| {
        const pool = try ParallelExecutor.WorkerPool.init(allocator, std.testing.io, threads);
        defer pool.deinit();
        var serial = Database.init(allocator);
        defer serial.deinit();
        var db = Database.init(allocator);
        defer db.deinit();
        for (0..4) |n| {
            try serial.set_balance(@splat(@intCast(n)), 1_000_000 + n);
            try db.set_balance(@splat(@intCast(n)), 1_000_000 + n);
        }
        var ctx: Context = .{};
        var worker: Context.Worker = .{};
        var expected: [37]ParallelExecutor.Receipt = undefined;
        var receipts: [37]ParallelExecutor.Receipt = undefined;
        while (ctx.block < 40) : (ctx.block += 1) {
            // Block sizes vary so retained rows shrink and grow.
            const count = 1 + (ctx.block * 11) % expected.len;
            for (expected[0..count], 0..) |*receipt, idx| receipt.* = try ctx.execute(&worker, &serial, @intCast(idx));
            // Odd blocks park idle workers at once, even blocks keep them polling.
            pool.setSpinNs(if (ctx.block % 2 == 0) ParallelExecutor.WorkerPool.default_spin_ns else 0);
            const stats = try ParallelExecutor.runWithPool(pool, &db, @splat(0xc0), receipts[0..count], &ctx);
            try std.testing.expectEqual(count + stats.reexecutions, stats.executions);
            // Workers account for their time by activity and never for more than they had.
            const work = stats.work;
            const accounted = work.execute_ns + work.aborted_ns + work.publish_ns + work.validate_ns + work.idle_ns;
            try std.testing.expect(work.execute_ns > 0);
            try std.testing.expect(accounted + work.wake_ns <= stats.speculate_ns * @min(threads, count));
            try std.testing.expect(work.join_ns <= stats.speculate_ns);
            try std.testing.expectEqualSlices(ParallelExecutor.Receipt, expected[0..count], receipts[0..count]);
            try std.testing.expectEqual(try serial.get_state_root(), try db.get_state_root());
        }
    }
}
