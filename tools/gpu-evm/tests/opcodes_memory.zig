//! Memory, copy and hash opcodes: results against a byte array, expansion gas, huge operands.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("opcodes_check.zig");

const print = std.fmt.allocPrint;

/// Gas of a memory of `bytes` bytes.
fn memory(bytes: u64) u64 {
    const words = (bytes + 31) / 32;
    return 3 * words + words * words / 512;
}
fn wordsOf(bytes: u64) u64 {
    return (bytes + 31) / 32;
}
/// Bytes that differ from their neighbours and from zero.
fn pattern(comptime n: usize, comptime seed: u8) [n]u8 {
    @setEvalBranchQuota(10 * n + 1000);
    var out: [n]u8 = undefined;
    for (&out, 0..) |*b, i| b.* = @truncate((i * 7 + seed) | 1);
    return out;
}
const data = pattern(300, 17);

/// Builds tables in one arena.
const Tables = struct {
    state: std.heap.ArenaAllocator,
    wants: std.ArrayList(c.Want) = .empty,

    fn init() Tables {
        return .{ .state = .init(std.testing.allocator) };
    }
    fn deinit(self: *Tables) void {
        self.state.deinit();
    }
    fn add(self: *Tables, want: c.Want, comptime text: []const u8, args: anytype) !void {
        var item = want;
        item.code = try print(self.state.allocator(), text, args);
        try self.wants.append(self.state.allocator(), item);
    }
    /// Memory of `size` bytes, zeroed.
    fn zeros(self: *Tables, size: usize) ![]u8 {
        const out = try self.state.allocator().alloc(u8, size);
        @memset(out, 0);
        return out;
    }
};

/// Size of the memory after touching [at, at + n).
fn touched(before: usize, at: usize, n: usize) usize {
    return if (n == 0) before else @max(before, std.mem.alignForward(usize, at + n, 32));
}

test "MSTORE, MSTORE8 and MLOAD at every alignment" {
    var t = Tables.init();
    defer t.deinit();
    const value: u256 = 0x0102030405060708_090a0b0c0d0e0f10_1112131415161718_191a1b1c1d1e1f20;
    for (0..70) |at| {
        const m = try t.zeros(touched(0, at, 32));
        std.mem.writeInt(u256, m[at..][0..32], value, .big);
        const word = 3 + 3 + 3 + memory(m.len);
        try t.add(.{ .out = m, .gas = word + 4 }, "PUSH32 {d} PUSH1 {d} MSTORE MSIZE 0 RETURN", .{ value, at });
        const low = std.mem.readInt(u256, m[0..32], .big);
        try t.add(.{ .word = low, .gas = word + 5 + 13 - 3 }, "PUSH32 {d} PUSH1 {d} MSTORE 0 MLOAD RET", .{ value, at });
        const b = try t.zeros(touched(0, at, 1));
        b[at] = 0xcd;
        try t.add(.{ .out = b, .gas = 9 + memory(b.len) + 4 }, "PUSH3 0x12abcd PUSH1 {d} MSTORE8 MSIZE 0 RETURN", .{at});
        const loaded = std.mem.readInt(u256, data[at..][0..32], .big);
        try t.add(.{ .word = loaded, .data = &data }, "CALLDATASIZE 0 0 CALLDATACOPY {d} MLOAD RET", .{at});
    }
    try c.check(.osaka, &.{}, t.wants.items);
}

test "memory expansion" {
    var t = Tables.init();
    defer t.deinit();
    for ([_]u64{ 0, 32, 64, 1024, 22 * 32, 23 * 32, 724 * 32, 1000 * 32, 65536 - 32 }) |at| {
        const gas = 3 + memory(at + 32) + 2;
        const push: u64 = if (at == 0) 2 else 3;
        try t.add(.{ .gas = push + gas, .limit = 100_000 }, "{d} MLOAD STOP POP", .{at});
        // MSIZE counts whole words.
        try t.add(.{ .word = at + 64, .limit = 100_000 }, "{d} MLOAD POP MSIZE RET", .{at + 1});
    }
    for (t.wants.items) |*want| if (want.word == null) {
        want.gas.? -= 2;
    };
    const huge = [_]u256{ 1 << 26, 0xffff_ffe0, 0xffff_ffff, 1 << 32, 1 << 64, (1 << 128) + 5, std.math.maxInt(u256) };
    const operations = [_][]const u8{
        "{d} MLOAD",                  "1 {d} MSTORE",                "1 {d} MSTORE8",          "1 {d} KECCAK256",
        "1 {d} RETURN",               "1 {d} REVERT",                "1 {d} LOG0",             "1 0 {d} CALLDATACOPY",
        "1 0 {d} CODECOPY",           "1 0 {d} ADDRESS EXTCODECOPY", "1 0 {d} MCOPY",          "1 {d} 0 MCOPY",
        "{d} 0 0 CALLDATACOPY",       "{d} 0 RETURN",                "{d} 0 KECCAK256",        "{d} 0 LOG0",
        "0 0 1 {d} 0 0 GAS CALL",     "1 {d} 0 0 0 0 GAS CALL",      "{d} 0 0 0 0 0 GAS CALL", "0 0 {d} 0 0 0 GAS CALL",
        "1 {d} 0 CREATE",             "0 1 {d} 0 CREATE2",           "{d} 0 0 CREATE",         "{d} 0 0 0 0 GAS STATICCALL",
        "0 0 1 {d} 0 GAS STATICCALL",
    };
    inline for (operations) |text| for (huge) |at| try t.add(.{ .status = .out_of_gas }, text, .{at});
    try c.checkWith(.osaka, &.{}, t.wants.items, .{ .caps = .{ .memory = 1 << 17 } });
}

test "ranges without bytes do not grow the memory" {
    const huge = "PUSH32 0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";
    try c.check(.osaka, &.{}, &.{
        .{ .code = "0 " ++ huge ++ " RETURN", .out = "", .gas = 5 },
        .{ .code = "0 " ++ huge ++ " KECCAK256 POP MSIZE RET", .word = 0, .gas = 5 + 30 + 2 + 2 + c.ret },
        .{ .code = "0 0 " ++ huge ++ " CALLDATACOPY MSIZE RET", .word = 0, .gas = 7 + 3 + 2 + c.ret },
        .{ .code = "0 " ++ huge ++ " " ++ huge ++ " CODECOPY MSIZE RET", .word = 0, .gas = 8 + 3 + 2 + c.ret },
        .{ .code = "0 " ++ huge ++ " " ++ huge ++ " MCOPY MSIZE RET", .word = 0, .gas = 8 + 3 + 2 + c.ret },
        .{ .code = "0 0 " ++ huge ++ " RETURNDATACOPY MSIZE RET", .word = 0, .gas = 7 + 3 + 2 + c.ret },
        .{ .code = "0 " ++ huge ++ " LOG0 MSIZE RET", .word = 0, .logs = 1, .gas = 5 + 375 + 2 + c.ret },
        .{ .code = "0 " ++ huge ++ " 0 " ++ huge ++ " 0 5 GAS CALL POP MSIZE RET", .word = 0 },
        .{ .code = "0 " ++ huge ++ " 0 CREATE POP MSIZE RET", .word = 0 },
    });
}

const Copy = struct { dst: usize, src: usize, len: usize };
fn copies(r: std.Random) Copy {
    const small = [_]usize{ 0, 1, 3, 4, 28, 31, 32, 33, 60, 64, 95, 96, 100 };
    return .{
        .dst = if (r.boolean()) small[r.uintLessThan(usize, small.len)] else r.uintLessThan(usize, 200),
        .src = if (r.boolean()) small[r.uintLessThan(usize, small.len)] else r.uintLessThan(usize, 340),
        .len = if (r.boolean()) small[r.uintLessThan(usize, small.len)] else r.uintLessThan(usize, 260),
    };
}
/// Copies with zeros for the bytes past the end of the source.
fn copy(m: []u8, source: []const u8, k: Copy) void {
    for (0..k.len) |i| m[k.dst + i] = if (k.src + i < source.len) source[k.src + i] else 0;
}

test "CALLDATACOPY, CODECOPY, EXTCODECOPY and MCOPY" {
    var t = Tables.init();
    defer t.deinit();
    var prng = std.Random.DefaultPrng.init(0xc0b1e5);
    const r = prng.random();
    const foreign = try print(t.state.allocator(), "x{x}", .{&data});
    const fill = "x5b CALLDATASIZE 0 0 CALLDATACOPY ";
    for (0..120) |_| {
        const k = copies(r);
        const m = try t.zeros(touched(320, k.dst, k.len));
        @memcpy(m[0..data.len], &data);
        const other = try t.state.allocator().dupe(u8, m);
        const args = .{ k.len, k.src, k.dst };
        copy(m, &data, k);
        const want: c.Want = .{ .data = &data, .out = m };
        try t.add(want, fill ++ "{d} {d} {d} CALLDATACOPY MSIZE 0 RETURN", args);
        try t.add(want, fill ++ "{d} {d} {d} 0xaa EXTCODECOPY MSIZE 0 RETURN", args);
        const reach = touched(320, @max(k.dst, k.src), k.len);
        const moved = try t.zeros(reach);
        @memcpy(moved[0..other.len], other);
        std.mem.copyBackwards(u8, moved[k.dst..][0..k.len], (try t.state.allocator().dupe(u8, moved))[k.src..][0..k.len]);
        try t.add(.{ .data = &data, .out = moved }, fill ++ "{d} {d} {d} MCOPY MSIZE 0 RETURN", args);
        try t.add(.{ .data = &data }, fill ++ "{d} {d} {d} CODECOPY MSIZE 0 RETURN", args);
    }
    try c.check(.osaka, &.{.{ .at = 0xaa, .code = foreign }}, t.wants.items);
}

test "copies cost three gas per word" {
    var t = Tables.init();
    defer t.deinit();
    for ([_]u64{ 1, 31, 32, 33, 64, 1000 }) |n| {
        const push: u64 = 3;
        const gas = push + 2 + 2 + 3 + 3 * wordsOf(n) + memory(n);
        try t.add(.{ .gas = gas }, "{d} 0 0 CALLDATACOPY", .{n});
        try t.add(.{ .gas = gas }, "{d} 0 0 CODECOPY", .{n});
        try t.add(.{ .gas = gas }, "{d} 0 0 MCOPY", .{n});
        try t.add(.{ .gas = gas - 3 + 2 + 100 }, "{d} 0 0 ADDRESS EXTCODECOPY", .{n});
        try t.add(.{ .gas = push + 2 + 30 + 6 * wordsOf(n) + memory(n) + 2 }, "{d} 0 KECCAK256 POP", .{n});
        try t.add(.{ .gas = push + 2 + 375 + 8 * n + memory(n), .logs = 1 }, "{d} 0 LOG0", .{n});
    }
    // Offsets far past the end of the source read zeros.
    const far = "PUSH32 0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";
    for ([_][]const u8{ "CALLDATACOPY", "CODECOPY", "ADDRESS EXTCODECOPY" }) |name| {
        try t.add(.{ .word = 0 }, "PUSH32 7 0 MSTORE 32 " ++ far ++ " 0 {s} 0 MLOAD RET", .{name});
        try t.add(.{ .word = 0 }, "PUSH32 7 0 MSTORE 32 PUSH5 0x100000000 0 {s} 0 MLOAD RET", .{name});
    }
    try c.check(.osaka, &.{}, t.wants.items);
}

test "KECCAK256 of every length around the block size" {
    var t = Tables.init();
    defer t.deinit();
    const lengths = [_]usize{ 0, 1, 2, 3, 4, 5, 31, 32, 33, 63, 64, 65, 127, 128, 132, 134, 135, 136, 137, 138, 200, 271, 272, 273 };
    for (lengths) |n| for ([_]usize{ 0, 1, 2, 3, 4, 15, 27 }) |at| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(data[at..][0..n], &digest, .{});
        const word = std.mem.readInt(u256, &digest, .big);
        try t.add(.{ .data = &data, .word = word }, "CALLDATASIZE 0 0 CALLDATACOPY {d} {d} KECCAK256 RET", .{ n, at });
    };
    try c.check(.osaka, &.{}, t.wants.items);
}

test "RETURNDATACOPY stays inside the return data" {
    const echo: c.Contract = .{ .at = 0xaa, .code = "CALLDATASIZE 0 0 CALLDATACOPY CALLDATASIZE 0 RETURN" };
    const call = "PUSH32 0x1111111122222222333333334444444455555555666666667777777788888888 0 MSTORE " ++
        "0 0 40 0 0 0xaa GAS CALL POP ";
    const oob = gpu.types.Status.returndata_oob;
    const big = "PUSH32 0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";
    try c.check(.osaka, &.{echo}, &.{
        .{ .code = call ++ "RETURNDATASIZE RET", .word = 40 },
        .{ .code = call ++ "40 0 64 RETURNDATACOPY 64 MLOAD RET", .word = 0x1111111122222222333333334444444455555555666666667777777788888888 },
        .{ .code = call ++ "8 32 64 RETURNDATACOPY 64 MLOAD RET", .word = 0 },
        .{ .code = call ++ "4 5 64 RETURNDATACOPY 64 MLOAD RET", .word = 0x22222233 << 224 },
        .{ .code = call ++ "0 40 64 RETURNDATACOPY MSIZE RET", .word = 64 },
        .{ .code = call ++ "1 40 64 RETURNDATACOPY", .status = oob },
        .{ .code = call ++ "0 41 64 RETURNDATACOPY", .status = oob },
        .{ .code = call ++ "41 0 64 RETURNDATACOPY", .status = oob },
        .{ .code = call ++ big ++ " 1 0 RETURNDATACOPY", .status = oob },
        .{ .code = call ++ "1 " ++ big ++ " 0 RETURNDATACOPY", .status = oob },
        .{ .code = "1 0 0 RETURNDATACOPY", .status = oob },
        .{ .code = "0 0 0 RETURNDATACOPY", .gas = 9 },
    });
}
