//! Zig wrapper of the Metal bridge (metal/bridge.m).
//!
//! Buffers live in shared memory: the CPU uses `ptr`, kernels use `address`. A command buffer runs
//! its dispatches in order and command buffers run in the order they are committed.
const std = @import("std");

pub const Error = error{ NoDevice, OutOfGpuMemory, LibraryFailed, PipelineFailed, CommandFailed, GpuFault };

/// Threads per threadgroup: one SIMD group of the Apple GPU.
pub const default_group: u32 = 32;
/// Largest `params` slice of a dispatch.
pub const max_params: usize = 4096;
pub const page: usize = 16384;

const RawBuffer = extern struct {
    handle: ?*anyopaque = null,
    ptr: ?*anyopaque = null,
    len: u64 = 0,
    address: u64 = 0,
};

pub const Info = extern struct {
    name: [64]u8,
    working_set: u64,
    max_buffer: u64,
    apple_family: u32,

    pub fn text(self: *const Info) []const u8 {
        return std.mem.sliceTo(&self.name, 0);
    }
};

extern fn ge_open(blocking_wait: u32) ?*anyopaque;
extern fn ge_close(device: *anyopaque) void;
extern fn ge_describe(device: *anyopaque, out: *Info) void;
extern fn ge_error(device: *anyopaque) [*:0]const u8;
extern fn ge_release(handle: *anyopaque) void;
extern fn ge_buffer_create(device: *anyopaque, memory: ?*anyopaque, bytes: u64, out: *RawBuffer) c_int;
extern fn ge_buffer_destroy(device: *anyopaque, buffer: *RawBuffer) void;
extern fn ge_library_from_data(device: *anyopaque, bytes: [*]const u8, len: usize) ?*anyopaque;
extern fn ge_library_from_source(device: *anyopaque, source: [*]const u8, len: usize) ?*anyopaque;
extern fn ge_pipeline_create(
    device: *anyopaque,
    library: *anyopaque,
    name: [*:0]const u8,
    constants: [*]const u32,
    constant_count: u32,
    simd_width: *u32,
    max_threads: *u32,
) ?*anyopaque;
extern fn ge_commands_begin(device: *anyopaque) ?*anyopaque;
extern fn ge_commands_begin_unretained(device: *anyopaque) ?*anyopaque;
extern fn ge_commands_dispatch(
    commands: *anyopaque,
    pipeline: *anyopaque,
    table: *anyopaque,
    params: ?[*]const u8,
    params_len: usize,
    threads: u32,
    group: u32,
) void;
extern fn ge_commands_dispatch_indirect(
    commands: *anyopaque,
    pipeline: *anyopaque,
    table: *anyopaque,
    params: ?[*]const u8,
    params_len: usize,
    args: *anyopaque,
    args_offset: u64,
    group: u32,
) void;
extern fn ge_commands_commit(commands: *anyopaque) void;
extern fn ge_commands_wait(commands: *anyopaque, gpu_start: *u64, gpu_end: *u64) c_int;

const State = struct { handle: *anyopaque, buffers: usize = 0, bytes: u64 = 0 };

/// The system GPU. Copies of the value refer to the same device.
pub const Device = struct {
    // Local to this device handle so fault injection never affects another test.
    fail_after: if (@import("builtin").is_test) ?usize else void = if (@import("builtin").is_test) null else {},
    allocator: std.mem.Allocator,
    state: *State,

    /// Opens the default GPU. Fails with `error.NoDevice` when Metal 3 is not available.
    pub fn init(allocator: std.mem.Allocator) !Device {
        return initWithWait(allocator, false);
    }

    pub fn initWithWait(allocator: std.mem.Allocator, blocking_wait: bool) !Device {
        const state = try allocator.create(State);
        errdefer allocator.destroy(state);
        state.* = .{ .handle = ge_open(@intFromBool(blocking_wait)) orelse return error.NoDevice };
        return .{ .allocator = allocator, .state = state };
    }

    /// Releases the device. Free all buffers, libraries and pipelines first.
    pub fn deinit(self: *Device) void {
        ge_close(self.state.handle);
        self.allocator.destroy(self.state);
        self.* = undefined;
    }

    pub fn info(self: *Device) Info {
        var out: Info = undefined;
        ge_describe(self.state.handle, &out);
        return out;
    }

    /// Text of the last failure. Valid until the next failing call.
    pub fn diagnostics(self: *Device) []const u8 {
        return std.mem.span(ge_error(self.state.handle));
    }

    /// Bytes currently allocated through `buffer`.
    pub fn allocated(self: *const Device) u64 {
        return self.state.bytes;
    }

    /// Allocates zeroed shared memory that every kernel can reach by address.
    pub fn buffer(self: *Device, bytes: usize) !Buffer {
        if (@import("builtin").is_test) {
            if (self.fail_after) |left| {
                if (left == 0) return error.OutOfGpuMemory;
                self.fail_after = left - 1;
            }
        }
        const size = std.mem.alignForward(usize, @max(bytes, 1), page);
        return self.create(null, size, bytes);
    }

    /// Wraps caller memory without a copy. The memory must be page aligned, a whole number of
    /// pages long and must outlive the buffer.
    pub fn wrap(self: *Device, memory: []align(page) u8) !Buffer {
        return self.create(memory.ptr, memory.len, memory.len);
    }

    fn create(self: *Device, memory: ?*anyopaque, size: usize, len: usize) !Buffer {
        var raw: RawBuffer = .{};
        if (ge_buffer_create(self.state.handle, memory, size, &raw) != 0) return error.OutOfGpuMemory;
        const ptr: [*]align(page) u8 = @ptrCast(@alignCast(raw.ptr orelse return error.OutOfGpuMemory));
        self.state.buffers += 1;
        self.state.bytes += size;
        return .{ .ptr = ptr, .len = len, .address = raw.address, .raw = raw, .state = self.state };
    }

    /// Loads a library compiled by `xcrun metal`.
    pub fn library(self: *Device, metallib: []const u8) !Library {
        const handle = ge_library_from_data(self.state.handle, metallib.ptr, metallib.len);
        return .{ .handle = handle orelse return error.LibraryFailed };
    }

    /// Compiles Metal source at run time. `diagnostics` holds the compiler output on failure.
    pub fn compile(self: *Device, source: []const u8) !Library {
        const handle = ge_library_from_source(self.state.handle, source.ptr, source.len);
        return .{ .handle = handle orelse return error.LibraryFailed };
    }

    /// Builds a compute pipeline. `constants` are the values of function constants 0, 1, ...
    pub fn pipeline(self: *Device, source: Library, name: [:0]const u8, constants: []const u32) !Pipeline {
        var out: Pipeline = .{ .handle = undefined, .simd_width = 0, .max_threads = 0 };
        out.handle = ge_pipeline_create(
            self.state.handle,
            source.handle,
            name.ptr,
            constants.ptr,
            @intCast(constants.len),
            &out.simd_width,
            &out.max_threads,
        ) orelse return error.PipelineFailed;
        return out;
    }

    /// Starts a command buffer. Finish it with `commit` and `wait`.
    pub fn begin(self: *Device) !Commands {
        return .{ .handle = ge_commands_begin(self.state.handle) orelse return error.CommandFailed };
    }

    /// Starts a command buffer without retaining referenced Metal objects. The caller must ensure every
    /// buffer, pipeline, and device resource outlives `wait`.
    pub fn beginUnretained(self: *Device) !Commands {
        return .{ .handle = ge_commands_begin_unretained(self.state.handle) orelse return error.CommandFailed };
    }
};

pub const Buffer = struct {
    ptr: [*]align(page) u8,
    len: usize,
    address: u64,
    raw: RawBuffer,
    state: *State,

    /// The whole buffer as elements of T; a partial element at the end is left out.
    pub fn slice(self: Buffer, comptime T: type) []T {
        const items: [*]T = @ptrCast(@alignCast(self.ptr));
        return items[0 .. self.len / @sizeOf(T)];
    }

    pub fn deinit(self: *Buffer) void {
        self.state.buffers -= 1;
        self.state.bytes -= self.raw.len;
        ge_buffer_destroy(self.state.handle, &self.raw);
        self.* = undefined;
    }
};

pub const Library = struct {
    handle: *anyopaque,

    pub fn deinit(self: *Library) void {
        ge_release(self.handle);
        self.* = undefined;
    }
};

pub const Pipeline = struct {
    handle: *anyopaque,
    simd_width: u32,
    max_threads: u32,
    /// Threads per threadgroup, a multiple of `simd_width` up to `max_threads`.
    group: u32 = default_group,

    pub fn deinit(self: *Pipeline) void {
        ge_release(self.handle);
        self.* = undefined;
    }
};

/// Time of one command buffer on the GPU timeline, in nanoseconds.
pub const Timing = struct { gpu_ns: u64, gpu_start: u64, gpu_end: u64 };

pub const Commands = struct {
    handle: *anyopaque,

    /// Runs `threads` threads. `table` is bound at buffer(0) and `params` at buffer(1).
    pub fn dispatch(self: *Commands, p: Pipeline, table: Buffer, params: []const u8, threads: u32) void {
        std.debug.assert(params.len <= max_params);
        if (threads == 0) return;
        ge_commands_dispatch(self.handle, p.handle, table.raw.handle.?, params.ptr, params.len, threads, p.group);
    }

    /// Runs as many threadgroups as the three u32 values at `offset` in `args` say.
    pub fn dispatchIndirect(
        self: *Commands,
        p: Pipeline,
        table: Buffer,
        params: []const u8,
        args: Buffer,
        offset: usize,
    ) void {
        std.debug.assert(params.len <= max_params);
        const handle = table.raw.handle.?;
        const counts = args.raw.handle.?;
        ge_commands_dispatch_indirect(self.handle, p.handle, handle, params.ptr, params.len, counts, offset, p.group);
    }

    pub fn commit(self: *Commands) void {
        ge_commands_commit(self.handle);
    }

    /// Waits for a committed buffer and releases it. `Device.diagnostics` explains a GPU fault.
    pub fn wait(self: *Commands) !Timing {
        var start: u64 = 0;
        var end: u64 = 0;
        const status = ge_commands_wait(self.handle, &start, &end);
        self.* = undefined;
        if (status != 0) return error.GpuFault;
        return .{ .gpu_ns = end -| start, .gpu_start = start, .gpu_end = end };
    }
};
