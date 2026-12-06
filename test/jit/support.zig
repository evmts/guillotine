//! Shared harness for the JIT execution tests.
//!
//! `runJit` assembles a program and executes its machine code in the AArch64
//! simulator, on every host. On hosts where native code can run it also maps
//! and runs the code natively and requires the same result, so the simulator
//! and the CPU check each other.
//!
//! `reference` is a plain per-instruction interpreter with its own gas, stack
//! and fork tables. It shares the runtime helpers with the JIT; the engine
//! differential test compares against implementations that share nothing.
//!
//! The harness is generic over the JIT namespace: the execution tests pass
//! the standalone `jit` module, and the differential tests pass the same
//! sources as they are compiled into the `evm` module (`jit_evm.zig`). A
//! source file belongs to one module per compilation, so a test binary that
//! links the EVM must reach the JIT through it.

const std = @import("std");
const sim = @import("a64_sim.zig");

const testing = std.testing;

pub fn Support(comptime jit: type) type {
    return struct {
        pub const ExitCode = jit.ExitCode;
        pub const JitContext = jit.JitContext;
        pub const Frame = jit.Frame;
        pub const Options = jit.Options;
        pub const stack_capacity = jit.stack_capacity;
        pub const default_helpers = jit.default_helpers;

        /// Simulator steps allowed per run; far above any test program.
        const step_limit = 1 << 34;

        /// Machine code loaded at a page boundary for the simulator.
        pub const Loaded = struct {
            allocator: std.mem.Allocator,
            assembly: jit.Assembly,
            page: []align(4096) u32,
            /// The program and its options, for the Tier 3 cross-check.
            code: []const u8,
            options: Options,

            const tier3 = @import("tier3_check.zig").Check(jit);

            /// Returns null when the code is ineligible. `code` must outlive the result.
            pub fn init(allocator: std.mem.Allocator, code: []const u8, options: Options) !?Loaded {
                var assembly = (try jit.assemble(allocator, code, options)) orelse return null;
                errdefer assembly.deinit(allocator);
                const page = try allocator.alignedAlloc(u32, .fromByteUnits(4096), assembly.words.len);
                @memcpy(page, assembly.words);
                return .{ .allocator = allocator, .assembly = assembly, .page = page, .code = code, .options = options };
            }

            pub fn deinit(self: *Loaded) void {
                self.allocator.free(self.page);
                self.assembly.deinit(self.allocator);
            }

            pub fn enter(self: *const Loaded, ctx: *JitContext) sim.Error!u32 {
                return @truncate(try sim.call(self.page, @intFromPtr(ctx), step_limit, null));
            }

            /// Runs the code in the simulator under the same guard as
            /// `Program.run` and, in an LLVM build, as Tier 3 code on a
            /// shadow frame; the two must agree.
            pub fn run(self: *const Loaded, ctx: *JitContext) !ExitCode {
                var shadow = try tier3.start(self.allocator, self.code, self.options, ctx);
                defer shadow.deinit();
                const exit = try self.assembly.guard().run(ctx, self);
                try shadow.expectSame(ctx, exit);
                return exit;
            }
        };

        pub const reference = struct {
            const Shape = struct { pops: u8, pushes: u8, gas: u32 };

            fn shape(op: u8) ?Shape {
                return switch (op) {
                    0x00 => .{ .pops = 0, .pushes = 0, .gas = 0 },
                    0x01, 0x03 => .{ .pops = 2, .pushes = 1, .gas = 3 },
                    0x02, 0x04, 0x05, 0x06, 0x07, 0x0B => .{ .pops = 2, .pushes = 1, .gas = 5 },
                    0x08, 0x09 => .{ .pops = 3, .pushes = 1, .gas = 8 },
                    0x0A => .{ .pops = 2, .pushes = 1, .gas = 10 },
                    0x10...0x14, 0x16...0x18, 0x1A...0x1D => .{ .pops = 2, .pushes = 1, .gas = 3 },
                    0x15, 0x19 => .{ .pops = 1, .pushes = 1, .gas = 3 },
                    0x1E => .{ .pops = 1, .pushes = 1, .gas = 5 },
                    0x20 => .{ .pops = 2, .pushes = 1, .gas = 30 },
                    0x35 => .{ .pops = 1, .pushes = 1, .gas = 3 },
                    0x36, 0x58, 0x59, 0x5A, 0x5F => .{ .pops = 0, .pushes = 1, .gas = 2 },
                    0x50 => .{ .pops = 1, .pushes = 0, .gas = 2 },
                    0x51 => .{ .pops = 1, .pushes = 1, .gas = 3 },
                    0x52, 0x53 => .{ .pops = 2, .pushes = 0, .gas = 3 },
                    0x56 => .{ .pops = 1, .pushes = 0, .gas = 8 },
                    0x57 => .{ .pops = 2, .pushes = 0, .gas = 10 },
                    0x5B => .{ .pops = 0, .pushes = 0, .gas = 1 },
                    0x5E => .{ .pops = 3, .pushes = 0, .gas = 3 },
                    0x60...0x7F => .{ .pops = 0, .pushes = 1, .gas = 3 },
                    0x80...0x8F => .{ .pops = op - 0x7F, .pushes = op - 0x7E, .gas = 3 },
                    0x90...0x9F => .{ .pops = op - 0x8E, .pushes = op - 0x8E, .gas = 3 },
                    0xF3, 0xFD => .{ .pops = 2, .pushes = 0, .gas = 0 },
                    0xFE => .{ .pops = 0, .pushes = 0, .gas = 0 },
                    else => null,
                };
            }

            fn halt(ctx: *JitContext, code: ExitCode) ExitCode {
                ctx.gas_remaining = 0;
                ctx.exit_code = @backingInt(code);
                return code;
            }

            fn pop(ctx: *JitContext) u256 {
                const v = ctx.stack_ptr[0];
                ctx.stack_ptr += 1;
                return v;
            }

            fn push(ctx: *JitContext, v: u256) void {
                ctx.stack_ptr -= 1;
                ctx.stack_ptr[0] = v;
            }

            fn enabled(op: u8, options: Options) bool {
                return switch (op) {
                    0x1B...0x1D => options.shifts,
                    0x1E => options.clz,
                    0x5E => options.mcopy,
                    0x5F => options.push0,
                    0xFD => options.revert,
                    else => true,
                };
            }

            pub fn run(allocator: std.mem.Allocator, frame: *Frame, code: []const u8, options: Options) !ExitCode {
                const ctx = &frame.ctx;
                const dests = try allocator.alloc(bool, code.len);
                defer allocator.free(dests);
                @memset(dests, false);
                var scan: usize = 0;
                while (scan < code.len) {
                    const op = code[scan];
                    if (op == 0x5B) dests[scan] = true;
                    scan += 1 + (if (op >= 0x60 and op <= 0x7F) @as(usize, op - 0x5F) else 0);
                }

                var pc: usize = 0;
                while (pc < code.len) {
                    const op = code[pc];
                    const s = shape(op) orelse return error.UnsupportedInReference;
                    const depth = (@intFromPtr(ctx.stack_base) - @intFromPtr(ctx.stack_ptr)) / 32;
                    if (op == 0xFE or !enabled(op, options)) return halt(ctx, .invalid_opcode);
                    if (depth < s.pops) return halt(ctx, .stack_underflow);
                    if (depth - s.pops + s.pushes > stack_capacity) return halt(ctx, .stack_overflow);
                    if (ctx.gas_remaining < s.gas) return halt(ctx, .out_of_gas);
                    ctx.gas_remaining -= s.gas;
                    var next = pc + 1;
                    const h = ctx.helpers;
                    switch (op) {
                        0x00 => return .stop,
                        0x01 => push(ctx, pop(ctx) +% pop(ctx)),
                        0x02 => push(ctx, pop(ctx) *% pop(ctx)),
                        0x03 => {
                            const a = pop(ctx);
                            push(ctx, a -% pop(ctx));
                        },
                        0x04...0x07, 0x0B, 0x1A...0x1D => {
                            const f = switch (op) {
                                0x04 => h.div,
                                0x05 => h.sdiv,
                                0x06 => h.mod,
                                0x07 => h.smod,
                                0x0B => h.signextend,
                                0x1A => h.byte,
                                0x1B => h.shl,
                                0x1C => h.shr,
                                else => h.sar,
                            };
                            const a = pop(ctx);
                            const b = pop(ctx);
                            var out: u256 = 0;
                            f(&a, &b, &out);
                            push(ctx, out);
                        },
                        0x08, 0x09 => {
                            const a = pop(ctx);
                            const b = pop(ctx);
                            const n = pop(ctx);
                            var out: u256 = 0;
                            (if (op == 0x08) h.addmod else h.mulmod)(&a, &b, &n, &out);
                            push(ctx, out);
                        },
                        0x10 => push(ctx, @intFromBool(pop(ctx) < pop(ctx))),
                        0x11 => push(ctx, @intFromBool(pop(ctx) > pop(ctx))),
                        0x12 => push(ctx, @intFromBool(@as(i256, @bitCast(pop(ctx))) < @as(i256, @bitCast(pop(ctx))))),
                        0x13 => push(ctx, @intFromBool(@as(i256, @bitCast(pop(ctx))) > @as(i256, @bitCast(pop(ctx))))),
                        0x14 => push(ctx, @intFromBool(pop(ctx) == pop(ctx))),
                        0x15 => push(ctx, @intFromBool(pop(ctx) == 0)),
                        0x16 => push(ctx, pop(ctx) & pop(ctx)),
                        0x17 => push(ctx, pop(ctx) | pop(ctx)),
                        0x18 => push(ctx, pop(ctx) ^ pop(ctx)),
                        0x19 => push(ctx, ~pop(ctx)),
                        0x1E => {
                            const a = pop(ctx);
                            var out: u256 = 0;
                            h.clz(&a, &out);
                            push(ctx, out);
                        },
                        0x0A => {
                            const rc = h.exp(ctx, options.exp_byte_gas);
                            if (rc != 0) return halt(ctx, @fromBackingInt(@intCast(rc)));
                        },
                        0x20, 0x51, 0x52, 0x53, 0x5E => {
                            const f = switch (op) {
                                0x20 => h.keccak256 orelse return error.UnsupportedInReference,
                                0x51 => h.mload,
                                0x52 => h.mstore,
                                0x53 => h.mstore8,
                                else => h.mcopy,
                            };
                            const rc = f(ctx);
                            if (rc != 0) return halt(ctx, @fromBackingInt(@intCast(rc)));
                        },
                        0x35 => h.calldataload(ctx),
                        0x36 => push(ctx, ctx.calldata_len),
                        0x50 => _ = pop(ctx),
                        0x56, 0x57 => {
                            const dest = pop(ctx);
                            const cond: u256 = if (op == 0x57) pop(ctx) else 1;
                            if (cond != 0) {
                                if (dest >= code.len or !dests[@intCast(dest)]) return halt(ctx, .invalid_jump);
                                next = @intCast(dest);
                            }
                        },
                        0x58 => push(ctx, pc),
                        0x59 => push(ctx, ctx.memory_len),
                        0x5A => push(ctx, @intCast(ctx.gas_remaining)),
                        0x5B => {},
                        0x5F => push(ctx, 0),
                        0x60...0x7F => {
                            const n: usize = op - 0x5F;
                            var v: u256 = 0;
                            for (0..n) |k| v = (v << 8) | (if (pc + 1 + k < code.len) code[pc + 1 + k] else 0);
                            push(ctx, v);
                            next = pc + 1 + n;
                        },
                        0x80...0x8F => push(ctx, ctx.stack_ptr[op - 0x80]),
                        0x90...0x9F => {
                            const n = op - 0x8F;
                            std.mem.swap(u256, &ctx.stack_ptr[0], &ctx.stack_ptr[n]);
                        },
                        0xF3, 0xFD => {
                            const rc = h.ret(ctx, @intFromBool(op == 0xFD));
                            if (rc != 0) return halt(ctx, @fromBackingInt(@intCast(rc)));
                            return if (op == 0xF3) .return_ok else .revert;
                        },
                        else => return error.UnsupportedInReference,
                    }
                    pc = next;
                }
                return .stop;
            }
        };

        pub const Outcome = struct {
            code: ExitCode,
            gas: i64,
            stack: []u256,
            memory: []u8,
            output: []u8,

            pub fn deinit(self: *Outcome, allocator: std.mem.Allocator) void {
                allocator.free(self.stack);
                allocator.free(self.memory);
                allocator.free(self.output);
            }

            pub fn capture(allocator: std.mem.Allocator, frame: *const Frame, code: ExitCode) !Outcome {
                return .{
                    .code = code,
                    .gas = frame.ctx.gas_remaining,
                    .stack = try allocator.dupe(u256, frame.stackItems()),
                    .memory = try allocator.dupe(u8, frame.memory()),
                    .output = try allocator.dupe(u8, frame.output()),
                };
            }
        };

        /// Assembles `code`, runs it in the simulator, and where native code can
        /// run, runs it natively too and requires the same outcome.
        pub fn runJit(allocator: std.mem.Allocator, code: []const u8, gas: i64, calldata: []const u8, options: Options) !Outcome {
            var loaded = (try Loaded.init(allocator, code, options)) orelse return error.NotCompiled;
            defer loaded.deinit();
            const frame = try allocator.create(Frame);
            defer allocator.destroy(frame);
            frame.init(gas, calldata, &default_helpers);
            defer frame.deinit();
            const exit = try loaded.run(&frame.ctx);
            try testing.expectEqual(@backingInt(exit), frame.ctx.exit_code);
            var simulated = try Outcome.capture(allocator, frame, exit);
            errdefer simulated.deinit(allocator);
            if (comptime !jit.compiler.native_supported) return simulated;

            var program = (try jit.compile(allocator, code, options)) orelse return error.NotCompiled;
            defer program.deinit();
            const native_frame = try allocator.create(Frame);
            defer allocator.destroy(native_frame);
            native_frame.init(gas, calldata, &default_helpers);
            defer native_frame.deinit();
            var native = try Outcome.capture(allocator, native_frame, try program.run(&native_frame.ctx));
            defer native.deinit(allocator);
            // On exceptional halts, the JIT contract guarantees gas == 0 and
            // restored entry stack_ptr, while scratch memory contents may differ
            // between backends (e.g. AArch64 simulated vs x86_64 native).
            try testing.expectEqual(native.code.isExceptional(), simulated.code.isExceptional());
            try testing.expectEqual(native.gas, simulated.gas);
            if (simulated.code.isExceptional()) {
                try testing.expectEqual(@as(i64, 0), native.gas);
                return simulated;
            }
            try testing.expectEqual(native.code, simulated.code);
            try testing.expectEqualSlices(u256, native.stack, simulated.stack);
            try testing.expectEqualSlices(u8, native.memory, simulated.memory);
            try testing.expectEqualSlices(u8, native.output, simulated.output);
            return simulated;
        }

        pub fn runReference(
            allocator: std.mem.Allocator,
            code: []const u8,
            gas: i64,
            calldata: []const u8,
            options: Options,
        ) !Outcome {
            const frame = try allocator.create(Frame);
            defer allocator.destroy(frame);
            frame.init(gas, calldata, &default_helpers);
            defer frame.deinit();
            const exit = try reference.run(allocator, frame, code, options);
            return Outcome.capture(allocator, frame, exit);
        }

        /// Runs both engines and requires identical results. Exceptional halts must
        /// agree in class (both exceptional, all gas consumed); the specific reason
        /// may differ because the JIT checks stack bounds per block.
        pub fn expectSame(
            allocator: std.mem.Allocator,
            code: []const u8,
            gas: i64,
            calldata: []const u8,
            options: Options,
        ) !Outcome {
            var compiled = try runJit(allocator, code, gas, calldata, options);
            errdefer compiled.deinit(allocator);
            var ref = try runReference(allocator, code, gas, calldata, options);
            defer ref.deinit(allocator);
            try testing.expectEqual(ref.code.isExceptional(), compiled.code.isExceptional());
            try testing.expectEqual(ref.gas, compiled.gas);
            if (ref.code.isExceptional()) {
                try testing.expectEqual(@as(i64, 0), compiled.gas);
                return compiled;
            }
            try testing.expectEqual(ref.code, compiled.code);
            try testing.expectEqualSlices(u256, ref.stack, compiled.stack);
            try testing.expectEqualSlices(u8, ref.memory, compiled.memory);
            try testing.expectEqualSlices(u8, ref.output, compiled.output);
            return compiled;
        }

        /// Tiny assembler with labels for test programs.
        pub const Asm = struct {
            allocator: std.mem.Allocator,
            bytes: std.ArrayList(u8) = .empty,
            labels: [16]?u16 = @as([16]?u16, @splat(null)),
            refs: std.ArrayList(struct { at: usize, label: u8 }) = .empty,

            pub fn deinit(self: *Asm) void {
                self.bytes.deinit(self.allocator);
                self.refs.deinit(self.allocator);
            }

            pub fn op(self: *Asm, ops: []const u8) !void {
                try self.bytes.appendSlice(self.allocator, ops);
            }

            pub fn push(self: *Asm, value: u256) !void {
                const n: u8 = if (value == 0) 1 else @intCast((256 - @as(u16, @clz(value)) + 7) / 8);
                try self.bytes.append(self.allocator, 0x5F + n);
                var k = n;
                while (k > 0) : (k -= 1) try self.bytes.append(self.allocator, @truncate(value >> @intCast((k - 1) * 8)));
            }

            /// PUSH2 <label>
            pub fn pushLabel(self: *Asm, label: u8) !void {
                try self.bytes.append(self.allocator, 0x61);
                try self.refs.append(self.allocator, .{ .at = self.bytes.items.len, .label = label });
                try self.bytes.appendSlice(self.allocator, &.{ 0, 0 });
            }

            /// JUMPDEST bound to `label`.
            pub fn mark(self: *Asm, label: u8) !void {
                self.labels[label] = @intCast(self.bytes.items.len);
                try self.bytes.append(self.allocator, 0x5B);
            }

            pub fn finish(self: *Asm) ![]const u8 {
                for (self.refs.items) |r| {
                    const target = self.labels[r.label] orelse return error.UnboundLabel;
                    std.mem.writeInt(u16, self.bytes.items[r.at..][0..2], target, .big);
                }
                return self.bytes.items;
            }
        };

        pub fn push32(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u256) !void {
            try buf.append(allocator, 0x7F);
            var raw: [32]u8 = undefined;
            std.mem.writeInt(u256, &raw, value, .big);
            try buf.appendSlice(allocator, &raw);
        }

        /// Runs `PUSH32 c? PUSH32 b? PUSH32 a OP STOP` through the JIT and returns
        /// the single resulting stack item, also checking it against the reference.
        pub fn evalOp(op: u8, args: []const u256, options: Options) !u256 {
            const allocator = testing.allocator;
            var code: std.ArrayList(u8) = .empty;
            defer code.deinit(allocator);
            var k = args.len;
            while (k > 0) : (k -= 1) try push32(&code, allocator, args[k - 1]);
            try code.appendSlice(allocator, &.{ op, 0x00 });
            var out = try expectSame(allocator, code.items, 1_000_000, &.{}, options);
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.stop, out.code);
            try testing.expectEqual(@as(usize, 1), out.stack.len);
            return out.stack[0];
        }

        pub const min_i256: u256 = 1 << 255;
        pub const max_u256: u256 = std.math.maxInt(u256);

        pub fn neg(x: u256) u256 {
            return 0 -% x;
        }
    };
}
