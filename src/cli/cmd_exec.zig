//! `sim` and `trace`: execute bytecode on the Guillotine EVM and report the
//! result, the call tree (`CallTracer`) or per-instruction `structLogs`.
const std = @import("std");
const evm = @import("evm");
const exec = @import("exec.zig");
const framework = @import("framework.zig");
const value = @import("value.zig");

const Value = value.Value;
const Context = framework.Context;

/// `guillotine sim`.
pub fn sim(ctx: *Context) anyerror!Value {
    const req = try exec.request(ctx);
    const jit = ctx.flag("jit");
    inline for (exec.forks) |fork| {
        if (req.hardfork == fork) {
            if (jit) return simWith(exec.Jit(fork), ctx, req, "jit");
            return simWith(exec.Plain(fork), ctx, req, "interpreter");
        }
    }
    return ctx.fail("UNSUPPORTED_HARDFORK", "hardfork {s} is not compiled into the CLI", .{@tagName(req.hardfork)});
}

fn simWith(comptime E: type, ctx: *Context, req: exec.Request, tier: []const u8) !Value {
    const gpa = ctx.env.gpa;
    const machine = try exec.Machine(E).create(gpa, req);
    defer machine.destroy(gpa);
    var result = machine.vm.call(exec.callParams(req));
    defer result.deinit(gpa);
    var out = try exec.resultValue(ctx.arena, req, result);
    try value.put(ctx.arena, &out, "tier", value.str(tier));
    return out;
}

/// `guillotine trace`.
pub fn trace(ctx: *Context) anyerror!Value {
    const req = try exec.request(ctx);
    inline for (exec.forks) |fork| {
        if (req.hardfork == fork) return traceWith(exec.Traced(fork), ctx, req);
    }
    return ctx.fail("UNSUPPORTED_HARDFORK", "hardfork {s} is not compiled into the CLI", .{@tagName(req.hardfork)});
}

fn traceWith(comptime E: type, ctx: *Context, req: exec.Request) !Value {
    const machine = try exec.Machine(E).create(ctx.env.gpa, req);
    defer machine.destroy(ctx.env.gpa);
    return traceOnMachine(ctx, req, &machine.vm);
}

fn traceOnMachine(ctx: *Context, req: exec.Request, vm: anytype) !Value {
    const gpa = ctx.env.gpa;
    const arena = ctx.arena;
    const want_calls = std.mem.eql(u8, ctx.str("tracer") orelse "call", "call");
    const max_steps = (try ctx.int("max-steps")) orelse 256;
    const stack_items = (try ctx.int("stack-items")) orelse 8;

    // The lockstep sidecar is `diff`'s concern; here a divergence must not add log noise.
    vm.tracer.failure_log_level = .warn;
    var calls = evm.CallTracer.init(gpa);
    defer calls.deinit();
    if (want_calls) vm.setInspector(&calls);
    defer if (want_calls) vm.setInspector(null);

    var result = vm.call(exec.callParams(req));
    defer result.deinit(gpa);
    var out = try exec.resultValue(arena, req, result);
    if (want_calls) {
        if (calls.oom) return error.OutOfMemory;
        try value.put(arena, &out, "tracer", value.str("call"));
        try value.put(arena, &out, "calls", try callsValue(arena, calls.calls.items));
        return out;
    }
    const Steps = @TypeOf(result.trace.?.steps);
    const steps: Steps = if (result.trace) |captured| captured.steps else &.{};
    const shown = steps[0..@intCast(@min(steps.len, max_steps))];
    try value.put(arena, &out, "tracer", value.str("struct"));
    try value.put(arena, &out, "total_steps", try value.int(arena, steps.len));
    try value.put(arena, &out, "truncated", value.boolean(vm.tracer.isTruncated() or shown.len < steps.len));
    const limit: usize = @intCast(@min(stack_items, 1024));
    for (shown) |step| {
        if (step.stack.len > limit) {
            try value.put(arena, &out, "stack_truncated", value.boolean(true));
            break;
        }
    }
    try value.put(arena, &out, "struct_logs", try stepsValue(arena, shown, limit));
    return out;
}

fn callsValue(arena: std.mem.Allocator, records: []const evm.inspectors.CallRecord) !Value {
    var out = value.array(arena);
    for (records) |record| {
        var entry = value.object();
        try value.put(arena, &entry, "type", value.str(record.kind.name()));
        try value.put(arena, &entry, "depth", try value.int(arena, record.depth));
        try value.put(arena, &entry, "from", try value.hex(arena, &record.from.bytes));
        try value.put(arena, &entry, "to", if (record.to) |to| try value.hex(arena, &to.bytes) else .null);
        try value.put(arena, &entry, "value", try value.word(arena, record.value));
        try value.put(arena, &entry, "gas", try value.int(arena, record.gas));
        try value.put(arena, &entry, "gas_used", try value.int(arena, record.gas_used));
        try value.put(arena, &entry, "success", value.boolean(record.success));
        try value.put(arena, &entry, "input", try value.hex(arena, record.input));
        try value.put(arena, &entry, "output", try value.hex(arena, record.output));
        try value.put(arena, &entry, "logs", try value.int(arena, record.log_count));
        try value.push(&out, entry);
    }
    return out;
}

/// One `structLogs` entry per captured step. `stack` holds the top `stack_items`
/// words, top first, so a row stays short on deep stacks.
pub fn stepsValue(arena: std.mem.Allocator, steps: anytype, stack_items: usize) !Value {
    var out = value.array(arena);
    for (steps) |step| try value.push(&out, try stepValue(arena, step, stack_items));
    return out;
}

/// One captured step as `{pc, op, gas, gas_cost, depth, stack}`.
pub fn stepValue(arena: std.mem.Allocator, step: anytype, stack_items: usize) !Value {
    var entry = value.object();
    try value.put(arena, &entry, "pc", try value.int(arena, step.pc));
    try value.put(arena, &entry, "op", value.str(try arena.dupe(u8, step.opcode_name)));
    try value.put(arena, &entry, "gas", try value.int(arena, step.gas));
    try value.put(arena, &entry, "gas_cost", try value.int(arena, step.gas_cost));
    try value.put(arena, &entry, "depth", try value.int(arena, step.depth));
    var stack = value.array(arena);
    for (step.stack[0..@min(step.stack.len, stack_items)]) |item| try value.push(&stack, try value.word(arena, item));
    try value.put(arena, &entry, "stack", stack);
    return entry;
}

const testing = std.testing;
const empty_cli = framework.Cli{ .name = "guillotine", .version = "0", .description = "", .commands = &.{} };

/// PUSH1 0x2a PUSH1 0 MSTORE PUSH1 0x20 PUSH1 0 RETURN: returns the word 42.
pub const return_42 = "0x602a60005260206000f3";
const word_42 = "0x000000000000000000000000000000000000000000000000000000000000002a";

test "sim returns output and gas for a successful call" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx = try exec.testContext(arena_state.allocator(), &empty_cli, &.{.{ "code", return_42 }});
    const out = try sim(&ctx);
    try testing.expect(out.object.get("success").?.bool);
    try testing.expectEqualStrings(word_42, out.object.get("output").?.string);
    // 21000 intrinsic + 4 PUSH1 (12) + MSTORE (3) + memory expansion (3).
    try testing.expectEqual(@as(i64, 21_018), out.object.get("gas_used").?.integer);
    try testing.expectEqual(@as(i64, 1_000_000 - 21_018), out.object.get("gas_left").?.integer);
    try testing.expectEqualStrings("interpreter", out.object.get("tier").?.string);
    try testing.expectEqualStrings("OSAKA", out.object.get("hardfork").?.string);
}

test "sim reads calldata, preset storage and emits logs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // PUSH1 1 SLOAD PUSH1 0 CALLDATALOAD ADD PUSH1 0 MSTORE PUSH1 7 PUSH1 0x20 PUSH1 0 LOG1 PUSH1 0x20 PUSH1 0 RETURN
    const code = "0x60015460003501600052600760206000a160206000f3";
    var ctx = try exec.testContext(arena_state.allocator(), &empty_cli, &.{
        .{ "code", code },
        .{ "storage", "1=40" },
        .{ "calldata", "0x0000000000000000000000000000000000000000000000000000000000000002" },
        .{ "hardfork", "cancun" },
    });
    const out = try sim(&ctx);
    try testing.expect(out.object.get("success").?.bool);
    try testing.expectEqualStrings(word_42, out.object.get("output").?.string);
    try testing.expectEqualStrings("CANCUN", out.object.get("hardfork").?.string);
    const logs = out.object.get("logs").?.array.items;
    try testing.expectEqual(@as(usize, 1), logs.len);
    try testing.expectEqualStrings(
        "0xc0de000000000000000000000000000000000000",
        logs[0].object.get("address").?.string,
    );
    try testing.expectEqualStrings(word_42, logs[0].object.get("data").?.string);
    try testing.expectEqualStrings(
        "0x0000000000000000000000000000000000000000000000000000000000000007",
        logs[0].object.get("topics").?.array.items[0].string,
    );
}

test "sim reports a revert and an exceptional halt" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // PUSH1 0 PUSH1 0 REVERT
    var reverting = try exec.testContext(arena, &empty_cli, &.{.{ "code", "0x60006000fd" }});
    const reverted = try sim(&reverting);
    try testing.expect(!reverted.object.get("success").?.bool);
    try testing.expect(reverted.object.get("reverted").?.bool);

    // INVALID consumes all gas.
    var halting = try exec.testContext(arena, &empty_cli, &.{.{ "code", "0xfe" }});
    const halted = try sim(&halting);
    try testing.expect(!halted.object.get("success").?.bool);
    try testing.expect(!halted.object.get("reverted").?.bool);
    try testing.expectEqual(@as(i64, 0), halted.object.get("gas_left").?.integer);
    try testing.expect(halted.object.get("halt_reason") != null);
}

test "sim --create deploys init code and reports the created address" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // PUSH1 0xfe PUSH1 0 MSTORE8 PUSH1 1 PUSH1 0 RETURN: deploys the one-byte runtime 0xfe.
    var ctx = try exec.testContext(arena_state.allocator(), &empty_cli, &.{
        .{ "code", "0x60fe60005360016000f3" }, .{ "create", "true" },
    });
    const out = try sim(&ctx);
    try testing.expect(out.object.get("success").?.bool);
    try testing.expectEqual(@as(usize, 42), out.object.get("created_address").?.string.len);
}

test "sim --jit matches the interpreter" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx = try exec.testContext(
        arena_state.allocator(),
        &empty_cli,
        &.{ .{ "code", return_42 }, .{ "jit", "true" } },
    );
    const out = try sim(&ctx);
    try testing.expect(out.object.get("success").?.bool);
    try testing.expectEqualStrings(word_42, out.object.get("output").?.string);
    try testing.expectEqual(@as(i64, 21_018), out.object.get("gas_used").?.integer);
    try testing.expectEqualStrings("jit", out.object.get("tier").?.string);
}

test "trace --tracer struct lists every instruction with pc, gas and stack" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx = try exec.testContext(arena_state.allocator(), &empty_cli, &.{
        .{ "code", return_42 }, .{ "tracer", "struct" },
    });
    const out = try trace(&ctx);
    try testing.expect(out.object.get("success").?.bool);
    try testing.expectEqual(@as(i64, 6), out.object.get("total_steps").?.integer);
    try testing.expect(!out.object.get("truncated").?.bool);
    const steps = out.object.get("struct_logs").?.array.items;
    try testing.expectEqualStrings("PUSH1", steps[0].object.get("op").?.string);
    try testing.expectEqual(@as(i64, 0), steps[0].object.get("pc").?.integer);
    try testing.expectEqual(@as(i64, 979_000), steps[0].object.get("gas").?.integer);
    try testing.expectEqualStrings("MSTORE", steps[2].object.get("op").?.string);
    try testing.expectEqual(@as(i64, 4), steps[2].object.get("pc").?.integer);
    const stack = steps[2].object.get("stack").?.array.items;
    try testing.expectEqualStrings("0x0", stack[0].string);
    try testing.expectEqualStrings("0x2a", stack[1].string);
    try testing.expectEqualStrings("RETURN", steps[5].object.get("op").?.string);
}

test "trace expands a fused shift before subtraction and flags only hidden stack words" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "0", "2", "3", "1024" }, 0..) |limit, i| {
        var ctx = try exec.testContext(arena, &empty_cli, &.{
            .{ "code", "0x6001600160081b0300" }, .{ "tracer", "struct" }, .{ "stack-items", limit },
        });
        const out = try trace(&ctx);
        try testing.expect(!out.object.get("truncated").?.bool);
        try testing.expectEqual(i < 2, out.object.get("stack_truncated") != null);
        const rows = out.object.get("struct_logs").?.array.items;
        try testing.expectEqual(@as(usize, 6), rows.len);
        try testing.expectEqualStrings("SHL", rows[3].object.get("op").?.string);
        if (i > 0) {
            try testing.expectEqualStrings("0x100", rows[4].object.get("stack").?.array.items[0].string);
            try testing.expectEqualStrings("0xff", rows[5].object.get("stack").?.array.items[0].string);
        }
    }
}

test "trace --max-steps truncates the struct log" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx = try exec.testContext(arena_state.allocator(), &empty_cli, &.{
        .{ "code", return_42 }, .{ "tracer", "struct" }, .{ "max-steps", "2" },
    });
    const out = try trace(&ctx);
    try testing.expect(out.object.get("truncated").?.bool);
    try testing.expectEqual(@as(usize, 2), out.object.get("struct_logs").?.array.items.len);
    try testing.expectEqual(@as(i64, 6), out.object.get("total_steps").?.integer);
}

test "trace reports capture truncation even when every retained step fits the display limit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx = try exec.testContext(arena_state.allocator(), &empty_cli, &.{
        .{ "code", return_42 }, .{ "tracer", "struct" }, .{ "max-steps", "10" },
    });
    const req = try exec.request(&ctx);
    const machine = try exec.Machine(exec.Traced(.OSAKA)).create(testing.allocator, req);
    defer machine.destroy(testing.allocator);
    machine.vm.tracer.config.max_steps = 2;
    const out = try traceOnMachine(&ctx, req, &machine.vm);
    try testing.expect(out.object.get("truncated").?.bool);
    try testing.expectEqual(@as(i64, 2), out.object.get("total_steps").?.integer);
    try testing.expectEqual(@as(usize, 2), out.object.get("struct_logs").?.array.items.len);
    try testing.expectEqualStrings(word_42, out.object.get("output").?.string);
}

test "trace --tracer call records the nested call tree" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // STATICCALL the identity precompile (0x04) with no input, then STOP.
    // PUSH1 0 x4, PUSH1 4, GAS, STATICCALL, STOP
    var ctx = try exec.testContext(
        arena_state.allocator(),
        &empty_cli,
        &.{.{ "code", "0x600060006000600060045afa00" }},
    );
    const out = try trace(&ctx);
    try testing.expect(out.object.get("success").?.bool);
    const calls = out.object.get("calls").?.array.items;
    try testing.expect(calls.len >= 1);
    try testing.expectEqualStrings("CALL", calls[0].object.get("type").?.string);
    try testing.expectEqualStrings("0xc0de000000000000000000000000000000000000", calls[0].object.get("to").?.string);
    try testing.expect(calls[0].object.get("success").?.bool);
}
