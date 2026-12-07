//! Unit tests (`test*` without parameters) and stateless fuzz tests (`test*`
//! with parameters). Every run executes against the state `setUp` left behind
//! and discards its own state changes.
const std = @import("std");
const abi = @import("abi.zig");
const artifacts = @import("artifacts.zig");
const campaign = @import("campaign.zig");
const engine_mod = @import("engine.zig");
const shrink = @import("shrink.zig");

pub const Job = struct {
    /// Address of the deployed test contract.
    target: engine_mod.Address,
    function: *const artifacts.Function,
    /// Runs this worker executes.
    share: u64,
    rng: std.Random,
    /// Reset before every run.
    scratch: *std.heap.ArenaAllocator,
    /// Outlives the campaign; owns reasons and counterexamples.
    keep: std.mem.Allocator,
    options: *const campaign.Options,
    /// Addresses worth passing as `address` arguments.
    hints: []const u256,
};

/// Run a test that takes no parameters once.
pub fn runUnit(engine: anytype, job: Job, tally: *campaign.Tally) !void {
    const exec = engine.probe(engine_mod.default_sender, job.target, &job.function.selector);
    tally.execs += 1;
    switch (exec.outcome) {
        .pass => {
            tally.runs += 1;
            tally.recordGas(exec.gas_used);
        },
        .reject => try tally.settle(job.keep, .fail, "vm.assume rejected a test without inputs", ""),
        .fail => try tally.settle(job.keep, .fail, exec.reason, ""),
        .unsupported => try tally.settle(job.keep, .unsupported, exec.reason, ""),
    }
}

/// Run `job.share` random inputs. Stops at the first failure and shrinks it.
pub fn run(engine: anytype, job: Job, tally: *campaign.Tally) !void {
    var calldata: std.ArrayList(u8) = .empty;
    defer calldata.deinit(job.keep);
    var rejects: u64 = 0;
    while (tally.runs < job.share) {
        _ = job.scratch.reset(.retain_capacity);
        const values = try abi.generate(job.scratch.allocator(), job.rng, job.function.params, job.hints);
        try abi.encodeCall(job.keep, &calldata, job.function.selector, job.function.params, values);
        const exec = engine.probe(engine_mod.default_sender, job.target, calldata.items);
        tally.execs += 1;
        switch (exec.outcome) {
            .pass => {
                tally.runs += 1;
                tally.recordGas(exec.gas_used);
            },
            .reject => {
                rejects += 1;
                tally.rejects += 1;
                if (rejects > job.options.max_rejects) {
                    return tally.settle(job.keep, .fail, "vm.assume rejected too many inputs", "");
                }
            },
            .unsupported => return tally.settle(job.keep, .unsupported, exec.reason, ""),
            .fail => return refute(engine, job, tally, values, &calldata),
        }
    }
}

fn Replay(comptime EnginePtr: type) type {
    return struct {
        engine: EnginePtr,
        job: Job,
        values: []abi.Value,
        calldata: *std.ArrayList(u8),
        execs: u64 = 0,

        pub fn fails(self: *@This()) !bool {
            const function = self.job.function;
            try abi.encodeCall(self.job.keep, self.calldata, function.selector, function.params, self.values);
            self.execs += 1;
            return self.engine.probe(engine_mod.default_sender, self.job.target, self.calldata.items).outcome == .fail;
        }
    };
}

/// Shrink a failing input and record it as the counterexample.
fn refute(
    engine: anytype,
    job: Job,
    tally: *campaign.Tally,
    values: []abi.Value,
    calldata: *std.ArrayList(u8),
) !void {
    var replay = Replay(@TypeOf(engine)){ .engine = engine, .job = job, .values = values, .calldata = calldata };
    var budget = job.options.shrink_limit;
    try shrink.shrinkValues(&replay, job.function.params, values, &budget);
    // Run the shrunk input once more: it yields the reason that is reported.
    try abi.encodeCall(job.keep, calldata, job.function.selector, job.function.params, values);
    const exec = engine.probe(engine_mod.default_sender, job.target, calldata.items);
    tally.execs += replay.execs + 1;

    var text = std.Io.Writer.Allocating.init(job.keep);
    defer text.deinit();
    try text.writer.writeAll("calldata=0x");
    for (calldata.items) |byte| try text.writer.print("{x:0>2}", .{byte});
    try text.writer.writeAll(" args=[");
    try abi.formatArgs(&text.writer, job.function.params, values);
    try text.writer.writeAll("]");
    const reason = if (exec.outcome == .fail) exec.reason else "failure did not reproduce after shrinking";
    try tally.settle(job.keep, .fail, reason, text.written());
}
