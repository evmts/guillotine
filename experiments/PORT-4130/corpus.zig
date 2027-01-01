//! Inputs shared by the checks and the benchmark. Real transactions are read from the
//! Guillotine checkout at run time; nothing third-party is stored here.
const std = @import("std");

pub const Case = struct { name: []const u8, bytes: []const u8 };

fn hexAfter(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    var digits: std.ArrayList(u8) = .empty;
    defer digits.deinit(gpa);
    for (text) |c| if (std.ascii.isHex(c)) try digits.append(gpa, c);
    const out = try gpa.alloc(u8, digits.items.len / 2);
    errdefer gpa.free(out);
    _ = try std.fmt.hexToBytes(out, digits.items);
    return out;
}

/// The signed Robinhood Chain envelope asserted by `src/chains/robinhood/fees.zig`.
pub fn robinhood(gpa: std.mem.Allocator, root: std.Io.Dir, io: std.Io) ![]u8 {
    const text = try root.readFileAlloc(io, "src/chains/robinhood/fees.zig", gpa, .limited(1 << 20));
    defer gpa.free(text);
    const begin = std.mem.indexOf(u8, text, "const hex = ") orelse return error.FixtureMoved;
    const end = std.mem.indexOfPos(u8, text, begin, ";") orelse return error.FixtureMoved;
    return literals(gpa, text[begin..end]);
}

fn literals(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    var digits: std.ArrayList(u8) = .empty;
    defer digits.deinit(gpa);
    var parts = std.mem.splitScalar(u8, text, '"');
    _ = parts.next();
    while (parts.next()) |part| {
        try digits.appendSlice(gpa, part);
        _ = parts.next();
    }
    return hexAfter(gpa, digits.items);
}

/// The archived OP Mainnet transaction, a real 1.2 kB router call.
pub fn router(gpa: std.mem.Allocator, root: std.Io.Dir, io: std.Io) ![]u8 {
    const path = "src/chains/op_mainnet/testdata/op_mainnet_tx_4d09206e.hex";
    const text = try root.readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(text);
    return hexAfter(gpa, if (std.mem.startsWith(u8, text, "0x")) text[2..] else text);
}

/// ABI-shaped data: 32-byte words that are small integers, addresses from a small pool or
/// hashes, mixed the way router calldata is.
pub fn abi(random: std.Random, out: []u8) void {
    var pool: [6][20]u8 = undefined;
    for (&pool) |*address| random.bytes(address);
    var at: usize = 0;
    while (at < out.len) {
        var word: [32]u8 = @splat(0);
        switch (random.uintLessThan(u8, 10)) {
            0...3 => std.mem.writeInt(u16, word[30..], random.int(u16) & 0x3ff, .big),
            4...6 => word[12..].* = pool[random.uintLessThan(usize, pool.len)],
            7...8 => random.bytes(word[32 - random.intRangeAtMost(usize, 4, 12) ..]),
            else => random.bytes(&word),
        }
        const n = @min(word.len, out.len - at);
        @memcpy(out[at..][0..n], word[0..n]);
        at += n;
    }
}
