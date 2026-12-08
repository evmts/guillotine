//! Storage-plan extractor fuzzing.
//!
//! For arbitrary bytecode and tight random limits, `storage_plan_extract` must:
//! 1. return without trapping, with all work bounded by `Limits`;
//! 2. emit a well-formed plan: operands below their user, constant, read and
//!    selector indexes in range, so `Plan.resolve` can never read out of bounds;
//! 3. be deterministic for the same code and limits;
//! 4. resolve every read against arbitrary inputs and values without trapping.

const std = @import("std");
const evm = @import("evm");
const fuzz_alloc = @import("fuzz_alloc.zig");

fn expectWellFormed(plan: *const evm.storage_plan.Plan) !void {
    try std.testing.expect(plan.node_count <= evm.storage_plan.max_nodes);
    try std.testing.expect(plan.const_count <= evm.storage_plan.max_consts);
    try std.testing.expect(plan.read_count <= evm.storage_plan.max_reads);
    try std.testing.expect(plan.selector_count <= evm.storage_plan.max_selectors);
    try std.testing.expectEqual(plan.read_count > 0, plan.status == .ok);
    for (plan.nodes[0..plan.node_count], 0..) |node, position| {
        const arity = evm.storage_plan.operandCount(node.tag);
        if (arity >= 1) try std.testing.expect(node.a < position);
        if (arity == 2) try std.testing.expect(node.b < position);
        if (node.tag == .constant) try std.testing.expect(node.a < plan.const_count);
        if (node.tag == .read_value) try std.testing.expect(node.a < plan.read_count);
    }
    for (plan.reads[0..plan.read_count]) |read| {
        try std.testing.expect(read.expr < plan.node_count);
        try std.testing.expect(read.scope == evm.storage_plan.any_scope or read.scope < plan.selector_count);
        if (read.forwards_calldata) try std.testing.expectEqual(evm.storage_plan.ReadKind.delegate, read.kind);
        if (read.kind == .delegate) try std.testing.expectEqual(evm.storage_plan.Access.read, read.access);
        if (read.has_dependents) try std.testing.expect(read.access.mayRead());
    }
}

pub fn fuzzStoragePlanExtract(_: void, input: []const u8) !void {
    const allocator = fuzz_alloc.get();
    if (input.len < 4) return;
    const limits = evm.storage_plan_extract.Limits{
        .total_steps = 64 + @as(u32, input[0]) * 64,
        .scope_steps = 16 + @as(u32, input[1]) * 8,
        .scope_forks = input[2] % 20,
        .scope_reads = 1 + input[3] % 20,
        .dispatch_steps = 32 + @as(u32, input[1]) * 32,
        .dispatch_forks = input[2],
    };
    const code = input[4..];

    const ws = try allocator.create(evm.storage_plan_extract.Workspace);
    defer allocator.destroy(ws);
    const first = try allocator.create(evm.storage_plan.Plan);
    defer allocator.destroy(first);
    const second = try allocator.create(evm.storage_plan.Plan);
    defer allocator.destroy(second);
    first.* = .{};
    second.* = .{};

    evm.storage_plan_extract.extractWithLimits(code, ws, first, limits);
    try expectWellFormed(first);
    evm.storage_plan_extract.extractWithLimits(code, ws, second, limits);
    try std.testing.expectEqual(first.status, second.status);
    try std.testing.expectEqual(first.truncated, second.truncated);
    try std.testing.expectEqual(first.read_count, second.read_count);
    try std.testing.expectEqual(first.node_count, second.node_count);
    try std.testing.expectEqualSlices(u32, first.selectors[0..first.selector_count], second.selectors[0..second.selector_count]);

    // Resolve with the code bytes reused as calldata and with every dependency value present, then absent.
    const inputs = evm.storage_plan.Inputs{
        .calldata = code[0..@min(code.len, 68)],
        .calldata_len = code.len,
        .caller = @splat(input[0]),
        .address = @splat(input[1]),
        .origin = @splat(input[2]),
        .value = input[3],
    };
    var values: [evm.storage_plan.max_reads]?u256 = @splat(@as(u256, input[3]));
    const scope = first.scopeOf(inputs);
    for (0..first.read_count) |index| {
        _ = first.applies(index, scope);
        const with_values = first.resolve(index, inputs, &values);
        const without_values = first.resolve(index, inputs, &.{});
        if (first.reads[index].class != .dependent and with_values != null) {
            try std.testing.expectEqual(with_values, without_values);
        }
        if (index > 0) _ = first.dependsOn(index, index - 1);
    }
}

const corpus: []const []const u8 = &.{
    &.{ 0, 0, 0, 0 },
    // JUMPDEST PUSH0 JUMP
    &.{ 255, 255, 255, 255, 0x5b, 0x5f, 0x56 },
    // JUMPDEST CALLVALUE PUSH0 JUMPI PUSH0 JUMP
    &.{ 255, 255, 19, 19, 0x5b, 0x34, 0x5f, 0x57, 0x5f, 0x56 },
    // CALLER PUSH0 MSTORE PUSH1 1 PUSH1 0x20 MSTORE PUSH1 0x40 PUSH0 KECCAK256 SLOAD SLOAD STOP
    &.{ 8, 8, 4, 4, 0x33, 0x5f, 0x52, 0x60, 0x01, 0x60, 0x20, 0x52, 0x60, 0x40, 0x5f, 0x20, 0x54, 0x54, 0x00 },
    // CALLDATASIZE PUSH0 PUSH0 CALLDATACOPY PUSH0 PUSH0 CALLDATASIZE PUSH0 PUSH0 SLOAD GAS DELEGATECALL
    &.{ 8, 8, 4, 4, 0x36, 0x5f, 0x5f, 0x37, 0x5f, 0x5f, 0x36, 0x5f, 0x5f, 0x54, 0x5a, 0xf4 },
    // PUSH0 CALLDATALOAD PUSH1 0xe0 SHR PUSH4 aabbccdd EQ PUSH1 0x0f JUMPI STOP JUMPDEST PUSH1 4 CALLDATALOAD SLOAD
    &.{
        8,    8,    4,    4,    0x5f, 0x35, 0x60, 0xe0, 0x1c, 0x63, 0xaa, 0xbb, 0xcc, 0xdd, 0x14,
        0x60, 0x0f, 0x57, 0x00, 0x5b, 0x60, 0x04, 0x35, 0x54,
    },
    // PUSH1 1 PUSH1 4 CALLDATALOAD SSTORE, then PUSH1 7 SLOAD PUSH1 7 SSTORE: write-only and read-write slots.
    &.{ 8, 8, 4, 4, 0x60, 0x01, 0x60, 0x04, 0x35, 0x55, 0x60, 0x07, 0x54, 0x60, 0x07, 0x55 },
    // Truncated PUSH32 and a jump into PUSH data.
    &.{ 1, 1, 1, 1, 0x7f, 0x5b, 0x5b },
    &.{ 1, 1, 1, 1, 0x60, 0x5b, 0x60, 0x01, 0x56 },
    // DUP16, SWAP16 and LOG4 on an empty stack.
    &.{ 1, 1, 1, 1, 0x8f, 0x9f, 0xa4 },
};

test "fuzz storage plan extraction is bounded, well formed and deterministic" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzStoragePlanExtract), .{ .corpus = corpus });
}
