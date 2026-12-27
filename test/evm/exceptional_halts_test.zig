//! A caller needs the specific frame failure even when the gas balance is zero.
const std = @import("std");
const testing = std.testing;
const evm = @import("evm");
const Address = @import("voltaire").Address;
const Reason = @FieldType(evm.CallResult, "halt_reason");

test "pre-funded frames distinguish exceptional halts from zero-gas revert" {
    var db = evm.Database.init(testing.allocator);
    defer db.deinit();
    const caller = Address{ .bytes = @splat(1) };
    const owner = Address{ .bytes = @splat(2) };
    const block = evm.BlockInfo{
        .number = 1,
        .timestamp = 1,
        .difficulty = 0,
        .gas_limit = 30000000,
        .coinbase = caller,
        .base_fee = 0,
        .prev_randao = @splat(0),
    };
    const context = evm.TransactionContext{ .gas_limit = 1000000, .coinbase = caller, .chain_id = 1 };
    var vm = try evm.Evm(.{}).init(testing.allocator, &db, block, context, 0, caller);
    defer vm.deinit();
    const overflow: [1025]u8 = @splat(0x5f);
    const Case = struct {
        code: []const u8,
        reason: Reason,
        gas: u64 = 100000,
        read_only: bool = false,
    };
    const cases = [_]Case{
        .{ .code = &.{0xfd}, .reason = .stack_underflow },
        .{ .code = &.{ 0x60, 1, 0x57 }, .reason = .stack_underflow },
        .{ .code = &.{0xfa}, .reason = .stack_underflow },
        .{ .code = &overflow, .reason = .stack_overflow },
        .{ .code = &.{ 0x60, 1, 0x56 }, .reason = .bad_jump_destination },
        .{ .code = &.{0xfe}, .reason = .invalid_instruction },
        .{ .code = &.{0x0c}, .reason = .undefined_instruction },
        .{ .code = &.{ 0x60, 1 }, .reason = .out_of_gas, .gas = 2 },
        .{ .code = &.{ 0x60, 1, 0x60, 0, 0x55 }, .reason = .static_mode_violation, .read_only = true },
        .{ .code = &.{ 0x60, 1, 0x60, 0, 0x60, 0, 0x3e }, .reason = .invalid_memory_access },
        .{ .code = &.{ 0x60, 0, 0x60, 0, 0xfd }, .reason = .none, .gas = 6 },
    };
    for (cases, 0..) |case, i| {
        const depth: u11 = @intCast(i * 3);
        const result = vm.executePreFundedFrame(case.code, &.{}, case.gas, owner, caller, 0, case.read_only, depth);
        try testing.expect(!result.success);
        try testing.expectEqual(case.reason, result.halt_reason);
        try testing.expectEqual(case.reason == .none, result.reverted);
        try testing.expectEqual(@as(u64, 0), result.gas_left);
        try testing.expectEqual(@as(usize, 0), result.output.len);
        try testing.expect(vm.host_failure == null);
        try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
        const next = vm.executePreFundedFrame(&.{0}, &.{}, case.gas, owner, caller, 0, false, depth);
        try testing.expect(next.success);
        try testing.expectEqual(Reason.none, next.halt_reason);
        try testing.expectEqual(case.gas, next.gas_left);
    }
}
