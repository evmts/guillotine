//! Names of the executors, for example "serial-osaka", and of the symbols that hold their functions.

const std = @import("std");
const api = @import("api.zig");

pub const Spec = struct {
    kind: api.Kind,
    fork: api.Fork,

    pub fn parse(comptime text: []const u8) Spec {
        @setEvalBranchQuota(10_000);
        const dash = std.mem.findScalar(u8, text, '-') orelse @compileError("expected KIND-FORK: " ++ text);
        return .{
            .kind = std.meta.stringToEnum(api.Kind, text[0..dash]) orelse @compileError("unknown kind: " ++ text),
            .fork = std.meta.stringToEnum(api.Fork, text[dash + 1 ..]) orelse @compileError("unknown fork: " ++ text),
        };
    }

    pub fn symbol(comptime self: Spec) [:0]const u8 {
        return "gref_engine_" ++ @tagName(self.kind) ++ "_" ++ @tagName(self.fork);
    }
};
