//! Intrusive doubly linked lists stored in `Delegator::ListNode`.
//!
//! Mirrors `LinkedListTrait`, `linked_list_insert`, `linked_list_remove` and
//! `linked_list_traverse` in `category/execution/monad/staking/staking_contract.cpp`.
//! Two lists share each delegator record's node:
//! - `ValidatorsOfDelegator` (key = delegator address, ptr = val id, sentinel 2^64-1,
//!   node at `delegator(ptr, key)`, fields `inext` / `iprev`).
//! - `DelegatorsOfValidator` (key = val id, ptr = delegator address, sentinel 0xff*20,
//!   node at `delegator(key, ptr)`, fields `anext` / `aprev`).
//! A node is in the list iff its prev pointer is non-empty (the sentinel's prev is empty).

const std = @import("std");
const errors = @import("errors.zig");
const constants = @import("constants.zig");
const delegator_mod = @import("delegator.zig");

pub const State = delegator_mod.State;
pub const Address = delegator_mod.Address;
const Delegator = delegator_mod.Delegator;
const ListNode = delegator_mod.ListNode;

pub const ValidatorsOfDelegator = struct {
    pub const Key = Address;
    pub const Ptr = u64;
    pub const sentinel: Ptr = std.math.maxInt(u64);
    pub const empty: Ptr = 0;

    pub fn eql(a: Ptr, b: Ptr) bool {
        return a == b;
    }
    pub fn prev(n: ListNode) Ptr {
        return n.iprev;
    }
    pub fn next(n: ListNode) Ptr {
        return n.inext;
    }
    pub fn setPrev(n: *ListNode, p: Ptr) void {
        n.iprev = p;
    }
    pub fn setNext(n: *ListNode, p: Ptr) void {
        n.inext = p;
    }
    pub fn record(state: State, key: Key, ptr: Ptr) Delegator {
        return Delegator.at(state, ptr, key);
    }
};

pub const DelegatorsOfValidator = struct {
    pub const Key = u64;
    pub const Ptr = Address;
    pub const sentinel: Ptr = .{ .bytes = @splat(0xff) };
    pub const empty: Ptr = .{ .bytes = @splat(0) };

    pub fn eql(a: Ptr, b: Ptr) bool {
        return a.equals(b);
    }
    pub fn prev(n: ListNode) Ptr {
        return n.aprev;
    }
    pub fn next(n: ListNode) Ptr {
        return n.anext;
    }
    pub fn setPrev(n: *ListNode, p: Ptr) void {
        n.aprev = p;
    }
    pub fn setNext(n: *ListNode, p: Ptr) void {
        n.anext = p;
    }
    pub fn record(state: State, key: Key, ptr: Ptr) Delegator {
        return Delegator.at(state, key, ptr);
    }
};

fn loadNode(comptime T: type, state: State, key: T.Key, ptr: T.Ptr) anyerror!ListNode {
    return T.record(state, key, ptr).loadListNode();
}

fn storeNode(comptime T: type, state: State, key: T.Key, ptr: T.Ptr, node: ListNode) anyerror!void {
    return T.record(state, key, ptr).storeListNode(node);
}

/// `linked_list_insert(key, this_ptr)`: pushes at the head; no-op when present.
pub fn insert(comptime T: type, state: State, key: T.Key, this_ptr: T.Ptr) anyerror!void {
    if (T.eql(this_ptr, T.empty) or T.eql(this_ptr, T.sentinel)) return error.StakingInvalidInput;
    var this_node = try loadNode(T, state, key, this_ptr);
    if (!T.eql(T.prev(this_node), T.empty)) return;

    var sentinel_node = try loadNode(T, state, key, T.sentinel);
    const next_ptr = T.next(sentinel_node);
    if (!T.eql(next_ptr, T.empty)) {
        var next_node = try loadNode(T, state, key, next_ptr);
        T.setPrev(&next_node, this_ptr);
        try storeNode(T, state, key, next_ptr, next_node);
    }
    T.setPrev(&this_node, T.sentinel);
    T.setNext(&this_node, next_ptr);
    T.setNext(&sentinel_node, this_ptr);
    try storeNode(T, state, key, this_ptr, this_node);
    try storeNode(T, state, key, T.sentinel, sentinel_node);
}

/// `linked_list_remove(key, this_ptr)`: no-op when absent. Upstream
/// `MONAD_ASSERT_THROW(..., "invalid list entry")` becomes `StakingInvariantViolated`.
pub fn remove(comptime T: type, state: State, key: T.Key, this_ptr: T.Ptr) anyerror!void {
    if (T.eql(this_ptr, T.empty) or T.eql(this_ptr, T.sentinel)) {
        return errors.Invariant.StakingInvariantViolated;
    }
    var this_node = try loadNode(T, state, key, this_ptr);
    if (T.eql(T.prev(this_node), T.empty)) return;

    const prev_ptr = T.prev(this_node);
    const next_ptr = T.next(this_node);
    var prev_node = try loadNode(T, state, key, prev_ptr);
    T.setNext(&prev_node, next_ptr);
    try storeNode(T, state, key, prev_ptr, prev_node);
    if (!T.eql(next_ptr, T.empty)) {
        var next_node = try loadNode(T, state, key, next_ptr);
        T.setPrev(&next_node, prev_ptr);
        try storeNode(T, state, key, next_ptr, next_node);
    }
    T.setPrev(&this_node, T.empty);
    T.setNext(&this_node, T.empty);
    try storeNode(T, state, key, this_ptr, this_node);
}

pub fn Page(comptime Ptr: type) type {
    return struct {
        done: bool,
        next: Ptr,
        /// Slice of the caller's buffer.
        items: []const Ptr,
    };
}

/// `linked_list_traverse(key, start_ptr, limit)`. `start_ptr == empty` starts at the head.
/// A start pointer that is not in the list returns `(true, start_ptr, [])`.
pub fn traverse(
    comptime T: type,
    state: State,
    key: T.Key,
    start_ptr: T.Ptr,
    limit: u32,
    buffer: *[constants.limits.max_linked_list_pagination]T.Ptr,
) anyerror!Page(T.Ptr) {
    if (limit > buffer.len) return errors.Invariant.StakingInvariantViolated;
    var ptr = start_ptr;
    if (T.eql(start_ptr, T.empty)) ptr = T.next(try loadNode(T, state, key, T.sentinel));
    if (T.eql(T.prev(try loadNode(T, state, key, ptr)), T.empty)) {
        return .{ .done = true, .next = ptr, .items = buffer[0..0] };
    }
    var nodes_read: u32 = 0;
    while (!T.eql(ptr, T.empty) and nodes_read < limit) : (nodes_read += 1) {
        const node = try loadNode(T, state, key, ptr);
        buffer[nodes_read] = ptr;
        ptr = T.next(node);
    }
    return .{ .done = T.eql(ptr, T.empty), .next = ptr, .items = buffer[0..nodes_read] };
}

const testing = std.testing;
const MemoryState = @import("memory_state.zig").MemoryState;

test "Monad staking: linked list insert, remove and traverse" {
    var mem = MemoryState.init(testing.allocator);
    defer mem.deinit();
    const s = mem.state();
    const T = DelegatorsOfValidator;
    const a = Address.fromU256(0xa);
    const b = Address.fromU256(0xb);
    const c = Address.fromU256(0xc);
    try insert(T, s, 1, a);
    try insert(T, s, 1, b);
    try insert(T, s, 1, c);
    try insert(T, s, 1, b); // already present: no-op
    var buf: [100]Address = undefined;
    var page = try traverse(T, s, 1, T.empty, 100, &buf);
    try testing.expect(page.done);
    try testing.expectEqual(@as(usize, 3), page.items.len);
    try testing.expect(page.items[0].equals(c) and page.items[1].equals(b) and page.items[2].equals(a));

    page = try traverse(T, s, 1, T.empty, 2, &buf);
    try testing.expect(!page.done and page.next.equals(a));
    page = try traverse(T, s, 1, page.next, 2, &buf);
    try testing.expect(page.done and page.items.len == 1);

    // Bogus pointer and sentinel start: (true, ptr, []).
    page = try traverse(T, s, 1, Address.fromU256(0xdead), 100, &buf);
    try testing.expect(page.done and page.items.len == 0 and page.next.equals(Address.fromU256(0xdead)));
    page = try traverse(T, s, 1, T.sentinel, 100, &buf);
    try testing.expect(page.done and page.items.len == 0);

    try remove(T, s, 1, b);
    try remove(T, s, 1, b); // absent: no-op
    page = try traverse(T, s, 1, T.empty, 100, &buf);
    try testing.expect(page.items.len == 2 and page.items[0].equals(c) and page.items[1].equals(a));
    try remove(T, s, 1, c);
    try remove(T, s, 1, a);
    page = try traverse(T, s, 1, T.empty, 100, &buf);
    try testing.expect(page.done and page.items.len == 0 and page.next.equals(T.empty));

    try testing.expectError(error.StakingInvalidInput, insert(T, s, 1, T.empty));
    try testing.expectError(error.StakingInvalidInput, insert(T, s, 1, T.sentinel));
    try testing.expectError(error.StakingInvariantViolated, remove(T, s, 1, T.sentinel));
    try testing.expectError(error.StakingInvalidInput, insert(ValidatorsOfDelegator, s, a, 0));
    try testing.expectError(error.StakingInvariantViolated, remove(ValidatorsOfDelegator, s, a, std.math.maxInt(u64)));
}
