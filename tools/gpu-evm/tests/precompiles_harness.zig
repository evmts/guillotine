//! Runs precompile calls on the device through shaders/precompile_unit.metal.
const std = @import("std");
const gpu = @import("gpu");

pub const Status = gpu.types.Status;
/// GE_ST_RETRY_PRECOMPILE: the light kernel leaves the call to the heavy one.
pub const retry: Status = @fromBackingInt(107);
pub const Call = struct { id: u32, input: []const u8, gas: u32 = 30_000_000 };
pub const Result = struct { status: Status, gas: u32, output: []const u8, slices: u32 };

const Item = extern struct { id: u32, off: u32, len: u32, gas: u32 };
const Table = extern struct { items: u64, data: u64, results: u64, out: u64 };
const Params = extern struct { base: u32 = 0, stride: u32 = 256, slice: u32 };

/// How a batch of calls runs.
pub const Mode = struct {
    fork: gpu.types.Fork = .osaka,
    heavy: bool = true,
    /// Work units per slice, 0 for precompile_run.
    slice: u32 = 0,
    /// Words of output kept per call. A small number makes timing runs exact.
    stride: u32 = 256,
    /// Threads per dispatch. Lower it for expensive calls: a dispatch must stay below one second.
    threads: u32 = 16384,
};

pub const Harness = struct {
    dev: gpu.device.Device,
    lib: gpu.device.Library,
    pipelines: [6]?gpu.device.Pipeline = @splat(null),
    /// GPU time of the last batch.
    gpu_ns: u64 = 0,

    pub fn init() !Harness {
        return initWith(std.testing.allocator);
    }

    pub fn initWith(allocator: std.mem.Allocator) !Harness {
        var dev = try gpu.device.Device.init(allocator);
        errdefer dev.deinit();
        return .{ .dev = dev, .lib = try dev.library(@embedFile("metallib")) };
    }

    pub fn deinit(self: *Harness) void {
        for (&self.pipelines) |*slot| {
            if (slot.*) |*ready| ready.deinit();
        }
        self.lib.deinit();
        self.dev.deinit();
    }

    fn pipeline(self: *Harness, mode: Mode) !gpu.device.Pipeline {
        const fork = @backingInt(mode.fork);
        const heavy = @intFromBool(mode.heavy);
        const slot = &self.pipelines[2 * fork + heavy];
        if (slot.*) |ready| return ready;
        slot.* = self.dev.pipeline(self.lib, "pre_unit", &.{ fork, heavy }) catch |err| {
            std.debug.print("{s}\n", .{self.dev.diagnostics()});
            return err;
        };
        return slot.*.?;
    }

    /// Runs the calls and returns their results in the same order. Memory comes from `arena`.
    /// Bytes behind an input are 0xff, so a precompile that reads them gives a wrong answer.
    pub fn run(self: *Harness, arena: std.mem.Allocator, mode: Mode, calls: []const Call) ![]Result {
        var words: usize = 0;
        for (calls) |call| words += call.input.len / 4 + 2;
        var items = try self.dev.buffer(calls.len * @sizeOf(Item));
        defer items.deinit();
        var data = try self.dev.buffer(words * 4);
        defer data.deinit();
        var results = try self.dev.buffer(calls.len * 16);
        defer results.deinit();
        const stride: usize = mode.stride * 4;
        var out = try self.dev.buffer(calls.len * stride);
        defer out.deinit();
        var table = try self.dev.buffer(@sizeOf(Table));
        defer table.deinit();
        table.slice(Table)[0] = .{
            .items = items.address,
            .data = data.address,
            .results = results.address,
            .out = out.address,
        };
        @memset(data.slice(u8), 0xff);
        var at: usize = 0;
        for (calls, items.slice(Item)) |call, *item| {
            @memcpy(data.slice(u8)[at * 4 ..][0..call.input.len], call.input);
            item.* = .{ .id = call.id, .off = @intCast(at), .len = @intCast(call.input.len), .gas = call.gas };
            at += call.input.len / 4 + 2;
        }
        try self.dispatch(mode, table, @intCast(calls.len));
        const list = try arena.alloc(Result, calls.len);
        for (list, results.slice([4]u32), 0..) |*to, from, i| {
            to.* = .{
                .status = @fromBackingInt(@intCast(from[0])),
                .gas = from[1],
                .output = try arena.dupe(u8, out.slice(u8)[i * stride ..][0..@min(from[2], stride)]),
                .slices = from[3],
            };
        }
        return list;
    }

    fn dispatch(self: *Harness, mode: Mode, table: gpu.device.Buffer, count: u32) !void {
        const kernel = try self.pipeline(mode);
        var params: Params = .{ .slice = mode.slice, .stride = mode.stride };
        self.gpu_ns = 0;
        while (params.base < count) : (params.base += mode.threads) {
            var commands = try self.dev.begin();
            commands.dispatch(kernel, table, std.mem.asBytes(&params), @min(count - params.base, mode.threads));
            commands.commit();
            const timing = commands.wait() catch |err| {
                std.debug.print("{s}\n", .{self.dev.diagnostics()});
                return err;
            };
            self.gpu_ns += timing.gpu_ns;
        }
    }
};

pub const Want = struct { status: Status = .success, gas: u32, output: []const u8 = &.{} };

/// A list of calls with their expected results.
pub const Suite = struct {
    harness: Harness,
    memory: std.heap.ArenaAllocator,
    calls: std.ArrayList(Call) = .empty,
    wants: std.ArrayList(Want) = .empty,

    pub fn init() !Suite {
        return .{ .harness = try Harness.init(), .memory = .init(std.testing.allocator) };
    }
    pub fn deinit(self: *Suite) void {
        self.memory.deinit();
        self.harness.deinit();
    }
    /// Copies the input and the expected output.
    pub fn add(self: *Suite, call: Call, want: Want) !void {
        const arena = self.memory.allocator();
        var owned = call;
        owned.input = try arena.dupe(u8, call.input);
        var result = want;
        result.output = try arena.dupe(u8, want.output);
        try self.calls.append(arena, owned);
        try self.wants.append(arena, result);
    }
    /// Runs all calls. Returns how many of them gave an output.
    pub fn check(self: *Suite, mode: Mode) !usize {
        const got = try self.harness.run(self.memory.allocator(), mode, self.calls.items);
        var some: usize = 0;
        for (self.calls.items, got, self.wants.items) |call, result, want| {
            try expect(call, result, want.status, want.gas, want.output);
            some += @intFromBool(want.output.len != 0);
        }
        return some;
    }
};

/// Compares one result and prints the call when it differs.
pub fn expect(call: Call, got: Result, status: Status, gas: u32, output: []const u8) !void {
    if (got.status == status and got.gas == gas and std.mem.eql(u8, got.output, output)) return;
    std.debug.print("precompile 0x{x} gas={d} input={x}\n got status {d} gas={d} {x}\nwant status {d} gas={d} {x}\n", .{
        call.id,                 call.gas, call.input[0..@min(call.input.len, 4096)],
        @backingInt(got.status), got.gas,  got.output,
        @backingInt(status),     gas,      output,
    });
    return error.TestUnexpectedResult;
}

/// The bytes of a hex string.
pub fn hex(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, text.len / 2);
    return std.fmt.hexToBytes(out, text);
}
