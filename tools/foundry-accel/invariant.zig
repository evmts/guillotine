//! Stateful invariant campaigns. Each run sends a random sequence of calls,
//! from a small pool of senders, into the contracts `setUp` deployed, and checks
//! one `invariant*` function after every call. A failing sequence is shrunk by
//! removing calls and then shrinking the arguments of the calls that remain.
const std = @import("std");
const abi = @import("abi.zig");
const artifacts = @import("artifacts.zig");
const campaign = @import("campaign.zig");
const engine_mod = @import("engine.zig");
const fuzz = @import("fuzz.zig");
const shrink = @import("shrink.zig");

const Address = engine_mod.Address;

/// One callable function of a deployed target contract.
pub const Action = struct {
    address: Address,
    contract: *const artifacts.Contract,
    function: *const artifacts.Function,
};

const Step = struct {
    sender: u8,
    action: u32,
    values: []abi.Value,
};

/// Contracts found by `discover` are capped, so a `setUp` that deploys in a
/// loop cannot make discovery unbounded.
pub const max_targets = 64;

/// Find the contracts created during deployment and `setUp` and list their
/// state-changing functions. Walks `CREATE` addresses by creator nonce, starting
/// at the test contract, and matches runtime code against the artifacts.
pub fn discover(
    engine: anytype,
    keep: std.mem.Allocator,
    contracts: []const artifacts.Contract,
    test_address: Address,
) ![]const Action {
    var actions: std.ArrayList(Action) = .empty;
    var creators: std.ArrayList(Address) = .empty;
    defer creators.deinit(keep);
    try creators.append(keep, test_address);
    var cursor: usize = 0;
    while (cursor < creators.items.len and creators.items.len <= max_targets) : (cursor += 1) {
        const creator = creators.items[cursor];
        const next_nonce = try engine.nonce(creator);
        var nonce: u64 = 1;
        while (nonce < next_nonce and creators.items.len <= max_targets) : (nonce += 1) {
            const created = try Address.getContractAddress(keep, creator, nonce);
            const code = try engine.code(created);
            if (code.len == 0) continue;
            try creators.append(keep, created);
            const contract = for (contracts) |*candidate| {
                if (candidate.matchesRuntime(code)) break candidate;
            } else continue;
            for (contract.functions) |*function| {
                if (!function.mutates or function.unsupported_type != null) continue;
                try actions.append(keep, .{ .address = created, .contract = contract, .function = function });
            }
        }
    }
    return actions.toOwnedSlice(keep);
}

pub const Job = struct {
    base: fuzz.Job,
    actions: []const Action,
};

fn Runner(comptime EnginePtr: type) type {
    return struct {
        const Self = @This();

        engine: EnginePtr,
        job: Job,
        tally: *campaign.Tally,
        calldata: std.ArrayList(u8) = .empty,
        steps: std.ArrayList(Step) = .empty,

        fn send(self: *Self, step: Step) !engine_mod.Exec {
            const action = self.job.actions[step.action];
            const function = action.function;
            try abi.encodeCall(self.job.base.keep, &self.calldata, function.selector, function.params, step.values);
            self.tally.execs += 1;
            return self.engine.transact(engine_mod.senderAddress(step.sender), action.address, self.calldata.items);
        }

        fn check(self: *Self) engine_mod.Exec {
            const base = self.job.base;
            self.tally.execs += 1;
            return self.engine.probe(engine_mod.default_sender, base.target, &base.function.selector);
        }

        /// Replay `self.steps` from the post-`setUp` state. True when the
        /// invariant fails after the last call.
        pub fn fails(self: *Self) !bool {
            const depth = try self.engine.checkpoint();
            defer self.engine.rollback(depth);
            for (self.steps.items) |step| _ = try self.send(step);
            return self.check().outcome == .fail;
        }

        /// Generate and execute one sequence. Returns the failing check, if any.
        fn sequence(self: *Self) !?engine_mod.Exec {
            const base = self.job.base;
            const depth = try self.engine.checkpoint();
            defer self.engine.rollback(depth);
            self.steps.clearRetainingCapacity();
            const first = self.check();
            if (first.outcome != .pass) return first;
            for (0..base.options.depth) |_| {
                const index = base.rng.uintLessThan(u32, @intCast(self.job.actions.len));
                const params = self.job.actions[index].function.params;
                const step = Step{
                    .sender = base.rng.uintLessThan(u8, base.options.senders),
                    .action = index,
                    .values = try abi.generate(base.scratch.allocator(), base.rng, params, base.hints),
                };
                const sent = try self.send(step);
                self.tally.calls += 1;
                if (!sent.success) self.tally.reverts += 1;
                try self.steps.append(base.keep, step);
                const checked = self.check();
                if (checked.outcome != .pass) return checked;
                self.tally.recordGas(checked.gas_used);
            }
            return null;
        }

        /// Drop every call the failure does not need, then shrink the arguments.
        fn minimize(self: *Self) !void {
            var budget = self.job.base.options.shrink_limit;
            var changed = true;
            while (changed and budget != 0) {
                changed = false;
                var index = self.steps.items.len;
                while (index > 0 and budget != 0) {
                    index -= 1;
                    const removed = self.steps.orderedRemove(index);
                    budget -= 1;
                    if (try self.fails()) {
                        changed = true;
                        continue;
                    }
                    try self.steps.insert(self.job.base.keep, index, removed);
                }
            }
            for (self.steps.items) |step| {
                const params = self.job.actions[step.action].function.params;
                try shrink.shrinkValues(self, params, step.values, &budget);
            }
        }

        fn describe(self: *Self, original_len: usize) ![]const u8 {
            var text = std.Io.Writer.Allocating.init(self.job.base.keep);
            errdefer text.deinit();
            const w = &text.writer;
            try w.print("{d} calls, shrunk from {d}", .{ self.steps.items.len, original_len });
            for (self.steps.items) |step| {
                const action = self.job.actions[step.action];
                try w.print("\n  sender=0x{x:0>40} {s}(0x{x:0>40}).{s}(", .{
                    engine_mod.senderAddress(step.sender).toU256(),
                    action.contract.name,
                    action.address.toU256(),
                    action.function.name,
                });
                try abi.formatArgs(w, action.function.params, step.values);
                try w.writeAll(")");
            }
            return text.toOwnedSlice();
        }

        fn refute(self: *Self) !void {
            const keep = self.job.base.keep;
            const original_len = self.steps.items.len;
            try self.minimize();
            // Replay the shrunk sequence once more for the reason that is reported.
            const depth = try self.engine.checkpoint();
            defer self.engine.rollback(depth);
            for (self.steps.items) |step| _ = try self.send(step);
            const exec = self.check();
            const text = try self.describe(original_len);
            defer keep.free(text);
            const reason = if (exec.outcome == .fail) exec.reason else "failure did not reproduce after shrinking";
            try self.tally.settle(keep, .fail, reason, text);
        }
    };
}

/// Run `job.base.share` call sequences against one invariant function.
pub fn run(engine: anytype, job: Job, tally: *campaign.Tally) !void {
    const keep = job.base.keep;
    if (job.actions.len == 0) {
        return tally.settle(keep, .unsupported, "no deployed contract with state-changing functions to call", "");
    }
    var runner = Runner(@TypeOf(engine)){ .engine = engine, .job = job, .tally = tally };
    defer runner.calldata.deinit(keep);
    defer runner.steps.deinit(keep);
    while (tally.runs < job.base.share) {
        _ = job.base.scratch.reset(.retain_capacity);
        const failure = try runner.sequence() orelse {
            tally.runs += 1;
            continue;
        };
        if (failure.outcome == .unsupported) return tally.settle(keep, .unsupported, failure.reason, "");
        if (failure.outcome == .reject) {
            return tally.settle(keep, .fail, "vm.assume rejected inside an invariant function", "");
        }
        return runner.refute();
    }
}
