//! Old values of the parts of a batch that are already committed. When a later part is refused they go
//! back into the tables, so that a refused batch leaves the state as it was.
const std = @import("std");
const abi = @import("abi.zig");
const state = @import("state.zig");

/// Records whose value is a change of the balance.
const summed = abi.acc_add | abi.acc_spend | abi.acc_pay;
const written = abi.acc_write | abi.acc_code_write | summed;

pub const Log = struct {
    allocator: std.mem.Allocator,
    /// Oldest first. WRITE and CODE_WRITE records hold old values, the others a change of the balance.
    records: std.ArrayList(abi.Access) = .empty,

    pub fn deinit(self: *Log) void {
        self.records.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *Log) void {
        self.records.clearRetainingCapacity();
    }

    /// Keeps the written records of a part that was committed with `kernels.undo`. `live` has one word
    /// per group; null when every group counts.
    pub fn keep(self: *Log, records: []const abi.Access, live: ?[]const u32) !void {
        for (records) |*record| {
            if (record.kind & written == 0) continue;
            if (live) |words| if (words[record.group] == 0) continue;
            try self.records.append(self.allocator, record.*);
        }
    }

    /// Keeps a credit that the host made.
    pub fn credited(self: *Log, id: u32, addr: abi.Addr, amount: u256) !void {
        const record: abi.Access = .{
            .kind = abi.acc_add,
            .group = 0,
            .id = id,
            .addr = addr,
            .key = .{},
            .value = .from(amount),
        };
        try self.records.append(self.allocator, record);
    }

    /// Restores the state before the first part. Records of keys that were new stay in the tables with
    /// zero values, which means the same as absent.
    pub fn restore(self: *Log, world: *state.State) void {
        while (self.records.pop()) |record| put(world, &record);
    }

    fn put(world: *state.State, old: *const abi.Access) void {
        if (old.kind & abi.acc_slot != 0) {
            world.slots.records.slice(abi.SlotRec)[old.id].value = old.value;
            return;
        }
        const account = &world.accts.records.slice(abi.AccountRec)[old.id];
        if (old.kind & summed != 0) {
            account.balance = .from(account.balance.int() -% old.value.int());
        }
        if (old.kind & abi.acc_write != 0) account.balance = old.value;
        if (old.kind & (abi.acc_write | abi.acc_spend) != 0) account.nonce = .{ old.key.l[0], old.key.l[1] };
        if (old.kind & abi.acc_code_write != 0) account.code = old.key.l[2];
    }
};
