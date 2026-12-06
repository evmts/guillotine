//! Incremental RLP/Keccak Merkle Patricia Trie root hash builder.
const std = @import("std");
const Allocator = std.mem.Allocator;
const trie = @import("trie.zig");
const primitives = @import("voltaire");

const TrieNode = trie.TrieNode;
const HashValue = trie.HashValue;
const BranchNode = trie.BranchNode;
const ExtensionNode = trie.ExtensionNode;
const LeafNode = trie.LeafNode;
const TrieError = trie.TrieError;

/// Error types for HashBuilder operations
const HashBuilderError = std.mem.Allocator.Error || TrieError;

/// Iterator for traversing all key-value pairs in the trie
pub const TrieIterator = struct {
    const StackItem = struct {
        node: TrieNode,
        path: []u8, // Nibbles traversed so far
        branch_index: u8, // For branch nodes, which child we're on
        /// For branch nodes: the branch's own value has been returned. Tracked apart
        /// from `branch_index` so that child 0 is still visited afterwards.
        value_returned: bool = false,
    };

    allocator: Allocator,
    builder: *const HashBuilder,
    stack: std.ArrayList(StackItem),
    finished: bool,

    pub fn init(allocator: Allocator, builder: *const HashBuilder) !TrieIterator {
        var stack = std.ArrayList(StackItem).empty;
        errdefer stack.deinit(allocator);

        // Initialize with root if it exists
        if (builder.root_hash) |root| {
            if (builder.nodes.get(root)) |root_node| {
                const path = try allocator.alloc(u8, 0);
                errdefer allocator.free(path);
                try stack.append(allocator, StackItem{
                    .node = root_node,
                    .path = path,
                    .branch_index = 0,
                });
            }
        }

        return TrieIterator{
            .allocator = allocator,
            .builder = builder,
            .stack = stack,
            .finished = builder.root_hash == null,
        };
    }

    pub fn deinit(self: *TrieIterator) void {
        // Free all path allocations
        for (self.stack.items) |item| {
            self.allocator.free(item.path);
        }
        self.stack.deinit(self.allocator);
    }

    /// Get the next key-value pair
    /// Returns null when iteration is complete
    /// Caller must free the returned key and value
    pub fn next(self: *TrieIterator) !?struct { key: []u8, value: []u8 } {
        if (self.finished or self.stack.items.len == 0) {
            return null;
        }

        while (self.stack.items.len > 0) {
            const top_idx = self.stack.items.len - 1;
            const current = &self.stack.items[top_idx];

            switch (current.node) {
                .Empty => {
                    self.allocator.free(current.path);
                    _ = self.stack.pop();
                },
                .Leaf => |leaf| {
                    const full_path = try self.allocator.alloc(u8, current.path.len + leaf.nibbles.len);
                    defer self.allocator.free(full_path);
                    @memcpy(full_path[0..current.path.len], current.path);
                    @memcpy(full_path[current.path.len..], leaf.nibbles);

                    const key = try trie.nibbles_to_key(self.allocator, full_path);
                    errdefer self.allocator.free(key);

                    const value = switch (leaf.value) {
                        .Raw => |data| try self.allocator.dupe(u8, data),
                        .Hash => return TrieError.InvalidNode,
                    };

                    self.allocator.free(current.path);
                    _ = self.stack.pop();

                    return .{ .key = key, .value = value };
                },
                .Extension => |extension| {
                    const next_node = switch (extension.next) {
                        .Raw => return TrieError.InvalidNode,
                        .Hash => |hash| self.builder.nodes.get(hash) orelse return TrieError.NonExistentNode,
                    };
                    const new_path = try self.allocator.alloc(u8, current.path.len + extension.nibbles.len);
                    @memcpy(new_path[0..current.path.len], current.path);
                    @memcpy(new_path[current.path.len..], extension.nibbles);

                    self.allocator.free(current.path);
                    current.* = StackItem{
                        .node = next_node,
                        .path = new_path,
                        .branch_index = 0,
                    };
                },
                .Branch => |branch| {
                    if (!current.value_returned and branch.value != null) {
                        const key = try trie.nibbles_to_key(self.allocator, current.path);
                        errdefer self.allocator.free(key);
                        const value = switch (branch.value.?) {
                            .Raw => |data| try self.allocator.dupe(u8, data),
                            .Hash => return TrieError.InvalidNode,
                        };

                        current.value_returned = true;
                        return .{ .key = key, .value = value };
                    }

                    var found_child = false;
                    while (self.stack.items[top_idx].branch_index < 16) {
                        const branch_idx = self.stack.items[top_idx].branch_index;
                        const idx: u4 = @intCast(branch_idx);
                        if (!branch.children_mask.is_set(idx)) {
                            self.stack.items[top_idx].branch_index += 1;
                            continue;
                        }
                        const child = branch.children[branch_idx].?;
                        const parent_path = self.stack.items[top_idx].path;
                        const new_path = try self.allocator.alloc(u8, parent_path.len + 1);
                        errdefer self.allocator.free(new_path);
                        @memcpy(new_path[0..parent_path.len], parent_path);
                        new_path[parent_path.len] = branch_idx;

                        switch (child) {
                            .Raw => |data| {
                                const key = try trie.nibbles_to_key(self.allocator, new_path);
                                errdefer self.allocator.free(key);
                                const value = try self.allocator.dupe(u8, data);
                                self.allocator.free(new_path);
                                self.stack.items[top_idx].branch_index = branch_idx + 1;
                                return .{ .key = key, .value = value };
                            },
                            .Hash => |hash| {
                                const child_node = self.builder.nodes.get(hash) orelse return TrieError.NonExistentNode;
                                try self.stack.append(self.allocator, StackItem{
                                    .node = child_node,
                                    .path = new_path,
                                    .branch_index = 0,
                                });
                                self.stack.items[top_idx].branch_index = branch_idx + 1;
                                found_child = true;
                                break;
                            },
                        }
                    }

                    if (!found_child) {
                        self.allocator.free(self.stack.items[top_idx].path);
                        _ = self.stack.pop();
                    }
                },
            }
        }

        self.finished = true;
        return null;
    }
};

/// Complete Patricia Merkle Trie implementation with safe memory management
pub const HashBuilder = struct {
    allocator: Allocator,
    // Store nodes by their 32-byte Keccak hash directly (zero hex-string heap allocations).
    nodes: std.AutoHashMap([32]u8, TrieNode),
    // The root node's hash (if built)
    root_hash: ?[32]u8,

    pub fn init(allocator: Allocator) HashBuilder {
        return HashBuilder{
            .allocator = allocator,
            .nodes = std.AutoHashMap([32]u8, TrieNode).init(allocator),
            .root_hash = null,
        };
    }

    pub fn deinit(self: *HashBuilder) void {
        var it = self.nodes.valueIterator();
        while (it.next()) |node_ptr| {
            var node = node_ptr.*;
            node.deinit(self.allocator);
        }
        self.nodes.deinit();
    }

    pub fn reset(self: *HashBuilder) void {
        var it = self.nodes.valueIterator();
        while (it.next()) |node_ptr| {
            var node = node_ptr.*;
            node.deinit(self.allocator);
        }
        self.nodes.clearRetainingCapacity();

        self.root_hash = null;
    }

    /// Store a node and return its hash. Always takes ownership of `node`,
    /// freeing it on both duplicate-hash and error paths.
    fn store_node(self: *HashBuilder, node: TrieNode) HashBuilderError![32]u8 {
        var owned = node;
        errdefer owned.deinit(self.allocator);
        const hash = try owned.hash(self.allocator);

        if (self.nodes.contains(hash)) {
            owned.deinit(self.allocator);
            return hash;
        }

        try self.nodes.put(hash, owned);
        return hash;
    }

    fn makeLeafRaw(self: *HashBuilder, nibbles: []const u8, value: []const u8) HashBuilderError!TrieNode {
        const path_copy = try self.allocator.dupe(u8, nibbles);
        errdefer self.allocator.free(path_copy);
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);
        return .{ .Leaf = try LeafNode.init(self.allocator, path_copy, .{ .Raw = value_copy }) };
    }

    fn makeLeafFromHashValue(self: *HashBuilder, nibbles: []const u8, val: HashValue) HashBuilderError!TrieNode {
        const path_copy = try self.allocator.dupe(u8, nibbles);
        errdefer self.allocator.free(path_copy);
        const val_copy = try val.dupe(self.allocator);
        errdefer val_copy.deinit(self.allocator);
        return .{ .Leaf = try LeafNode.init(self.allocator, path_copy, val_copy) };
    }

    /// Add a key-value pair to the trie
    pub fn insert(self: *HashBuilder, key: []const u8, value: []const u8) HashBuilderError!void {
        const nibbles = try trie.key_to_nibbles(self.allocator, key);
        defer self.allocator.free(nibbles);

        const root_node = if (self.root_hash) |hash|
            self.nodes.get(hash) orelse return TrieError.NonExistentNode
        else
            TrieNode{ .Empty = {} };

        const new_root = try self.insert_node(root_node, nibbles, value);
        self.root_hash = try self.store_node(new_root);
    }

    /// Get a value from the trie
    pub fn get(self: *HashBuilder, key: []const u8) HashBuilderError!?[]const u8 {
        const root = self.root_hash orelse return null;

        const nibbles = try trie.key_to_nibbles(self.allocator, key);
        defer self.allocator.free(nibbles);

        const root_node = self.nodes.get(root) orelse return TrieError.NonExistentNode;
        return try self.get_value(root_node, nibbles);
    }

    /// Delete a key-value pair from the trie
    pub fn delete(self: *HashBuilder, key: []const u8) HashBuilderError!void {
        const root = self.root_hash orelse return;

        const nibbles = try trie.key_to_nibbles(self.allocator, key);
        defer self.allocator.free(nibbles);

        const root_node = self.nodes.get(root) orelse return TrieError.NonExistentNode;

        const result = try self.delete_node(root_node, nibbles);
        if (result) |new_root| {
            self.root_hash = try self.store_node(new_root);
        } else {
            self.root_hash = null;
        }
    }

    /// Get the root hash
    pub fn get_root_hash(self: *const HashBuilder) ?[32]u8 {
        return self.root_hash;
    }

    /// Create an iterator for traversing all key-value pairs
    /// Returns keys in lexicographic order (depth-first traversal)
    pub fn iterator(self: *const HashBuilder, allocator: Allocator) !TrieIterator {
        return try TrieIterator.init(allocator, self);
    }

    const TraversalFrame = union(enum) {
        extension: []const u8,
        branch: struct {
            node: BranchNode,
            key: u8,
        },

        fn deinit(self: *TraversalFrame, allocator: Allocator) void {
            switch (self.*) {
                .extension => {},
                .branch => |*b| b.node.deinit(allocator),
            }
        }
    };

    fn deinitFrames(self: *HashBuilder, frames: *std.ArrayList(TraversalFrame)) void {
        for (frames.items) |*frame| frame.deinit(self.allocator);
        frames.deinit(self.allocator);
    }

    /// Iteratively insert a key-value pair (descent + bottom-up rebuild, zero recursion).
    fn insert_node(
        self: *HashBuilder,
        start_node: TrieNode,
        start_nibbles: []const u8,
        value: []const u8,
    ) HashBuilderError!TrieNode {
        var frames = std.ArrayList(TraversalFrame).empty;
        errdefer self.deinitFrames(&frames);

        var cur_node = start_node;
        var remaining = start_nibbles;
        const max_steps: usize = start_nibbles.len + 2;
        var steps: usize = 0;

        var rebuilt: ?TrieNode = null;
        errdefer if (rebuilt) |*owned| owned.deinit(self.allocator);

        while (steps < max_steps) : (steps += 1) {
            switch (cur_node) {
                .Empty => {
                    rebuilt = try self.makeLeafRaw(remaining, value);
                    break;
                },
                .Leaf => |leaf| {
                    if (std.mem.eql(u8, leaf.nibbles, remaining)) {
                        rebuilt = try self.makeLeafRaw(remaining, value);
                    } else {
                        rebuilt = try self.split_leaf(leaf, remaining, value);
                    }
                    break;
                },
                .Extension => |extension| {
                    const common_len = common_prefix_length(extension.nibbles, remaining);
                    if (common_len == extension.nibbles.len) {
                        const next_node = switch (extension.next) {
                            .Raw => return TrieError.InvalidNode,
                            .Hash => |hash| self.nodes.get(hash) orelse return TrieError.NonExistentNode,
                        };
                        try frames.append(self.allocator, .{ .extension = extension.nibbles });
                        cur_node = next_node;
                        remaining = remaining[common_len..];
                    } else {
                        rebuilt = try self.split_extension(extension, remaining, value, common_len);
                        break;
                    }
                },
                .Branch => |branch| {
                    var new_branch = try branch.dupe(self.allocator);
                    errdefer new_branch.deinit(self.allocator);

                    if (remaining.len == 0) {
                        const val_copy = try self.allocator.dupe(u8, value);
                        if (new_branch.value) |*old_value| old_value.deinit(self.allocator);
                        new_branch.value = HashValue{ .Raw = val_copy };
                        rebuilt = TrieNode{ .Branch = new_branch };
                        break;
                    }

                    const key = remaining[0];
                    const tail = remaining[1..];
                    if (new_branch.children_mask.is_set(@intCast(key))) {
                        const child = new_branch.children[key].?;
                        if (child == .Hash) {
                            const next_node = self.nodes.get(child.Hash) orelse return TrieError.NonExistentNode;
                            try frames.append(self.allocator, .{ .branch = .{ .node = new_branch, .key = key } });
                            cur_node = next_node;
                            remaining = tail;
                            continue;
                        }
                        rebuilt = try self.insert_branch_raw_child(&new_branch, key, child.Raw, tail, value);
                        break;
                    }

                    if (tail.len == 0) {
                        new_branch.children[key] = HashValue{ .Raw = try self.allocator.dupe(u8, value) };
                    } else {
                        const leaf_node = try self.makeLeafRaw(tail, value);
                        const leaf_hash = try self.store_node(leaf_node);
                        new_branch.children[key] = HashValue{ .Hash = leaf_hash };
                    }
                    new_branch.children_mask.set(@intCast(key));
                    rebuilt = TrieNode{ .Branch = new_branch };
                    break;
                },
            }
        }
        if (rebuilt == null) return TrieError.InvalidNode;

        while (frames.pop()) |frame| {
            switch (frame) {
                .extension => |ext_nibbles| {
                    const path_copy = try self.allocator.dupe(u8, ext_nibbles);
                    errdefer self.allocator.free(path_copy);
                    const child_node = rebuilt.?;
                    rebuilt = null;
                    const updated_hash = try self.store_node(child_node);
                    const new_ext = try ExtensionNode.init(
                        self.allocator,
                        path_copy,
                        HashValue{ .Hash = updated_hash },
                    );
                    rebuilt = TrieNode{ .Extension = new_ext };
                },
                .branch => |b| {
                    var branch_node = b.node;
                    errdefer branch_node.deinit(self.allocator);
                    const child_node = rebuilt.?;
                    rebuilt = null;
                    const updated_hash = try self.store_node(child_node);
                    branch_node.children[b.key].?.deinit(self.allocator);
                    branch_node.children[b.key] = HashValue{ .Hash = updated_hash };
                    rebuilt = TrieNode{ .Branch = branch_node };
                },
            }
        }
        frames.deinit(self.allocator);
        return rebuilt.?;
    }

    fn insert_branch_raw_child(
        self: *HashBuilder,
        new_branch: *BranchNode,
        key: u8,
        existing_data: []const u8,
        remaining_path: []const u8,
        value: []const u8,
    ) HashBuilderError!TrieNode {
        if (remaining_path.len == 0) {
            const replacement = HashValue{ .Raw = try self.allocator.dupe(u8, value) };
            new_branch.children[key].?.deinit(self.allocator);
            new_branch.children[key] = replacement;
            return TrieNode{ .Branch = new_branch.* };
        }

        var sub_branch: ?BranchNode = BranchNode.init();
        errdefer if (sub_branch) |*b| b.deinit(self.allocator);
        if (remaining_path.len == 1) {
            sub_branch.?.children[remaining_path[0]] = HashValue{ .Raw = try self.allocator.dupe(u8, value) };
            sub_branch.?.children_mask.set(@intCast(remaining_path[0]));
        } else {
            const leaf_node = try self.makeLeafRaw(remaining_path[1..], value);
            const leaf_hash = try self.store_node(leaf_node);
            sub_branch.?.children[remaining_path[0]] = HashValue{ .Hash = leaf_hash };
            sub_branch.?.children_mask.set(@intCast(remaining_path[0]));
        }
        sub_branch.?.value = HashValue{ .Raw = try self.allocator.dupe(u8, existing_data) };
        const completed_sub = sub_branch.?;
        sub_branch = null;
        const updated_hash = try self.store_node(TrieNode{ .Branch = completed_sub });
        new_branch.children[key].?.deinit(self.allocator);
        new_branch.children[key] = HashValue{ .Hash = updated_hash };
        return TrieNode{ .Branch = new_branch.* };
    }

    fn split_leaf(
        self: *HashBuilder,
        leaf: LeafNode,
        nibbles: []const u8,
        value: []const u8,
    ) HashBuilderError!TrieNode {
        const common_len = common_prefix_length(leaf.nibbles, nibbles);
        var branch_opt: ?BranchNode = BranchNode.init();
        errdefer if (branch_opt) |*b| b.deinit(self.allocator);

        if (leaf.nibbles.len > common_len) {
            const existing_key = leaf.nibbles[common_len];
            if (leaf.nibbles.len == common_len + 1) {
                branch_opt.?.children[existing_key] = try leaf.value.dupe(self.allocator);
            } else {
                const new_node = try self.makeLeafFromHashValue(leaf.nibbles[common_len + 1 ..], leaf.value);
                branch_opt.?.children[existing_key] = HashValue{ .Hash = try self.store_node(new_node) };
            }
            branch_opt.?.children_mask.set(@intCast(existing_key));
        } else if (common_len > 0) {
            branch_opt.?.value = try leaf.value.dupe(self.allocator);
        }

        if (nibbles.len > common_len) {
            const new_key = nibbles[common_len];
            if (nibbles.len == common_len + 1) {
                branch_opt.?.children[new_key] = HashValue{ .Raw = try self.allocator.dupe(u8, value) };
            } else {
                const new_node = try self.makeLeafRaw(nibbles[common_len + 1 ..], value);
                branch_opt.?.children[new_key] = HashValue{ .Hash = try self.store_node(new_node) };
            }
            branch_opt.?.children_mask.set(@intCast(new_key));
        } else {
            branch_opt.?.value = HashValue{ .Raw = try self.allocator.dupe(u8, value) };
        }

        if (common_len == 0) {
            const completed_branch = branch_opt.?;
            branch_opt = null;
            return TrieNode{ .Branch = completed_branch };
        }

        const common_prefix = try self.allocator.dupe(u8, nibbles[0..common_len]);
        errdefer self.allocator.free(common_prefix);
        const completed_branch = branch_opt.?;
        branch_opt = null;
        const branch_hash = try self.store_node(TrieNode{ .Branch = completed_branch });
        const extension = try ExtensionNode.init(self.allocator, common_prefix, HashValue{ .Hash = branch_hash });
        return TrieNode{ .Extension = extension };
    }

    fn split_extension(
        self: *HashBuilder,
        extension: ExtensionNode,
        nibbles: []const u8,
        value: []const u8,
        common_len: usize,
    ) HashBuilderError!TrieNode {
        var branch_opt: ?BranchNode = BranchNode.init();
        errdefer if (branch_opt) |*b| b.deinit(self.allocator);

        const ext_key = extension.nibbles[common_len];
        if (extension.nibbles.len == common_len + 1) {
            branch_opt.?.children[ext_key] = try extension.next.dupe(self.allocator);
            branch_opt.?.children_mask.set(@intCast(ext_key));
        } else {
            var remaining_ext_path: ?[]u8 = try self.allocator.dupe(u8, extension.nibbles[common_len + 1 ..]);
            errdefer if (remaining_ext_path) |p| self.allocator.free(p);
            var next_copy: ?HashValue = try extension.next.dupe(self.allocator);
            errdefer if (next_copy) |v| v.deinit(self.allocator);
            const new_extension = try ExtensionNode.init(self.allocator, remaining_ext_path.?, next_copy.?);
            remaining_ext_path = null;
            next_copy = null;
            const ext_hash = try self.store_node(TrieNode{ .Extension = new_extension });
            branch_opt.?.children[ext_key] = HashValue{ .Hash = ext_hash };
            branch_opt.?.children_mask.set(@intCast(ext_key));
        }

        if (nibbles.len > common_len) {
            const new_key = nibbles[common_len];
            if (nibbles.len == common_len + 1) {
                branch_opt.?.children[new_key] = HashValue{ .Raw = try self.allocator.dupe(u8, value) };
            } else {
                const leaf_node = try self.makeLeafRaw(nibbles[common_len + 1 ..], value);
                branch_opt.?.children[new_key] = HashValue{ .Hash = try self.store_node(leaf_node) };
            }
            branch_opt.?.children_mask.set(@intCast(new_key));
        } else {
            branch_opt.?.value = HashValue{ .Raw = try self.allocator.dupe(u8, value) };
        }

        if (common_len == 0) {
            const completed_branch = branch_opt.?;
            branch_opt = null;
            return TrieNode{ .Branch = completed_branch };
        }

        const common_prefix = try self.allocator.dupe(u8, nibbles[0..common_len]);
        errdefer self.allocator.free(common_prefix);
        const completed_branch = branch_opt.?;
        branch_opt = null;
        const branch_hash = try self.store_node(TrieNode{ .Branch = completed_branch });
        const new_extension = try ExtensionNode.init(self.allocator, common_prefix, HashValue{ .Hash = branch_hash });
        return TrieNode{ .Extension = new_extension };
    }

    /// Iteratively look up a key in the trie (zero recursion, zero heap allocations).
    fn get_value(
        self: *const HashBuilder,
        start_node: TrieNode,
        start_nibbles: []const u8,
    ) HashBuilderError!?[]const u8 {
        var cur_node = start_node;
        var remaining = start_nibbles;
        const max_steps: usize = start_nibbles.len + 2;
        var steps: usize = 0;

        while (steps < max_steps) : (steps += 1) {
            switch (cur_node) {
                .Empty => return null,
                .Leaf => |leaf| {
                    if (!std.mem.eql(u8, leaf.nibbles, remaining)) return null;
                    return switch (leaf.value) {
                        .Raw => |data| data,
                        .Hash => TrieError.InvalidNode,
                    };
                },
                .Extension => |extension| {
                    if (remaining.len < extension.nibbles.len) return null;
                    if (!std.mem.eql(u8, extension.nibbles, remaining[0..extension.nibbles.len])) return null;
                    cur_node = switch (extension.next) {
                        .Raw => return TrieError.InvalidNode,
                        .Hash => |hash| self.nodes.get(hash) orelse return TrieError.NonExistentNode,
                    };
                    remaining = remaining[extension.nibbles.len..];
                },
                .Branch => |branch| {
                    if (remaining.len == 0) {
                        const value = branch.value orelse return null;
                        return switch (value) {
                            .Raw => |data| data,
                            .Hash => TrieError.InvalidNode,
                        };
                    }
                    const key = remaining[0];
                    if (!branch.children_mask.is_set(@intCast(key))) return null;
                    const child = branch.children[key].?;
                    switch (child) {
                        .Raw => |data| return if (remaining.len == 1) data else null,
                        .Hash => |hash| {
                            cur_node = self.nodes.get(hash) orelse return TrieError.NonExistentNode;
                            remaining = remaining[1..];
                        },
                    }
                },
            }
        }
        return TrieError.InvalidNode;
    }

    /// Iteratively delete a key from the trie (descent + bottom-up canonical collapse, zero recursion).
    fn delete_node(self: *HashBuilder, start_node: TrieNode, start_nibbles: []const u8) HashBuilderError!?TrieNode {
        var frames = std.ArrayList(TraversalFrame).empty;
        errdefer self.deinitFrames(&frames);

        var cur_node = start_node;
        var remaining = start_nibbles;
        const max_steps: usize = start_nibbles.len + 2;
        var steps: usize = 0;

        var current: ?TrieNode = null;
        errdefer if (current) |*owned| owned.deinit(self.allocator);
        var settled = false;

        while (steps < max_steps) : (steps += 1) {
            switch (cur_node) {
                .Empty => {
                    current = null;
                    settled = true;
                    break;
                },
                .Leaf => |leaf| {
                    if (std.mem.eql(u8, leaf.nibbles, remaining)) {
                        current = null;
                    } else {
                        current = try self.makeLeafFromHashValue(leaf.nibbles, leaf.value);
                    }
                    settled = true;
                    break;
                },
                .Extension => |extension| {
                    if (remaining.len < extension.nibbles.len or
                        !std.mem.eql(u8, extension.nibbles, remaining[0..extension.nibbles.len]))
                    {
                        const path_copy = try self.allocator.dupe(u8, extension.nibbles);
                        errdefer self.allocator.free(path_copy);
                        const next_copy = try extension.next.dupe(self.allocator);
                        errdefer next_copy.deinit(self.allocator);
                        const new_ext = try ExtensionNode.init(self.allocator, path_copy, next_copy);
                        current = TrieNode{ .Extension = new_ext };
                        settled = true;
                        break;
                    }
                    const next_node = switch (extension.next) {
                        .Raw => return TrieError.InvalidNode,
                        .Hash => |hash| self.nodes.get(hash) orelse return TrieError.NonExistentNode,
                    };
                    try frames.append(self.allocator, .{ .extension = extension.nibbles });
                    cur_node = next_node;
                    remaining = remaining[extension.nibbles.len..];
                },
                .Branch => |branch| {
                    var new_branch: ?BranchNode = try branch.dupe(self.allocator);
                    errdefer if (new_branch) |*b| b.deinit(self.allocator);

                    if (remaining.len == 0) {
                        if (new_branch.?.value) |*value| {
                            value.deinit(self.allocator);
                            new_branch.?.value = null;
                        }
                        current = try self.collapse_branch(&new_branch);
                        settled = true;
                        break;
                    }

                    const key = remaining[0];
                    if (new_branch.?.children_mask.is_set(@intCast(key))) {
                        const child = new_branch.?.children[key].?;
                        switch (child) {
                            .Raw => {
                                if (remaining.len == 1) {
                                    new_branch.?.children[key].?.deinit(self.allocator);
                                    new_branch.?.children[key] = null;
                                    new_branch.?.children_mask.unset(@intCast(key));
                                }
                            },
                            .Hash => |hash| {
                                const next_node = self.nodes.get(hash) orelse return TrieError.NonExistentNode;
                                const owned_branch = new_branch.?;
                                try frames.append(self.allocator, .{ .branch = .{ .node = owned_branch, .key = key } });
                                new_branch = null;
                                cur_node = next_node;
                                remaining = remaining[1..];
                                continue;
                            },
                        }
                    }

                    current = try self.collapse_branch(&new_branch);
                    settled = true;
                    break;
                },
            }
        }
        if (!settled) return TrieError.InvalidNode;

        while (frames.pop()) |frame| {
            switch (frame) {
                .extension => |ext_nibbles| {
                    current = try self.unwind_delete_extension(ext_nibbles, &current);
                },
                .branch => |b| {
                    var branch_node: ?BranchNode = b.node;
                    errdefer if (branch_node) |*owned| owned.deinit(self.allocator);
                    current = try self.unwind_delete_branch(&branch_node, b.key, &current);
                },
            }
        }
        frames.deinit(self.allocator);
        return current;
    }

    fn unwind_delete_extension(
        self: *HashBuilder,
        ext_nibbles: []const u8,
        child: *?TrieNode,
    ) HashBuilderError!?TrieNode {
        const new_next = child.* orelse return null;
        return switch (new_next) {
            .Leaf => |child_leaf| {
                const merged_path = try self.allocator.alloc(u8, ext_nibbles.len + child_leaf.nibbles.len);
                errdefer self.allocator.free(merged_path);
                @memcpy(merged_path[0..ext_nibbles.len], ext_nibbles);
                @memcpy(merged_path[ext_nibbles.len..], child_leaf.nibbles);
                child.* = null;
                self.allocator.free(child_leaf.nibbles);
                return TrieNode{ .Leaf = try LeafNode.init(self.allocator, merged_path, child_leaf.value) };
            },
            .Extension => |child_ext| {
                const merged_path = try self.allocator.alloc(u8, ext_nibbles.len + child_ext.nibbles.len);
                errdefer self.allocator.free(merged_path);
                @memcpy(merged_path[0..ext_nibbles.len], ext_nibbles);
                @memcpy(merged_path[ext_nibbles.len..], child_ext.nibbles);
                child.* = null;
                self.allocator.free(child_ext.nibbles);
                return TrieNode{ .Extension = try ExtensionNode.init(self.allocator, merged_path, child_ext.next) };
            },
            else => {
                const path_copy = try self.allocator.dupe(u8, ext_nibbles);
                errdefer self.allocator.free(path_copy);
                child.* = null;
                const new_hash = try self.store_node(new_next);
                return TrieNode{ .Extension = try ExtensionNode.init(
                    self.allocator,
                    path_copy,
                    HashValue{ .Hash = new_hash },
                ) };
            },
        };
    }

    fn unwind_delete_branch(
        self: *HashBuilder,
        branch: *?BranchNode,
        key: u8,
        child: *?TrieNode,
    ) HashBuilderError!?TrieNode {
        if (child.*) |new_next| {
            if (new_next == .Leaf and new_next.Leaf.nibbles.len == 0 and new_next.Leaf.value == .Raw) {
                const inline_value = HashValue{ .Raw = try self.allocator.dupe(u8, new_next.Leaf.value.Raw) };
                var discarded = new_next;
                child.* = null;
                discarded.deinit(self.allocator);
                branch.*.?.children[key].?.deinit(self.allocator);
                branch.*.?.children[key] = inline_value;
            } else {
                child.* = null;
                const new_hash = try self.store_node(new_next);
                branch.*.?.children[key].?.deinit(self.allocator);
                branch.*.?.children[key] = HashValue{ .Hash = new_hash };
            }
        } else {
            branch.*.?.children[key].?.deinit(self.allocator);
            branch.*.?.children[key] = null;
            branch.*.?.children_mask.unset(@intCast(key));
        }
        return try self.collapse_branch(branch);
    }

    /// Canonical MPT branch compression (Yellow Paper Appendix D):
    /// - 0 children & no value -> null (empty)
    /// - 0 children & value -> Leaf([], value)
    /// - 1 child & no value -> collapse with remaining child into Leaf/Extension
    fn collapse_branch(self: *HashBuilder, branch_slot: *?BranchNode) TrieError!?TrieNode {
        var branch = &branch_slot.*.?;
        const child_count = branch.children_mask.bit_count();
        if (child_count == 0) {
            if (branch.value) |val| {
                const val_copy = try val.dupe(self.allocator);
                errdefer val_copy.deinit(self.allocator);
                const empty_path = try self.allocator.alloc(u8, 0);
                errdefer self.allocator.free(empty_path);
                const leaf = try LeafNode.init(self.allocator, empty_path, val_copy);
                branch.deinit(self.allocator);
                branch_slot.* = null;
                return TrieNode{ .Leaf = leaf };
            }
            branch.deinit(self.allocator);
            branch_slot.* = null;
            return null;
        }
        if (child_count == 1 and branch.value == null) {
            var only_nibble: u8 = 0;
            for (0..16) |idx| {
                if (branch.children_mask.is_set(@intCast(idx))) {
                    only_nibble = @intCast(idx);
                    break;
                }
            }
            const remaining_child = branch.children[only_nibble].?;
            switch (remaining_child) {
                .Raw => |raw_val| {
                    const val_copy = try self.allocator.dupe(u8, raw_val);
                    errdefer self.allocator.free(val_copy);
                    const path = try self.allocator.alloc(u8, 1);
                    errdefer self.allocator.free(path);
                    path[0] = only_nibble;
                    const leaf = try LeafNode.init(self.allocator, path, HashValue{ .Raw = val_copy });
                    branch.deinit(self.allocator);
                    branch_slot.* = null;
                    return TrieNode{ .Leaf = leaf };
                },
                .Hash => |child_hash| {
                    if (self.nodes.get(child_hash)) |target_node| {
                        switch (target_node) {
                            .Leaf => |child_leaf| {
                                const merged = try self.allocator.alloc(u8, 1 + child_leaf.nibbles.len);
                                errdefer self.allocator.free(merged);
                                merged[0] = only_nibble;
                                @memcpy(merged[1..], child_leaf.nibbles);
                                const val_copy = try child_leaf.value.dupe(self.allocator);
                                errdefer val_copy.deinit(self.allocator);
                                const leaf = try LeafNode.init(self.allocator, merged, val_copy);
                                branch.deinit(self.allocator);
                                branch_slot.* = null;
                                return TrieNode{ .Leaf = leaf };
                            },
                            .Extension => |child_ext| {
                                const merged = try self.allocator.alloc(u8, 1 + child_ext.nibbles.len);
                                errdefer self.allocator.free(merged);
                                merged[0] = only_nibble;
                                @memcpy(merged[1..], child_ext.nibbles);
                                const next_copy = try child_ext.next.dupe(self.allocator);
                                errdefer next_copy.deinit(self.allocator);
                                const ext = try ExtensionNode.init(self.allocator, merged, next_copy);
                                branch.deinit(self.allocator);
                                branch_slot.* = null;
                                return TrieNode{ .Extension = ext };
                            },
                            else => {
                                const path = try self.allocator.alloc(u8, 1);
                                errdefer self.allocator.free(path);
                                path[0] = only_nibble;
                                const ext = try ExtensionNode.init(
                                    self.allocator,
                                    path,
                                    HashValue{ .Hash = child_hash },
                                );
                                branch.deinit(self.allocator);
                                branch_slot.* = null;
                                return TrieNode{ .Extension = ext };
                            },
                        }
                    }
                },
            }
        }
        const completed = branch.*;
        branch_slot.* = null;
        return TrieNode{ .Branch = completed };
    }
};

// Helper functions
fn common_prefix_length(a: []const u8, b: []const u8) usize {
    const min_len = @min(a.len, b.len);
    var i: usize = 0;
    while (i < min_len and a[i] == b[i]) : (i += 1) {}
    return i;
}

// Tests
test "HashBuilder - complete trie operations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var builder = HashBuilder.init(allocator);
    defer builder.deinit();

    // Test basic operations
    try builder.insert(&[_]u8{ 1, 2, 3 }, "value1");
    try testing.expect(builder.get_root_hash() != null);

    const value = try builder.get(&[_]u8{ 1, 2, 3 });
    try testing.expect(value != null);
    try testing.expectEqualStrings("value1", value.?);

    // Test multiple keys with common prefixes
    try builder.insert(&[_]u8{ 1, 2, 4 }, "value2");
    try builder.insert(&[_]u8{ 1, 3, 5 }, "value3");

    const value1 = try builder.get(&[_]u8{ 1, 2, 3 });
    try testing.expectEqualStrings("value1", value1.?);

    const value2 = try builder.get(&[_]u8{ 1, 2, 4 });
    try testing.expectEqualStrings("value2", value2.?);

    const value3 = try builder.get(&[_]u8{ 1, 3, 5 });
    try testing.expectEqualStrings("value3", value3.?);

    // Test deletion
    try builder.delete(&[_]u8{ 1, 2, 3 });
    const deleted = try builder.get(&[_]u8{ 1, 2, 3 });
    try testing.expect(deleted == null);

    // Other values should still exist
    const remaining = try builder.get(&[_]u8{ 1, 2, 4 });
    try testing.expectEqualStrings("value2", remaining.?);
}
