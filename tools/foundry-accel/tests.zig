//! Test root of the Foundry accelerator: the inline tests of every module plus
//! end-to-end runs against the compiled sample project in `fixture/`.
const std = @import("std");
const builtin = @import("builtin");
const accel_options = @import("accel_options");
const artifacts = @import("artifacts.zig");
const campaign = @import("campaign.zig");
const report = @import("report.zig");
const runner = @import("runner.zig");

test {
    _ = @import("abi.zig");
    _ = @import("artifacts.zig");
    _ = @import("campaign.zig");
    _ = @import("cheatcodes.zig");
    _ = @import("main.zig");
    _ = @import("shrink.zig");
}

const testing = std.testing;
const jit_supported = builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .x86_64;

fn loadFixture() !artifacts.Project {
    return artifacts.load(testing.allocator, testing.io, accel_options.fixture_dir, null);
}

fn fixtureOptions(project: *const artifacts.Project, jit: bool, threads: u32) campaign.Options {
    return .{
        .fuzz_runs = project.config.fuzz_runs,
        .invariant_runs = project.config.invariant_runs,
        .depth = project.config.invariant_depth,
        .seed = project.config.fuzz_seed.?,
        .threads = threads,
        .jit = jit,
    };
}

test "fixture: foundry.toml settings and forge artifacts load" {
    var project = try loadFixture();
    defer project.deinit();
    try testing.expectEqual(@as(u64, 512), project.config.fuzz_runs);
    try testing.expectEqual(@as(?u64, 0x2a), project.config.fuzz_seed);
    try testing.expectEqual(@as(u64, 64), project.config.invariant_runs);
    try testing.expectEqual(@as(u32, 24), project.config.invariant_depth);

    var suites: usize = 0;
    for (project.contracts) |*contract| suites += @intFromBool(contract.isSuite());
    try testing.expectEqual(@as(usize, 3), suites);
    const plan = try runner.buildPlan(testing.allocator, &project, &.{});
    defer testing.allocator.free(plan);
    try testing.expectEqual(@as(usize, 10), plan.len);
    const filter = campaign.Options{ .match_contract = "Counter", .match_test = "Fuzz" };
    const filtered = try runner.buildPlan(testing.allocator, &project, &filter);
    defer testing.allocator.free(filtered);
    try testing.expectEqual(@as(usize, 4), filtered.len);
}

test "fixture: a missing out directory is reported, not treated as zero tests" {
    try testing.expectError(
        error.ArtifactsNotFound,
        artifacts.load(testing.allocator, testing.io, accel_options.fixture_dir, "no-such-dir"),
    );
}

/// The verdicts every engine configuration must reach on the sample project.
fn expectFixtureVerdicts(summary: *const runner.Summary, options: *const campaign.Options) !void {
    try testing.expectEqual(@as(usize, 6), summary.count(.pass));
    try testing.expectEqual(@as(usize, 3), summary.count(.fail));
    try testing.expectEqual(@as(usize, 1), summary.count(.unsupported));

    // Passing properties run exactly the configured number of times.
    for ([_][]const u8{ "testFuzz_AddIsBounded", "testFuzz_MixedAbiTypes", "testFuzz_StoreLoadRoundTrip" }) |name| {
        const tally = summary.find("CounterTest", name).?;
        try testing.expectEqual(campaign.Status.pass, tally.status);
        try testing.expectEqual(options.fuzz_runs, tally.runs);
        try testing.expectEqual(@as(u64, 0), tally.rejects);
        try testing.expect(tally.gas_min > 21_000 and tally.gas_min <= tally.gas_max);
    }
    const assumed = summary.find("CounterTest", "testFuzz_AssumeFiltersInputs").?;
    try testing.expectEqual(options.fuzz_runs, assumed.runs);
    try testing.expect(assumed.rejects > 0);
    const unit = summary.find("CounterTest", "test_IncrementFromZero").?;
    try testing.expectEqual(@as(u64, 1), unit.runs);
    const holds = summary.find("CounterTest", "invariant_NumberBoundedByCalls").?;
    try testing.expectEqual(campaign.Status.pass, holds.status);
    try testing.expectEqual(options.invariant_runs, holds.runs);
    try testing.expectEqual(options.invariant_runs * options.depth, holds.calls);
    try testing.expectEqual(@as(u64, 0), holds.reverts);

    // A failing unit test reports the Solidity revert reason.
    const deposit = summary.find("BuggyVaultTest", "test_DepositIsFree").?;
    try testing.expectEqual(campaign.Status.fail, deposit.status);
    try testing.expectEqualStrings("deposit changed totalDeposits", deposit.reason);

    // The fuzz counterexample shrinks to the exact boundary: fee(1,000,000) == 10,000.
    const fee = summary.find("BuggyVaultTest", "testFuzz_FeeStaysBelowCap").?;
    try testing.expectEqual(campaign.Status.fail, fee.status);
    try testing.expectEqualStrings("assertion failed", fee.reason);
    try testing.expectEqualStrings(
        "calldata=0x25983a5900000000000000000000000000000000000000000000000000000000000f4240 args=[1000000]",
        fee.counterexample,
    );

    // The invariant counterexample shrinks to the two calls the bug needs.
    const accounting = summary.find("BuggyVaultTest", "invariant_AccountingMatchesDeposits").?;
    try testing.expectEqual(campaign.Status.fail, accounting.status);
    try testing.expectEqualStrings("assertion failed: 1 != 0", accounting.reason);
    try testing.expect(std.mem.startsWith(u8, accounting.counterexample, "2 calls, shrunk from "));
    var lines = std.mem.splitScalar(u8, accounting.counterexample, '\n');
    _ = lines.first();
    const first = lines.next().?;
    const second = lines.next().?;
    try testing.expectEqual(@as(?[]const u8, null), lines.next());
    try testing.expect(std.mem.endsWith(u8, first, ".deposit(1)"));
    try testing.expect(std.mem.endsWith(u8, second, ".withdrawAll()"));
    try testing.expect(std.mem.indexOf(u8, first, "BuggyVault(0x") != null);
    // Both calls come from the same sender: `sender=0x` plus 40 hex digits.
    try testing.expectEqualStrings(first[0..51], second[0..51]);

    // A cheatcode the tool does not implement is neither a pass nor a failure.
    const prank = summary.find("PrankTest", "test_UsesPrank").?;
    try testing.expectEqual(campaign.Status.unsupported, prank.status);
    try testing.expectEqualStrings("unsupported cheatcode 0xca669fa7", prank.reason);
}

test "fixture: interpreter run passes true properties and refutes false ones" {
    var project = try loadFixture();
    defer project.deinit();
    const options = fixtureOptions(&project, false, 2);
    var summary = try runner.run(testing.allocator, testing.io, &project, &options);
    defer summary.deinit();
    try expectFixtureVerdicts(&summary, &options);
    try testing.expectEqual(@as(u64, 0), summary.native_frames);
    try testing.expect(summary.execs > 4 * options.fuzz_runs);
}

test "fixture: Tier 2 JIT run reaches the same verdicts on native code" {
    var project = try loadFixture();
    defer project.deinit();
    const options = fixtureOptions(&project, true, 3);
    var summary = try runner.run(testing.allocator, testing.io, &project, &options);
    defer summary.deinit();
    try expectFixtureVerdicts(&summary, &options);
    // Architectures without a native backend run the same tests on the interpreter.
    if (jit_supported) try testing.expect(summary.native_frames > 0);
}

test "fixture: the same seed and thread count reproduce the same report" {
    var project = try loadFixture();
    defer project.deinit();
    const options = fixtureOptions(&project, false, 2);
    var first = try runner.run(testing.allocator, testing.io, &project, &options);
    defer first.deinit();
    var second = try runner.run(testing.allocator, testing.io, &project, &options);
    defer second.deinit();
    for (first.results, second.results) |a, b| {
        try testing.expectEqual(a.status, b.status);
        try testing.expectEqual(a.runs, b.runs);
        try testing.expectEqual(a.execs, b.execs);
        try testing.expectEqual(a.gas_sum, b.gas_sum);
        try testing.expectEqualStrings(a.counterexample, b.counterexample);
    }
    var other = options;
    other.seed += 1;
    var third = try runner.run(testing.allocator, testing.io, &project, &other);
    defer third.deinit();
    try expectFixtureVerdicts(&third, &other);
}

test "fixture: text and JSON reports carry verdicts, counterexamples and throughput" {
    var project = try loadFixture();
    defer project.deinit();
    var options = fixtureOptions(&project, false, 1);
    options.match_contract = "BuggyVault";
    var summary = try runner.run(testing.allocator, testing.io, &project, &options);
    defer summary.deinit();

    var text = std.Io.Writer.Allocating.init(testing.allocator);
    defer text.deinit();
    try report.writeText(&text.writer, &summary, &options);
    for ([_][]const u8{
        "BuggyVault.t.sol:BuggyVaultTest",
        "[FAIL] testFuzz_FeeStaysBelowCap(uint256)",
        "       counterexample: calldata=0x25983a59",
        "       reason: assertion failed: 1 != 0",
        "Result: 0 passed, 3 failed, 0 unsupported | ",
        " execs/s | native frames: 0",
    }) |needle| try testing.expect(std.mem.indexOf(u8, text.written(), needle) != null);

    var json = std.Io.Writer.Allocating.init(testing.allocator);
    defer json.deinit();
    try report.writeJson(&json.writer, &summary, &options);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json.written(), .{});
    defer parsed.deinit();
    const tests = parsed.value.object.get("tests").?.array.items;
    try testing.expectEqual(@as(usize, 3), tests.len);
    try testing.expectEqualStrings("fail", tests[0].object.get("status").?.string);
    try testing.expect(parsed.value.object.get("execs_per_second").?.integer > 0);
}

test "runner rejects zero threads and out-of-range sender counts" {
    var project = try loadFixture();
    defer project.deinit();
    for ([_]campaign.Options{ .{ .threads = 0 }, .{ .senders = 0 }, .{ .senders = 17 } }) |options| {
        try testing.expectError(error.InvalidOptions, runner.run(testing.allocator, testing.io, &project, &options));
    }
}
