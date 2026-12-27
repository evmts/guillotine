//! Compare complete branch patterns to every proper prefix.
const std = @import("std");
const testing = std.testing;
const evm = @import("evm");
const Enabled = evm.Bytecode(.{ .fusion_profile = .all });
const Disabled = evm.Bytecode(.{ .fusions_enabled = false });
const London = evm.Bytecode(.{ .fusion_profile = .all, .hardfork = .LONDON });

pub fn exercise() !void {
    var prng = std.Random.DefaultPrng.init(0x0cdb1164);
    var bytes: [36]u8 = undefined;
    for (0..33) |width| {
        const end = width + 4;
        bytes[1] = 0x15;
        bytes[2] = @intCast(0x5f + width);
        prng.random().bytes(bytes[3..][0..width]);
        var target: u256 = 0;
        for (bytes[3..][0..width]) |byte| target = target * 256 + byte;
        bytes[end - 1] = 0x57;
        const plain = Enabled.fusionAt(bytes[0..end], 1) orelse return error.MissingFusion;
        try testing.expect(plain == .iszero_jumpi);
        try testing.expectEqual(target, plain.iszero_jumpi.target);
        try testing.expectEqual(end - 1, plain.iszero_jumpi.original_length);
        try testing.expectEqual(width == 0, London.fusionAt(bytes[0..end], 1) == null);
        for (2..end) |short| try testing.expect(Enabled.fusionAt(bytes[0..short], 1) == null);
        for (1..17) |depth| {
            bytes[0] = @intCast(0x7f + depth);
            const dup = Enabled.fusionAt(bytes[0..end], 0) orelse return error.MissingFusion;
            try testing.expect(dup == .dup_iszero_jumpi);
            try testing.expectEqual(depth, dup.dup_iszero_jumpi.dup_n);
            try testing.expectEqual(target, dup.dup_iszero_jumpi.target);
            try testing.expectEqual(end, dup.dup_iszero_jumpi.original_length);
            try testing.expect(Disabled.fusionAt(bytes[0..end], 0) == null);
            for (1..end) |short| try testing.expect(Enabled.fusionAt(bytes[0..short], 0) == null);
        }
        for ([_]u8{ 0x10, 0x11, 0x14 }) |op| {
            bytes[0] = op;
            const cmp = Enabled.fusionAt(bytes[0..end], 0) orelse return error.MissingFusion;
            try testing.expect(cmp == .compare_jumpi);
            try testing.expectEqual(op, cmp.compare_jumpi.compare);
            try testing.expect(cmp.compare_jumpi.invert);
            try testing.expectEqual(target, cmp.compare_jumpi.target);
            try testing.expectEqual(end, cmp.compare_jumpi.original_length);
            for (1..end) |short| try testing.expect(Enabled.fusionAt(bytes[0..short], 0) == null);
        }
        bytes[end - 1] = 0x50;
        try testing.expect(Enabled.fusionAt(bytes[0..end], 1) == null);
    }
}

test "branch fusions respect PUSH widths, boundaries and fork rules" {
    try exercise();
}
