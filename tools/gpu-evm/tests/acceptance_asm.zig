//! A comptime assembler for the programs of the acceptance tests.
//!
//! "7 0 sstore" pushes 7, pushes 0 and stores. `name:` places a JUMPDEST, `@name` pushes its
//! offset. Numbers are decimal or 0x and use the shortest PUSH.
const std = @import("std");

const Name = struct { []const u8, u8 };
const names = [_]Name{
    .{ "stop", 0x00 },         .{ "add", 0x01 },            .{ "sub", 0x03 },
    .{ "eq", 0x14 },           .{ "iszero", 0x15 },         .{ "balance", 0x31 },
    .{ "origin", 0x32 },       .{ "caller", 0x33 },         .{ "callvalue", 0x34 },
    .{ "calldataload", 0x35 }, .{ "calldatasize", 0x36 },   .{ "calldatacopy", 0x37 },
    .{ "codecopy", 0x39 },     .{ "returndatasize", 0x3d }, .{ "returndatacopy", 0x3e },
    .{ "extcodehash", 0x3f },  .{ "coinbase", 0x41 },       .{ "selfbalance", 0x47 },
    .{ "pop", 0x50 },          .{ "mload", 0x51 },          .{ "mstore", 0x52 },
    .{ "sload", 0x54 },        .{ "sstore", 0x55 },         .{ "jump", 0x56 },
    .{ "jumpi", 0x57 },        .{ "gas", 0x5a },            .{ "dup1", 0x80 },
    .{ "log0", 0xa0 },         .{ "create", 0xf0 },         .{ "call", 0xf1 },
    .{ "return", 0xf3 },       .{ "create2", 0xf5 },        .{ "revert", 0xfd },
    .{ "invalid", 0xfe },      .{ "selfdestruct", 0xff },
};

const Label = struct { []const u8, u16 };

fn push(comptime value: u256) []const u8 {
    comptime {
        const width = (256 - @as(usize, @clz(value)) + 7) / 8;
        var out: []const u8 = &.{0x5f + width};
        for (0..width) |i| out = out ++ .{@as(u8, @truncate(value >> (8 * (width - 1 - i))))};
        return out;
    }
}

fn encode(comptime token: []const u8, comptime labels: []const Label) []const u8 {
    comptime {
        if (token[token.len - 1] == ':') return &.{0x5b};
        if (token[0] == '@') {
            for (labels) |label| {
                if (std.mem.eql(u8, label[0], token[1..])) return &.{ 0x61, label[1] >> 8, label[1] & 0xff };
            }
            if (labels.len != 0) @compileError("unknown label " ++ token);
            return &.{ 0x61, 0, 0 };
        }
        if (std.ascii.isDigit(token[0])) return push(std.fmt.parseInt(u256, token, 0) catch unreachable);
        for (names) |name| if (std.mem.eql(u8, name[0], token)) return &.{name[1]};
        @compileError("unknown opcode " ++ token);
    }
}

pub fn code(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var labels: []const Label = &.{};
        var size: u16 = 0;
        var first = std.mem.tokenizeAny(u8, text, " \n");
        while (first.next()) |token| {
            if (token[token.len - 1] == ':') labels = labels ++ .{Label{ token[0 .. token.len - 1], size }};
            size += encode(token, &.{}).len;
        }
        var out: []const u8 = &.{};
        var second = std.mem.tokenizeAny(u8, text, " \n");
        while (second.next()) |token| out = out ++ encode(token, labels);
        return out;
    }
}

test "labels, numbers and opcodes" {
    const want = [_]u8{ 0x36, 0x61, 0x00, 0x07, 0x57, 0x5f, 0x00, 0x5b, 0x61, 0x01, 0x02, 0x55 };
    try std.testing.expectEqualSlices(u8, &want, comptime code("calldatasize @set jumpi 0 stop set: 0x102 sstore"));
}
