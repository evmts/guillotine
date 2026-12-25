//! Lane classes: how many lanes run at once and how much scratch each of them has. Small lanes keep
//! the GPU busy; a group that does not fit runs again in the next class. Scratch is allocated when
//! a class is used for the first time.
const std = @import("std");
const abi = @import("abi.zig");
const device = @import("device.zig");

pub const Class = struct {
    /// A multiple of 32.
    lanes: u32,
    /// Work units per lane in one dispatch. Together with `lanes` it bounds the time of a dispatch.
    budget: u32,
    /// Stack entries of all frames.
    stack: u32,
    /// Memory bytes of all frames.
    memory: u32,
    accts: u32,
    slots: u32,
    journal: u32,
    frames: u32,
    /// Words.
    logs: u32,
    /// Bytes of created code.
    code: u32,
};

pub const count = 5;

/// Every limit grows from class to class.
pub const default: [count]Class = .{
    .{
        .lanes = 8192,
        .budget = 1 << 16,
        .stack = 256,
        .memory = 8 << 10,
        .accts = 16,
        .slots = 48,
        .journal = 128,
        .frames = 6,
        .logs = 256,
        .code = 256,
    },
    .{
        .lanes = 2048,
        .budget = 1 << 18,
        .stack = 2048,
        .memory = 128 << 10,
        .accts = 128,
        .slots = 512,
        .journal = 2048,
        .frames = 24,
        .logs = 4096,
        .code = 64 << 10,
    },
    .{
        .lanes = 256,
        .budget = 1 << 19,
        .stack = 8192,
        .memory = 1 << 20,
        .accts = 2048,
        .slots = 8192,
        .journal = 32 << 10,
        .frames = 128,
        .logs = 64 << 10,
        .code = 256 << 10,
    },
    .{
        .lanes = 32,
        .budget = 1 << 20,
        .stack = 64 << 10,
        .memory = 8 << 20,
        .accts = 32 << 10,
        .slots = 128 << 10,
        .journal = 512 << 10,
        .frames = 1026,
        .logs = 1 << 20,
        .code = 2 << 20,
    },
    .{
        .lanes = 32,
        .budget = 1 << 20,
        .stack = 512 << 10,
        .memory = 64 << 20,
        .accts = 64 << 10,
        .slots = 256 << 10,
        .journal = 1 << 20,
        .frames = 1026,
        .logs = 8 << 20,
        .code = 8 << 20,
    },
};

/// The scratch arrays, in the order of the lane pointers in `abi.Gpu`.
const arrays = 8;

/// Writes the limits of a class into the parameters of a dispatch.
pub fn limits(class: Class, params: *abi.Params) void {
    params.lanes = class.lanes;
    params.step_budget = class.budget;
    params.stack_cap = class.stack;
    params.mem_cap = class.memory;
    params.ov_acct_cap = class.accts;
    params.ov_slot_cap = class.slots;
    params.journal_cap = class.journal;
    params.frame_cap = class.frames;
    params.lane_log_cap = class.logs;
    params.lane_code_cap = class.code;
}

/// GE_ST_RETRY_* in shaders/abi.h: the limit that ended a group.
pub const Retry = enum(u32) {
    stack = 96,
    memory = 97,
    overlay = 98,
    journal = 99,
    frames = 100,
    steps = 101,
    log = 102,
    out = 103,
    access = 104,
    jit = 105,
    code = 106,
    precompile = 107,
    _,

    pub const first: u32 = 96;
};

/// The smallest class above `class` in which the exceeded limit is larger, or null when the largest
/// class has already failed.
pub fn above(classes: *const [count]Class, class: u32, retry: Retry) ?u32 {
    const old = classes[class];
    var next = class + 1;
    while (next < count) : (next += 1) {
        const new = classes[next];
        const larger = switch (retry) {
            .stack => new.stack > old.stack,
            .memory => new.memory > old.memory,
            .overlay => new.accts > old.accts or new.slots > old.slots,
            .journal => new.journal > old.journal,
            .frames => new.frames > old.frames,
            .steps => new.budget > old.budget,
            .log => new.logs > old.logs,
            .code => new.code > old.code,
            else => true,
        };
        if (larger) return next;
    }
    return null;
}

/// Scratch of one class.
pub const Scratch = struct {
    buffers: [arrays]device.Buffer,

    fn init(dev: *device.Device, lanes: u32, words: [arrays]u32) !Scratch {
        var self: Scratch = undefined;
        var made: usize = 0;
        errdefer for (self.buffers[0..made]) |*buffer| buffer.deinit();
        for (&self.buffers, words) |*buffer, n| {
            buffer.* = try dev.buffer(@max(@as(usize, lanes) * n * 4, 4));
            made += 1;
        }
        return self;
    }

    fn deinit(self: *Scratch) void {
        for (&self.buffers) |*buffer| buffer.deinit();
        self.* = undefined;
    }

    pub fn bind(self: *const Scratch, table: *abi.Gpu) void {
        table.lane_stack = self.buffers[0].address;
        table.lane_mem = self.buffers[1].address;
        table.lane_overlay = self.buffers[2].address;
        table.lane_journal = self.buffers[3].address;
        table.lane_frames = self.buffers[4].address;
        table.lane_logs = self.buffers[5].address;
        table.lane_code = self.buffers[6].address;
        table.lane_save = self.buffers[7].address;
    }
};

pub const Lanes = struct {
    dev: device.Device,
    classes: [count]Class,
    /// Scratch words per lane, as the kernel `exec_sizes` reports them.
    words: [count][arrays]u32,
    scratch: [count]?Scratch = @splat(null),

    /// Asks the kernels for the scratch sizes of every class.
    pub fn init(dev: device.Device, sizes: device.Pipeline, classes: [count]Class) !Lanes {
        var handle = dev;
        var self: Lanes = .{ .dev = dev, .classes = classes, .words = undefined };
        var out = try handle.buffer(arrays * 4);
        defer out.deinit();
        var table = try handle.buffer(@sizeOf(abi.Gpu));
        defer table.deinit();
        table.slice(abi.Gpu)[0] = .{ .spare = .{ out.address, 0, 0, 0 } };
        for (classes, &self.words) |class, *words| {
            var params: abi.Params = .{};
            limits(class, &params);
            var commands = try handle.begin();
            commands.dispatch(sizes, table, std.mem.asBytes(&params), 1);
            commands.commit();
            _ = try commands.wait();
            words.* = out.slice(u32)[0..arrays].*;
        }
        return self;
    }

    pub fn deinit(self: *Lanes) void {
        for (&self.scratch) |*scratch| if (scratch.*) |*s| s.deinit();
        self.* = undefined;
    }

    /// Scratch of a class, allocated at the first use.
    pub fn get(self: *Lanes, class: u32) !*const Scratch {
        if (self.scratch[class] == null) {
            self.scratch[class] = try Scratch.init(&self.dev, self.classes[class].lanes, self.words[class]);
        }
        return &self.scratch[class].?;
    }

    /// Drops the lanes that stored their state, so that a later resume does not continue them.
    pub fn forget(self: *Lanes) void {
        for (&self.scratch) |*scratch| if (scratch.*) |*s| @memset(s.buffers[arrays - 1].slice(u32), 0);
    }

    /// Bytes of scratch in use.
    pub fn bytes(self: *const Lanes) u64 {
        var total: u64 = 0;
        for (self.scratch, self.words, self.classes) |scratch, words, class| {
            if (scratch == null) continue;
            for (words) |n| total += @as(u64, n) * 4 * class.lanes;
        }
        return total;
    }
};
