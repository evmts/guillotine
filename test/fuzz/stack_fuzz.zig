//! Stateful Stack Model-Checking Fuzz Tests
//!
//! Drives arbitrary sequences of EVM stack operations (push, pop, peek, set_top,
//! dup_n 1..16, swap_n 1..16, reset) against an independent flat ArrayList reference model.
//! Verifies exact LIFO ordering, StackOverflow at capacity (1024), StackUnderflow on
//! empty/insufficient stack, and exact element-by-element equality after every step.

const std = @import("std");
const evm = @import("evm");
const fuzz_alloc = @import("fuzz_alloc.zig");

const DefaultStack = evm.Stack(.{});
const SmallStack = evm.Stack(.{ .stack_size = 32 });

fn makeWord(seed_byte: u8, step: usize) u256 {
    const b: u256 = seed_byte;
    const s: u256 = step;
    return switch (seed_byte & 0x07) {
        0 => 0,
        1 => 1,
        2 => std.math.maxInt(u256),
        3 => (@as(u256, 1) << 255),
        4 => (@as(u256, 1) << 255) - 1,
        5 => (@as(u256, 1) << 128) | b,
        6 => (b << 248) | s,
        else => (b *% 0x9e3779b97f4a7c15) ^ (s << 64) ^ b,
    };
}

fn checkStackMatchesModel(comptime StackT: type, stack: *StackT, model: []const u256) !void {
    try std.testing.expectEqual(model.len, stack.size());
    const actual_slice = stack.get_slice();
    try std.testing.expectEqual(model.len, actual_slice.len);
    // stack.get_slice()[0] is top of stack; model[model.len - 1] is top of stack
    for (0..model.len) |idx| {
        const expected = model[model.len - 1 - idx];
        try std.testing.expectEqual(expected, actual_slice[idx]);
    }
}

fn runStackModel(comptime StackT: type, input: []const u8) !void {
    const allocator = fuzz_alloc.get();
    var stack = try StackT.init(allocator, null);
    defer stack.deinit(allocator);

    var model = std.ArrayList(u256).empty;
    defer model.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const op = input[i];
        const arg = if (i + 1 < input.len) input[i + 1] else op;

        switch (op % 9) {
            0, 1 => { // push (weighted 2x to grow stack deeply & test overflow)
                const val = makeWord(arg, i);
                if (model.items.len >= StackT.stack_capacity) {
                    try std.testing.expectError(StackT.Error.StackOverflow, stack.push(val));
                } else {
                    try stack.push(val);
                    try model.append(allocator, val);
                }
            },
            2 => { // pop
                if (model.items.len == 0) {
                    try std.testing.expectError(StackT.Error.StackUnderflow, stack.pop());
                } else {
                    const actual = try stack.pop();
                    const expected = model.pop().?;
                    try std.testing.expectEqual(expected, actual);
                }
            },
            3 => { // peek
                if (model.items.len == 0) {
                    try std.testing.expectError(StackT.Error.StackUnderflow, stack.peek());
                } else {
                    const actual = try stack.peek();
                    const expected = model.items[model.items.len - 1];
                    try std.testing.expectEqual(expected, actual);
                }
            },
            4 => { // set_top
                const val = makeWord(arg, i);
                if (model.items.len == 0) {
                    try std.testing.expectError(StackT.Error.StackUnderflow, stack.set_top(val));
                } else {
                    try stack.set_top(val);
                    model.items[model.items.len - 1] = val;
                }
            },
            5 => { // dup_n (1..16)
                const n: u8 = (arg % 16) + 1;
                if (model.items.len < n) {
                    try std.testing.expectError(StackT.Error.StackUnderflow, stack.dup_n(n));
                } else if (model.items.len >= StackT.stack_capacity) {
                    try std.testing.expectError(StackT.Error.StackOverflow, stack.dup_n(n));
                } else {
                    try stack.dup_n(n);
                    const val = model.items[model.items.len - n];
                    try model.append(allocator, val);
                }
            },
            6 => { // swap_n (1..16)
                const n: u8 = (arg % 16) + 1;
                if (model.items.len < @as(usize, n) + 1) {
                    try std.testing.expectError(StackT.Error.StackUnderflow, stack.swap_n(n));
                } else {
                    try stack.swap_n(n);
                    const top_idx = model.items.len - 1;
                    const nth_idx = model.items.len - 1 - n;
                    std.mem.swap(u256, &model.items[top_idx], &model.items[nth_idx]);
                }
            },
            7 => { // batch push burst (stress near capacity)
                const count: usize = (arg % 8) + 1;
                for (0..count) |k| {
                    const val = makeWord(arg +% @as(u8, @truncate(k)), i + k);
                    if (model.items.len >= StackT.stack_capacity) {
                        try std.testing.expectError(StackT.Error.StackOverflow, stack.push(val));
                        break;
                    }
                    try stack.push(val);
                    try model.append(allocator, val);
                }
            },
            else => { // binary_op_unsafe / dup_n_unsafe / swap_n_unsafe when preconditions hold
                if (arg < 64 and model.items.len >= 2) {
                    const n: u8 = @intCast((arg % @min(model.items.len - 1, 16)) + 1);
                    stack.swap_n_unsafe(n);
                    const top_idx = model.items.len - 1;
                    const nth_idx = model.items.len - 1 - n;
                    std.mem.swap(u256, &model.items[top_idx], &model.items[nth_idx]);
                } else if (arg < 128 and model.items.len >= 1 and model.items.len < StackT.stack_capacity) {
                    const n: u8 = @intCast((arg % @min(model.items.len, 16)) + 1);
                    stack.dup_n_unsafe(n);
                    const val = model.items[model.items.len - n];
                    try model.append(allocator, val);
                } else if (model.items.len >= 2) {
                    // Exercise binary_op_unsafe (wrapping add) when safe
                    const add_fn = struct {
                        fn wrapAdd(a: u256, b: u256) u256 {
                            return a +% b;
                        }
                    }.wrapAdd;
                    stack.binary_op_unsafe(add_fn);
                    const top = model.pop().?;
                    const second = model.pop().?;
                    try model.append(allocator, top +% second);
                }
            },
        }

        try checkStackMatchesModel(StackT, &stack, model.items);
    }
}

pub fn fuzzDefaultStack(_: void, input: []const u8) !void {
    try runStackModel(DefaultStack, input);
}

pub fn fuzzSmallStackOverflow(_: void, input: []const u8) !void {
    // Small 32-slot stack rapidly exercises exact capacity overflow boundaries with DUP & PUSH
    try runStackModel(SmallStack, input);
}

pub fn fuzzBorrowedStack(_: void, input: []const u8) !void {
    // Exercise borrowed-buffer initialization (zero heap alloc for stack buffer)
    // plus pre-validated *_unsafe fast paths & LIFO slice invariants against a reference model.
    const allocator = fuzz_alloc.get();
    var backing: [SmallStack.buffer_len]u256 align(64) = undefined;
    var stack = SmallStack.initBorrowed(&backing);

    var model = std.ArrayList(u256).empty;
    defer model.deinit(allocator);

    for (input, 0..) |b, i| {
        if ((b & 3) == 0) {
            const val = makeWord(b, i);
            if (model.items.len >= SmallStack.stack_capacity) {
                try std.testing.expectError(SmallStack.Error.StackOverflow, stack.push(val));
            } else {
                stack.push_unsafe(val);
                try model.append(allocator, val);
            }
        } else if ((b & 3) == 1) {
            if (model.items.len == 0) {
                try std.testing.expectError(SmallStack.Error.StackUnderflow, stack.pop());
            } else {
                try std.testing.expectEqual(model.pop().?, stack.pop_unsafe());
            }
        } else if ((b & 3) == 2 and model.items.len > 0) {
            const new_val = makeWord(b ^ 0x5a, i);
            stack.set_top_unsafe(new_val);
            model.items[model.items.len - 1] = new_val;
            try std.testing.expectEqual(new_val, stack.peek_unsafe());
        } else if (model.items.len >= 2) {
            const sub_fn = struct {
                fn wrapSub(a: u256, c: u256) u256 {
                    return a -% c;
                }
            }.wrapSub;
            stack.binary_op_unsafe(sub_fn);
            const top = model.pop().?;
            const second = model.pop().?;
            try model.append(allocator, top -% second);
        }
        try checkStackMatchesModel(SmallStack, &stack, model.items);
    }
}

/// Checked `dup_n` / `swap_n` over the whole `u8` operand domain. The opcodes use
/// 1..16, but the checked entry points take any byte: `n == 0`, `n` above the
/// height and `n == 255` (where `n + 1` wraps in `u8`) must be typed errors, and
/// every accepted operand must act on exactly the item the model names.
pub fn fuzzCheckedDupSwapDomain(_: void, input: []const u8) !void {
    const allocator = fuzz_alloc.get();
    var stack = try DefaultStack.init(allocator, null);
    defer stack.deinit(allocator);

    var model = std.ArrayList(u256).empty;
    defer model.deinit(allocator);

    var i: usize = 0;
    while (i + 1 < input.len) : (i += 2) {
        const n = input[i + 1];
        const height = model.items.len;
        switch (input[i] % 5) {
            0 => { // push burst, so heights pass 255 and reach the capacity
                const count: usize = @as(usize, n % 96) + 1;
                for (0..count) |k| {
                    if (model.items.len >= DefaultStack.stack_capacity) break;
                    const word = makeWord(n +% @as(u8, @truncate(k)), i + k);
                    try stack.push(word);
                    try model.append(allocator, word);
                }
            },
            1, 2 => { // dup_n with any operand byte
                const in_domain = n != 0 and @as(usize, n) <= height;
                try std.testing.expectEqual(in_domain, evm.verified_ops.checkedDupIndex(n, height) != null);
                if (!in_domain) {
                    try std.testing.expectError(DefaultStack.Error.StackUnderflow, stack.dup_n(n));
                } else if (height >= DefaultStack.stack_capacity) {
                    try std.testing.expectError(DefaultStack.Error.StackOverflow, stack.dup_n(n));
                } else {
                    try std.testing.expectEqual(@as(?usize, @as(usize, n) - 1), evm.verified_ops.checkedDupIndex(n, height));
                    try stack.dup_n(n);
                    try model.append(allocator, model.items[height - n]);
                }
            },
            3 => { // swap_n with any operand byte
                const in_domain = n != 0 and @as(usize, n) + 1 <= height;
                try std.testing.expectEqual(in_domain, evm.verified_ops.checkedSwapIndex(n, height) != null);
                if (!in_domain) {
                    try std.testing.expectError(DefaultStack.Error.StackUnderflow, stack.swap_n(n));
                } else {
                    try stack.swap_n(n);
                    std.mem.swap(u256, &model.items[height - 1], &model.items[height - 1 - n]);
                }
            },
            else => { // pop, so the height also shrinks under the operand
                if (height == 0) {
                    try std.testing.expectError(DefaultStack.Error.StackUnderflow, stack.pop());
                } else {
                    try std.testing.expectEqual(model.pop().?, try stack.pop());
                }
            },
        }
        try checkStackMatchesModel(DefaultStack, &stack, model.items);
    }
}

const dup_swap_domain_corpus: []const []const u8 = &.{
    &.{},
    &.{ 1, 0, 3, 0 }, // DUP0 and SWAP0 on an empty stack
    &.{ 0, 0, 1, 0, 3, 0, 1, 1, 3, 1 }, // one item: DUP0, SWAP0, DUP1, SWAP1
    &.{ 0, 95, 0, 95, 0, 95, 1, 255, 3, 255, 1, 254, 3, 254 }, // 288 items: n = 255 and 254 in range
    &.{ 0, 95, 0, 95, 0, 63, 3, 255, 1, 255, 0, 0, 3, 255 }, // 256 items: SWAP255 exact, then 257
    &.{ 0, 15, 1, 16, 3, 15, 3, 16, 1, 17, 4, 0, 3, 15 }, // 16 items: boundaries at 15, 16, 17
    &.{ 0, 95, 0, 95, 0, 95, 0, 95, 0, 95, 0, 95, 0, 95, 0, 95, 0, 95, 0, 95, 0, 95, 1, 1, 1, 200 }, // capacity
};

const seed_corpus: []const []const u8 = &.{
    &.{},
    &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 },
    &.{ 0, 0, 0, 0, 5, 0, 5, 1, 6, 1, 2, 2, 2, 2, 2 },
    &.{ 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 5, 15, 6, 15 },
    &.{ 1, 0xff, 1, 0x02, 8, 0x20, 3, 0, 2, 0 },
};

test "fuzz default 1024-slot stack model checker" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzDefaultStack), .{ .corpus = seed_corpus });
}

test "fuzz 32-slot stack overflow and boundary model checker" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzSmallStackOverflow), .{ .corpus = seed_corpus });
}

test "fuzz checked dup_n and swap_n over every operand byte" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzCheckedDupSwapDomain), .{ .corpus = dup_swap_domain_corpus });
}

test "fuzz borrowed stack buffer alignment and reset" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBorrowedStack), .{ .corpus = seed_corpus });
}

/// Two little-endian height bytes, then (operation, depth) pairs. The array
/// model grows upward. The two borrowed buffers grow downward, starting with
/// poisoned spare slots so an out-of-range write is visible even on failure.
pub fn fuzzBorrowedDupSwap(_: void, input: []const u8) !void {
    if (input.len < 4) return;
    inline for (.{ SmallStack, DefaultStack }) |S| {
        const capacity: usize = S.stack_capacity;
        const poison = std.math.maxInt(u256);
        var checked_buf: [S.buffer_len]u256 align(64) = @splat(poison);
        var fast_buf: [S.buffer_len]u256 align(64) = @splat(poison);
        var checked = S.initBorrowed(&checked_buf);
        var fast = S.initBorrowed(&fast_buf);
        var model: [capacity]u256 = undefined;
        var height: usize = std.mem.readInt(u16, input[0..2], .little) % (capacity + 1);
        for (0..height) |index| {
            // Distinguish every depth even when a seed generates many zero words.
            const word = (makeWord(input[index % input.len], index) & ~@as(u256, 0xffff)) | index;
            model[index] = word;
            try checked.push(word);
            fast.push_unsafe(word);
        }

        var i: usize = 2;
        while (i + 1 < input.len) : (i += 2) {
            const n = input[i + 1];
            if (input[i] & 1 == 0) {
                if (n == 0 or n > height) {
                    try std.testing.expectError(S.Error.StackUnderflow, checked.dup_n(n));
                } else if (height == capacity) {
                    try std.testing.expectError(S.Error.StackOverflow, checked.dup_n(n));
                } else {
                    try checked.dup_n(n);
                    fast.dup_n_unsafe(n);
                    model[height] = model[height - n];
                    height += 1;
                }
            } else if (n == 0 or n >= height) {
                try std.testing.expectError(S.Error.StackUnderflow, checked.swap_n(n));
            } else {
                try checked.swap_n(n);
                fast.swap_n_unsafe(n);
                std.mem.swap(u256, &model[height - 1], &model[height - 1 - n]);
            }

            try checkStackMatchesModel(S, &checked, model[0..height]);
            try std.testing.expectEqual(height, fast.size());
            try std.testing.expect(std.mem.allEqual(u256, checked_buf[0 .. capacity - height], poison));
            try std.testing.expectEqual(@as(u256, 0), checked_buf[capacity]);
            try std.testing.expectEqualSlices(u256, &checked_buf, &fast_buf);
        }
    }
}

test "fuzz borrowed stack DUP and SWAP against bottom-indexed model" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBorrowedDupSwap), .{ .corpus = &.{
        &.{ 0, 0, 0, 0, 1, 0, 0, 1, 1, 1 },
        &.{ 16, 0, 1, 16, 0, 16, 1, 16, 1, 16 },
        &.{ 31, 0, 0, 31, 0, 1, 1, 31, 1, 32, 0, 0 },
        &.{ 255, 0, 1, 255, 0, 255, 1, 255 },
        &.{ 255, 3, 0, 1, 0, 255, 1, 255, 0, 0 },
        &.{ 0, 4, 0, 16, 1, 16, 1, 0, 0, 0 },
    } });
}

test "borrowed stack DUP and SWAP at every opcode depth boundary" {
    for (1..17) |depth| {
        const n: u8 = @intCast(depth);
        for ([_]u16{ n - 1, n, n + 1, 31, 32, 1023, 1024 }) |height| {
            const lo: u8 = @truncate(height);
            const hi: u8 = @intCast(height >> 8);
            try fuzzBorrowedDupSwap({}, &.{ lo, hi, 1, n, 1, n, 0, n, 1, n });
        }
    }
}

test "borrowed stack DUP and SWAP cover every starting height and operand byte" {
    // SWAP first: even on failure it leaves the height unchanged, so both
    // operations see the same depth boundary. This exhausts the control inputs
    // for both capacities, while the fuzzer varies word values and sequences.
    for (0..DefaultStack.stack_capacity + 1) |height| {
        const lo: u8 = @truncate(height);
        const hi: u8 = @intCast(height >> 8);
        for (0..256) |depth| {
            const n: u8 = @intCast(depth);
            try fuzzBorrowedDupSwap({}, &.{ lo, hi, 1, n, 0, n });
        }
    }
}
