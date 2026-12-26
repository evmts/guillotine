//! Root of the objects of the CPU reference library.
//!
//! Guillotine's evm module takes minutes to compile, so the executors that judge the GPU live in a library of
//! their own with a small C ABI (ref/api.zig). ref/build.sh compiles this file once per executor and links the
//! objects with ref/library.zig. ref.zig is the client.
//!
//! `ref_options.local` lists the executors of an object, for example "serial-osaka".

const std = @import("std");
const options = @import("ref_options");
const api = @import("ref/api.zig");
const Spec = @import("ref/spec.zig").Spec;

pub const std_options: std.Options = .{ .log_level = .err };

fn Executor(comptime spec: Spec) type {
    const serial = @import("ref/serial.zig");
    const parallel = @import("ref/parallel.zig");
    return switch (spec.kind) {
        .serial => serial.Serial(spec.fork, false),
        .serial_jit => serial.Serial(spec.fork, true),
        .parallel => parallel.Parallel(spec.fork, false, .block_stm),
        .parallel_jit => parallel.Parallel(spec.fork, true, .block_stm),
        .shards => parallel.Parallel(spec.fork, false, .shards),
        .shards_jit => parallel.Parallel(spec.fork, true, .shards),
        .minimal => @import("ref/minimal.zig").Minimal(spec.fork),
        .revm => @compileError("revm is a library of its own"),
    };
}

/// The C functions of an executor.
fn EngineOf(comptime Implementation: type) type {
    return struct {
        const table: api.Engine = .{
            .create = create,
            .destroy = destroy,
            .load = load,
            .execute = execute,
            .dump = dump,
        };

        fn cast(handle: *anyopaque) *Implementation {
            return @ptrCast(@alignCast(handle));
        }

        fn create(settings: *const api.Config, out: *?*anyopaque) callconv(.c) api.Failure {
            out.* = Implementation.create(settings) catch |err| return @errorName(err).ptr;
            return null;
        }

        fn destroy(handle: *anyopaque) callconv(.c) void {
            cast(handle).destroy();
        }

        fn load(handle: *anyopaque, accounts: ?[*]const api.Account, count: usize) callconv(.c) api.Failure {
            cast(handle).load(api.slice(api.Account, accounts, count)) catch |err| return @errorName(err).ptr;
            return null;
        }

        fn execute(handle: *anyopaque, batch: *const api.Batch, out: *api.Outcome) callconv(.c) api.Failure {
            out.* = .{};
            cast(handle).execute(batch, out) catch |err| return @errorName(err).ptr;
            return null;
        }

        fn dump(handle: *anyopaque, out: *api.State) callconv(.c) api.Failure {
            const accounts = cast(handle).dump() catch |err| return @errorName(err).ptr;
            out.* = .{ .accounts = accounts.ptr, .count = accounts.len };
            return null;
        }
    };
}

comptime {
    for (options.local) |text| {
        const spec = Spec.parse(text);
        @export(&EngineOf(Executor(spec)).table, .{ .name = spec.symbol() });
    }
}
