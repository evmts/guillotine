//! Runs every program the JIT suites execute through Tier 3 (LLVM) as well.
//!
//! `Loaded.run` of both simulators calls `start` before it runs the Tier 2
//! machine code and `expectSame` after: the LLVM code runs on a shadow frame
//! that starts from the same context, and both must leave the same exit
//! code, gas, stack, memory and output. In a build without LLVM
//! (`enabled == false`) the hooks compile to nothing.

const std = @import("std");

const testing = std.testing;

pub fn Check(comptime jit: type) type {
    return struct {
        pub const enabled = jit.llvm.enabled;

        /// Engine 0 is the default configuration plus guessed jump
        /// destinations, which are off by default; the suites run with them
        /// on so that every dynamic jump they contain covers that path.
        /// Engine 1 also turns `call_scan` off, so every JUMPDEST is a
        /// dispatch target: programs compiled with `Options.call_scan` run
        /// on both, which checks proven destinations against the dispatch.
        var shared_engines: [2]?*jit.llvm.Engine = .{ null, null };

        fn engine(which: usize) !*jit.llvm.Engine {
            if (shared_engines[which]) |live| return live;
            const config = jit.llvm.engine.Config{ .guess_jumps = true, .call_scan = which == 0 };
            shared_engines[which] = try jit.llvm.Engine.create(std.heap.c_allocator, config);
            return shared_engines[which].?;
        }

        /// The last program each engine compiled, kept so a test that runs
        /// one program many times compiles it once.
        const Last = struct { hash: u64, bits: u64, len: usize, code: jit.llvm.engine.Code };
        var last: [2]?Last = .{ null, null };

        fn compiled(which: usize, code: []const u8, options: jit.Options) !jit.llvm.engine.Code {
            const hash = std.hash.Wyhash.hash(0, code);
            const bits = options.bits();
            if (last[which]) |kept| {
                if (kept.hash == hash and kept.bits == bits and kept.len == code.len) return kept.code;
            }
            const owner = try engine(which);
            const fresh = (try owner.compile(code, options)) orelse return error.Tier3NotCompiled;
            if (last[which]) |kept| owner.free(kept.code);
            last[which] = .{ .hash = hash, .bits = bits, .len = code.len, .code = fresh };
            return fresh;
        }

        pub const Shadow = struct {
            allocator: std.mem.Allocator,
            frame: ?*jit.Frame = null,
            exit: jit.ExitCode = .stop,

            pub fn deinit(self: *Shadow) void {
                const frame = self.frame orelse return;
                frame.ctx.helpers.memory_free(&frame.ctx);
                self.allocator.destroy(frame);
            }

            /// Requires the Tier 2 run that left `ctx` with `exit` to match.
            pub fn expectSame(self: *const Shadow, ctx: *const jit.JitContext, exit: jit.ExitCode) !void {
                const frame = self.frame orelse return;
                const mine = &frame.ctx;
                try testing.expectEqual(exit.isExceptional(), self.exit.isExceptional());
                try testing.expectEqual(ctx.gas_remaining, mine.gas_remaining);
                if (exit.isExceptional()) return;
                try testing.expectEqual(exit, self.exit);
                const height = (@intFromPtr(ctx.stack_base) - @intFromPtr(ctx.stack_ptr)) / 32;
                try testing.expectEqualSlices(u256, ctx.stack_ptr[0..height], frame.stackItems());
                try testing.expectEqual(ctx.memory_len, mine.memory_len);
                if (ctx.memory_len != 0) {
                    try testing.expectEqualSlices(u8, ctx.memory_ptr.?[0..ctx.memory_len], frame.memory());
                }
                try testing.expectEqual(ctx.output_len, mine.output_len);
                if (ctx.output_len == 0) return;
                try testing.expectEqual(ctx.output_offset, mine.output_offset);
                const output = ctx.memory_ptr.?[ctx.output_offset..][0..ctx.output_len];
                try testing.expectEqualSlices(u8, output, frame.output());
            }
        };

        /// Compiles `code` with LLVM and runs it from a copy of `ctx`. A run
        /// that starts with active memory or a host context has no shadow.
        pub fn start(
            allocator: std.mem.Allocator,
            code: []const u8,
            options: jit.Options,
            ctx: *const jit.JitContext,
        ) !Shadow {
            var shadow = Shadow{ .allocator = allocator };
            if (comptime !enabled) return shadow;
            if (ctx.memory_len != 0 or ctx.memory_cap != 0 or ctx.host_ctx != null) return shadow;
            const base = @intFromPtr(ctx.stack_base);
            const top = @intFromPtr(ctx.stack_ptr);
            if (top > base or (base - top) % 32 != 0 or base - top > jit.stack_capacity * 32) return shadow;
            errdefer shadow.deinit();
            shadow.frame = try allocator.create(jit.Frame);
            shadow.exit = try runOn(0, shadow.frame.?, code, options, ctx);
            if (!options.call_scan) return shadow;
            var dispatched = Shadow{ .allocator = allocator };
            defer dispatched.deinit();
            dispatched.frame = try allocator.create(jit.Frame);
            dispatched.exit = try runOn(1, dispatched.frame.?, code, options, ctx);
            try dispatched.expectSame(&shadow.frame.?.ctx, shadow.exit);
            return shadow;
        }

        /// Runs the code engine `which` compiles for `code` on `frame`, from a copy of `ctx`.
        fn runOn(
            which: usize,
            frame: *jit.Frame,
            code: []const u8,
            options: jit.Options,
            ctx: *const jit.JitContext,
        ) !jit.ExitCode {
            // Until the copy below, `Shadow.deinit` must find no memory to free.
            frame.ctx = ctx.*;
            const native = try compiled(which, code, options);
            const height = (@intFromPtr(ctx.stack_base) - @intFromPtr(ctx.stack_ptr)) / 32;
            const buffer: [*]align(32) u256 = &frame.stack;
            frame.ctx.stack_base = buffer + jit.stack_capacity;
            frame.ctx.stack_limit = buffer;
            frame.ctx.stack_ptr = buffer + (jit.stack_capacity - height);
            @memcpy(frame.ctx.stack_ptr[0..height], ctx.stack_ptr[0..height]);
            const program = jit.llvm.programOf(native, options.replay_exceptional_halts);
            return program.run(&frame.ctx);
        }
    };
}
