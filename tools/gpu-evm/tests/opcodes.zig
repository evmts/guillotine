//! Device tests of the interpreter: every opcode group with results and gas from the specification,
//! compared with the CPU executor.
//!
//!   tools/gpu-evm/ref/build.sh
//!   GE_LINK=.scratch/ref/libguillotine_ref.dylib tools/gpu-evm/dev.sh test tests/opcodes.zig shaders/exec_interp.metal
const std = @import("std");
const gpu = @import("gpu");
const c = @import("opcodes_check.zig");
const assemble = @import("opcodes_asm.zig").assemble;
const types = gpu.types;

test {
    _ = @import("opcodes_asm.zig");
    _ = @import("opcodes_arith.zig");
    _ = @import("opcodes_memory.zig");
    _ = @import("opcodes_env.zig");
    _ = @import("opcodes_flow.zig");
    _ = @import("opcodes_storage.zig");
    _ = @import("opcodes_call.zig");
    _ = @import("opcodes_create.zig");
    _ = @import("opcodes_lane.zig");
    _ = @import("opcodes_fuzz.zig");
}

test "stack operations across control flow and aligned memory growth" {
    const data = [_]u8{ 0xaa, 0xbb, 0xcc, 0xdd, 0x11, 0x22, 0x33, 0x44 };
    const top_word: u256 = (@as(u256, 0xaabbccdd_11223344) << 192);
    const shifted_word: u256 = (@as(u256, 0x11223344) << 224);
    try c.check(.osaka, &.{}, &.{
        // Leave live entries below the operands of POP, MSTORE and JUMPI.
        .{ .code = "10 20 30 40 POP POP SWAP1 RET", .word = 10 },
        .{ .code = "10 20 30 40 POP POP DUP1 RET", .word = 20 },
        .{ .code = "10 20 30 40 POP POP DUP2 RET", .word = 10 },
        .{ .code = "10 20 30 40 POP POP ADD RET", .word = 30 },
        .{ .code = "10 20 30 40 POP POP PUSH1 5 ADD RET", .word = 25 },
        .{ .code = "10 20 30 40 POP POP DIV RET", .word = 2 },
        .{ .code = "10 20 DIV RET", .word = 2 },
        // Exercise SWAP and DUP at several stack depths.
        .{ .code = "10 20 30 ADD SWAP1 RET", .word = 10 },
        .{ .code = "10 20 30 ADD DUP2 RET", .word = 10 },
        .{ .code = "10 20 30 40 POP SWAP2 RET", .word = 10 },
        .{ .code = "10 20 30 SWAP2 POP RET", .word = 20 },
        .{ .code = "10 20 30 DUP3 SWAP1 POP RET", .word = 10 },
        // Exercise aligned memory expansion on reads and writes.
        .{ .code = "PUSH1 0x80 PUSH1 0x40 MSTORE 0 MLOAD 32 MLOAD OR 64 MLOAD ADD MSIZE ADD RET", .word = 0xe0 },
        .{ .code = "PUSH1 0x60 MLOAD MSIZE ADD RET", .word = 0x80 },
        .{ .code = "1 PUSH1 0xc0 MSTORE MSIZE RET", .word = 0xe0 },
        .{ .code = "1 PUSH1 0xe0 MSTORE MSIZE RET", .word = 0x100 },
        .{ .code = "1 PUSH1 0x40 MSTORE 2 PUSH1 0x80 MSTORE PUSH1 0x40 MLOAD PUSH1 0x80 MLOAD ADD MSIZE ADD RET", .word = 0xa3 },
        // Read calldata at an immediate offset.
        .{ .code = "PUSH0 CALLDATALOAD RET", .data = &data, .word = top_word },
        .{ .code = "PUSH1 4 CALLDATALOAD RET", .data = &data, .word = shifted_word },
        .{ .code = "PUSH1 32 CALLDATALOAD RET", .data = &data, .word = 0 },
    });
}

test "PUSH0 through PUSH4 and conditional jumps across bytecode alignments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const print = std.fmt.allocPrint;
    var wants: std.ArrayList(c.Want) = .empty;

    const max: u256 = std.math.maxInt(u256);
    const bases = [_]u256{ 0, 1, 0xffffffff, 1 << 32, (1 << 32) + 1, 1 << 255, max };
    const imms = [_]struct { width: usize, val: u32 }{
        .{ .width = 0, .val = 0 },
        .{ .width = 1, .val = 1 },
        .{ .width = 1, .val = 0xe0 },
        .{ .width = 2, .val = 0x0100 },
        .{ .width = 4, .val = 0xa9059cbb },
        .{ .width = 4, .val = 0xffffffff },
    };

    for (bases) |x| {
        for (imms) |imm| {
            const k: u256 = imm.val;
            const push = if (imm.width == 0)
                "PUSH0"
            else
                try print(arena, "PUSH{d} {d}", .{ imm.width, imm.val });
            const shl_res: u256 = if (imm.val >= 256) 0 else x << @as(u8, @intCast(imm.val));
            const shr_res: u256 = if (imm.val >= 256) 0 else x >> @as(u8, @intCast(imm.val));
            const cases = [_]struct { op: []const u8, word: u256 }{
                .{ .op = "ADD", .word = x +% k },
                .{ .op = "MUL", .word = x *% k },
                .{ .op = "SUB", .word = k -% x },
                .{ .op = "SWAP1 SUB", .word = x -% k },
                .{ .op = "LT", .word = @intFromBool(k < x) },
                .{ .op = "GT", .word = @intFromBool(k > x) },
                .{ .op = "EQ", .word = @intFromBool(k == x) },
                .{ .op = "AND", .word = k & x },
                .{ .op = "OR", .word = k | x },
                .{ .op = "XOR", .word = k ^ x },
                .{ .op = "SHL", .word = shl_res },
                .{ .op = "SHR", .word = shr_res },
            };
            for (cases) |entry| {
                const code = try print(arena, "PUSH32 {d} {s} {s} RET", .{ x, push, entry.op });
                try wants.append(arena, .{ .code = code, .word = entry.word });
            }
        }
    }

    // Move each sequence through eight instruction alignments.
    const pad_bytes = "5b5b5b5b5b5b5b";
    for (0..8) |align_off| {
        const pad = if (align_off == 0) "" else try print(arena, "x{s}", .{pad_bytes[0 .. 2 * align_off]});
        try wants.append(arena, .{
            .code = try print(arena, "{s} PUSH4 0xa9059cbb DUP1 PUSH4 0xa9059cbb EQ @ok JUMPI INVALID :ok POP 7 RET", .{pad}),
            .word = 7,
        });
        try wants.append(arena, .{
            .code = try print(arena, "{s} PUSH4 0x00010005 PUSH4 0x00010000 SWAP1 SUB RET", .{pad}),
            .word = 5,
        });
        try wants.append(arena, .{
            .code = try print(arena, "{s} 0 ISZERO @ok JUMPI INVALID :ok 11 RET", .{pad}),
            .word = 11,
        });
        try wants.append(arena, .{
            .code = try print(arena, "{s} PUSH32 {d} ISZERO PUSH2 0x1234 JUMPI 12 RET", .{ pad, @as(u256, 1) << 255 }),
            .word = 12,
        });
    }

    // Underflow, invalid jump, last-byte JUMPDEST, and full-stack overflow checks on adjacent operations.
    try wants.appendSlice(arena, &.{
        .{ .code = "PUSH1 1 SWAP1 SUB", .status = .stack_underflow },
        .{ .code = "PUSH1 1 ADD", .status = .stack_underflow },
        .{ .code = "PUSH1 0 MSTORE", .status = .stack_underflow },
        .{ .code = "PUSH1 1 JUMPI", .status = .stack_underflow },
        .{ .code = "0 ISZERO PUSH2 0x1234 JUMPI", .status = .invalid_jump },
        .{ .code = "1 PUSH2 0x1234 JUMPI", .status = .invalid_jump },
        .{ .code = "0 PUSH2 0x1234 JUMPI 9 RET", .word = 9 },
        .{ .code = "@end JUMP INVALID :end", .out = "" },
    });

    var full: std.ArrayList(u8) = .empty;
    for (0..1024) |_| try full.appendSlice(arena, "PUSH1 1 ");
    var almost: std.ArrayList(u8) = .empty;
    for (0..1023) |_| try almost.appendSlice(arena, "PUSH1 1 ");
    try wants.appendSlice(arena, &.{
        .{ .code = try std.mem.concat(arena, u8, &.{ full.items, "ISZERO @end JUMPI :end STOP" }), .status = .stack_overflow },
        .{ .code = try std.mem.concat(arena, u8, &.{ full.items, "@end JUMP :end STOP" }), .status = .stack_overflow },
        .{ .code = try std.mem.concat(arena, u8, &.{ full.items, "PUSH1 1 SWAP1 SUB" }), .status = .stack_overflow },
        .{ .code = try std.mem.concat(arena, u8, &.{ almost.items, "ISZERO @end JUMPI :end STOP" }), .out = "" },
        .{ .code = try std.mem.concat(arena, u8, &.{ almost.items, "POP 0 ISZERO @end JUMPI INVALID :end STOP" }), .out = "" },
    });

    try c.check(.osaka, &.{}, wants.items);
}

test "step count and output are independent of suspension budget" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const program =
        "PUSH1 0x80 PUSH1 0x40 MSTORE " ++
        "CALLVALUE DUP1 ISZERO @ok JUMPI PUSH0 DUP1 REVERT :ok POP " ++
        "PUSH0 CALLDATALOAD PUSH1 0xe0 SHR " ++
        "DUP1 PUSH4 0x11111111 EQ @wrong JUMPI " ++
        "DUP1 PUSH4 0xa9059cbb EQ @go JUMPI " ++
        ":wrong PUSH0 DUP1 REVERT " ++
        ":go POP " ++
        "PUSH1 0x04 CALLDATALOAD " ++
        ":loop PUSH1 1 SWAP1 SUB DUP1 @loop JUMPI POP " ++
        "PUSH1 0x40 MLOAD RET";

    var calldata: [36]u8 = @splat(0);
    calldata[0] = 0xa9;
    calldata[1] = 0x05;
    calldata[2] = 0x9c;
    calldata[3] = 0xbb;
    calldata[35] = 25;

    const code = try assemble(arena, program);
    const accounts = [_]types.Account{
        .{ .address = c.address(c.sender_base), .balance = 1 << 100 },
        .{ .address = c.address(c.target_base), .nonce = 1, .code = code },
    };
    const txs = [_]types.Transaction{.{
        .from = c.address(c.sender_base),
        .to = c.address(c.target_base),
        .gas_limit = 21_000 + 200_000,
        .max_fee = c.price,
        .data = &calldata,
    }};
    const groups = [_]u32{1};

    const host = try c.hostOf(.osaka);
    try host.state.load(&accounts);
    try host.run(.{ .txs = &txs, .groups = &groups, .block = c.block }, .{ .lanes = 32, .budget = 100_000 });
    try std.testing.expectEqual(@as(u32, 1), host.dispatches);
    const baseline = host.raw(0);
    const want_out = try arena.dupe(u8, host.output(0));
    try std.testing.expectEqual(@as(u32, 1), baseline.status);
    try std.testing.expectEqual(@as(u32, 211), baseline.steps);
    try std.testing.expectEqual(@as(u256, 0x80), std.mem.readInt(u256, want_out[0..32], .big));

    for ([_]u32{ 5, 7, 13, 70, 95 }) |budget| {
        try host.state.load(&accounts);
        try host.run(.{ .txs = &txs, .groups = &groups, .block = c.block }, .{ .lanes = 32, .budget = budget });
        try std.testing.expect(host.dispatches > 1);
        const got = host.raw(0);
        try std.testing.expectEqual(baseline.status, got.status);
        try std.testing.expectEqual(baseline.gas_used, got.gas_used);
        try std.testing.expectEqual(baseline.steps, got.steps);
        try std.testing.expectEqualSlices(u8, want_out, host.output(0));
    }
}
