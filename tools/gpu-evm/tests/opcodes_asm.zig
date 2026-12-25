//! A text assembler for test programs.
//!
//!   assemble("5 3 SUB RET")            numbers push themselves with the smallest PUSH
//!   assemble("PUSH4 0x01020304 POP")   a PUSHn takes the next number as its immediate
//!   assemble("@end JUMP :end STOP")    `:x` is a JUMPDEST with the name x, `@x` pushes its offset (PUSH2)
//!   assemble("x5b0060")                raw bytes
//!   RET                                stores the top of the stack at 0 and returns 32 bytes
const std = @import("std");

pub const Error = error{ UnknownWord, UnknownLabel, BadNumber, OutOfMemory };

const names = [_]struct { []const u8, u8 }{
    .{ "STOP", 0x00 },         .{ "ADD", 0x01 },            .{ "MUL", 0x02 },            .{ "SUB", 0x03 },
    .{ "DIV", 0x04 },          .{ "SDIV", 0x05 },           .{ "MOD", 0x06 },            .{ "SMOD", 0x07 },
    .{ "ADDMOD", 0x08 },       .{ "MULMOD", 0x09 },         .{ "EXP", 0x0a },            .{ "SIGNEXTEND", 0x0b },
    .{ "LT", 0x10 },           .{ "GT", 0x11 },             .{ "SLT", 0x12 },            .{ "SGT", 0x13 },
    .{ "EQ", 0x14 },           .{ "ISZERO", 0x15 },         .{ "AND", 0x16 },            .{ "OR", 0x17 },
    .{ "XOR", 0x18 },          .{ "NOT", 0x19 },            .{ "BYTE", 0x1a },           .{ "SHL", 0x1b },
    .{ "SHR", 0x1c },          .{ "SAR", 0x1d },            .{ "CLZ", 0x1e },            .{ "KECCAK256", 0x20 },
    .{ "ADDRESS", 0x30 },      .{ "BALANCE", 0x31 },        .{ "ORIGIN", 0x32 },         .{ "CALLER", 0x33 },
    .{ "CALLVALUE", 0x34 },    .{ "CALLDATALOAD", 0x35 },   .{ "CALLDATASIZE", 0x36 },   .{ "CALLDATACOPY", 0x37 },
    .{ "CODESIZE", 0x38 },     .{ "CODECOPY", 0x39 },       .{ "GASPRICE", 0x3a },       .{ "EXTCODESIZE", 0x3b },
    .{ "EXTCODECOPY", 0x3c },  .{ "RETURNDATASIZE", 0x3d }, .{ "RETURNDATACOPY", 0x3e }, .{ "EXTCODEHASH", 0x3f },
    .{ "BLOCKHASH", 0x40 },    .{ "COINBASE", 0x41 },       .{ "TIMESTAMP", 0x42 },      .{ "NUMBER", 0x43 },
    .{ "PREVRANDAO", 0x44 },   .{ "GASLIMIT", 0x45 },       .{ "CHAINID", 0x46 },        .{ "SELFBALANCE", 0x47 },
    .{ "BASEFEE", 0x48 },      .{ "BLOBHASH", 0x49 },       .{ "BLOBBASEFEE", 0x4a },    .{ "POP", 0x50 },
    .{ "MLOAD", 0x51 },        .{ "MSTORE", 0x52 },         .{ "MSTORE8", 0x53 },        .{ "SLOAD", 0x54 },
    .{ "SSTORE", 0x55 },       .{ "JUMP", 0x56 },           .{ "JUMPI", 0x57 },          .{ "PC", 0x58 },
    .{ "MSIZE", 0x59 },        .{ "GAS", 0x5a },            .{ "JUMPDEST", 0x5b },       .{ "TLOAD", 0x5c },
    .{ "TSTORE", 0x5d },       .{ "MCOPY", 0x5e },          .{ "LOG0", 0xa0 },           .{ "LOG1", 0xa1 },
    .{ "LOG2", 0xa2 },         .{ "LOG3", 0xa3 },           .{ "LOG4", 0xa4 },           .{ "CREATE", 0xf0 },
    .{ "CALL", 0xf1 },         .{ "CALLCODE", 0xf2 },       .{ "RETURN", 0xf3 },         .{ "DELEGATECALL", 0xf4 },
    .{ "CREATE2", 0xf5 },      .{ "STATICCALL", 0xfa },     .{ "REVERT", 0xfd },         .{ "INVALID", 0xfe },
    .{ "SELFDESTRUCT", 0xff },
};

const Fix = struct { at: usize, name: []const u8 };

/// Translates `text` to code. The caller owns the result.
pub fn assemble(allocator: std.mem.Allocator, text: []const u8) Error![]u8 {
    var code: std.ArrayList(u8) = .empty;
    errdefer code.deinit(allocator);
    var labels: std.StringHashMapUnmanaged(u16) = .empty;
    defer labels.deinit(allocator);
    var fixes: std.ArrayList(Fix) = .empty;
    defer fixes.deinit(allocator);
    var words = std.mem.tokenizeAny(u8, text, " \n\t");
    while (words.next()) |word| {
        if (word[0] == ':') {
            try labels.put(allocator, word[1..], @intCast(code.items.len));
            try code.append(allocator, 0x5b);
        } else if (word[0] == '@') {
            try fixes.append(allocator, .{ .at = code.items.len + 1, .name = word[1..] });
            try code.appendSlice(allocator, &.{ 0x61, 0, 0 });
        } else if (word[0] == 'x') {
            const raw = try code.addManyAsSlice(allocator, (word.len - 1) / 2);
            _ = std.fmt.hexToBytes(raw, word[1..]) catch return error.BadNumber;
        } else if (std.ascii.isDigit(word[0])) {
            const value = std.fmt.parseInt(u256, word, 0) catch return error.BadNumber;
            try push(allocator, &code, value, (256 - @as(usize, @clz(value)) + 7) / 8);
        } else {
            try named(allocator, &code, word, &words);
        }
    }
    for (fixes.items) |fix| {
        const at = labels.get(fix.name) orelse return error.UnknownLabel;
        std.mem.writeInt(u16, code.items[fix.at..][0..2], at, .big);
    }
    return code.toOwnedSlice(allocator);
}

fn push(allocator: std.mem.Allocator, code: *std.ArrayList(u8), value: u256, width: usize) !void {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, value, .big);
    try code.append(allocator, @intCast(0x5f + width));
    try code.appendSlice(allocator, bytes[32 - width ..]);
}

fn named(allocator: std.mem.Allocator, code: *std.ArrayList(u8), word: []const u8, words: anytype) Error!void {
    if (std.mem.eql(u8, word, "RET")) {
        return code.appendSlice(allocator, &.{ 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 });
    }
    inline for (.{ .{ "PUSH", 0x5f, 32 }, .{ "DUP", 0x7f, 16 }, .{ "SWAP", 0x8f, 16 } }) |family| {
        if (std.mem.startsWith(u8, word, family[0])) {
            const n = std.fmt.parseInt(u8, word[family[0].len..], 10) catch return error.UnknownWord;
            if (n > family[2]) return error.UnknownWord;
            if (family[1] != 0x5f) return code.append(allocator, family[1] + n);
            if (n == 0) return code.append(allocator, 0x5f);
            const next = words.next() orelse return error.BadNumber;
            const value = std.fmt.parseInt(u256, next, 0) catch return error.BadNumber;
            return push(allocator, code, value, n);
        }
    }
    for (names) |entry| {
        if (std.mem.eql(u8, word, entry[0])) return code.append(allocator, entry[1]);
    }
    return error.UnknownWord;
}

test "numbers, labels, immediates and raw bytes" {
    const a = std.testing.allocator;
    const code = try assemble(a, "0 5 0x1234 PUSH4 7 @end JUMP x00fe :end DUP2 SWAP16 RET");
    defer a.free(code);
    try std.testing.expectEqualSlices(u8, &.{
        0x5f, 0x60, 5,    0x61, 0x12, 0x34, 0x63, 0,    0,    0,    7,    0x61, 0, 17,
        0x56, 0x00, 0xfe, 0x5b, 0x81, 0x9f, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3,
    }, code);
    try std.testing.expectError(error.UnknownWord, assemble(a, "PUSH1 1 FOO"));
    try std.testing.expectError(error.UnknownLabel, assemble(a, "@nowhere"));
}
