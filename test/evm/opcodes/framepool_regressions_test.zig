//! Regression tests for the frame resource pools:
//!
//! - frame memory is reserved address space that commits pages as it grows, so a
//!   call chain as deep as the call depth limit runs under a data-segment limit
//!   far below one memory limit per frame,
//! - a commit the host refuses is a host failure, never a crash,
//! - frame stacks and memory buffers are taken and given back in call order on
//!   every way out of a frame, and are reused by later transactions.
//!
//! Call chains are run on a Frontier EVM: before EIP-150 a call forwards all the
//! gas it is asked for, so 1,025 nested frames fit in one transaction.

const std = @import("std");
const builtin = @import("builtin");
const evm = @import("evm");
const primitives = @import("voltaire");

const Address = primitives.Address;

/// Frames get their memory from the pool.
const PooledVm = evm.Evm(.{ .eips = .{ .hardfork = .FRONTIER } });
/// A memory limit above what the pool reserves: frames own arena-backed memory.
const ArenaVm = evm.Evm(.{ .eips = .{ .hardfork = .FRONTIER }, .memory_limit = 128 * 1024 * 1024 });

/// Calls itself with all but 1,000 of its gas, asking for one word of return data
/// at memory 0, then returns that word plus one. The call the depth limit refuses
/// writes nothing, so the deepest frame returns 1 and the outermost returns the
/// number of frames that ran. Every frame grows its memory while every frame above
/// it is still live.
const chain_code = [_]u8{
    0x60, 0x20, 0x60, 0x00, // out size 32, out offset 0
    0x60, 0x00, 0x60, 0x00, // in size 0, in offset 0
    0x60, 0x00, // value 0
    0x30, // ADDRESS
    0x61, 0x03, 0xE8, 0x5A, 0x03, // GAS - 1000
    0xF1, 0x50, // CALL, POP
    0x60, 0x00, 0x51, // MLOAD(0)
    0x60, 0x01, 0x01, // + 1
    0x60, 0x00, 0x52, // MSTORE(0)
    0x60, 0x20, 0x60, 0x00, 0xF3, // RETURN(0, 32)
};

test "a call chain as deep as the depth limit runs the same on pooled and arena memory" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA7)) };
    const chain = Address{ .bytes = @as([20]u8, @splat(0xB7)) };
    try std.testing.expect(PooledVm.FrameMemory.enabled);
    try std.testing.expect(!ArenaVm.FrameMemory.enabled);

    var gas_left: [2]u64 = undefined;
    inline for (.{ PooledVm, ArenaVm }, 0..) |VmType, index| {
        var db = evm.Database.init(allocator);
        defer db.deinit();
        var account = evm.Account.zero();
        account.code_hash = try db.set_code(&chain_code);
        try db.set_account(chain.bytes, account);
        var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), .{ .gas_limit = 30_000_000, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1 }, 0, origin);
        defer vm.deinit();

        // Twice: the second transaction reuses what the first left in the pools.
        for (0..2) |_| {
            var result = vm.call(.{ .call = .{ .caller = origin, .to = chain, .value = 0, .input = &.{}, .gas = 30_000_000 } });
            defer result.deinit(allocator);
            try std.testing.expect(result.success);
            try std.testing.expect(vm.host_failure == null);
            try std.testing.expectEqual(@as(usize, 32), result.output.len);
            // Frames run at depths 0 through 1024: 1,025 of them.
            try std.testing.expectEqual(@as(u256, 1025), std.mem.readInt(u256, result.output[0..32], .big));
            gas_left[index] = result.gas_left;

            try std.testing.expectEqual(@as(usize, 0), vm.frame_stacks.in_use);
            try std.testing.expectEqual(@as(usize, 0), vm.frame_memory.in_use);
            if (VmType.FrameMemory.enabled) {
                try std.testing.expect(vm.frame_memory.buffers.items.len <= VmType.FrameMemory.max_retained_buffers);
            }
        }
        // A subsequent shallow transaction reclaims excess stacks back to max_retained.
        var shallow = vm.call(.{ .call = .{ .caller = origin, .to = origin, .value = 0, .input = &.{}, .gas = 50_000 } });
        defer shallow.deinit(allocator);
        try std.testing.expectEqual(@TypeOf(vm.frame_stacks).max_retained, vm.frame_stacks.stacks.items.len);
    }
    try std.testing.expectEqual(gas_left[0], gas_left[1]);
}

test "a full-depth call chain fits under a data-segment limit of 512 MiB" {
    if (builtin.os.tag != .linux) return;
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA8)) };
    const chain = Address{ .bytes = @as([20]u8, @splat(0xB8)) };

    // Kilobytes of one /proc/self/status line. `VmData` is the private writable
    // memory mapped (what strict overcommit charges and RLIMIT_DATA limits);
    // `VmHWM` is the peak resident set.
    const status = struct {
        fn kb(comptime field: []const u8) !usize {
            const linux = std.os.linux;
            const fd_rc = linux.open("/proc/self/status", .{ .ACCMODE = .RDONLY }, 0);
            if (linux.errno(fd_rc) != .SUCCESS) return error.StatusUnavailable;
            const fd: linux.fd_t = @intCast(fd_rc);
            defer _ = linux.close(fd);
            var buffer: [8192]u8 = undefined;
            var len: usize = 0;
            while (len < buffer.len) {
                const read_rc = linux.read(fd, buffer[len..].ptr, buffer.len - len);
                if (linux.errno(read_rc) != .SUCCESS) return error.StatusUnavailable;
                if (read_rc == 0) break;
                len += read_rc;
            }
            var lines = std.mem.tokenizeScalar(u8, buffer[0..len], '\n');
            while (lines.next()) |line| {
                if (!std.mem.startsWith(u8, line, field ++ ":")) continue;
                var words = std.mem.tokenizeAny(u8, line[field.len + 1 ..], " \t");
                return std.fmt.parseInt(usize, words.next() orelse return error.StatusUnavailable, 10);
            }
            return error.StatusUnavailable;
        }
    };

    var db = evm.Database.init(allocator);
    defer db.deinit();
    var account = evm.Account.zero();
    account.code_hash = try db.set_code(&chain_code);
    try db.set_account(chain.bytes, account);
    var vm = try PooledVm.init(allocator, &db, evm.BlockInfo.init(), .{ .gas_limit = 30_000_000, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1 }, 0, origin);
    defer vm.deinit();

    // 1,025 frames with a 16 MiB memory limit each are 16 GiB of memory limit.
    // The whole transaction (memory buffers, stacks, the call arena and the
    // large native stack) must fit in 512 MiB of new writable memory.
    const headroom_kb = 512 * 1024;
    const limit = try std.posix.getrlimit(.DATA);
    const data_before = try status.kb("VmData");
    const peak_before = try status.kb("VmHWM");
    try std.posix.setrlimit(.DATA, .{ .cur = (data_before + headroom_kb) * 1024, .max = limit.max });
    var result = vm.call(.{ .call = .{ .caller = origin, .to = chain, .value = 0, .input = &.{}, .gas = 30_000_000 } });
    try std.posix.setrlimit(.DATA, limit);
    defer result.deinit(allocator);

    try std.testing.expect(vm.host_failure == null);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u256, 1025), std.mem.readInt(u256, result.output[0..32], .big));
    // Resident memory stayed bounded too.
    try std.testing.expect(try status.kb("VmHWM") - peak_before < headroom_kb);
    try std.testing.expectEqual(@as(usize, 0), vm.frame_memory.in_use);
}

test "a memory commit the host refuses is a host failure and the next transaction runs" {
    if (builtin.os.tag != .linux) return;
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA9)) };
    const small = Address{ .bytes = @as([20]u8, @splat(0xB9)) };
    const large = Address{ .bytes = @as([20]u8, @splat(0xC9)) };
    const sized = Address{ .bytes = @as([20]u8, @splat(0xD9)) };

    // MSTORE(0, 1); STOP and MSTORE(0x200000, 1); SSTORE(0, 1); STOP.
    const small_code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x52, 0x00 };
    const large_code = [_]u8{ 0x60, 0x01, 0x62, 0x20, 0x00, 0x00, 0x52, 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 };
    // MSTORE(0x20, 1); SSTORE(0, 1); STOP, padded to the length of `large_code`:
    // the first call of a code allocates its cache entry by code length.
    const sized_code = [_]u8{ 0x60, 0x01, 0x60, 0x20, 0x52, 0x60, 0x01, 0x60, 0x00, 0x55, 0x00, 0x00, 0x00 };

    var db = evm.Database.init(allocator);
    defer db.deinit();
    for ([_]struct { address: Address, code: []const u8 }{
        .{ .address = small, .code = &small_code },
        .{ .address = large, .code = &large_code },
        .{ .address = sized, .code = &sized_code },
    }) |contract| {
        var account = evm.Account.zero();
        account.code_hash = try db.set_code(contract.code);
        try db.set_account(contract.address.bytes, account);
    }
    var vm = try PooledVm.init(allocator, &db, evm.BlockInfo.init(), .{ .gas_limit = 30_000_000, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1 }, 0, origin);
    defer vm.deinit();

    // Two first transactions map the buffer, commit its first pages and make
    // every allocation a cold call of 13 bytes of code makes, so the refused
    // transaction below fails at the commit and nowhere else.
    for ([_]Address{ small, sized }) |target| {
        var warm = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 100_000 } });
        defer warm.deinit(allocator);
        try std.testing.expect(warm.success);
    }

    // A data-segment limit of one page: the kernel refuses every new writable
    // page, as strict overcommit does at the commit limit.
    const limit = try std.posix.getrlimit(.DATA);
    try std.posix.setrlimit(.DATA, .{ .cur = std.heap.pageSize(), .max = limit.max });
    var refused = vm.call(.{ .call = .{ .caller = origin, .to = large, .value = 0, .input = &.{}, .gas = 20_000_000 } });
    const failure = vm.host_failure;
    try std.posix.setrlimit(.DATA, limit);
    defer refused.deinit(allocator);

    // The host ran out of memory: not a transaction outcome, and no state changed.
    try std.testing.expect(!refused.success);
    try std.testing.expect(failure != null);
    try std.testing.expect(std.mem.startsWith(u8, refused.error_info orelse "", "host failure"));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(large.bytes, 0));
    try std.testing.expectEqual(@as(usize, 0), vm.frame_memory.in_use);
    try std.testing.expectEqual(@as(usize, 0), vm.frame_stacks.in_use);

    // With the limit lifted the same transaction succeeds on the same buffer.
    var retried = vm.call(.{ .call = .{ .caller = origin, .to = large, .value = 0, .input = &.{}, .gas = 20_000_000 } });
    defer retried.deinit(allocator);
    try std.testing.expect(retried.success);
    try std.testing.expect(vm.host_failure == null);
    try std.testing.expectEqual(@as(u256, 1), try db.get_storage(large.bytes, 0));
}

test "frames that revert, halt or run out of gas give their stack and memory back" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xAA)) };
    const reverting = Address{ .bytes = @as([20]u8, @splat(0xBA)) };
    const halting = Address{ .bytes = @as([20]u8, @splat(0xCA)) };
    const starving = Address{ .bytes = @as([20]u8, @splat(0xDA)) };

    // Each recurses while calldata byte 0 (a countdown the caller decrements) is
    // nonzero, growing memory on the way, then ends the innermost frame its own
    // way. The enclosing frames ignore the failure and stop.
    //   MSTORE(0x1000, 1)
    //   if CALLDATALOAD(0) == 0 goto end
    //   MSTORE(0, CALLDATALOAD(0) - (1 << 248)); CALL(GAS - 5000, self, 0, 0, 32, 0, 0); STOP
    //   end: <ending>
    const prefix = [_]u8{
        0x60, 0x01, 0x61, 0x10, 0x00, 0x52, // MSTORE(0x1000, 1)
        0x60, 0x00, 0x35, 0x15, 0x60, 0x47, 0x57, // CALLDATALOAD(0) ISZERO PUSH1 end JUMPI
        0x7F, 0x01,
    } ++ @as([31]u8, @splat(0)) ++ [_]u8{
        0x60, 0x00, 0x35, 0x03, 0x60, 0x00, 0x52, // MSTORE(0, CALLDATALOAD(0) - 2^248)
        0x60, 0x00, 0x60, 0x00, 0x60, 0x20, 0x60, 0x00, 0x60, 0x00, 0x30, // 0 0 32 0 0 ADDRESS
        0x61, 0x13, 0x88, 0x5A, 0x03, 0xF1, 0x00, // GAS - 5000, CALL, STOP
    };
    if (prefix.len != 0x47) @compileError("the end label must follow the prefix");
    const revert_code = prefix ++ [_]u8{ 0x5B, 0x60, 0x00, 0x60, 0x00, 0xFD }; // JUMPDEST REVERT(0, 0)
    const halt_code = prefix ++ [_]u8{ 0x5B, 0xFE }; // JUMPDEST INVALID
    const starve_code = prefix ++ [_]u8{ 0x5B, 0x5B, 0x60, 0x48, 0x56 }; // JUMPDEST; loop: JUMPDEST JUMP loop

    const Vm = evm.Evm(.{ .eips = .{ .hardfork = .BYZANTIUM } });
    var db = evm.Database.init(allocator);
    defer db.deinit();
    for ([_]struct { address: Address, code: []const u8 }{
        .{ .address = reverting, .code = &revert_code },
        .{ .address = halting, .code = &halt_code },
        .{ .address = starving, .code = &starve_code },
    }) |contract| {
        var account = evm.Account.zero();
        account.code_hash = try db.set_code(contract.code);
        try db.set_account(contract.address.bytes, account);
    }
    var vm = try Vm.init(allocator, &db, evm.BlockInfo.init(), .{ .gas_limit = 30_000_000, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1 }, 0, origin);
    defer vm.deinit();

    // Depth 0 ends the transaction's own frame; deeper chains end a nested one.
    for ([_]u8{ 0, 1, 5, 40 }) |depth| {
        for ([_]Address{ reverting, halting, starving, reverting }) |to| {
            var input = @as([32]u8, @splat(0));
            input[0] = depth;
            var result = vm.call(.{ .call = .{ .caller = origin, .to = to, .value = 0, .input = &input, .gas = 3_000_000 } });
            defer result.deinit(allocator);
            try std.testing.expect(vm.host_failure == null);
            // Only the frame that ends abnormally fails: a nested one is ignored.
            try std.testing.expectEqual(depth != 0, result.success);
            try std.testing.expectEqual(@as(usize, 0), vm.frame_stacks.in_use);
            try std.testing.expectEqual(@as(usize, 0), vm.frame_memory.in_use);
            try std.testing.expect(vm.frame_stacks.stacks.items.len <= 41);
            try std.testing.expect(vm.frame_memory.buffers.items.len <= Vm.FrameMemory.max_retained_buffers);
            if (Vm.FrameMemory.enabled and depth == 40) {
                try std.testing.expectEqual(Vm.FrameMemory.max_retained_buffers, vm.frame_memory.buffers.items.len);
            }
        }
    }
}
