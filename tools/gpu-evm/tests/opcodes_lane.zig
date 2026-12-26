//! Lane limits, the step budget and lanes that wait for another dispatch.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("opcodes_check.zig");
const hosts = @import("opcodes_host.zig");
const assemble = @import("opcodes_asm.zig").assemble;
const abi = gpu.abi;
const types = gpu.types;

/// Runs programs, one group each, and returns the host with the raw receipts.
fn run(arena: std.mem.Allocator, programs: []const []const u8, gas: u64, caps: hosts.Caps) !*hosts.Host {
    const host = try c.hostOf(.osaka);
    const accounts = try arena.alloc(types.Account, programs.len * 2);
    const txs = try arena.alloc(types.Transaction, programs.len);
    const groups = try arena.alloc(u32, programs.len);
    @memset(groups, 1);
    for (programs, txs, 0..) |text, *tx, i| {
        const from = c.address(c.sender_base + i);
        const to = c.address(c.target_base + i);
        accounts[2 * i] = .{ .address = from, .balance = 1 << 100 };
        accounts[2 * i + 1] = .{ .address = to, .nonce = 1, .code = try assemble(arena, text) };
        tx.* = .{ .from = from, .to = to, .gas_limit = 21_000 + gas, .max_fee = c.price };
    }
    try host.state.load(accounts);
    try host.run(.{ .txs = txs, .groups = groups, .block = c.block }, caps);
    return host;
}

const counter = "PUSH3 {d} :loop 1 SWAP1 SUB DUP1 @loop JUMPI 7 RET";

test "a group that does not fit asks for a larger lane" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const small: hosts.Caps = .{
        .lanes = 32,
        .stack = 32,
        .memory = 1024,
        .accounts = 5,
        .slots = 4,
        .journal = 24,
        .frames = 3,
        .logs = 32,
        .code = 256,
        .budget = 4000,
        .flags = 0,
    };
    const Row = struct { u32, []const u8 };
    const rows = [_]Row{
        .{ 1, "5 RET" },
        .{ 96, "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33" },
        .{ 1, "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31" },
        .{ 97, "1 1024 MSTORE" },
        .{ 1, "1 992 MSTORE" },
        .{ 98, "0x100 BALANCE 0x101 BALANCE 0x102 BALANCE 0x103 BALANCE 0x104 BALANCE 0x105 BALANCE" },
        .{ 98, "0 SLOAD 1 SLOAD 2 SLOAD 3 SLOAD 4 SLOAD" },
        .{ 99, ":l 1 0 SSTORE 0 0 SSTORE @l JUMP" },
        .{ 100, "0 0 0 0 0 ADDRESS GAS CALL" },
        .{ 101, ":l @l JUMP" },
        .{ 102, ":l 32 0 LOG0 @l JUMP" },
        .{ 106, "PUSH2 512 0 0 CREATE" },
        .{ 1, "6 RET" },
    };
    var programs: [rows.len][]const u8 = undefined;
    for (rows, &programs) |row, *text| text.* = row[1];
    const host = try run(arena, &programs, 1_000_000, small);
    for (rows, 0..) |row, i| {
        const status = host.raw(i).status;
        if (status != row[0]) std.debug.print("\"{s}\": status {d}, not {d}\n", .{ row[1], status, row[0] });
        try std.testing.expectEqual(row[0], status);
    }
}

test "a suspended lane continues where it stopped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const texts = [_][]const u8{
        try std.fmt.allocPrint(arena, counter, .{20_000}),
        "0 TLOAD 1 ADD 0 TSTORE 0 0 0 0 0 ADDRESS GAS CALL POP 0 TLOAD RET",
        "PUSH2 500 :l DUP1 DUP1 32 MUL MSTORE 1 SWAP1 SUB DUP1 @l JUMPI PUSH2 16000 0 KECCAK256 RET",
        "PUSH2 300 :l DUP1 DUP1 SSTORE 1 SWAP1 SUB DUP1 @l JUMPI 7 SLOAD RET",
        "PUSH1 200 :l DUP1 0 MSTORE DUP1 32 0 LOG1 1 SWAP1 SUB DUP1 @l JUMPI 7 RET",
        "PUSH1 90 :l 0 0 0 CREATE POP 1 SWAP1 SUB DUP1 @l JUMPI 7 RET",
        "PUSH1 100 :l 32 0 32 0 0 2 GAS CALL POP 1 SWAP1 SUB DUP1 @l JUMPI 0 MLOAD RET",
        "INVALID",
    };
    // Many lanes with different programs, so that some wait and others do not.
    var programs: [40][]const u8 = undefined;
    for (&programs, 0..) |*text, i| text.* = texts[i % texts.len];
    var caps: hosts.Caps = .{ .lanes = 64, .frames = 600, .stack = 8192, .slots = 512, .journal = 4096, .accounts = 128, .logs = 1 << 14 };
    const host = try run(arena, &programs, 8_000_000, caps);
    try std.testing.expectEqual(@as(u32, 1), host.dispatches);
    var want: [programs.len]abi.Receipt = undefined;
    var outputs: [programs.len][]const u8 = undefined;
    for (&want, &outputs, 0..) |*receipt, *out, i| {
        receipt.* = host.raw(i);
        out.* = try arena.dupe(u8, host.output(i));
        try std.testing.expectEqual(@as(u32, if (i % texts.len == 7) 7 else 1), receipt.status);
    }
    for ([_]u32{ 200, 1000, 7777, 50_000 }) |budget| {
        caps.budget = budget;
        _ = try run(arena, &programs, 8_000_000, caps);
        try std.testing.expect(host.dispatches > 1);
        for (want, outputs, 0..) |receipt, out, i| {
            const got = host.raw(i);
            try std.testing.expectEqual(receipt.status, got.status);
            try std.testing.expectEqual(receipt.gas_used, got.gas_used);
            try std.testing.expectEqual(receipt.gas_refund, got.gas_refund);
            try std.testing.expectEqual(receipt.steps, got.steps);
            try std.testing.expectEqual(receipt.log_count, got.log_count);
            try std.testing.expectEqualSlices(u8, out, host.output(i));
        }
    }
}

test "a transaction with 16 million gas runs in short dispatches" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gas = (1 << 24) - 21_000;
    const programs = [_][]const u8{
        ":loop @loop JUMP",
        "PUSH3 600000 :loop 1 SWAP1 SUB DUP1 @loop JUMPI 7 RET",
    };
    const caps: hosts.Caps = .{ .lanes = 32, .budget = 1 << 18 };
    const host = try run(arena, &programs, gas, caps);
    try std.testing.expectEqual(@as(u32, @backingInt(types.Status.out_of_gas)), host.raw(0).status);
    try std.testing.expectEqual(@as(u32, 1 << 24), host.raw(0).gas_used);
    try std.testing.expectEqual(@as(u32, 1), host.raw(1).status);
    try std.testing.expectEqual(@as(u32, 1 + 600_000 * 7 + 6), host.raw(1).steps);
    // 1.4 million rounds of three opcodes.
    try std.testing.expect(host.raw(0).steps > 4_000_000);
    try std.testing.expect(host.dispatches > 10);
    const longest = host.gpu_ns / host.dispatches;
    if (longest > 200_000_000) return error.DispatchTooLong;
}

test "stack and memory across boundaries, nested calls, precompiles and suspension" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const programs = [_][]const u8{
        // Stack depth 15 with DUP, SWAP and ADD.
        "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 DUP15 SWAP14 ADD ADD ADD ADD ADD ADD ADD ADD ADD ADD ADD ADD ADD ADD ADD RET",
        // Memory accesses across the 0xa0 boundary with MSTORE, MSTORE8, MLOAD, MCOPY (fwd + bwd overlap).
        "0x11223344 0x80 MSTORE 0x55667788 0xa0 MSTORE 0xab 0x9f MSTORE8 0xcd 0xa0 MSTORE8 32 0x90 0xb0 MCOPY 32 0x88 0x90 MCOPY 32 0x90 0x88 MCOPY 0x88 MLOAD 0xb0 MLOAD XOR RET",
        // KECCAK256 across 32B aligned, 64B aligned, 32B unaligned, 64B straddling 0x80->0xc0, and 65B.
        "0xaa 0 MSTORE 0xbb 0x20 MSTORE 0x20 0 KECCAK256 0x40 0 KECCAK256 XOR 0x20 1 KECCAK256 XOR 0xcc 0x80 MSTORE 0xdd 0xa0 MSTORE 0x40 0x80 KECCAK256 XOR 0x41 0 KECCAK256 XOR RET",
        // LOG1 aligned 32B (0x80) and straddling 40B (0x8c) + RETURN straddling 0x80..0xa8.
        "0x1234 0x80 MSTORE 0x5678 0xa0 MSTORE 0x777 32 0x80 LOG1 0x888 40 0x8c LOG1 40 0x8c RETURN",
        // Precompiles SHA256 (0x02) and IDENTITY (0x04) read 0x00..0x3f and write 0x80..0x9f.
        "0xdeadbeef 0 MSTORE 0xcafebabe 0x20 MSTORE 32 0x80 64 0 2 GAS STATICCALL POP 32 0x60 32 0x80 4 GAS STATICCALL POP 0x60 MLOAD RET",
    };
    var caps: hosts.Caps = .{ .lanes = 32, .budget = 1 << 16 };
    const host = try run(arena, &programs, 2_000_000, caps);
    try std.testing.expectEqual(@as(u32, 1), host.dispatches);
    var want: [programs.len]abi.Receipt = undefined;
    var outputs: [programs.len][]const u8 = undefined;
    for (&want, &outputs, 0..) |*receipt, *out, i| {
        receipt.* = host.raw(i);
        out.* = try arena.dupe(u8, host.output(i));
        try std.testing.expectEqual(@as(u32, 1), receipt.status);
    }
    // Verify stack sum == 1 + 2 + ... + 15 + 1 = 121 (DUP15 copies bottom item 1, SWAP14 swaps, 15 ADDs sum 16 items).
    try std.testing.expectEqual(@as(u256, 121), std.mem.readInt(u256, outputs[0][0..32], .big));
    // Verify aligned + straddling RETURN produced 40 bytes and 2 logs.
    try std.testing.expectEqual(@as(usize, 40), outputs[3].len);
    try std.testing.expectEqual(@as(u32, 2), want[3].log_count);

    // Tight budgets exercise stack and memory across suspensions.
    for ([_]u32{ 12, 25, 80 }) |budget| {
        caps.budget = budget;
        _ = try run(arena, &programs, 2_000_000, caps);
        try std.testing.expect(host.dispatches > 1);
        for (want, outputs, 0..) |receipt, out, i| {
            const got = host.raw(i);
            try std.testing.expectEqual(receipt.status, got.status);
            try std.testing.expectEqual(receipt.gas_used, got.gas_used);
            try std.testing.expectEqual(receipt.steps, got.steps);
            try std.testing.expectEqual(receipt.log_count, got.log_count);
            try std.testing.expectEqualSlices(u8, out, host.output(i));
        }
    }
}

test "PUSH before jumps, memory and calldata operations preserves steps and faults" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const programs = [_][]const u8{
        // Fused PUSH1 MSTORE (growth to 0x60), PUSH1 MLOAD (0x40), PUSH0 CALLDATALOAD, PUSH2 JUMP, untaken & taken PUSH2 JUMPI.
        "0x80 0x40 MSTORE 0x40 MLOAD 0 CALLDATALOAD ADD 0 @bad JUMPI @next JUMP :bad INVALID :next 1 @done JUMPI INVALID :done RET",
        // Stack underflow on PUSH1 JUMPI (only 1 item on stack after PUSH1).
        "PUSH1 0 JUMPI",
        // Stack underflow on PUSH0 MSTORE (only 1 item on stack after PUSH0).
        "PUSH0 MSTORE",
        // Invalid jump on PUSH1 JUMP.
        "PUSH1 99 JUMP",
        // Invalid jump on taken PUSH1 JUMPI.
        "1 PUSH1 99 JUMPI",
        // Untaken PUSH1 JUMPI to invalid target succeeds.
        "0 PUSH1 99 JUMPI 42 RET",
    };
    const host = try run(arena, &programs, 500_000, .{ .lanes = 32, .budget = 1 << 16 });
    try std.testing.expectEqual(@as(u32, 1), host.raw(0).status);
    try std.testing.expectEqual(@as(u256, 0x80), std.mem.readInt(u256, host.output(0)[0..32], .big));
    // Program 0 opcodes: PUSH1(1) PUSH1(2) MSTORE(3) PUSH1(4) MLOAD(5) PUSH0(6) CALLDATALOAD(7) ADD(8)
    // PUSH0(9) PUSH2(10) JUMPI(11) PUSH2(12) JUMP(13) JUMPDEST(14) PUSH1(15) PUSH2(16) JUMPI(17) JUMPDEST(18) RET expands to PUSH0 MSTORE PUSH1 PUSH0 RETURN, five more steps.
    try std.testing.expectEqual(@as(u32, 23), host.raw(0).steps);
    try std.testing.expectEqual(@as(u32, @backingInt(types.Status.stack_underflow)), host.raw(1).status);
    try std.testing.expectEqual(@as(u32, @backingInt(types.Status.stack_underflow)), host.raw(2).status);
    try std.testing.expectEqual(@as(u32, @backingInt(types.Status.invalid_jump)), host.raw(3).status);
    try std.testing.expectEqual(@as(u32, @backingInt(types.Status.invalid_jump)), host.raw(4).status);
    try std.testing.expectEqual(@as(u32, 1), host.raw(5).status);
    try std.testing.expectEqual(@as(u256, 42), std.mem.readInt(u256, host.output(5)[0..32], .big));

    // Narrow memory (64B) must still report GE_ST_RETRY_MEMORY (97) on PUSH1 0x40 MSTORE.
    const narrow_caps: hosts.Caps = .{ .lanes = 32, .memory = 64, .flags = 0 };
    const host_narrow = try run(arena, &.{"0x80 0x40 MSTORE"}, 100_000, narrow_caps);
    try std.testing.expectEqual(@as(u32, 97), host_narrow.raw(0).status);
}
