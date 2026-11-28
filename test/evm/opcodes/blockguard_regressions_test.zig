//! Regression tests for the block-entry stack guard on precomputed spans
//! (`JumpDestMetadata.init`, `verified_ops.blockStackGuardSpan`).
//!
//! Each program pushes `height` items, jumps to a JUMPDEST and runs a block with
//! known stack bounds. The jump is dynamic without fusion (JUMPDEST handler) and
//! static with fusion (the jump enters the block itself), and the traced EVM checks
//! every step against the reference interpreter. All three must agree with the
//! expected outcome at every edge: an empty stack for a block that pops, a block
//! that fills the stack exactly, one item too many, and blocks whose bounds no
//! entry height satisfies.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const FusedVm = evm.Evm(.{});
const PlainVm = evm.Evm(.{ .enable_fusion = false });
const TracedVm = evm.MainnetEvmWithTracer;
const Address = primitives.Address;

test "block entry accepts exactly the heights between its bounds on every build" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA3)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xB3)) };

    // `pops` POPs then `pushes` PUSH0s: the block needs `pops` items and grows the
    // stack by `pushes - pops` beyond its entry height.
    const Case = struct { height: u16, pops: u16, pushes: u16, succeeds: bool };
    const cases = [_]Case{
        .{ .height = 0, .pops = 1, .pushes = 0, .succeeds = false }, // underflow
        .{ .height = 1, .pops = 1, .pushes = 0, .succeeds = true },
        .{ .height = 0, .pops = 0, .pushes = 1024, .succeeds = true }, // fills the stack
        .{ .height = 1, .pops = 0, .pushes = 1024, .succeeds = false }, // one too many
        .{ .height = 1, .pops = 0, .pushes = 1023, .succeeds = true },
        .{ .height = 3, .pops = 2, .pushes = 1023, .succeeds = true }, // 3 - 2 + 1023 = 1024
        .{ .height = 4, .pops = 2, .pushes = 1023, .succeeds = false },
        // Needs 1 item and adds 1024 more after the pop: no entry height works.
        .{ .height = 0, .pops = 1, .pushes = 1025, .succeeds = false },
        .{ .height = 1, .pops = 1, .pushes = 1025, .succeeds = false },
        .{ .height = 2, .pops = 1, .pushes = 1025, .succeeds = false },
    };

    for (cases) |case| {
        var code = std.ArrayList(u8).empty;
        defer code.deinit(allocator);
        try code.appendNTimes(allocator, 0x5F, case.height); // PUSH0 x height
        const jumpdest: u16 = case.height + 4;
        try code.appendSlice(allocator, &.{ 0x61, @intCast(jumpdest >> 8), @intCast(jumpdest & 0xFF), 0x56 }); // PUSH2 dest JUMP
        try std.testing.expectEqual(@as(usize, jumpdest), code.items.len);
        try code.append(allocator, 0x5B); // JUMPDEST
        try code.appendNTimes(allocator, 0x50, case.pops); // POP x pops
        try code.appendNTimes(allocator, 0x5F, case.pushes); // PUSH0 x pushes
        try code.append(allocator, 0x00); // STOP

        var gas_left: [3]u64 = undefined;
        inline for (.{ FusedVm, PlainVm, TracedVm }, 0..) |VmType, index| {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            var account = evm.Account.zero();
            account.code_hash = try db.set_code(code.items);
            try db.set_account(target.bytes, account);
            var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), .{ .gas_limit = 16_000_000, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1 }, 0, origin);
            defer vm.deinit();

            // Twice: the first call analyzes the code, the second runs the cached schedule.
            for (0..2) |_| {
                var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 100_000 } });
                defer result.deinit(allocator);
                try std.testing.expect(vm.host_failure == null);
                try std.testing.expectEqual(case.succeeds, result.success);
                // A failed block entry is an exceptional halt: it consumes all gas.
                if (!case.succeeds) try std.testing.expectEqual(@as(u64, 0), result.gas_left);
                gas_left[index] = result.gas_left;
            }
            if (VmType == TracedVm) try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
        }
        try std.testing.expectEqual(gas_left[0], gas_left[1]);
        try std.testing.expectEqual(gas_left[0], gas_left[2]);
    }
}
