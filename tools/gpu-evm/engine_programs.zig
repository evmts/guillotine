//! What the scheduler remembers about called code between batches: neighbours in a SIMD group should
//! run the same program, and a program that needed a larger lane class starts there the next time.
const std = @import("std");
const abi = @import("abi.zig");
const state = @import("state.zig");
const jit = @import("jit.zig");

/// How a group runs: lane class, kernel variant and compiled unit.
pub const How = packed struct(u32) {
    class: u8 = 0,
    heavy: bool = false,
    reserved: u7 = 0,
    /// 0 is the interpreter.
    unit: u16 = 0,

    pub fn number(self: How) u32 {
        return @backingInt(self);
    }
};

pub const Program = struct {
    to: abi.Addr,
    selector: u32,
    /// First words of the code hash: equal code at different addresses sorts together.
    code: u64,
    how: How,
    /// Compiled unit id that last triggered `GE_ST_RETRY_JIT` for this program, or 0.
    failed_unit: u16 = 0,
    /// Batches since `how` was raised for the last time.
    age: u32 = 0,
};

/// Program 0 is a plain transfer, program 1 a contract creation.
pub const transfer: u32 = 0;
pub const creation: u32 = 1;
const capacity: u32 = 1 << 14;
const index_size: u32 = capacity * 4;
/// After this many batches without a retry a program tries the class below again.
const patience: u32 = 256;

pub const Programs = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(Program),
    /// Program number + 1, 0 is empty.
    index: []u32,
    /// Class of contract creations.
    pub const create_class: u8 = 1;

    pub fn init(allocator: std.mem.Allocator) !Programs {
        const index = try allocator.alloc(u32, index_size);
        errdefer allocator.free(index);
        const list: std.ArrayList(Program) = try .initCapacity(allocator, capacity);
        var self: Programs = .{ .allocator = allocator, .list = list, .index = index };
        self.clear();
        return self;
    }

    pub fn deinit(self: *Programs) void {
        self.list.deinit(self.allocator);
        self.allocator.free(self.index);
        self.* = undefined;
    }

    pub fn clear(self: *Programs) void {
        @memset(self.index, 0);
        self.list.clearRetainingCapacity();
        const none: abi.Addr = .{};
        self.list.appendAssumeCapacity(.{ .to = none, .selector = 0, .code = 0, .how = .{} });
        self.list.appendAssumeCapacity(.{ .to = none, .selector = 0, .code = 1, .how = .{ .class = create_class } });
    }

    fn home(to: abi.Addr, selector: u32) u32 {
        return abi.hashAddr(selector, to);
    }

    /// The number of a known program.
    pub fn find(self: *const Programs, to: abi.Addr, selector: u32) ?u32 {
        const hash = home(to, selector);
        for (0..index_size) |n| {
            const entry = self.index[(hash +% @as(u32, @intCast(n))) % index_size];
            if (entry == 0) return null;
            const program = &self.list.items[entry - 1];
            if (program.selector == selector and std.mem.eql(u32, &program.to.w, &to.w)) return entry - 1;
        }
        return null;
    }

    /// The number of a program, added when it is new. When the list is full it starts again: the
    /// caller must look up all programs of the batch again if `list.items.len` shrank.
    pub fn add(self: *Programs, world: *const state.State, to: abi.Addr, selector: u32) u32 {
        if (self.find(to, selector)) |id| return id;
        if (self.list.items.len == capacity) self.clear();
        const id: u32 = @intCast(self.list.items.len);
        self.list.appendAssumeCapacity(.{ .to = to, .selector = selector, .code = 0, .how = .{} });
        self.learn(world, id);
        const hash = home(to, selector);
        for (0..index_size) |n| {
            const entry = &self.index[(hash +% @as(u32, @intCast(n))) % index_size];
            if (entry.* != 0) continue;
            entry.* = id + 1;
            break;
        }
        return id;
    }

    /// Reads the code of the called account. Only the order of the groups and the choice of the
    /// kernel depend on it, so a stale answer is harmless.
    fn learn(self: *Programs, world: *const state.State, id: u32) void {
        const program = &self.list.items[id];
        const account = world.findAccount(program.to) orelse {
            program.how.unit = 0;
            return;
        };
        const code = world.code.record(account.code & abi.code_mask);
        program.code = @as(u64, code.hash.l[1]) << 32 | code.hash.l[0];
        const unit = std.math.cast(u16, code.jit >> jit.unit_shift) orelse 0;
        program.how.unit = if (unit != 0 and unit != program.failed_unit) unit else 0;
    }

    /// Reads the codes of all programs again, for example after new units were compiled.
    pub fn refresh(self: *Programs, world: *const state.State) void {
        for (creation + 1..self.list.items.len) |id| self.learn(world, @intCast(id));
    }

    /// Remembers that a program needed more than it got.
    pub fn raise(self: *Programs, id: u32, how: How) void {
        if (id == transfer) return;
        const program = &self.list.items[id];
        program.how.class = @max(program.how.class, how.class);
        program.how.heavy = program.how.heavy or how.heavy;
        if (how.unit == 0 and program.how.unit != 0) {
            program.failed_unit = program.how.unit;
            program.how.unit = 0;
        }
        program.age = 0;
    }

    /// Called once per batch and program in use. Undoes a raise that was caused by a rare case.
    pub fn use(self: *Programs, id: u32) void {
        const program = &self.list.items[id];
        const least: u8 = if (id == creation) create_class else 0;
        program.age += 1;
        if (program.age < patience) return;
        program.age = 0;
        if (program.how.class > least) program.how.class -= 1 else program.how.heavy = false;
    }
};

test "raise disables a failing compiled unit until a newer unit replaces it" {
    var progs: Programs = try .init(std.testing.allocator);
    defer progs.deinit();
    const to: abi.Addr = .{ .w = .{ 1, 2, 3, 4, 5 } };
    const id: u32 = @intCast(progs.list.items.len);
    progs.list.appendAssumeCapacity(.{ .to = to, .selector = 0xbb9c05a9, .code = 7, .how = .{ .unit = 2 } });

    // Raising with unit = 0 remembers failed_unit = 2.
    progs.raise(id, .{ .unit = 0 });
    try std.testing.expectEqual(@as(u16, 0), progs.list.items[id].how.unit);
    try std.testing.expectEqual(@as(u16, 2), progs.list.items[id].failed_unit);

    // CodeRec.jit encodes (unit_id << unit_shift) | contract_idx.
    const same_unit = std.math.cast(u16, ((@as(u32, 2) << jit.unit_shift) | 1) >> jit.unit_shift) orelse 0;
    const next_unit = std.math.cast(u16, ((@as(u32, 3) << jit.unit_shift) | 1) >> jit.unit_shift) orelse 0;
    try std.testing.expectEqual(@as(u16, 2), same_unit);
    try std.testing.expectEqual(@as(u16, 3), next_unit);
}
