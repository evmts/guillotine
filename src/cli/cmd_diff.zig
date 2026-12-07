//! `diff`: differential execution of runtime bytecode on Guillotine and on the
//! MinimalEvm reference interpreter.
//!
//! Two independent checks run. The result check compares success, gas used and
//! output of an untraced Guillotine run with a standalone MinimalEvm run. The
//! lockstep check runs Guillotine with the tracer's MinimalEvm sidecar, which
//! steps the reference per instruction and compares the stack after each one and
//! gas at every basic-block boundary; the first failed check is reported with the
//! instruction it happened at.
const std = @import("std");
const evm = @import("evm");
const exec = @import("exec.zig");
const cmd_exec = @import("cmd_exec.zig");
const framework = @import("framework.zig");
const value = @import("value.zig");

const Value = value.Value;
const Context = framework.Context;

/// `guillotine diff`.
pub fn diff(ctx: *Context) anyerror!Value {
    const req = try exec.request(ctx);
    inline for (exec.forks) |fork| {
        if (req.hardfork == fork) return diffWith(exec.Plain(fork), exec.Traced(fork), ctx, req);
    }
    return ctx.fail("UNSUPPORTED_HARDFORK", "hardfork {s} is not compiled into the CLI", .{@tagName(req.hardfork)});
}

/// What both interpreters must agree on.
const Summary = struct {
    success: bool,
    gas_used: u64,
    output: []const u8,

    fn toValue(self: Summary, arena: std.mem.Allocator) !Value {
        var out = value.object();
        try value.put(arena, &out, "success", value.boolean(self.success));
        try value.put(arena, &out, "gas_used", try value.int(arena, self.gas_used));
        try value.put(arena, &out, "output", try value.hex(arena, self.output));
        return out;
    }
};

fn runGuillotine(comptime E: type, ctx: *Context, req: exec.Request) !Summary {
    const gpa = ctx.env.gpa;
    const machine = try exec.Machine(E).create(gpa, req);
    defer machine.destroy(gpa);
    var result = machine.vm.call(exec.callParams(req));
    defer result.deinit(gpa);
    return .{
        .success = result.success,
        .gas_used = req.gas -| result.gas_left,
        .output = try ctx.arena.dupe(u8, result.output),
    };
}

fn runReference(ctx: *Context, req: exec.Request) !Summary {
    var reference = try evm.MinimalEvm.init(ctx.env.gpa);
    defer reference.deinit();
    reference.setHardfork(req.hardfork);
    reference.setBlockchainContext(
        req.chain.chain_id,
        exec.block_number,
        exec.block_timestamp,
        0,
        0,
        exec.Address.ZERO_ADDRESS,
        req.chain.block_gas_limit,
        0,
        0,
    );
    reference.setTransactionContext(req.caller, 0);
    try reference.setBalance(req.caller, exec.caller_balance);
    try reference.setCode(req.to, req.code);
    for (req.storage) |slot| try reference.setStorage(req.to, slot.key, slot.value);
    const result = try reference.execute(req.code, @intCast(req.gas), req.caller, req.to, req.value, req.calldata);
    return .{
        .success = result.success,
        .gas_used = req.gas -| result.gas_left,
        .output = try ctx.arena.dupe(u8, result.output),
    };
}

/// Run with the lockstep sidecar and report its checks.
fn runLockstep(comptime E: type, ctx: *Context, req: exec.Request) !Value {
    const gpa = ctx.env.gpa;
    const arena = ctx.arena;
    const machine = try exec.Machine(E).create(gpa, req);
    defer machine.destroy(gpa);
    // The divergence is this command's output; it does not also belong in the error log.
    machine.vm.tracer.failure_log_level = .warn;
    var result = machine.vm.call(exec.callParams(req));
    defer result.deinit(gpa);

    const tracer = &machine.vm.tracer;
    const Steps = @TypeOf(result.trace.?.steps);
    const steps: Steps = if (result.trace) |captured| captured.steps else &.{};
    var out = value.object();
    try value.put(arena, &out, "sidecar", value.str(@tagName(tracer.sidecar_state)));
    try value.put(arena, &out, "steps", try value.int(arena, steps.len));
    try value.put(arena, &out, "failed_checks", try value.int(arena, tracer.failed_checks));
    if (tracer.failed_checks == 0) return out;

    const first = &tracer.first_failure;
    var divergence = value.object();
    try value.put(arena, &divergence, "kind", value.str(@tagName(first.kind)));
    try value.put(arena, &divergence, "message", value.str(try arena.dupe(u8, first.message())));
    if (first.captured_steps > 0 and first.captured_steps <= steps.len) {
        const step = steps[first.captured_steps - 1];
        try value.put(arena, &divergence, "step", try value.int(arena, first.captured_steps - 1));
        const detail = try cmd_exec.stepValue(arena, step, 16);
        for (detail.object.keys(), detail.object.values()) |key, item| try value.put(arena, &divergence, key, item);
        try value.put(arena, &divergence, "opcode", try value.int(arena, step.opcode));
    }
    try value.put(arena, &out, "divergence", divergence);
    return out;
}

fn diffWith(comptime PlainEvm: type, comptime TracedEvm: type, ctx: *Context, req: exec.Request) !Value {
    const arena = ctx.arena;
    const guillotine = try runGuillotine(PlainEvm, ctx, req);
    const reference = try runReference(ctx, req);
    const lockstep = try runLockstep(TracedEvm, ctx, req);

    var mismatches = value.array(arena);
    if (guillotine.success != reference.success) try value.push(&mismatches, value.str("success"));
    if (guillotine.gas_used != reference.gas_used) try value.push(&mismatches, value.str("gas_used"));
    if (!std.mem.eql(u8, guillotine.output, reference.output)) try value.push(&mismatches, value.str("output"));
    const failed_checks = lockstep.object.get("failed_checks").?;
    const lockstep_clean = failed_checks == .integer and failed_checks.integer == 0;

    var out = value.object();
    try value.put(arena, &out, "parity", value.boolean(mismatches.array.items.len == 0 and lockstep_clean));
    try value.put(arena, &out, "mismatches", mismatches);
    try value.put(arena, &out, "guillotine", try guillotine.toValue(arena));
    try value.put(arena, &out, "reference", try reference.toValue(arena));
    try value.put(arena, &out, "lockstep", lockstep);
    try value.put(arena, &out, "chain", value.str(req.chain.name));
    try value.put(arena, &out, "hardfork", value.str(@tagName(req.hardfork)));
    return out;
}

const testing = std.testing;
const empty_cli = framework.Cli{ .name = "guillotine", .version = "0", .description = "", .commands = &.{} };

test "diff reports parity for bytecode both interpreters agree on" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // PUSH1 3 PUSH1 4 ADD PUSH1 9 JUMP INVALID JUMPDEST PUSH1 0 MSTORE PUSH1 0x20 PUSH1 0 RETURN
    var ctx = try exec.testContext(arena_state.allocator(), &empty_cli, &.{
        .{ "code", "0x60036004016009" ++ "56fe5b60005260206000f3" },
    });
    const out = try diff(&ctx);
    try testing.expect(out.object.get("parity").?.bool);
    try testing.expectEqual(@as(usize, 0), out.object.get("mismatches").?.array.items.len);
    const guillotine = out.object.get("guillotine").?.object;
    const reference = out.object.get("reference").?.object;
    try testing.expect(guillotine.get("success").?.bool);
    try testing.expectEqual(guillotine.get("gas_used").?.integer, reference.get("gas_used").?.integer);
    try testing.expectEqualStrings(
        "0x0000000000000000000000000000000000000000000000000000000000000007",
        reference.get("output").?.string,
    );
    const lockstep = out.object.get("lockstep").?.object;
    try testing.expectEqual(@as(i64, 0), lockstep.get("failed_checks").?.integer);
    try testing.expect(lockstep.get("steps").?.integer > 0);
    try testing.expect(lockstep.get("divergence") == null);
}

test "diff agrees on reverts and on storage-dependent code" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reverting = try exec.testContext(arena, &empty_cli, &.{.{ "code", "0x60006000fd" }});
    const reverted = try diff(&reverting);
    try testing.expect(reverted.object.get("parity").?.bool);
    try testing.expect(!reverted.object.get("guillotine").?.object.get("success").?.bool);

    // PUSH1 1 SLOAD PUSH1 0 MSTORE PUSH1 0x20 PUSH1 0 RETURN
    var stored = try exec.testContext(
        arena,
        &empty_cli,
        &.{ .{ "code", "0x60015460005260206000f3" }, .{ "storage", "1=42" } },
    );
    const loaded = try diff(&stored);
    try testing.expect(loaded.object.get("parity").?.bool);
    try testing.expect(std.mem.endsWith(u8, loaded.object.get("reference").?.object.get("output").?.string, "2a"));
}

test "diff reports the first lockstep divergence with pc, opcode, gas and stack" {
    // With gas checks off (honored in Debug builds only) Frame charges nothing while
    // the reference charges every instruction: a guaranteed divergence at the jump.
    const Diverging = evm.Evm(.{
        .enable_fusion = false,
        .disable_gas_checks = true,
        .tracer_config = .{
            .enabled = true,
            .enable_validation = true,
            .enable_step_capture = true,
            .enable_pc_tracking = true,
            .enable_gas_tracking = true,
        },
    });
    if (!Diverging.Frame.gas_checks_disabled) return;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // PUSH1 1 PUSH1 2 ADD POP PUSH1 9 JUMP INVALID JUMPDEST STOP
    var ctx = try exec.testContext(
        arena_state.allocator(),
        &empty_cli,
        &.{.{ "code", "0x6001600201506009" ++ "565b00" }},
    );
    const req = try exec.request(&ctx);
    const out = try diffWith(exec.Plain(.OSAKA), Diverging, &ctx, req);
    try testing.expect(!out.object.get("parity").?.bool);
    const lockstep = out.object.get("lockstep").?.object;
    try testing.expect(lockstep.get("failed_checks").?.integer >= 1);
    const divergence = lockstep.get("divergence").?.object;
    try testing.expectEqualStrings("gas_divergence", divergence.get("kind").?.string);
    try testing.expect(std.mem.indexOf(u8, divergence.get("message").?.string, "Gas divergence") != null);
    try testing.expectEqualStrings("JUMP", divergence.get("op").?.string);
    try testing.expectEqual(@as(i64, 8), divergence.get("pc").?.integer);
    try testing.expectEqual(@as(i64, 0x56), divergence.get("opcode").?.integer);
    try testing.expectEqualStrings("0x9", divergence.get("stack").?.array.items[0].string);
}
