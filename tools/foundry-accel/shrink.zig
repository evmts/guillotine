//! Counterexample shrinking. Each routine mutates values in place, asks the
//! caller whether the property still fails, and keeps the smallest failing value.
//! `budget` bounds the number of executions a shrink may spend.
const std = @import("std");
const abi = @import("abi.zig");

/// Shrink every value of one call. `ctx.fails()` re-runs the property against
/// the current contents of `values` and returns whether it still fails.
pub fn shrinkValues(ctx: anytype, params: []const abi.Param, values: []abi.Value, budget: *u32) !void {
    for (params, values) |param, *value| switch (param) {
        .scalar => try shrinkWord(ctx, &value.word, budget),
        .bytes, .string => try shrinkBlob(ctx, &value.blob, budget),
        .dynamic_array => {
            try shrinkLength(ctx, &value.words, budget);
            for (value.words) |*item| try shrinkWord(ctx, item, budget);
        },
        .fixed_array => for (value.words) |*item| try shrinkWord(ctx, item, budget),
    };
}

/// Move `word` toward zero: try zero, then bisect between the largest value
/// known to pass and the smallest known to fail.
fn shrinkWord(ctx: anytype, word: *u256, budget: *u32) !void {
    const original = word.*;
    if (original == 0) return;
    word.* = 0;
    if (try spend(ctx, budget)) return;
    var low: u256 = 0;
    var high = original;
    while (high - low > 1 and budget.* != 0) {
        const middle = low + (high - low) / 2;
        word.* = middle;
        if (try spend(ctx, budget)) high = middle else low = middle;
    }
    word.* = high;
}

fn shrinkBlob(ctx: anytype, blob: *[]u8, budget: *u32) !void {
    while (blob.len != 0 and budget.* != 0) {
        const original = blob.*;
        blob.* = original[0 .. original.len / 2];
        if (try spend(ctx, budget)) continue;
        blob.* = original;
        return;
    }
}

fn shrinkLength(ctx: anytype, words: *[]u256, budget: *u32) !void {
    while (words.len != 0 and budget.* != 0) {
        const original = words.*;
        words.* = original[0 .. original.len / 2];
        if (try spend(ctx, budget)) continue;
        words.* = original;
        return;
    }
}

/// One budgeted evaluation. An exhausted budget reports "does not fail", which
/// makes every caller keep its last known failing value.
fn spend(ctx: anytype, budget: *u32) !bool {
    if (budget.* == 0) return false;
    budget.* -= 1;
    return ctx.fails();
}

const Threshold = struct {
    values: []const abi.Value,
    evaluations: u32 = 0,

    /// Fails when the first word is at least 1,000,000 and the blob is non-empty.
    fn fails(self: *Threshold) !bool {
        self.evaluations += 1;
        return self.values[0].word >= 1_000_000 and self.values[1].blob.len >= 1;
    }
};

test "shrinkValues finds the boundary word and the shortest blob" {
    const params = [_]abi.Param{ .{ .scalar = .{ .kind = .uint, .bits = 256 } }, .bytes };
    var blob: [40]u8 = @splat(0xaa);
    var values = [_]abi.Value{ .{ .word = 1 << 200 }, .{ .blob = &blob } };
    var ctx = Threshold{ .values = &values };
    var budget: u32 = 4096;
    try shrinkValues(&ctx, &params, &values, &budget);
    try std.testing.expectEqual(@as(u256, 1_000_000), values[0].word);
    try std.testing.expectEqual(@as(usize, 1), values[1].blob.len);
    try std.testing.expect(try ctx.fails());
}

test "shrinkValues keeps a failing value when the budget runs out" {
    const params = [_]abi.Param{ .{ .scalar = .{ .kind = .uint, .bits = 256 } }, .bytes };
    var blob: [4]u8 = @splat(0xaa);
    var values = [_]abi.Value{ .{ .word = 1 << 200 }, .{ .blob = &blob } };
    var ctx = Threshold{ .values = &values };
    var budget: u32 = 5;
    try shrinkValues(&ctx, &params, &values, &budget);
    try std.testing.expectEqual(@as(u32, 0), budget);
    try std.testing.expectEqual(@as(u32, 5), ctx.evaluations);
    try std.testing.expect(try ctx.fails());
}

const SumAtLeast = struct {
    values: []const abi.Value,

    fn fails(self: *SumAtLeast) !bool {
        var sum: u256 = 0;
        for (self.values[0].words) |w| sum +|= w;
        return sum >= 10;
    }
};

test "shrinkValues shortens dynamic arrays and shrinks their elements" {
    const params = [_]abi.Param{.{ .dynamic_array = .{ .kind = .uint, .bits = 64 } }};
    var words = [_]u256{ 900, 5, 7, 300 };
    var values = [_]abi.Value{.{ .words = &words }};
    var ctx = SumAtLeast{ .values = &values };
    var budget: u32 = 4096;
    try shrinkValues(&ctx, &params, &values, &budget);
    try std.testing.expectEqual(@as(usize, 1), values[0].words.len);
    try std.testing.expectEqual(@as(u256, 10), values[0].words[0]);
}
