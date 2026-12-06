//! Guesses the destinations of dynamic jumps.
//!
//! Solidity calls an internal function by pushing a return address and
//! jumping to the function, which later jumps back to that address. The
//! return is a dynamic jump, but its destination is a constant some caller
//! pushed. This pass follows such constants along static edges, through the
//! stack moves of every block, and gives each dynamic JUMP the destinations
//! that reach its operand (at most `max_guesses`).
//!
//! The result is a hint, never a proof: the emitter compares the actual
//! destination with each guess and takes a direct, value-carrying edge on a
//! match, and falls back to the dispatch block otherwise. A wrong or missing
//! guess costs a compare; it cannot change behavior.

const std = @import("std");

/// Stack depths tracked per block; deeper items are not followed.
pub const width = 32;
pub const max_guesses = 4;

/// Where a stack item at block exit came from.
pub const Origin = union(enum) {
    /// The block's entry item at this depth.
    entry: u16,
    /// A pushed constant that is the JUMPDEST of this block.
    dest: u32,
    other,
};

/// One block as the dataflow sees it.
pub const Summary = struct {
    /// Origin of the item at each depth when the block ends (0 is the top).
    exit: [width]Origin = @splat(.other),
    /// Origin of the destination operand of a dynamic JUMP.
    jump: Origin = .other,
};

/// A set of at most `max_guesses` destination blocks.
pub const Set = struct {
    blocks: [max_guesses]u32 = undefined,
    len: u8 = 0,
    /// More destinations reached here than a compare chain is worth.
    many: bool = false,

    fn add(self: *Set, block: u32) bool {
        if (self.many) return false;
        for (self.blocks[0..self.len]) |have| {
            if (have == block) return false;
        }
        if (self.len == max_guesses) {
            self.many = true;
            return true;
        }
        self.blocks[self.len] = block;
        self.len += 1;
        return true;
    }

    fn merge(self: *Set, other: Set) bool {
        var changed = false;
        if (other.many and !self.many) {
            self.many = true;
            changed = true;
        }
        for (other.blocks[0..other.len]) |block| changed = self.add(block) or changed;
        return changed;
    }

    pub fn slice(self: *const Set) []const u32 {
        return if (self.many) &.{} else self.blocks[0..self.len];
    }
};

pub const Flow = struct {
    allocator: std.mem.Allocator,
    summaries: []const Summary,
    /// `sets[block * width + depth]`: destinations that may be in that entry item.
    sets: []Set,
    work: std.ArrayList(u32) = .empty,
    queued: []bool,

    pub fn init(allocator: std.mem.Allocator, summaries: []const Summary) error{OutOfMemory}!Flow {
        const sets = try allocator.alloc(Set, summaries.len * width);
        errdefer allocator.free(sets);
        @memset(sets, .{});
        const queued = try allocator.alloc(bool, summaries.len);
        @memset(queued, false);
        return .{ .allocator = allocator, .summaries = summaries, .sets = sets, .queued = queued };
    }

    pub fn deinit(self: *Flow) void {
        self.allocator.free(self.sets);
        self.allocator.free(self.queued);
        self.work.deinit(self.allocator);
    }

    fn entrySet(self: *const Flow, block: u32, depth: usize) Set {
        return if (depth < width) self.sets[block * width + depth] else .{};
    }

    fn exitSet(self: *const Flow, block: u32, depth: usize) Set {
        return switch (self.summaries[block].exit[depth]) {
            .entry => |from| self.entrySet(block, from),
            .dest => |target| blk: {
                var one = Set{};
                _ = one.add(target);
                break :blk one;
            },
            .other => .{},
        };
    }

    /// The guessed destinations of the dynamic JUMP that ends `block`.
    pub fn guesses(self: *const Flow, block: u32) Set {
        return switch (self.summaries[block].jump) {
            .entry => |from| self.entrySet(block, from),
            else => .{},
        };
    }

    pub fn enqueue(self: *Flow, block: u32) error{OutOfMemory}!void {
        if (self.queued[block]) return;
        self.queued[block] = true;
        try self.work.append(self.allocator, block);
    }

    /// Sends the exit state of `from` along the edge to `to`.
    pub fn propagate(self: *Flow, from: u32, to: u32) error{OutOfMemory}!void {
        var changed = false;
        for (0..width) |depth| {
            const out = self.exitSet(from, depth);
            if (out.len == 0 and !out.many) continue;
            changed = self.sets[to * width + depth].merge(out) or changed;
        }
        if (changed) try self.enqueue(to);
    }

    pub fn next(self: *Flow) ?u32 {
        const block = self.work.pop() orelse return null;
        self.queued[block] = false;
        return block;
    }
};

const testing = std.testing;

test "a destination pushed by two callers reaches the callee's return jump as two guesses" {
    // Blocks 0 and 1 push return addresses (blocks 3 and 4) and jump to block 2,
    // whose dynamic JUMP takes its destination from entry depth 0.
    var summaries: [5]Summary = @splat(.{});
    summaries[0].exit[0] = .{ .dest = 3 };
    summaries[1].exit[0] = .{ .dest = 4 };
    summaries[2].jump = .{ .entry = 0 };
    var flow = try Flow.init(testing.allocator, &summaries);
    defer flow.deinit();
    try flow.propagate(0, 2);
    try flow.propagate(1, 2);
    try testing.expectEqualSlices(u32, &.{ 3, 4 }, flow.guesses(2).slice());
    try testing.expectEqual(@as(?u32, 2), flow.next());
    try testing.expectEqual(@as(?u32, null), flow.next());
}

test "more destinations than a compare chain is worth give no guess" {
    var summaries: [7]Summary = @splat(.{});
    for (0..6) |index| summaries[index].exit[0] = .{ .dest = @intCast(index) };
    summaries[6].jump = .{ .entry = 0 };
    var flow = try Flow.init(testing.allocator, &summaries);
    defer flow.deinit();
    for (0..6) |index| try flow.propagate(@intCast(index), 6);
    try testing.expectEqual(@as(usize, 0), flow.guesses(6).slice().len);
}

test "an item a block passes through keeps its destinations" {
    // Block 0 pushes dest 2 at depth 1; block 1 moves entry depth 1 to its top and jumps there.
    var summaries: [3]Summary = @splat(.{});
    summaries[0].exit[1] = .{ .dest = 2 };
    summaries[1].jump = .{ .entry = 1 };
    var flow = try Flow.init(testing.allocator, &summaries);
    defer flow.deinit();
    try flow.propagate(0, 1);
    try testing.expectEqualSlices(u32, &.{2}, flow.guesses(1).slice());
}
