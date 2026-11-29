//! Values that stay in registers across blocks: loop headers that take their
//! top items in registers, the edges that pass them, blocks that continue the
//! virtual stack of a JUMPI, and the inline forms loops lean on (MCOPY of a
//! constant size, ADD and SUB of a small constant). Every program runs in the
//! AArch64 simulator, natively where possible, and against the reference
//! interpreter.

const std = @import("std");
const jit = @import("jit");
const support = @import("support.zig").Support(jit);

const testing = std.testing;
const ExitCode = jit.ExitCode;

fn word(value: u256) [32]u8 {
    var raw: [32]u8 = undefined;
    std.mem.writeInt(u256, &raw, value, .big);
    return raw;
}

test "fibonacci and factorial loops: every count, and out of gas at every point" {
    const allocator = testing.allocator;
    // PUSH0 CALLDATALOAD PUSH0 PUSH1 1 | JUMPDEST DUP3 ISZERO PUSH1 exit JUMPI | body PUSH1 5 JUMP | exit: return b
    const fibonacci = [_]u8{
        0x5F, 0x35, 0x5F, 0x60, 0x01, 0x5B, 0x82, 0x15, 0x60, 0x1A, 0x57, 0x81, 0x81,
        0x01, 0x91, 0x50, 0x90, 0x91, 0x60, 0x01, 0x90, 0x03, 0x91, 0x60, 0x05, 0x56,
        0x5B, 0x91, 0x50, 0x50, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3,
    };
    const factorial = [_]u8{
        0x5F, 0x35, 0x5F, 0x60, 0x01, 0x5B, 0x82, 0x15, 0x60, 0x1B, 0x57, 0x90, 0x60,
        0x01, 0x01, 0x80, 0x91, 0x02, 0x91, 0x60, 0x01, 0x90, 0x03, 0x91, 0x60, 0x05,
        0x56, 0x5B, 0x91, 0x50, 0x50, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3,
    };
    for ([_]u64{ 0, 1, 2, 3, 10, 400 }) |count| {
        const calldata = word(count);
        var a: u256 = 0;
        var b: u256 = 1;
        var product: u256 = 1;
        for (0..count) |index| {
            const sum = a +% b;
            a = b;
            b = sum;
            product *%= index + 1;
        }
        var fib = try support.expectSame(allocator, &fibonacci, 1_000_000, &calldata, .{});
        defer fib.deinit(allocator);
        try testing.expectEqual(ExitCode.return_ok, fib.code);
        try testing.expectEqualSlices(u8, &word(b), fib.output);
        var fac = try support.expectSame(allocator, &factorial, 1_000_000, &calldata, .{});
        defer fac.deinit(allocator);
        try testing.expectEqual(ExitCode.return_ok, fac.code);
        try testing.expectEqualSlices(u8, &word(product), fac.output);
    }
    // Three iterations cost 240 gas (10 to set up, 63 per turn, 20 for the
    // last test, 21 to return). Every smaller limit halts in a different
    // block or segment, including the loop header's register entry.
    const calldata = word(3);
    var gas: i64 = 0;
    while (gas <= 250) : (gas += 1) {
        var out = try support.expectSame(allocator, &fibonacci, gas, &calldata, .{});
        defer out.deinit(allocator);
        try testing.expectEqual(gas < 240, out.code.isExceptional());
    }
}

test "a loop header is entered by fall-through, static jump, dynamic jump and from a short window" {
    const allocator = testing.allocator;
    const first: u256 = (0x1111 << 192) | (0x2222 << 128) | (0x3333 << 64) | 0x4444;
    const second: u256 = (0xAAAA << 192) | (0xBBBB << 128) | (0xCCCC << 64) | 0xDDDD;
    const Entry = enum { fall, static, dynamic, short, underflow };
    for (std.enums.values(Entry)) |entry| {
        var program = support.Asm{ .allocator = allocator };
        defer program.deinit();
        // Stack: [count, first, second], except that `underflow` leaves out
        // the count the header reads.
        if (entry != .underflow) try program.op(&.{ 0x60, 0x20, 0x35 });
        try program.push(first);
        try program.push(second);
        switch (entry) {
            .fall => {},
            .static => {
                try program.pushLabel(0);
                try program.op(&.{0x56});
            },
            // The destination comes from calldata, so it goes through the
            // jump table to the header's in-memory entry.
            .dynamic, .underflow => try program.op(&.{ 0x5F, 0x35, 0x56 }),
            .short => {
                // An empty block in between: its window holds no item when
                // it falls into the header.
                try program.pushLabel(2);
                try program.op(&.{0x56});
                try program.mark(2);
            },
        }
        // header: JUMPDEST DUP3 ISZERO PUSH exit JUMPI
        try program.mark(0);
        try program.op(&.{ 0x82, 0x15 });
        try program.pushLabel(1);
        try program.op(&.{0x57});
        // body: count -= 1; second += first; swap the two; back to the header.
        try program.op(&.{ 0x91, 0x60, 0x01, 0x90, 0x03, 0x91, 0x81, 0x01, 0x90 });
        try program.pushLabel(0);
        try program.op(&.{0x56});
        try program.mark(1);
        try program.op(&.{0x00});
        const code = try program.finish();
        const header: u256 = program.labels[0].?;
        for ([_]u256{ 0, 1, 2, 7 }) |count| {
            var calldata: [64]u8 = undefined;
            @memcpy(calldata[0..32], &word(header));
            @memcpy(calldata[32..64], &word(count));
            var out = try support.expectSame(allocator, code, 100_000, &calldata, .{});
            defer out.deinit(allocator);
            if (entry == .underflow) {
                try testing.expectEqual(ExitCode.stack_underflow, out.code);
                continue;
            }
            var a = first;
            var b = second;
            for (0..@intCast(count)) |_| {
                const sum = a +% b;
                b = a;
                a = sum;
            }
            try testing.expectEqual(ExitCode.stop, out.code);
            // `stack` lists the top first.
            try testing.expectEqualSlices(u256, &.{ b, a, 0 }, out.stack);
        }
    }
}

test "back edges move carried items between registers: swaps, rotations, copies, constants, memory" {
    const allocator = testing.allocator;
    const x: u256 = (1 << 255) | (7 << 128) | (5 << 64) | 3;
    const y: u256 = std.math.maxInt(u256) - 9;
    const z: u256 = (0xFEED << 192) | 0xBEEF;
    // Each body permutes or rewrites the three items below the counter. The
    // header reads four items (DUP4), so its top three arrive in registers.
    const bodies = [_][]const u8{
        &.{0x90}, // SWAP1: a two-register cycle per limb
        &.{0x91}, // SWAP2
        &.{ 0x90, 0x91 }, // SWAP1 SWAP2: a three-way rotation
        &.{ 0x91, 0x90 }, // the opposite rotation
        &.{ 0x50, 0x80 }, // POP DUP1: two carried items share registers
        &.{ 0x50, 0x50, 0x80, 0x80 }, // all three share
        &.{ 0x50, 0x60, 0x2A }, // POP PUSH1 42: a carried constant
        &([_]u8{ 0x50, 0x50, 0x50, 0x5F, 0x61, 0x12, 0x34, 0x7F } ++ @as([32]u8, @splat(0xEE))), // three constants
        &.{ 0x82, 0x82, 0x82, 0x08, 0x90, 0x50 }, // DUP3 x3 ADDMOD SWAP1 POP: a helper call leaves the items in memory
        &.{ 0x81, 0x01, 0x90, 0x82, 0x18, 0x91, 0x19 }, // arithmetic into all three
        &.{ 0x80, 0x02, 0x91, 0x80, 0x02, 0x90 }, // two full multiplies: more values than registers
    };
    for (bodies) |body| {
        var program = support.Asm{ .allocator = allocator };
        defer program.deinit();
        try program.push(x);
        try program.push(y);
        try program.push(z);
        try program.op(&.{ 0x5F, 0x35 });
        // header: JUMPDEST DUP4 POP DUP1 ISZERO PUSH exit JUMPI, with the
        // counter on top and x, y, z below.
        try program.mark(0);
        try program.op(&.{ 0x83, 0x50, 0x80, 0x15 });
        try program.pushLabel(1);
        try program.op(&.{0x57});
        // counter -= 1, moved under the three items for the body.
        try program.op(&.{ 0x60, 0x01, 0x90, 0x03, 0x92, 0x91, 0x90 });
        try program.op(body);
        // The item that ended up on top goes back under the counter.
        try program.op(&.{ 0x90, 0x91, 0x92 });
        try program.pushLabel(0);
        try program.op(&.{0x56});
        try program.mark(1);
        try program.op(&.{0x00});
        const code = try program.finish();
        for ([_]u256{ 0, 1, 2, 3, 6 }) |count| {
            var out = try support.expectSame(allocator, code, 1_000_000, &word(count), .{});
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.stop, out.code);
            try testing.expectEqual(@as(usize, 4), out.stack.len);
        }
    }
}

test "a taken JUMPI writes back constants, registers and spilled values; the other side keeps them" {
    const allocator = testing.allocator;
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();
    // Twenty full-word register values (far more than there are registers),
    // with constants in between.
    for (0..20) |index| {
        try program.op(&.{ 0x60, 0x20, 0x35, 0x60, @intCast(index), 0x01 });
        if (index % 5 == 0) try program.push(@as(u256, 0xC0FFEE) << @intCast(index * 8));
    }
    try program.op(&.{ 0x60, 0x40, 0x35 });
    // JUMPI on calldata word 0; both sides read values from before it.
    try program.op(&.{ 0x5F, 0x35 });
    try program.pushLabel(0);
    try program.op(&.{0x57});
    try program.op(&.{ 0x01, 0x90, 0x02, 0x81, 0x18 });
    // A second JUMPI in the continued block, fused with a comparison.
    try program.op(&.{ 0x80, 0x60, 0x07, 0x10 });
    try program.pushLabel(1);
    try program.op(&.{ 0x57, 0x01, 0x01, 0x00 });
    try program.mark(0);
    try program.op(&.{ 0x02, 0x00 });
    try program.mark(1);
    try program.op(&.{ 0x03, 0x03, 0x00 });
    const code = try program.finish();
    for ([_]u256{ 0, 1 }) |taken| {
        for ([_]u256{ 0, 3, 1 << 70, std.math.maxInt(u256) }) |seed| {
            var calldata: [96]u8 = undefined;
            @memcpy(calldata[0..32], &word(taken));
            @memcpy(calldata[32..64], &word(seed));
            @memcpy(calldata[64..96], &word(seed ^ 0x55));
            var out = try support.expectSame(allocator, code, 1_000_000, &calldata, .{});
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.stop, out.code);
        }
    }
}

test "a block that continues after a JUMPI checks the stack below and above its window" {
    const allocator = testing.allocator;
    // `below` items, a jump to a fresh block whose window is empty, a JUMPI
    // that is not taken, then `pops` ADDs that reach under the window.
    for ([_]usize{ 0, 1, 3, 4, 5 }) |below| {
        var program = support.Asm{ .allocator = allocator };
        defer program.deinit();
        for (0..below) |index| try program.push(@as(u256, 1) << @intCast(60 * index + 3));
        try program.pushLabel(0);
        try program.op(&.{0x56});
        try program.mark(0);
        try program.op(&.{ 0x5F, 0x35 });
        try program.pushLabel(1);
        try program.op(&.{ 0x57, 0x01, 0x01, 0x01, 0x00 });
        try program.mark(1);
        try program.op(&.{0x00});
        var out = try support.expectSame(allocator, try program.finish(), 100_000, &word(0), .{});
        defer out.deinit(allocator);
        // Three ADDs need four items.
        try testing.expectEqual(if (below >= 4) ExitCode.stop else ExitCode.stack_underflow, out.code);
        if (below >= 4) try testing.expectEqual(below - 3, out.stack.len);
    }
    // 1020 items, a fresh block that pushes two and branches, then `extra`
    // pushes in the continued block: 1024 fits, 1025 does not.
    for ([_]usize{ 0, 1, 2, 3 }) |extra| {
        var program = support.Asm{ .allocator = allocator };
        defer program.deinit();
        for (0..1020) |_| try program.op(&.{0x5F});
        try program.pushLabel(0);
        try program.op(&.{0x56});
        try program.mark(0);
        try program.op(&.{ 0x60, 0x09, 0x60, 0x08, 0x5F, 0x35 });
        try program.pushLabel(1);
        try program.op(&.{0x57});
        for (0..extra) |_| try program.op(&.{0x80});
        try program.op(&.{0x00});
        try program.mark(1);
        try program.op(&.{0x00});
        var out = try support.expectSame(allocator, try program.finish(), 100_000, &word(0), .{});
        defer out.deinit(allocator);
        try testing.expectEqual(if (extra <= 2) ExitCode.stop else ExitCode.stack_overflow, out.code);
        if (extra <= 2) try testing.expectEqual(1022 + extra, out.stack.len);
    }
}

test "a long window is written back before the next block continues" {
    const allocator = testing.allocator;
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();
    // Ninety items live across three JUMPIs that are not taken.
    for (0..90) |index| try program.push(@as(u256, index + 1) << @intCast(index * 2));
    for (0..3) |_| {
        try program.op(&.{ 0x5F, 0x35 });
        try program.pushLabel(0);
        try program.op(&.{ 0x57, 0x01, 0x81, 0x18 });
    }
    try program.op(&.{0x00});
    try program.mark(0);
    try program.op(&.{0x00});
    const code = try program.finish();
    for ([_]u256{ 0, 1 }) |taken| {
        var out = try support.expectSame(allocator, code, 100_000, &word(taken), .{});
        defer out.deinit(allocator);
        try testing.expectEqual(ExitCode.stop, out.code);
        try testing.expectEqual(@as(usize, if (taken == 1) 90 else 87), out.stack.len);
    }
}

test "MCOPY of a constant size is inline in bounds and takes the helper when memory grows" {
    const allocator = testing.allocator;
    const sizes = [_]u16{ 0, 1, 31, 32, 64, 96, 128, 160 };
    // Offsets around the 256 active bytes: disjoint, overlapping both ways,
    // ending exactly at the end, and one byte or far past it.
    const offsets = [_]u256{ 0, 1, 31, 32, 96, 128, 129, 160, 224, 225, 256, 1 << 20, 1 << 64, std.math.maxInt(u256) };
    for (sizes) |size| {
        for (offsets) |dest| {
            for (offsets) |src| {
                for ([_]bool{ false, true }) |constant| {
                    var program = support.Asm{ .allocator = allocator };
                    defer program.deinit();
                    // Eight distinct words of memory.
                    for (0..8) |index| {
                        try program.push((@as(u256, 0x0102030405060708) << 192 | 0xA0B0C0D0) *% (index + 3));
                        try program.push(32 * index);
                        try program.op(&.{0x52});
                    }
                    try program.push(size);
                    if (constant) {
                        try program.push(src);
                        try program.push(dest);
                    } else {
                        try program.op(&.{ 0x60, 0x20, 0x35, 0x5F, 0x35 });
                    }
                    // MCOPY, then return all of memory.
                    try program.op(&.{ 0x5E, 0x59, 0x5F, 0xF3 });
                    var calldata: [64]u8 = undefined;
                    @memcpy(calldata[0..32], &word(dest));
                    @memcpy(calldata[32..64], &word(src));
                    var out = try support.expectSame(allocator, try program.finish(), 200_000, &calldata, .{});
                    defer out.deinit(allocator);
                    const in_bounds = @max(dest, src) <= 256 and @max(dest, src) + size <= 256;
                    if (in_bounds) try testing.expectEqual(@as(usize, 256), out.output.len);
                }
            }
        }
    }
}

test "inline MCOPY charges three gas per word: exact at the limit, out of gas one short" {
    const allocator = testing.allocator;
    // PUSH0 PUSH1 0x60 MSTORE (memory = 128 bytes) PUSH1 size PUSH0 PUSH1 0x20 MCOPY STOP
    for ([_]u8{ 32, 64, 96 }) |size| {
        const code = [_]u8{ 0x5F, 0x60, 0x60, 0x52, 0x60, size, 0x5F, 0x60, 0x20, 0x5E, 0x00 };
        // PUSH0 2, PUSH1 3, MSTORE 3 + 12 for four words, then three pushes
        // (3 + 2 + 3), MCOPY 3 and three per copied word.
        const cost: i64 = 2 + 3 + 3 + 12 + 3 + 2 + 3 + 3 + 3 * @as(i64, size / 32);
        var exact = try support.expectSame(allocator, &code, cost, &.{}, .{});
        defer exact.deinit(allocator);
        try testing.expectEqual(ExitCode.stop, exact.code);
        try testing.expectEqual(@as(i64, 0), exact.gas);
        var short = try support.expectSame(allocator, &code, cost - 1, &.{}, .{});
        defer short.deinit(allocator);
        try testing.expectEqual(ExitCode.out_of_gas, short.code);
    }
}

test "a loop that copies memory inline keeps its counter in a register" {
    const allocator = testing.allocator;
    // The loop_memory benchmark shape: MCOPY 64 bytes, MLOAD, XOR, MSTORE.
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();
    try program.push(0xDEADBEEFCAFEBABE1234567890ABCDEF0123456789ABCDEF0123456789ABCDEF);
    try program.op(&.{ 0x5F, 0x52, 0x5F, 0x35 });
    try program.mark(0);
    try program.op(&.{ 0x60, 0x40, 0x5F, 0x60, 0x40, 0x5E, 0x60, 0x40, 0x51, 0x81, 0x18, 0x5F, 0x52, 0x60, 0x01, 0x90, 0x03, 0x80 });
    try program.pushLabel(0);
    try program.op(&.{ 0x57, 0x50, 0x60, 0x80, 0x5F, 0xF3 });
    const code = try program.finish();
    for ([_]u256{ 1, 2, 3, 50 }) |count| {
        var out = try support.expectSame(allocator, code, 1_000_000, &word(count), .{});
        defer out.deinit(allocator);
        try testing.expectEqual(ExitCode.return_ok, out.code);
        try testing.expectEqual(@as(usize, 128), out.output.len);
    }
}

test "ADD and SUB of a small constant carry and borrow through every limb" {
    const allocator = testing.allocator;
    const max: u256 = std.math.maxInt(u256);
    const values = [_]u256{
        0,             1,              4095,     4096,           (1 << 64) - 1, 1 << 64,
        (1 << 64) + 1, (1 << 128) - 1, 1 << 128, (1 << 192) - 1, 1 << 192,      (1 << 255) - 1,
        1 << 255,      max - 1,        max,      (7 << 192) | 5,
    };
    const constants = [_]u16{ 1, 2, 31, 32, 4095, 4096 };
    for (constants) |constant| {
        // x + c, c + x, x - c and c - x on a full-word register, then the
        // same on a value the compiler knows to fit 64 bits (x >> 192).
        var program = support.Asm{ .allocator = allocator };
        defer program.deinit();
        for ([_]bool{ false, true }) |narrow| {
            for (0..4) |form| {
                try program.op(&.{ 0x5F, 0x35 });
                if (narrow) try program.op(&.{ 0x60, 0xC0, 0x1C });
                try program.push(constant);
                switch (form) {
                    0 => try program.op(&.{0x01}), // c + x
                    1 => try program.op(&.{ 0x90, 0x01 }), // x + c
                    2 => try program.op(&.{0x03}), // c - x
                    else => try program.op(&.{ 0x90, 0x03 }), // x - c
                }
            }
        }
        try program.op(&.{0x00});
        const code = try program.finish();
        for (values) |value| {
            var out = try support.expectSame(allocator, code, 100_000, &word(value), .{});
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.stop, out.code);
            const low = value >> 192;
            const c: u256 = constant;
            // `stack` lists the top first: the narrow forms were pushed last.
            const expected = [_]u256{ low -% c, c -% low, low +% c, c +% low, value -% c, c -% value, value +% c, c +% value };
            try testing.expectEqualSlices(u256, &expected, out.stack);
        }
    }
}

test "random loops with conditional skips match the reference interpreter" {
    const allocator = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x100B5);
    const random = prng.random();
    const binary = [_]u8{ 0x01, 0x02, 0x03, 0x16, 0x17, 0x18, 0x10, 0x11, 0x14, 0x04, 0x06 };
    var finished: usize = 0;
    for (0..600) |_| {
        var program = support.Asm{ .allocator = allocator };
        defer program.deinit();
        // Stack: the counter, then `width` values the body works on. The
        // header reads the counter, so its top three values are carried.
        const width = 3 + random.uintLessThan(u8, 10);
        try program.op(&.{ 0x5F, 0x35 });
        for (0..width) |index| {
            switch (random.uintLessThan(u8, 4)) {
                0 => try program.push(random.int(u256)),
                1 => try program.push(random.uintLessThan(u256, 5000)),
                2 => try program.op(&.{ 0x60, 0x20, 0x35 }),
                else => try program.op(&.{ 0x60, 0x20, 0x35, 0x60, @intCast(8 * index), 0x1C }),
            }
        }
        try program.mark(0);
        try program.op(&.{ 0x80 + width, 0x15 });
        try program.pushLabel(1);
        try program.op(&.{0x57});
        var skips: u8 = 2;
        // The label a conditional skip is waiting for, and how many steps
        // remain before it is placed.
        var open: ?u8 = null;
        var remaining: u8 = 0;
        for (0..4 + random.uintLessThan(usize, 24)) |_| {
            const depth = 1 + random.uintLessThan(u8, width);
            switch (random.uintLessThan(u8, 12)) {
                0, 1 => if (depth < width) try program.op(&.{0x8F + depth}),
                2, 3, 4 => try program.op(&.{ 0x7F + depth, binary[random.uintLessThan(usize, binary.len)] }),
                5 => try program.op(&.{ 0x50, 0x7F + @max(1, depth - 1) }),
                6 => {
                    try program.op(&.{0x50});
                    try program.push(random.int(u256) >> random.int(u8));
                },
                7 => try program.op(&.{if (random.boolean()) 0x19 else 0x15}),
                8 => try program.op(&.{ 0x61, random.int(u8) & 0x1F, random.int(u8), if (random.boolean()) 0x01 else 0x03 }),
                9 => try program.op(&.{ 0x82, 0x82, 0x82, 0x08, 0x90, 0x50 }),
                10 => try program.op(&.{ 0x80, 0x60, 32 * random.uintLessThan(u8, 4), 0x52, 0x50, 0x60, 32 * random.uintLessThan(u8, 4), 0x51 }),
                else => if (open == null and skips < 16) {
                    // DUPn PUSH1 1 AND PUSH skip JUMPI: skip the next steps
                    // when the value is odd.
                    try program.op(&.{ 0x7F + depth, 0x60, 0x01, 0x16 });
                    try program.pushLabel(skips);
                    try program.op(&.{0x57});
                    open = skips;
                    remaining = 1 + random.uintLessThan(u8, 3);
                    skips += 1;
                    continue;
                },
            }
            if (open) |label| {
                remaining -= 1;
                if (remaining == 0) {
                    try program.mark(label);
                    open = null;
                }
            }
        }
        if (open) |label| try program.mark(label);
        // counter -= 1, then around again.
        try program.op(&.{ 0x8F + width, 0x60, 0x01, 0x90, 0x03, 0x8F + width });
        try program.pushLabel(0);
        try program.op(&.{0x56});
        try program.mark(1);
        try program.op(&.{ 0x59, 0x5F, 0xF3 });
        var calldata: [64]u8 = undefined;
        @memcpy(calldata[0..32], &word(random.uintLessThan(u256, 5)));
        @memcpy(calldata[32..64], &word(random.int(u256) >> random.int(u8)));
        const gas: i64 = if (random.uintLessThan(u8, 4) == 0) @intCast(random.uintLessThan(u64, 1500)) else 1_000_000;
        var out = try support.expectSame(allocator, try program.finish(), gas, &calldata, .{});
        defer out.deinit(allocator);
        if (out.code == .return_ok) finished += 1;
    }
    try testing.expect(finished > 300);
}
