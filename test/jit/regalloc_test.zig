//! Tests of the register-allocated code generator: the virtual stack,
//! constant folding, 64-bit narrow-word paths and their promotion to full
//! words, inline division, shifts and CLZ, the inline memory and calldata
//! fast paths with their slow paths, and fused compare-and-branch.
//!
//! Operands come from calldata, so the compiler cannot fold them: the code
//! under test is the code that runs. Every program runs in the simulator,
//! natively where the host can, and in the reference interpreter
//! (`support.expectSame`).

const std = @import("std");
const jit = @import("jit");
const support = @import("support.zig").Support(jit);

const testing = std.testing;
const max = support.max_u256;

/// How an operand reaches the stack.
const Source = enum {
    /// `PUSH32 value`: a compile-time constant.
    constant,
    /// `CALLDATALOAD`: a full word in four registers.
    wide,
    /// `CALLDATALOAD(..) >> 192`: statically 64 bits, in one register.
    narrow,
};

const Operand = struct { value: u256, source: Source };

/// Builds calldata and the code that pushes `operands` (last one first, so
/// operand 0 ends on top), then appends `tail`.
const Program = struct {
    code: std.ArrayList(u8) = .empty,
    calldata: std.ArrayList(u8) = .empty,

    fn deinit(self: *Program) void {
        self.code.deinit(testing.allocator);
        self.calldata.deinit(testing.allocator);
    }

    fn pushOperand(self: *Program, operand: Operand) !void {
        const allocator = testing.allocator;
        if (operand.source == .constant) return support.push32(&self.code, allocator, operand.value);
        const offset: u8 = @intCast(self.calldata.items.len);
        var word: [32]u8 = undefined;
        // A narrow operand is the top eight bytes of its calldata word.
        const stored = if (operand.source == .narrow) operand.value << 192 else operand.value;
        std.mem.writeInt(u256, &word, stored, .big);
        try self.calldata.appendSlice(allocator, &word);
        try self.code.appendSlice(allocator, &.{ 0x60, offset, 0x35 });
        if (operand.source == .narrow) try self.code.appendSlice(allocator, &.{ 0x60, 192, 0x1C });
    }

    fn build(operands: []const Operand, tail: []const u8) !Program {
        var self = Program{};
        errdefer self.deinit();
        var index = operands.len;
        while (index > 0) : (index -= 1) try self.pushOperand(operands[index - 1]);
        try self.code.appendSlice(testing.allocator, tail);
        return self;
    }
};

/// Runs `operands OP STOP` and returns the one stack item it leaves.
fn eval(op: u8, operands: []const Operand, options: jit.Options) !u256 {
    var program = try Program.build(operands, &.{ op, 0x00 });
    defer program.deinit();
    var out = try support.expectSame(testing.allocator, program.code.items, 1_000_000, program.calldata.items, options);
    defer out.deinit(testing.allocator);
    try testing.expectEqual(jit.ExitCode.stop, out.code);
    try testing.expectEqual(@as(usize, 1), out.stack.len);
    return out.stack[0];
}

const min_i64: u256 = @bitCast(@as(i256, std.math.minInt(i64)));

const edges = [_]u256{
    0,                    1,                                                                     2,             0x61,
    (1 << 63) - 1,        1 << 63,                                                               (1 << 64) - 1, 1 << 64,
    (1 << 64) + 1,        (1 << 128) - 1,                                                        1 << 128,      (1 << 160) - 1,
    1 << 192,             (1 << 255) - 1,                                                        1 << 255,      max - 1,
    max,                  support.neg(5),                                                        min_i64,       min_i64 + 1,
    support.neg(1 << 70), 0x0123456789ABCDEF_FEDCBA9876543210_0F1E2D3C4B5A6978_8796A5B4C3D2E1F0,
};

fn expected(op: u8, a: u256, b: u256) u256 {
    const sa: i256 = @bitCast(a);
    const sb: i256 = @bitCast(b);
    return switch (op) {
        0x01 => a +% b,
        0x02 => a *% b,
        0x03 => a -% b,
        0x04 => if (b == 0) 0 else a / b,
        0x05 => if (b == 0) 0 else if (a == 1 << 255 and b == max) a else @bitCast(@divTrunc(sa, sb)),
        0x06 => if (b == 0) 0 else a % b,
        0x07 => if (b == 0 or b == max) 0 else @bitCast(@rem(sa, sb)),
        0x10 => @intFromBool(a < b),
        0x11 => @intFromBool(a > b),
        0x12 => @intFromBool(sa < sb),
        0x13 => @intFromBool(sa > sb),
        0x14 => @intFromBool(a == b),
        0x16 => a & b,
        0x17 => a | b,
        0x18 => a ^ b,
        0x1B => if (a >= 256) 0 else b << @intCast(a),
        0x1C => if (a >= 256) 0 else b >> @intCast(a),
        else => 0,
    };
}

const binary_ops = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17, 0x18 };

fn fits64(value: u256) bool {
    return value <= std.math.maxInt(u64);
}

test "binary ops on full-word registers match u256 math on every edge pair" {
    for (binary_ops) |op| {
        for (edges) |a| {
            for (edges) |b| {
                const got = try eval(op, &.{ .{ .value = a, .source = .wide }, .{ .value = b, .source = .wide } }, .{});
                try testing.expectEqual(expected(op, a, b), got);
            }
        }
    }
}

test "64-bit operands promote on ADD carry, SUB borrow and MUL overflow" {
    const narrow = [_]u256{ 0, 1, 2, 0x61, (1 << 32) - 1, 1 << 32, (1 << 63) - 1, 1 << 63, (1 << 64) - 2, (1 << 64) - 1 };
    for (binary_ops) |op| {
        for (narrow) |a| {
            for (narrow) |b| {
                const got = try eval(op, &.{ .{ .value = a, .source = .narrow }, .{ .value = b, .source = .narrow } }, .{});
                try testing.expectEqual(expected(op, a, b), got);
            }
        }
    }
    // The three promotions by name: 2^64 - 1 + 1, 0 - 1, and (2^64 - 1)^2.
    const top: u256 = (1 << 64) - 1;
    const n = Source.narrow;
    try testing.expectEqual(@as(u256, 1) << 64, try eval(0x01, &.{ .{ .value = top, .source = n }, .{ .value = 1, .source = n } }, .{}));
    try testing.expectEqual(max, try eval(0x03, &.{ .{ .value = 0, .source = n }, .{ .value = 1, .source = n } }, .{}));
    try testing.expectEqual(top * top, try eval(0x02, &.{ .{ .value = top, .source = n }, .{ .value = top, .source = n } }, .{}));
}

test "a constant operand with a register operand, in both positions and both widths" {
    for (binary_ops) |op| {
        for (edges) |a| {
            for (edges) |b| {
                const left = try eval(op, &.{ .{ .value = a, .source = .constant }, .{ .value = b, .source = .wide } }, .{});
                try testing.expectEqual(expected(op, a, b), left);
                const right = try eval(op, &.{ .{ .value = a, .source = .wide }, .{ .value = b, .source = .constant } }, .{});
                try testing.expectEqual(expected(op, a, b), right);
                if (!fits64(a) or !fits64(b)) continue;
                const mixed = try eval(op, &.{ .{ .value = a, .source = .narrow }, .{ .value = b, .source = .constant } }, .{});
                try testing.expectEqual(expected(op, a, b), mixed);
            }
        }
    }
}

test "constant operands fold at compile time to the same values" {
    for (binary_ops) |op| {
        for (edges) |a| {
            for (edges) |b| {
                const got = try eval(op, &.{ .{ .value = a, .source = .constant }, .{ .value = b, .source = .constant } }, .{});
                try testing.expectEqual(expected(op, a, b), got);
            }
        }
    }
    // A folded program is the prologue, one flush and the exits: the same
    // size whatever the constants and the operation.
    const allocator = testing.allocator;
    var sizes: [2]usize = undefined;
    for ([_]u8{ 0x01, 0x02 }, &sizes) |op, *size| {
        var program = try Program.build(&.{ .{ .value = 7, .source = .constant }, .{ .value = 9, .source = .constant } }, &.{ op, 0x00 });
        defer program.deinit();
        var assembly = (try jit.assemble(allocator, program.code.items, .{})).?;
        defer assembly.deinit(allocator);
        size.* = assembly.words.len;
    }
    try testing.expectEqual(sizes[0], sizes[1]);
}

test "DUP and SWAP permute constants, registers and memory entries without changing values" {
    const allocator = testing.allocator;
    // Sixteen distinct calldata words, then every DUPn and SWAPn in turn.
    var calldata: [16 * 32]u8 = undefined;
    for (0..16) |index| std.mem.writeInt(u256, calldata[index * 32 ..][0..32], (@as(u256, index) + 1) << @intCast(index * 13), .big);
    for (0..16) |n| {
        for ([_]u8{ 0x80, 0x90 }) |base| {
            var a = support.Asm{ .allocator = allocator };
            defer a.deinit();
            for (0..16) |index| {
                try a.push(index * 32);
                try a.op(&.{0x35});
            }
            // A constant on top, then a block boundary: the entries below
            // start the next block in memory.
            try a.push(0xC0FFEE);
            try a.pushLabel(0);
            try a.op(&.{0x56});
            try a.mark(0);
            try a.op(&.{ base + @as(u8, @intCast(n)), 0x80, 0x91, 0x00 });
            var out = try support.expectSame(allocator, try a.finish(), 1_000_000, &calldata, .{});
            defer out.deinit(allocator);
            try testing.expectEqual(jit.ExitCode.stop, out.code);
        }
    }
}

test "constant shifts are inline for every amount; variable shifts use the helper" {
    for ([_]u8{ 0x1B, 0x1C }) |op| {
        for ([_]u256{ max, 1, 1 << 255, edges[edges.len - 1] }) |value| {
            var shift: u256 = 0;
            while (shift <= 257) : (shift += 1) {
                const got = try eval(op, &.{ .{ .value = shift, .source = .constant }, .{ .value = value, .source = .wide } }, .{});
                try testing.expectEqual(expected(op, shift, value), got);
            }
            for ([_]u256{ 0, 1, 63, 64, 65, 255, 256, max }) |amount| {
                const got = try eval(op, &.{ .{ .value = amount, .source = .wide }, .{ .value = value, .source = .wide } }, .{});
                try testing.expectEqual(expected(op, amount, value), got);
            }
        }
    }
}

test "ISZERO, NOT and CLZ on full words and 64-bit values" {
    const osaka = jit.Options{ .clz = true };
    for (edges) |value| {
        for ([_]Source{ .wide, .narrow, .constant }) |source| {
            if (source == .narrow and !fits64(value)) continue;
            const operand = [_]Operand{.{ .value = value, .source = source }};
            try testing.expectEqual(@as(u256, @intFromBool(value == 0)), try eval(0x15, &operand, .{}));
            try testing.expectEqual(~value, try eval(0x19, &operand, .{}));
            try testing.expectEqual(@as(u256, @clz(value)), try eval(0x1E, &operand, osaka));
        }
    }
    // The leading bit in each position of each limb.
    for (0..256) |bit| {
        const value = @as(u256, 1) << @intCast(bit);
        const got = try eval(0x1E, &.{.{ .value = value | (value >> 1), .source = .wide }}, osaka);
        try testing.expectEqual(@as(u256, 255 - bit), got);
    }
}

test "AND with the 160-bit address mask and MUL, DIV, MOD by powers of two" {
    const mask: u256 = (1 << 160) - 1;
    for (edges) |value| {
        const dynamic = Operand{ .value = value, .source = .wide };
        try testing.expectEqual(value & mask, try eval(0x16, &.{ .{ .value = mask, .source = .constant }, dynamic }, .{}));
        for ([_]u8{ 0, 1, 5, 64, 70, 128, 255 }) |bit| {
            const power = Operand{ .value = @as(u256, 1) << @intCast(bit), .source = .constant };
            try testing.expectEqual(value *% power.value, try eval(0x02, &.{ power, dynamic }, .{}));
            try testing.expectEqual(value / power.value, try eval(0x04, &.{ dynamic, power }, .{}));
            try testing.expectEqual(value % power.value, try eval(0x06, &.{ dynamic, power }, .{}));
        }
    }
}

/// `MSTORE(0, x)` for a seed word, then `tail`.
fn memoryProgram(a: *support.Asm, tail: []const u8) ![]const u8 {
    try a.push(0x1122334455667788_99AABBCCDDEEFF00_0102030405060708_090A0B0C0D0E0F10);
    try a.push(0);
    try a.op(&.{0x52});
    try a.op(tail);
    return a.finish();
}

test "MLOAD, MSTORE and MSTORE8 take the inline path in bounds and the helper when memory grows" {
    const allocator = testing.allocator;
    // Offsets from calldata: in bounds, straddling the end, far, and wider than 64 bits.
    const offsets = [_]u256{ 0, 1, 31, 32, 33, 63, 64, 96, 1000, 1 << 32, 1 << 64, 1 << 200, max };
    for (offsets) |offset| {
        var calldata: [64]u8 = undefined;
        std.mem.writeInt(u256, calldata[0..32], offset, .big);
        std.mem.writeInt(u256, calldata[32..64], 0xA5A5_0000_FFFF_1234 << 100 | 0x77, .big);
        const tails = [_][]const u8{
            // MLOAD(offset), then MSIZE.
            &.{ 0x60, 0x00, 0x35, 0x51, 0x59, 0x00 },
            // MSTORE(64, seed) so 96 bytes are active; MLOAD(offset).
            &.{ 0x60, 0x20, 0x35, 0x60, 0x40, 0x52, 0x60, 0x00, 0x35, 0x51, 0x59, 0x00 },
            // MSTORE(offset, value); MLOAD(0); MSIZE.
            &.{ 0x60, 0x20, 0x35, 0x60, 0x00, 0x35, 0x52, 0x60, 0x00, 0x51, 0x59, 0x00 },
            // MSTORE8(offset, value); MLOAD(0); MSIZE.
            &.{ 0x60, 0x20, 0x35, 0x60, 0x00, 0x35, 0x53, 0x60, 0x00, 0x51, 0x59, 0x00 },
        };
        for (tails) |tail| {
            for ([_]i64{ 1_000_000, 40, 25 }) |gas| {
                var a = support.Asm{ .allocator = allocator };
                defer a.deinit();
                var out = try support.expectSame(allocator, try memoryProgram(&a, tail), gas, &calldata, .{});
                out.deinit(allocator);
            }
        }
    }
}

test "constant-offset memory accesses, in bounds and expanding" {
    const allocator = testing.allocator;
    for ([_]u256{ 0, 1, 31, 32, 64, 0x40, 0x80, 4095, 4096, 100_000, 1 << 32, (1 << 32) + 1, 1 << 80 }) |offset| {
        for ([_]u8{ 0x51, 0x52, 0x53 }) |op| {
            var a = support.Asm{ .allocator = allocator };
            defer a.deinit();
            try a.push(0xDEAD_BEEF_0BAD_F00D << 64);
            try a.push(0);
            try a.op(&.{0x52});
            if (op != 0x51) try a.push(0xFEED_FACE_CAFE << 180 | 0x99);
            try a.push(offset);
            try a.op(&.{op});
            try a.push(0);
            try a.op(&.{ 0x51, 0x59, 0x00 });
            for ([_]i64{ 10_000_000, 60 }) |gas| {
                var out = try support.expectSame(allocator, try a.finish(), gas, &.{}, .{});
                out.deinit(allocator);
            }
        }
    }
}

test "CALLDATALOAD is inline with a full word in range and padded by the helper at the tail" {
    const allocator = testing.allocator;
    var calldata: [100]u8 = undefined;
    for (&calldata, 0..) |*byte, index| byte.* = @truncate(index * 7 + 3);
    for ([_]usize{ 0, 1, 31, 32, 33, 64, 100 }) |len| {
        for ([_]u256{ 0, 1, 31, 32, 36, 67, 68, 69, 99, 100, 101, 1 << 32, 1 << 64, max }) |offset| {
            // The offset as a constant, and as a register value (offset + 0 via MSIZE).
            for ([_]bool{ false, true }) |dynamic| {
                var a = support.Asm{ .allocator = allocator };
                defer a.deinit();
                try a.push(offset);
                if (dynamic) try a.op(&.{ 0x59, 0x01 });
                try a.op(&.{ 0x35, 0x00 });
                var out = try support.expectSame(allocator, try a.finish(), 100_000, calldata[0..len], .{});
                defer out.deinit(allocator);
                var want = @as([32]u8, @splat(0));
                if (offset < len) {
                    const start: usize = @intCast(offset);
                    const n = @min(32, len - start);
                    @memcpy(want[0..n], calldata[start .. start + n]);
                }
                try testing.expectEqual(std.mem.readInt(u256, &want, .big), out.stack[0]);
            }
        }
    }
}

test "a slow path keeps every live register: values held across an expanding MSTORE" {
    const allocator = testing.allocator;
    var calldata: [12 * 32]u8 = undefined;
    for (0..12) |index| std.mem.writeInt(u256, calldata[index * 32 ..][0..32], (@as(u256, 0x9E3779B97F4A7C15) << @intCast(index * 16)) + index, .big);
    for ([_]u8{ 0x52, 0x53, 0x51 }) |op| {
        var a = support.Asm{ .allocator = allocator };
        defer a.deinit();
        // Twelve words in registers (more than the register file holds).
        for (0..12) |index| {
            try a.push(index * 32);
            try a.op(&.{0x35});
        }
        // An access far past the end of memory: the helper runs.
        if (op != 0x51) try a.op(&.{0x80});
        try a.push(0x2000);
        try a.op(&.{op});
        if (op == 0x51) try a.op(&.{0x50});
        // A wide division on the slow path, then fold everything together.
        try a.op(&.{ 0x81, 0x81, 0x04, 0x01 });
        for (0..11) |_| try a.op(&.{0x18});
        try a.op(&.{0x00});
        var out = try support.expectSame(allocator, try a.finish(), 1_000_000, &calldata, .{});
        defer out.deinit(allocator);
        try testing.expectEqual(jit.ExitCode.stop, out.code);
        try testing.expectEqual(@as(usize, 1), out.stack.len);
    }
}

test "fused compare-and-branch: every comparison, inverted or not, taken or not" {
    const allocator = testing.allocator;
    const values = [_]u256{ 0, 1, 5, (1 << 64) - 1, 1 << 64, 1 << 255, max };
    for ([_]u8{ 0x10, 0x11, 0x12, 0x13, 0x14, 0x15 }) |op| {
        for (0..3) |inversions| {
            for (values) |x| {
                for (values) |y| {
                    var calldata: [64]u8 = undefined;
                    std.mem.writeInt(u256, calldata[0..32], x, .big);
                    std.mem.writeInt(u256, calldata[32..64], y, .big);
                    var a = support.Asm{ .allocator = allocator };
                    defer a.deinit();
                    // A value below the comparison must survive the branch.
                    try a.push(0xBEEF);
                    if (op != 0x15) try a.op(&.{ 0x60, 0x20, 0x35 });
                    try a.op(&.{ 0x60, 0x00, 0x35, op });
                    for (0..inversions) |_| try a.op(&.{0x15});
                    try a.pushLabel(0);
                    try a.op(&.{0x57});
                    try a.push(0x11);
                    try a.op(&.{0x00});
                    try a.mark(0);
                    try a.push(0x22);
                    try a.op(&.{0x00});
                    var out = try support.expectSame(allocator, try a.finish(), 100_000, &calldata, .{});
                    defer out.deinit(allocator);
                    var truth = if (op == 0x15) x == 0 else expected(op, x, y) != 0;
                    if (inversions % 2 == 1) truth = !truth;
                    try testing.expectEqualSlices(u256, &.{ if (truth) 0x22 else 0x11, 0xBEEF }, out.stack);
                }
            }
        }
    }
}

test "jumps whose destination is only known at run time use the jump table" {
    const allocator = testing.allocator;
    // The destination and the condition come from calldata.
    for ([_]u256{ 0, 1, 12, 13, 14, 16, 17, 1000, 1 << 64, max }) |dest| {
        for ([_]u256{ 0, 1, 1 << 200 }) |condition| {
            for ([_]bool{ false, true }) |conditional| {
                var calldata: [64]u8 = undefined;
                std.mem.writeInt(u256, calldata[0..32], dest, .big);
                std.mem.writeInt(u256, calldata[32..64], condition, .big);
                var code: std.ArrayList(u8) = .empty;
                defer code.deinit(allocator);
                // 0: PUSH1 7 [PUSH1 32 CALLDATALOAD] PUSH1 0 CALLDATALOAD JUMP/JUMPI
                try code.appendSlice(allocator, &.{ 0x60, 0x07 });
                if (conditional) try code.appendSlice(allocator, &.{ 0x60, 0x20, 0x35 });
                try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x35, if (conditional) 0x57 else 0x56 });
                while (code.items.len < 13) try code.append(allocator, 0x00);
                // 13: JUMPDEST PUSH1 1 STOP ; 17: JUMPDEST PUSH1 2 STOP
                try code.appendSlice(allocator, &.{ 0x5B, 0x60, 0x01, 0x00, 0x5B, 0x60, 0x02, 0x00 });
                var out = try support.expectSame(allocator, code.items, 100_000, &calldata, .{});
                defer out.deinit(allocator);
                var assembly = (try jit.assemble(allocator, code.items, .{})).?;
                defer assembly.deinit(allocator);
                try testing.expect(assembly.tableLen() > 0);
            }
        }
    }
}

test "more live values than registers: spills and reloads keep every value" {
    const allocator = testing.allocator;
    var calldata: [32 * 32]u8 = undefined;
    for (0..32) |index| std.mem.writeInt(u256, calldata[index * 32 ..][0..32], (@as(u256, 0xD1B54A32D192ED03) << @intCast(index * 6)) | index, .big);
    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    for (0..32) |index| {
        try a.push(index * 32);
        try a.op(&.{0x35});
    }
    // Mix deep entries so spilled values are reloaded and rewritten.
    try a.op(&.{ 0x8F, 0x01, 0x9F, 0x8E, 0x02, 0x9E, 0x8D, 0x03, 0x9D });
    for (0..20) |_| try a.op(&.{0x01});
    try a.op(&.{0x00});
    var out = try support.expectSame(allocator, try a.finish(), 1_000_000, &calldata, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(jit.ExitCode.stop, out.code);
    try testing.expectEqual(@as(usize, 12), out.stack.len);
}

test "a64 deep register pressure: DUP1..16, SWAP1..16, spills and multi-word carry cycles" {
    const allocator = testing.allocator;
    var calldata: [24 * 32]u8 = undefined;
    for (0..24) |idx| {
        // Alternate all-ones-limb carry triggers and shifted sparse values.
        const val: u256 = if ((idx & 1) == 0)
            (max - @as(u256, idx * 7))
        else
            ((@as(u256, 0x8000_0000_0000_0001) << @intCast((idx * 13) % 192)) | (@as(u256, idx) + 1));
        std.mem.writeInt(u256, calldata[idx * 32 ..][0..32], val, .big);
    }
    var a = support.Asm{ .allocator = allocator };
    defer a.deinit();
    for (0..24) |idx| {
        try a.push(idx * 32);
        try a.op(&.{0x35});
    }
    for (0..16) |k| {
        const dup_op: u8 = @intCast(0x80 + k);
        const swap_op: u8 = @intCast(0x90 + k);
        const op: u8 = switch (k % 3) {
            0 => 0x01, // ADD carry across all 4 limbs
            1 => 0x03, // SUB borrow across all 4 limbs
            else => 0x02, // MUL full 256-bit
        };
        try a.op(&.{ dup_op, swap_op, op });
    }
    for (0..23) |k| {
        try a.op(&.{if ((k & 1) == 0) @as(u8, 0x01) else @as(u8, 0x03)});
    }
    try a.op(&.{0x00});
    var out = try support.expectSame(allocator, try a.finish(), 1_000_000, &calldata, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(jit.ExitCode.stop, out.code);
    try testing.expectEqual(@as(usize, 1), out.stack.len);
}
