//! Keeps other programs off the GPU while a measurement runs. All programs that share the machine use two
//! lock files in one directory:
//!
//!     gpu.gate    everybody passes it first. A measurement keeps it while it waits for gpu.lock, so
//!                 programs that come later queue behind the measurement
//!     gpu.lock    shared while a functional program uses the GPU, exclusive during a measurement
//!     gpu.slice   time in seconds until which the last measurement leaves the GPU to the others
const std = @import("std");

const exclusive = 2;
const unlock = 8;
extern "c" fn flock(fd: c_int, operation: c_int) c_int;

/// Longest time that a measurement gives back to the others when it ends.
const longest_slice_ns = 10 * std.time.ns_per_s;

pub const Lock = struct {
    io: std.Io,
    dir: std.Io.Dir,
    file: std.Io.File,
    start: i96,

    /// Waits until no other program uses the GPU.
    pub fn acquire(io: std.Io, path: []const u8) !Lock {
        const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
        errdefer dir.close(io);
        const gate = try dir.createFile(io, "gpu.gate", .{ .truncate = false });
        defer gate.close(io);
        try take(gate);
        while (try rest(io, dir) > 0) try std.Io.sleep(io, .fromMilliseconds(50), .awake);
        const file = try dir.createFile(io, "gpu.lock", .{ .truncate = false });
        errdefer file.close(io);
        try take(file);
        return .{ .io = io, .dir = dir, .file = file, .start = clock(io) };
    }

    pub fn release(self: *Lock) !void {
        defer self.dir.close(self.io);
        defer self.file.close(self.io);
        const now = clock(self.io);
        const until = now + @min(longest_slice_ns, now - self.start);
        var text: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&text, "{d:.3}", .{@as(f64, @floatFromInt(until)) / std.time.ns_per_s});
        try self.dir.writeFile(self.io, .{ .sub_path = "gpu.slice", .data = line });
        if (flock(self.file.handle, unlock) != 0) return error.UnlockFailed;
    }

    fn take(file: std.Io.File) !void {
        if (flock(file.handle, exclusive) != 0) return error.LockFailed;
    }

    /// Nanoseconds that still belong to the other programs.
    fn rest(io: std.Io, dir: std.Io.Dir) !i96 {
        var buffer: [64]u8 = undefined;
        const text = dir.readFile(io, "gpu.slice", &buffer) catch |e| switch (e) {
            error.FileNotFound => return 0,
            else => return e,
        };
        const until = std.fmt.parseFloat(f64, std.mem.trim(u8, text, " \n")) catch return 0;
        return @as(i96, @intFromFloat(until * std.time.ns_per_s)) - clock(io);
    }

    fn clock(io: std.Io) i96 {
        return std.Io.Timestamp.now(io, .real).toNanoseconds();
    }
};
