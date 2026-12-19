//! EIP-2929 / EIP-2930 warm address and storage-slot access-list tracking.
//!
//! Uses an inline fast path for small transactions before spilling to hash maps,
//! with checkpoint/revert support for nested call frames.
const std = @import("std");
const invariant = @import("../internal/invariant.zig");
const primitives = @import("voltaire");
const Address = primitives.Address;
const AccessListConfig = @import("access_list_config.zig").AccessListConfig;
const slot_hash = @import("slot_hash.zig");
const slot_key = @import("slot_key.zig");

/// Create an AccessList type with the given configuration
pub fn createAccessList(comptime config: AccessListConfig) type {
    comptime config.validate();

    return struct {
        const Self = @This();
        /// Warm addresses - addresses that have been accessed
        /// Using ArrayHashMap for better cache locality
        ///
        /// The value of an entry is a mark its owner may set (`Access.recorded`).
        /// The EVM sets it once it has recorded the entry for the state dump, so a
        /// later warm access needs no further lookup. A new entry starts unmarked.
        version: u64 = 1,
        allocator: std.mem.Allocator,
        addresses: std.array_hash_map.Custom(Address, bool, AddressContext, false),
        /// Warm storage slots - storage slots that have been accessed
        /// Using ArrayHashMap for better cache locality. Values as for `addresses`.
        /// Each entry keeps its 32-bit hash: a lookup rejects other entries
        /// without reading their keys, and neither growth nor `revert` hashes a
        /// key again.
        storage_slots: std.array_hash_map.Custom(StorageKey, bool, StorageKeyContext, true),
        /// Last warm address found in `addresses` (`no_last_warm` when empty/invalidated).
        last_warm_addr: Address = Address.ZERO_ADDRESS,
        last_warm_index: u32 = no_last_warm,
        /// Two most recent warm storage slots found in `storage_slots`
        /// (`no_last_warm` when empty/invalidated). Two entries avoid thrashing on
        /// alternating two-slot patterns such as ERC-20 `balance[from]` / `balance[to]`.
        last_slot_hash: [2]u64 = .{ 0, 0 },
        last_slot_index: [2]u32 = .{ no_last_warm, no_last_warm },
        /// Inline warm-address and warm-slot buffers when `config.inline_fast_addresses` is enabled.
        inline_state: InlineState = if (inline_fast) .{} else {},

        const no_last_warm: u32 = std.math.maxInt(u32);
        const inline_fast = config.inline_fast_addresses;
        const inline_capacity: usize = 16;
        const slot_inline_cap: usize = 16;
        const max_retained_map_cap: usize = 512;
        const InlineState = if (inline_fast) struct {
            addrs: [inline_capacity]Address = undefined,
            len: u8 = 0,
            spilled: bool = false,
            dummy_recorded: bool = false,
            slot_hashes: [slot_inline_cap]u64 = undefined,
            slot_addrs: [slot_inline_cap]Address = undefined,
            slot_keys: [slot_inline_cap]config.SlotType = undefined,
            slot_recorded: [slot_inline_cap]bool = undefined,
            slot_len: u8 = 0,
            slot_spilled: bool = false,
        } else void;

        // Gas costs from configuration
        pub const COLD_ACCOUNT_ACCESS_COST: u64 = config.cold_account_access_cost;
        pub const WARM_ACCOUNT_ACCESS_COST: u64 = config.warm_account_access_cost;
        pub const COLD_SLOAD_COST: u64 = config.cold_sload_cost;
        pub const WARM_SLOAD_COST: u64 = config.warm_sload_cost;

        /// A warm slot. The slot number is under-aligned so the key has no
        /// padding (52 bytes for a 256-bit slot number) and two keys are equal
        /// exactly when their bytes are.
        pub const StorageKey = struct {
            address: Address,
            slot: config.SlotType align(slot_key.wordAlignment(config.SlotType)),
        };

        const storage_key_size = @sizeOf(Address) + @sizeOf(config.SlotType);

        comptime {
            if (@sizeOf(Address) != 20) @compileError("Address must be 20 bytes");
            if (@sizeOf(StorageKey) != storage_key_size) @compileError("access list storage key has padding");
        }

        const AddressContext = struct {
            pub fn hash(self: @This(), addr: Address) u32 {
                _ = self;
                const lo = std.mem.readInt(u64, addr.bytes[0..8], .little);
                const mid = std.mem.readInt(u64, addr.bytes[8..16], .little);
                const hi: u64 = std.mem.readInt(u32, addr.bytes[16..20], .little);
                const mixed = (lo ^ (mid *% 0x9e3779b97f4a7c15) ^ (hi *% 0xbf58476d1ce4e5b9)) *% 0x94d049bb133111eb;
                return @truncate(mixed ^ (mixed >> 32));
            }

            pub fn eql(self: @This(), a: Address, b: Address, b_index: usize) bool {
                _ = self;
                _ = b_index;
                return slot_key.bytesEqual(20, &a.bytes, &b.bytes);
            }
        };

        fn storageKeyEql(a: StorageKey, b: StorageKey) bool {
            return a.slot == b.slot and slot_key.bytesEqual(20, &a.address.bytes, &b.address.bytes);
        }

        /// Hashes a slot with the shared `slot_hash`, so a caller that already has
        /// that hash can pass it in (`accessStorageSlotEntry`).
        const StorageKeyContext = struct {
            pub fn hash(self: @This(), key: StorageKey) u32 {
                _ = self;
                return @truncate(slot_hash.hash(key.address.bytes, key.slot));
            }

            pub fn eql(self: @This(), a: StorageKey, b: StorageKey, b_index: usize) bool {
                _ = self;
                _ = b_index;
                return storageKeyEql(a, b);
            }
        };

        const PrehashedStorageKey = slot_hash.PrehashedIndexed(storageKeyEql);

        /// Result of an access: its gas cost and the entry's mark (see `addresses`).
        /// `recorded` is valid until the next access or pre-warm.
        pub const Access = struct {
            cost: u64,
            recorded: *bool,
        };

        pub fn init(allocator: std.mem.Allocator) Self {
            return Self{
                .allocator = allocator,
                .addresses = .empty,
                .storage_slots = .empty,
            };
        }

        pub fn deinit(self: *Self) void {
            self.addresses.deinit(self.allocator);
            self.storage_slots.deinit(self.allocator);
        }

        inline fn clearMapBounded(self: *Self, map: anytype) void {
            if (map.capacity() > max_retained_map_cap) {
                map.clearAndFree(self.allocator);
            } else {
                map.clearRetainingCapacity();
            }
        }

        /// Clear all access lists for a new transaction
        pub fn clear(self: *Self) void {
            self.version +%= 1;
            self.last_warm_index = no_last_warm;
            self.last_slot_index = .{ no_last_warm, no_last_warm };
            if (comptime inline_fast) {
                self.inline_state.len = 0;
                if (self.inline_state.spilled) {
                    self.clearMapBounded(&self.addresses);
                    self.inline_state.spilled = false;
                }
                self.inline_state.slot_len = 0;
                if (self.inline_state.slot_spilled) {
                    self.clearMapBounded(&self.storage_slots);
                    self.inline_state.slot_spilled = false;
                }
                return;
            }
            self.clearMapBounded(&self.addresses);
            if (self.storage_slots.count() != 0) self.clearMapBounded(&self.storage_slots);
        }

        /// Most addresses `clearKeepingAddresses` removes one by one. Past this a
        /// full clear is cheaper than undoing each insertion.
        const max_incremental_clear = 32;

        /// Clear the access list for a new transaction, keeping the first `keep`
        /// addresses warm and unmarked.
        ///
        /// A host passes the number of leading addresses that every transaction
        /// warms anyway (the fork's precompiles). Keeping them saves re-inserting
        /// them, one hash-map insertion each, at the start of every transaction.
        /// When fewer than `keep` addresses are present, everything is cleared.
        pub fn clearKeepingAddresses(self: *Self, keep: usize) void {
            self.version +%= 1;
            self.last_warm_index = no_last_warm;
            self.last_slot_index = .{ no_last_warm, no_last_warm };
            if (comptime inline_fast) {
                self.inline_state.slot_len = 0;
                if (self.inline_state.slot_spilled) {
                    self.clearMapBounded(&self.storage_slots);
                    self.inline_state.slot_spilled = false;
                }
                if (keep == 0) {
                    self.inline_state.len = 0;
                    if (self.inline_state.spilled) {
                        self.clearMapBounded(&self.addresses);
                        self.inline_state.spilled = false;
                    }
                    return;
                }
                if (!self.inline_state.spilled) {
                    if (keep > self.inline_state.len) self.inline_state.len = 0 else self.inline_state.len = @intCast(keep);
                    return;
                }
            } else {
                if (self.storage_slots.count() != 0) self.clearMapBounded(&self.storage_slots);
            }
            const count = self.addresses.count();
            if (keep == 0 or keep > count or count - keep > max_incremental_clear) {
                self.clearMapBounded(&self.addresses);
                if (comptime inline_fast) {
                    self.inline_state.len = 0;
                    self.inline_state.spilled = false;
                }
                return;
            }
            self.addresses.shrinkRetainingCapacity(keep);
            @memset(self.addresses.values(), false);
        }

        fn spillInline(self: *Self, extra: usize) !void {
            invariant.assert(!self.inline_state.spilled, "AccessList.spillInline: already spilled");
            invariant.assert(self.inline_state.len <= inline_capacity, "AccessList.spillInline: len > cap");
            self.last_warm_index = no_last_warm;
            const existing = self.inline_state.addrs[0..self.inline_state.len];
            try self.addresses.ensureUnusedCapacity(self.allocator, existing.len + extra);
            for (existing) |addr| {
                const res = self.addresses.getOrPutAssumeCapacity(addr);
                if (!res.found_existing) res.value_ptr.* = false;
            }
            self.inline_state.spilled = true;
            self.inline_state.len = 0;
            invariant.assert(self.addresses.count() >= existing.len, "AccessList.spillInline: missing spilled addrs");
        }

        /// Mark an address as accessed and return the gas cost
        /// Returns COLD_ACCOUNT_ACCESS_COST if first access, WARM_ACCOUNT_ACCESS_COST if already accessed
        pub fn access_address(self: *Self, address: Address) !u64 {
            return (try self.accessAddressEntry(address)).cost;
        }

        /// `access_address` that also returns the entry's mark.
        pub fn accessAddressEntry(self: *Self, address: Address) !Access {
            if (comptime inline_fast) {
                if (!self.inline_state.spilled) {
                    if (self.last_warm_index != no_last_warm and slot_key.bytesEqual(20, &self.last_warm_addr.bytes, &address.bytes)) {
                        return .{ .cost = WARM_ACCOUNT_ACCESS_COST, .recorded = &self.inline_state.dummy_recorded };
                    }
                    const count: usize = self.inline_state.len;
                    for (self.inline_state.addrs[0..count]) |existing| {
                        if (slot_key.bytesEqual(20, &existing.bytes, &address.bytes)) {
                            self.last_warm_addr = address;
                            self.last_warm_index = 0;
                            return .{ .cost = WARM_ACCOUNT_ACCESS_COST, .recorded = &self.inline_state.dummy_recorded };
                        }
                    }
                    if (count < inline_capacity) {
                        self.inline_state.addrs[count] = address;
                        self.inline_state.len = @intCast(count + 1);
                        self.last_warm_addr = address;
                        self.last_warm_index = 0;
                        return .{ .cost = COLD_ACCOUNT_ACCESS_COST, .recorded = &self.inline_state.dummy_recorded };
                    }
                    try self.spillInline(1);
                }
            }
            if (self.last_warm_index != no_last_warm and slot_key.bytesEqual(20, &self.last_warm_addr.bytes, &address.bytes)) {
                return .{
                    .cost = WARM_ACCOUNT_ACCESS_COST,
                    .recorded = &self.addresses.values()[self.last_warm_index],
                };
            }
            const result = try self.addresses.getOrPut(self.allocator, address);
            self.last_warm_addr = address;
            self.last_warm_index = @intCast(result.index);
            if (result.found_existing) {
                return .{ .cost = WARM_ACCOUNT_ACCESS_COST, .recorded = result.value_ptr };
            }
            result.value_ptr.* = false;
            return .{ .cost = COLD_ACCOUNT_ACCESS_COST, .recorded = result.value_ptr };
        }

        /// Mark a storage slot as accessed and return the gas cost
        /// Returns COLD_SLOAD_COST if first access, WARM_SLOAD_COST if already accessed
        pub fn access_storage_slot(self: *Self, address: Address, slot: config.SlotType) !u64 {
            return (try self.accessStorageSlotEntry(address, slot, slot_hash.hash(address.bytes, slot))).cost;
        }

        noinline fn spillInlineSlots(self: *Self) !void {
            invariant.assert(!self.inline_state.slot_spilled, "AccessList.spillInlineSlots: already spilled");
            invariant.assert(self.inline_state.slot_len <= slot_inline_cap, "AccessList.spillInlineSlots: len > cap");
            self.last_slot_index = .{ no_last_warm, no_last_warm };
            const count: usize = self.inline_state.slot_len;
            try self.storage_slots.ensureUnusedCapacity(self.allocator, count + 1);
            for (0..count) |i| {
                const k = StorageKey{
                    .address = self.inline_state.slot_addrs[i],
                    .slot = self.inline_state.slot_keys[i],
                };
                const res = self.storage_slots.getOrPutAssumeCapacityAdapted(
                    k,
                    PrehashedStorageKey{ .value = self.inline_state.slot_hashes[i] },
                );
                res.key_ptr.* = k;
                res.value_ptr.* = self.inline_state.slot_recorded[i];
            }
            self.inline_state.slot_spilled = true;
            self.inline_state.slot_len = 0;
            invariant.assert(self.storage_slots.count() >= count, "AccessList.spillInlineSlots: missing spilled slots");
        }

        /// `access_storage_slot` for a caller that already has the slot's
        /// `slot_hash`. Also returns the entry's mark.
        pub fn accessStorageSlotEntry(self: *Self, address: Address, slot: config.SlotType, hash: u64) !Access {
            if (comptime inline_fast) {
                if (!self.inline_state.slot_spilled) {
                    const count: usize = self.inline_state.slot_len;
                    for (self.inline_state.slot_hashes[0..count], 0..) |h, i| {
                        if (h == hash and self.inline_state.slot_keys[i] == slot and slot_key.bytesEqual(20, &self.inline_state.slot_addrs[i].bytes, &address.bytes)) {
                            return .{ .cost = WARM_SLOAD_COST, .recorded = &self.inline_state.slot_recorded[i] };
                        }
                    }
                    if (count < slot_inline_cap) {
                        self.inline_state.slot_hashes[count] = hash;
                        self.inline_state.slot_addrs[count] = address;
                        self.inline_state.slot_keys[count] = slot;
                        self.inline_state.slot_recorded[count] = false;
                        self.inline_state.slot_len = @intCast(count + 1);
                        return .{ .cost = COLD_SLOAD_COST, .recorded = &self.inline_state.slot_recorded[count] };
                    }
                    try self.spillInlineSlots();
                }
            }
            if (self.last_slot_index[0] != no_last_warm and self.last_slot_hash[0] == hash) {
                const idx: usize = self.last_slot_index[0];
                const entry_key = &self.storage_slots.keys()[idx];
                if (entry_key.slot == slot and slot_key.bytesEqual(20, &entry_key.address.bytes, &address.bytes)) {
                    return .{ .cost = WARM_SLOAD_COST, .recorded = &self.storage_slots.values()[idx] };
                }
            }
            if (self.last_slot_index[1] != no_last_warm and self.last_slot_hash[1] == hash) {
                const idx: usize = self.last_slot_index[1];
                const entry_key = &self.storage_slots.keys()[idx];
                if (entry_key.slot == slot and slot_key.bytesEqual(20, &entry_key.address.bytes, &address.bytes)) {
                    self.last_slot_hash = .{ hash, self.last_slot_hash[0] };
                    self.last_slot_index = .{ self.last_slot_index[1], self.last_slot_index[0] };
                    return .{ .cost = WARM_SLOAD_COST, .recorded = &self.storage_slots.values()[idx] };
                }
            }
            const key = StorageKey{ .address = address, .slot = slot };
            const result = try self.storage_slots.getOrPutAdapted(
                self.allocator,
                key,
                PrehashedStorageKey{ .value = hash },
            );
            const new_idx: u32 = @intCast(result.index);
            if (new_idx != self.last_slot_index[0]) {
                self.last_slot_hash[1] = self.last_slot_hash[0];
                self.last_slot_index[1] = self.last_slot_index[0];
            }
            self.last_slot_hash[0] = hash;
            self.last_slot_index[0] = new_idx;
            if (result.found_existing) {
                return .{ .cost = WARM_SLOAD_COST, .recorded = result.value_ptr };
            }
            result.key_ptr.* = key;
            result.value_ptr.* = false;
            return .{ .cost = COLD_SLOAD_COST, .recorded = result.value_ptr };
        }

        /// Clear the mark of every entry.
        pub fn clearRecorded(self: *Self) void {
            self.version +%= 1;
            if (comptime !inline_fast) @memset(self.addresses.values(), false);
            if (comptime inline_fast) {
                if (!self.inline_state.slot_spilled) {
                    @memset(self.inline_state.slot_recorded[0..self.inline_state.slot_len], false);
                    return;
                }
            }
            if (self.storage_slots.count() != 0) @memset(self.storage_slots.values(), false);
        }

        /// Check if an address is warm (has been accessed)
        pub fn is_address_warm(self: *Self, address: Address) bool {
            if (self.last_warm_index != no_last_warm and slot_key.bytesEqual(20, &self.last_warm_addr.bytes, &address.bytes)) return true;
            if (comptime inline_fast) {
                if (!self.inline_state.spilled) {
                    for (self.inline_state.addrs[0..self.inline_state.len]) |existing| {
                        if (slot_key.bytesEqual(20, &existing.bytes, &address.bytes)) return true;
                    }
                    return false;
                }
            }
            return self.addresses.contains(address);
        }

        /// Check if a storage slot is warm (has been accessed)
        pub fn is_storage_slot_warm(self: *Self, address: Address, slot: config.SlotType) bool {
            if (comptime inline_fast) {
                if (!self.inline_state.slot_spilled) {
                    const count: usize = self.inline_state.slot_len;
                    for (0..count) |i| {
                        if (self.inline_state.slot_keys[i] == slot and slot_key.bytesEqual(20, &self.inline_state.slot_addrs[i].bytes, &address.bytes)) {
                            return true;
                        }
                    }
                    return false;
                }
            }
            const key = StorageKey{ .address = address, .slot = slot };
            return self.storage_slots.contains(key);
        }

        /// Pre-warm addresses for transaction initialization
        /// This is used to warm the tx.origin, coinbase, and transaction target
        ///
        /// Room for all of them is reserved first: warming a fork's precompiles
        /// into an empty list then allocates once instead of at every doubling.
        pub fn pre_warm_addresses(self: *Self, addresses: []const Address) !void {
            if (comptime inline_fast) {
                if (!self.inline_state.spilled) {
                    for (addresses, 0..) |address, idx| {
                        var found = false;
                        for (self.inline_state.addrs[0..self.inline_state.len]) |existing| {
                            if (slot_key.bytesEqual(20, &existing.bytes, &address.bytes)) {
                                found = true;
                                break;
                            }
                        }
                        if (found) continue;
                        if (self.inline_state.len < inline_capacity) {
                            self.inline_state.addrs[self.inline_state.len] = address;
                            self.inline_state.len += 1;
                            continue;
                        }
                        try self.spillInline(addresses.len - idx);
                        for (addresses[idx..]) |rem| {
                            const res = self.addresses.getOrPutAssumeCapacity(rem);
                            if (!res.found_existing) res.value_ptr.* = false;
                        }
                        return;
                    }
                    return;
                }
            }
            try self.addresses.ensureUnusedCapacity(self.allocator, addresses.len);
            for (addresses) |address| {
                const result = self.addresses.getOrPutAssumeCapacity(address);
                if (!result.found_existing) result.value_ptr.* = false;
            }
        }

        /// Sizes of the warm sets at one point of execution. Entries are only ever
        /// appended (or all cleared), so the sizes identify everything warmed later.
        pub const Checkpoint = struct {
            addresses: usize,
            storage_slots: usize,
        };

        pub fn checkpoint(self: *const Self) Checkpoint {
            const addr_count = if (comptime inline_fast)
                (if (!self.inline_state.spilled) @as(usize, self.inline_state.len) else self.addresses.count())
            else
                self.addresses.count();
            const slot_count = if (comptime inline_fast)
                (if (!self.inline_state.slot_spilled) @as(usize, self.inline_state.slot_len) else self.storage_slots.count())
            else
                self.storage_slots.count();
            return .{ .addresses = addr_count, .storage_slots = slot_count };
        }

        /// Forget every address and storage slot warmed since `mark`. execution-specs
        /// merges a child frame's accessed addresses and storage keys into its parent
        /// only when the child succeeds.
        pub fn revert(self: *Self, mark: Checkpoint) void {
            if (comptime inline_fast) {
                if (!self.inline_state.spilled) {
                    if (mark.addresses < self.inline_state.len) {
                        self.inline_state.len = @intCast(mark.addresses);
                        self.last_warm_index = no_last_warm;
                    }
                } else if (self.addresses.count() > mark.addresses) {
                    self.last_warm_index = no_last_warm;
                    const drop = self.addresses.count() - mark.addresses;
                    if (drop * 2 <= self.addresses.count()) {
                        for (0..drop) |_| _ = self.addresses.pop();
                    } else {
                        self.addresses.shrinkRetainingCapacity(mark.addresses);
                    }
                }
                if (!self.inline_state.slot_spilled) {
                    if (mark.storage_slots < self.inline_state.slot_len) {
                        self.inline_state.slot_len = @intCast(mark.storage_slots);
                        self.version +%= 1;
                        self.last_slot_index = .{ no_last_warm, no_last_warm };
                    }
                } else if (self.storage_slots.count() > mark.storage_slots) {
                    self.version +%= 1;
                    self.last_slot_index = .{ no_last_warm, no_last_warm };
                    const drop = self.storage_slots.count() - mark.storage_slots;
                    if (drop * 2 <= self.storage_slots.count()) {
                        for (0..drop) |_| _ = self.storage_slots.pop();
                    } else {
                        self.storage_slots.shrinkRetainingCapacity(mark.storage_slots);
                    }
                }
                return;
            }
            if (self.addresses.count() > mark.addresses) {
                self.last_warm_index = no_last_warm;
                self.addresses.shrinkRetainingCapacity(mark.addresses);
            }
            if (self.storage_slots.count() > mark.storage_slots) {
                self.version +%= 1;
                self.last_slot_index = .{ no_last_warm, no_last_warm };
                self.storage_slots.shrinkRetainingCapacity(mark.storage_slots);
            }
        }

        /// Clone the access list
        pub fn clone(self: *const Self) !Self {
            var addresses = try self.addresses.clone(self.allocator);
            errdefer addresses.deinit(self.allocator);
            return Self{
                .allocator = self.allocator,
                .addresses = addresses,
                .storage_slots = try self.storage_slots.clone(self.allocator),
                .inline_state = self.inline_state,
            };
        }
    };
}

/// Default AccessList type using standard EIP-2929 configuration
pub const AccessList = createAccessList(AccessListConfig{});

comptime {
    if (@sizeOf(AccessList.StorageKey) != 52) @compileError("AccessList storage key must be 52 bytes");
    if (@alignOf(AccessList.StorageKey) != 4) @compileError("AccessList storage key must be 4-byte aligned");
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const GasConstants = primitives.GasConstants;

test "AccessList - address access tracking" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const test_address = Address{ .bytes = @as([20]u8, @splat(1)) };

    // First access should be cold
    const cost1 = try access_list.access_address(test_address);
    try testing.expectEqual(AccessList.COLD_ACCOUNT_ACCESS_COST, cost1);

    // Second access should be warm
    const cost2 = try access_list.access_address(test_address);
    try testing.expectEqual(AccessList.WARM_ACCOUNT_ACCESS_COST, cost2);

    // Check warmth
    try testing.expect(access_list.is_address_warm(test_address));

    const cold_address = Address{ .bytes = @as([20]u8, @splat(2)) };
    try testing.expect(!access_list.is_address_warm(cold_address));
}

test "AccessList - storage slot access tracking" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const test_address = Address{ .bytes = @as([20]u8, @splat(1)) };
    const slot1: u256 = 42;
    const slot2: u256 = 100;

    // First access to slot1 should be cold
    const cost1 = try access_list.access_storage_slot(test_address, slot1);
    try testing.expectEqual(AccessList.COLD_SLOAD_COST, cost1);

    // Second access to slot1 should be warm
    const cost2 = try access_list.access_storage_slot(test_address, slot1);
    try testing.expectEqual(AccessList.WARM_SLOAD_COST, cost2);

    // First access to slot2 should be cold
    const cost3 = try access_list.access_storage_slot(test_address, slot2);
    try testing.expectEqual(AccessList.COLD_SLOAD_COST, cost3);

    // Check warmth
    try testing.expect(access_list.is_storage_slot_warm(test_address, slot1));
    try testing.expect(access_list.is_storage_slot_warm(test_address, slot2));
    try testing.expect(!access_list.is_storage_slot_warm(test_address, 999));
}

test "AccessList - pre-warming addresses" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const addresses = [_]Address{
        primitives.ZERO_ADDRESS,
        Address{ .bytes = @as([20]u8, @splat(1)) },
        Address{ .bytes = @as([20]u8, @splat(2)) },
    };

    try access_list.pre_warm_addresses(&addresses);

    // All should be warm
    for (addresses) |address| {
        try testing.expect(access_list.is_address_warm(address));
        try testing.expectEqual(AccessList.WARM_ACCOUNT_ACCESS_COST, try access_list.access_address(address));
    }
}

test "AccessList - pre-warming keeps earlier entries and their marks" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const first = Address{ .bytes = @as([20]u8, @splat(1)) };
    const entry = try access_list.accessAddressEntry(first);
    entry.recorded.* = true;

    // 18 addresses, one of them warm already: the list grows past its first
    // allocation, and the warm entry keeps its position and its mark.
    var addresses: [18]Address = undefined;
    for (&addresses, 0..) |*address, index| address.* = Address{ .bytes = @as([20]u8, @splat(@intCast(index + 1))) };
    try access_list.pre_warm_addresses(&addresses);

    try testing.expectEqual(@as(usize, 18), access_list.addresses.count());
    try testing.expect(access_list.addresses.keys()[0].equals(first));
    try testing.expect(access_list.addresses.values()[0]);
    for (addresses[1..]) |address| {
        const warm = try access_list.accessAddressEntry(address);
        try testing.expectEqual(AccessList.WARM_ACCOUNT_ACCESS_COST, warm.cost);
        try testing.expect(!warm.recorded.*);
    }
}

test "AccessList - clear functionality" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const test_address = Address{ .bytes = @as([20]u8, @splat(1)) };
    const slot: u256 = 42;

    // Access address and storage slot
    _ = try access_list.access_address(test_address);
    _ = try access_list.access_storage_slot(test_address, slot);

    try testing.expect(access_list.is_address_warm(test_address));
    try testing.expect(access_list.is_storage_slot_warm(test_address, slot));

    // Clear access list
    access_list.clear();

    try testing.expect(!access_list.is_address_warm(test_address));
    try testing.expect(!access_list.is_storage_slot_warm(test_address, slot));
}

test "AccessList - custom configuration" {
    const CustomConfig = AccessListConfig{
        .cold_account_access_cost = 5000,
        .warm_account_access_cost = 200,
        .cold_sload_cost = 4000,
        .warm_sload_cost = 150,
        .SlotType = u128,
    };

    const CustomAccessList = createAccessList(CustomConfig);
    var access_list = CustomAccessList.init(testing.allocator);
    defer access_list.deinit();

    const test_address = Address{ .bytes = @as([20]u8, @splat(1)) };
    const slot: u128 = 42;

    // Test custom gas costs
    try testing.expectEqual(@as(u64, 5000), try access_list.access_address(test_address));
    try testing.expectEqual(@as(u64, 200), try access_list.access_address(test_address));

    try testing.expectEqual(@as(u64, 4000), try access_list.access_storage_slot(test_address, slot));
    try testing.expectEqual(@as(u64, 150), try access_list.access_storage_slot(test_address, slot));
}

test "EIP-2929: correct gas costs" {
    // Verify that gas constants match EIP-2929 specification
    try testing.expectEqual(@as(u64, 2600), GasConstants.ColdAccountAccessCost);
    try testing.expectEqual(@as(u64, 100), GasConstants.WarmStorageReadCost);
    try testing.expectEqual(@as(u64, 2100), GasConstants.ColdSloadCost);
    try testing.expectEqual(@as(u64, 100), GasConstants.WarmStorageReadCost);
}

test "AccessList - memory stress test with many addresses" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    // Test with many unique addresses to stress hash map
    var addresses: [1000]Address = undefined;
    for (0..1000) |i| {
        std.mem.writeInt(u160, &addresses[i].bytes, @intCast(i + 1), .big);
        const cost = try access_list.access_address(addresses[i]);
        try testing.expectEqual(AccessList.COLD_ACCOUNT_ACCESS_COST, cost);
    }

    // Verify all are warm
    for (addresses) |addr| {
        try testing.expect(access_list.is_address_warm(addr));
        const cost = try access_list.access_address(addr);
        try testing.expectEqual(AccessList.WARM_ACCOUNT_ACCESS_COST, cost);
    }
}

test "AccessList - memory stress test with many storage slots" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const test_address = Address{ .bytes = @as([20]u8, @splat(1)) };

    // Test with many unique storage slots
    for (0..1000) |i| {
        const slot: u256 = @intCast(i);
        const cost = try access_list.access_storage_slot(test_address, slot);
        try testing.expectEqual(AccessList.COLD_SLOAD_COST, cost);
    }

    // Verify all slots are warm
    for (0..1000) |i| {
        const slot: u256 = @intCast(i);
        try testing.expect(access_list.is_storage_slot_warm(test_address, slot));
        const cost = try access_list.access_storage_slot(test_address, slot);
        try testing.expectEqual(AccessList.WARM_SLOAD_COST, cost);
    }
}

test "AccessList - boundary values for storage slots" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const test_address = Address{ .bytes = @as([20]u8, @splat(1)) };

    // Test boundary values
    const boundary_slots = [_]u256{ 0, 1, std.math.maxInt(u8), std.math.maxInt(u16), std.math.maxInt(u32), std.math.maxInt(u64), std.math.maxInt(u128), std.math.maxInt(u256) };

    for (boundary_slots) |slot| {
        // First access should be cold
        const cold_cost = try access_list.access_storage_slot(test_address, slot);
        try testing.expectEqual(AccessList.COLD_SLOAD_COST, cold_cost);

        // Second access should be warm
        const warm_cost = try access_list.access_storage_slot(test_address, slot);
        try testing.expectEqual(AccessList.WARM_SLOAD_COST, warm_cost);

        try testing.expect(access_list.is_storage_slot_warm(test_address, slot));
    }
}

test "AccessList - duplicate pre-warming should not affect behavior" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const addresses = [_]Address{
        Address{ .bytes = @as([20]u8, @splat(1)) },
        Address{ .bytes = @as([20]u8, @splat(2)) },
    };

    // Pre-warm once
    try access_list.pre_warm_addresses(&addresses);

    // All should be warm
    for (addresses) |address| {
        try testing.expect(access_list.is_address_warm(address));
    }

    // Pre-warm again with overlapping addresses
    const overlapping_addresses = [_]Address{
        Address{ .bytes = @as([20]u8, @splat(2)) },
        Address{ .bytes = @as([20]u8, @splat(3)) },
    };

    try access_list.pre_warm_addresses(&overlapping_addresses);

    // Verify behavior is still correct
    try testing.expect(access_list.is_address_warm(Address{ .bytes = @as([20]u8, @splat(1)) }));
    try testing.expect(access_list.is_address_warm(Address{ .bytes = @as([20]u8, @splat(2)) }));
    try testing.expect(access_list.is_address_warm(Address{ .bytes = @as([20]u8, @splat(3)) }));

    // All should return warm access cost
    for ([_]Address{
        Address{ .bytes = @as([20]u8, @splat(1)) },
        Address{ .bytes = @as([20]u8, @splat(2)) },
        Address{ .bytes = @as([20]u8, @splat(3)) },
    }) |address| {
        const cost = try access_list.access_address(address);
        try testing.expectEqual(AccessList.WARM_ACCOUNT_ACCESS_COST, cost);
    }
}

test "AccessList - storage slot collision resistance" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const address1 = Address{ .bytes = @as([20]u8, @splat(1)) };
    const address2 = Address{ .bytes = @as([20]u8, @splat(2)) };
    const slot: u256 = 42;

    // Access same slot on different addresses
    const cost1 = try access_list.access_storage_slot(address1, slot);
    try testing.expectEqual(AccessList.COLD_SLOAD_COST, cost1);

    const cost2 = try access_list.access_storage_slot(address2, slot);
    try testing.expectEqual(AccessList.COLD_SLOAD_COST, cost2);

    // Both should be warm for their respective addresses
    try testing.expect(access_list.is_storage_slot_warm(address1, slot));
    try testing.expect(access_list.is_storage_slot_warm(address2, slot));

    // But not warm for different combinations
    try testing.expect(!access_list.is_storage_slot_warm(address1, slot + 1));
    try testing.expect(!access_list.is_storage_slot_warm(address2, slot + 1));
}

test "AccessList - clear preserves capacity" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    // Fill with many entries to grow internal capacity
    for (0..100) |i| {
        var address = Address{ .bytes = @as([20]u8, @splat(0)) };
        std.mem.writeInt(u160, &address.bytes, @intCast(i + 1), .big);
        _ = try access_list.access_address(address);
        _ = try access_list.access_storage_slot(address, @intCast(i));
    }

    // Check that many entries are warm
    var fiftieth = Address{ .bytes = @as([20]u8, @splat(0)) };
    std.mem.writeInt(u160, &fiftieth.bytes, 50, .big);
    try testing.expect(access_list.is_address_warm(fiftieth));

    // Clear should preserve capacity but remove entries
    access_list.clear();

    // All entries should be cold again
    try testing.expect(!access_list.is_address_warm(fiftieth));

    // But accessing new entries should still work efficiently
    const new_address = Address{ .bytes = @as([20]u8, @splat(0xFF)) };
    const cost = try access_list.access_address(new_address);
    try testing.expectEqual(AccessList.COLD_ACCOUNT_ACCESS_COST, cost);
}

test "AccessList - zero address handling" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const zero_address = Address{ .bytes = @as([20]u8, @splat(0)) };

    // Zero address should behave like any other address
    const cost1 = try access_list.access_address(zero_address);
    try testing.expectEqual(AccessList.COLD_ACCOUNT_ACCESS_COST, cost1);

    const cost2 = try access_list.access_address(zero_address);
    try testing.expectEqual(AccessList.WARM_ACCOUNT_ACCESS_COST, cost2);

    try testing.expect(access_list.is_address_warm(zero_address));

    // Storage slots on zero address should also work
    const slot_cost1 = try access_list.access_storage_slot(zero_address, 0);
    try testing.expectEqual(AccessList.COLD_SLOAD_COST, slot_cost1);

    const slot_cost2 = try access_list.access_storage_slot(zero_address, 0);
    try testing.expectEqual(AccessList.WARM_SLOAD_COST, slot_cost2);
}

test "AccessList - custom config validation" {
    // Test configuration with different slot type
    const Config64 = AccessListConfig{
        .cold_account_access_cost = 1000,
        .warm_account_access_cost = 50,
        .cold_sload_cost = 800,
        .warm_sload_cost = 25,
        .SlotType = u64,
    };

    const AccessList64 = createAccessList(Config64);
    var access_list = AccessList64.init(testing.allocator);
    defer access_list.deinit();

    const test_address = Address{ .bytes = @as([20]u8, @splat(1)) };
    const slot: u64 = std.math.maxInt(u64);

    // Test with u64 slot type
    try testing.expectEqual(@as(u64, 1000), try access_list.access_address(test_address));
    try testing.expectEqual(@as(u64, 50), try access_list.access_address(test_address));

    try testing.expectEqual(@as(u64, 800), try access_list.access_storage_slot(test_address, slot));
    try testing.expectEqual(@as(u64, 25), try access_list.access_storage_slot(test_address, slot));
}

test "AccessList - empty pre-warm list" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const empty_addresses: []const Address = &.{};

    // Should not crash with empty slice
    try access_list.pre_warm_addresses(empty_addresses);

    // State should remain unchanged
    const test_address = Address{ .bytes = @as([20]u8, @splat(1)) };
    try testing.expect(!access_list.is_address_warm(test_address));

    const cost = try access_list.access_address(test_address);
    try testing.expectEqual(AccessList.COLD_ACCOUNT_ACCESS_COST, cost);
}

test "AccessList - revert forgets only what was warmed after the checkpoint" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const kept = Address{ .bytes = @as([20]u8, @splat(1)) };
    const dropped = Address{ .bytes = @as([20]u8, @splat(2)) };
    _ = try access_list.access_address(kept);
    _ = try access_list.access_storage_slot(kept, 7);

    const mark = access_list.checkpoint();
    _ = try access_list.access_address(dropped);
    _ = try access_list.access_storage_slot(kept, 8);
    _ = try access_list.access_storage_slot(dropped, 7);
    access_list.revert(mark);

    try testing.expect(access_list.is_address_warm(kept));
    try testing.expect(access_list.is_storage_slot_warm(kept, 7));
    try testing.expect(!access_list.is_address_warm(dropped));
    try testing.expect(!access_list.is_storage_slot_warm(kept, 8));
    try testing.expect(!access_list.is_storage_slot_warm(dropped, 7));
    // A reverted entry is cold again, and warming it again works.
    try testing.expectEqual(AccessList.COLD_ACCOUNT_ACCESS_COST, try access_list.access_address(dropped));
    try testing.expectEqual(AccessList.WARM_ACCOUNT_ACCESS_COST, try access_list.access_address(dropped));
}

test "AccessList - packed storage keys differing in one byte or limb are separate slots" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    try testing.expectEqual(@as(usize, 52), @sizeOf(AccessList.StorageKey));
    const zero = Address{ .bytes = @as([20]u8, @splat(0)) };
    try testing.expectEqual(AccessList.COLD_SLOAD_COST, try access_list.access_storage_slot(zero, 0));
    for (0..20) |index| {
        var address = zero;
        address.bytes[index] = 0x80;
        try testing.expect(!access_list.is_storage_slot_warm(address, 0));
        try testing.expectEqual(AccessList.COLD_SLOAD_COST, try access_list.access_storage_slot(address, 0));
        try testing.expectEqual(AccessList.WARM_SLOAD_COST, try access_list.access_storage_slot(address, 0));
    }
    for (0..4) |limb| {
        const slot = @as(u256, 1) << @intCast(64 * limb + 63);
        try testing.expect(!access_list.is_storage_slot_warm(zero, slot));
        try testing.expectEqual(AccessList.COLD_SLOAD_COST, try access_list.access_storage_slot(zero, slot));
        try testing.expectEqual(AccessList.WARM_SLOAD_COST, try access_list.access_storage_slot(zero, slot));
    }
    try testing.expectEqual(@as(usize, 25), access_list.storage_slots.count());
}

test "AccessList - warm slots survive growth and a revert drops exactly the later ones" {
    var access_list = AccessList.init(testing.allocator);
    defer access_list.deinit();

    const address = Address{ .bytes = @as([20]u8, @splat(7)) };
    for (0..3000) |index| {
        const slot = @as(u256, index) << @intCast(64 * (index % 4));
        try testing.expectEqual(AccessList.COLD_SLOAD_COST, try access_list.access_storage_slot(address, slot));
    }
    for (0..3000) |index| {
        const slot = @as(u256, index) << @intCast(64 * (index % 4));
        try testing.expectEqual(AccessList.WARM_SLOAD_COST, try access_list.access_storage_slot(address, slot));
    }
    access_list.revert(.{ .addresses = 0, .storage_slots = 1000 });
    for (0..3000) |index| {
        const slot = @as(u256, index) << @intCast(64 * (index % 4));
        try testing.expectEqual(index < 1000, access_list.is_storage_slot_warm(address, slot));
    }
}

test "AccessList - inline_fast_addresses matches map semantics before and after spill" {
    const FastList = createAccessList(.{ .inline_fast_addresses = true });
    var list = FastList.init(testing.allocator);
    defer list.deinit();

    var addrs: [20]Address = undefined;
    for (&addrs, 0..) |*a, i| a.* = .{ .bytes = @as([20]u8, @splat(@intCast(i + 1))) };

    // Warm first 4 addresses inline (zero heap allocations).
    try list.pre_warm_addresses(addrs[0..4]);
    try testing.expect(!list.inline_state.spilled);
    try testing.expectEqual(@as(u8, 4), list.inline_state.len);
    try testing.expectEqual(FastList.WARM_ACCOUNT_ACCESS_COST, try list.access_address(addrs[2]));
    try testing.expectEqual(FastList.COLD_ACCOUNT_ACCESS_COST, try list.access_address(addrs[4]));

    // Checkpoint and revert while inline.
    const mark_inline = list.checkpoint();
    try testing.expectEqual(FastList.COLD_ACCOUNT_ACCESS_COST, try list.access_address(addrs[5]));
    try testing.expect(list.is_address_warm(addrs[5]));
    list.revert(mark_inline);
    try testing.expect(!list.is_address_warm(addrs[5]));
    try testing.expect(list.is_address_warm(addrs[4]));

    // Spill past inline capacity (16) into the hash map and test revert across spill.
    for (addrs[5..17]) |a| try testing.expectEqual(FastList.COLD_ACCOUNT_ACCESS_COST, try list.access_address(a));
    try testing.expect(list.inline_state.spilled);
    const mark_spilled = list.checkpoint();
    try testing.expectEqual(FastList.COLD_ACCOUNT_ACCESS_COST, try list.access_address(addrs[17]));
    try testing.expectEqual(FastList.WARM_ACCOUNT_ACCESS_COST, try list.access_address(addrs[17]));
    list.revert(mark_spilled);
    try testing.expect(!list.is_address_warm(addrs[17]));
    try testing.expect(list.is_address_warm(addrs[0]));
    try testing.expect(list.is_address_warm(addrs[16]));

    // clearKeepingAddresses(0) returns to inline mode cleanly.
    list.clearKeepingAddresses(0);
    try testing.expect(!list.inline_state.spilled);
    try testing.expectEqual(@as(u8, 0), list.inline_state.len);
    try testing.expect(!list.is_address_warm(addrs[0]));
}

test "AccessList - inline storage slots match map semantics before, across, and after spill" {
    const FastList = createAccessList(.{ .inline_fast_addresses = true });
    var list = FastList.init(testing.allocator);
    defer list.deinit();

    const addr = Address{ .bytes = @as([20]u8, @splat(0x42)) };
    for (0..5) |i| {
        const entry = try list.accessStorageSlotEntry(addr, i, slot_hash.hash(addr.bytes, i));
        try testing.expectEqual(FastList.COLD_SLOAD_COST, entry.cost);
        try testing.expect(!entry.recorded.*);
        if (i % 2 == 0) entry.recorded.* = true;
    }
    try testing.expect(!list.inline_state.slot_spilled);
    const mark_inline = list.checkpoint();

    // Warm hits preserve `recorded` flags.
    for (0..5) |i| {
        const entry = try list.accessStorageSlotEntry(addr, i, slot_hash.hash(addr.bytes, i));
        try testing.expectEqual(FastList.WARM_SLOAD_COST, entry.cost);
        try testing.expectEqual(i % 2 == 0, entry.recorded.*);
    }

    // Spill past inline capacity (16) and verify recorded preservation + revert across spill.
    for (5..19) |i| {
        const entry = try list.accessStorageSlotEntry(addr, i, slot_hash.hash(addr.bytes, i));
        try testing.expectEqual(FastList.COLD_SLOAD_COST, entry.cost);
    }
    try testing.expect(list.inline_state.slot_spilled);
    for (0..5) |i| {
        const entry = try list.accessStorageSlotEntry(addr, i, slot_hash.hash(addr.bytes, i));
        try testing.expectEqual(FastList.WARM_SLOAD_COST, entry.cost);
        try testing.expectEqual(i % 2 == 0, entry.recorded.*);
    }
    list.revert(mark_inline);
    for (0..19) |i| try testing.expectEqual(i < 5, list.is_storage_slot_warm(addr, i));

    list.clearRecorded();
    for (0..5) |i| {
        const entry = try list.accessStorageSlotEntry(addr, i, slot_hash.hash(addr.bytes, i));
        try testing.expect(!entry.recorded.*);
    }
    list.clear();
    try testing.expect(!list.inline_state.slot_spilled);
    try testing.expect(!list.is_storage_slot_warm(addr, 0));
}

test "AccessList Wave 9: bounded clear frees oversized maps and AddressContext handles random addresses" {
    const FastList = createAccessList(.{ .inline_fast_addresses = true });
    var list = FastList.init(testing.allocator);
    defer list.deinit();

    // Insert 600 unique addresses to grow map capacity past max_retained_map_cap (512).
    var prng = std.Random.DefaultPrng.init(0x5761_7665_395F_414C);
    const rng = prng.random();
    var sample: [600]Address = undefined;
    for (&sample, 0..) |*a, i| {
        rng.bytes(&a.bytes);
        std.mem.writeInt(u32, a.bytes[16..20], @intCast(i), .little);
        try testing.expectEqual(FastList.COLD_ACCOUNT_ACCESS_COST, try list.access_address(a.*));
    }
    try testing.expect(list.inline_state.spilled);
    try testing.expect(list.addresses.capacity() > 512);
    for (sample) |a| try testing.expectEqual(FastList.WARM_ACCOUNT_ACCESS_COST, try list.access_address(a));

    list.clear();
    try testing.expect(!list.inline_state.spilled);
    try testing.expectEqual(@as(usize, 0), list.addresses.capacity());
    try testing.expect(!list.is_address_warm(sample[0]));
}
