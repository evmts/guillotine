//! Seeded random programs over the JIT-supported opcode subset, run in the
//! JIT, Frame and MinimalEvm for every fork in `engines.forks`.
//!
//! A program is a list of segments. Every segment after the first starts
//! with a JUMPDEST, and a segment ends by falling through or with a static
//! or dynamic JUMP/JUMPI to another segment, sometimes to an invalid target.
//! The generator keeps a lower bound of the stack height so most opcodes get
//! their operands, and deliberately omits them now and then.

const std = @import("std");
const jit = @import("jit_evm.zig").jit;
const support = @import("support.zig").Support(jit);
const engines = @import("engines.zig");

const testing = std.testing;
const Status = engines.Status;

const max_segments = 6;

const Generator = struct {
    allocator: std.mem.Allocator,
    random: std.Random,
    options: jit.Options,
    code: std.ArrayList(u8) = .empty,
    /// PUSH2 operands to patch with a segment's start pc.
    refs: std.ArrayList(Ref) = .empty,
    starts: [max_segments]u16 = @splat(0),
    /// Lower bound of the stack height at the current position.
    depth: usize = 0,
    loops: bool = false,

    const Ref = struct { at: usize, segment: usize };

    fn deinit(self: *Generator) void {
        self.code.deinit(self.allocator);
        self.refs.deinit(self.allocator);
    }

    fn byte(self: *Generator, value: u8) !void {
        try self.code.append(self.allocator, value);
    }

    fn push(self: *Generator, value: u256) !void {
        self.depth += 1;
        if (value == 0 and self.options.push0 and self.random.boolean()) return self.byte(0x5F);
        const size: u8 = if (value == 0) 1 else @intCast((256 - @as(u16, @clz(value)) + 7) / 8);
        // Sometimes wider than needed, so leading zero bytes are decoded too.
        const width: u8 = if (self.random.uintLessThan(u8, 8) == 0) 32 else size;
        try self.byte(0x5F + width);
        var index = width;
        while (index > 0) : (index -= 1) try self.byte(@truncate(value >> @intCast(@as(u16, index - 1) * 8)));
    }

    fn word(self: *Generator) u256 {
        return switch (self.random.uintLessThan(u8, 7)) {
            0 => self.random.int(u256),
            1 => self.random.uintLessThan(u256, 300),
            2 => std.math.maxInt(u256) - self.random.uintLessThan(u256, 3),
            3 => self.random.int(u256) >> self.random.int(u8),
            4 => @as(u256, 1) << self.random.int(u8),
            5 => 0,
            else => self.random.uintLessThan(u256, 64),
        };
    }

    /// A memory offset or size: small enough to pay for, with rare extremes.
    fn small(self: *Generator) u256 {
        return switch (self.random.uintLessThan(u8, 16)) {
            0 => self.random.int(u256),
            1 => @as(u256, 1) << 32,
            2 => 0,
            else => self.random.uintLessThan(u256, 700),
        };
    }

    /// Makes at least `count` operands available, except in about one case
    /// in thirty where the opcode is left to underflow.
    fn need(self: *Generator, count: usize) !void {
        if (self.random.uintLessThan(u8, 30) == 0) return;
        while (self.depth < count) try self.push(self.word());
    }

    fn operation(self: *Generator) !void {
        const pool = [_]u8{
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x10, 0x11, 0x12, 0x13, 0x14,
            0x15, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x20, 0x35, 0x36, 0x50, 0x51, 0x52,
            0x53, 0x58, 0x59, 0x5A, 0x5E, 0x5F, 0x80, 0x81, 0x84, 0x8F, 0x90, 0x92, 0x9F, 0x60, 0x60, 0x7F,
        };
        const op = pool[self.random.uintLessThan(usize, pool.len)];
        const disabled = switch (op) {
            0x1B...0x1D => !self.options.shifts,
            0x1E => !self.options.clz,
            0x5E => !self.options.mcopy,
            0x5F => !self.options.push0,
            else => false,
        };
        // An opcode the fork lacks halts the program; keep that rare.
        if (disabled and self.random.uintLessThan(u8, 40) != 0) return;
        switch (op) {
            0x60, 0x7F => return self.push(self.word()),
            0x0A => {
                // Exponents of every byte length, so the per-byte gas matters.
                try self.push(self.random.int(u256) >> self.random.int(u8));
                try self.push(self.word());
            },
            0x20 => {
                try self.push(self.small());
                try self.push(self.small());
            },
            0x51, 0x35 => try self.push(self.small()),
            0x52, 0x53 => {
                try self.need(1);
                try self.push(self.small());
            },
            0x5E => {
                try self.push(self.small());
                try self.push(self.small());
                try self.push(self.small());
            },
            0x80...0x8F => try self.need(op - 0x7F),
            0x90...0x9F => try self.need(op - 0x8E),
            0x08, 0x09 => try self.need(3),
            0x15, 0x19, 0x1E, 0x50 => try self.need(1),
            0x36, 0x58, 0x59, 0x5A, 0x5F => {},
            else => try self.need(2),
        }
        try self.byte(op);
        const effect: struct { pops: usize, pushes: usize } = switch (op) {
            0x08, 0x09 => .{ .pops = 3, .pushes = 1 },
            0x15, 0x19, 0x1E, 0x35, 0x51 => .{ .pops = 1, .pushes = 1 },
            0x36, 0x58, 0x59, 0x5A, 0x5F => .{ .pops = 0, .pushes = 1 },
            0x50 => .{ .pops = 1, .pushes = 0 },
            0x52, 0x53 => .{ .pops = 2, .pushes = 0 },
            0x5E => .{ .pops = 3, .pushes = 0 },
            0x80...0x8F => .{ .pops = 0, .pushes = 1 },
            0x90...0x9F => .{ .pops = 0, .pushes = 0 },
            else => .{ .pops = 2, .pushes = 1 },
        };
        self.depth = self.depth -| effect.pops;
        self.depth += effect.pushes;
    }

    /// PUSH2 of a segment start, patched by `finish`.
    fn pushSegment(self: *Generator, segment: usize) !void {
        try self.byte(0x61);
        try self.refs.append(self.allocator, .{ .at = self.code.items.len, .segment = segment });
        try self.code.appendSlice(self.allocator, &.{ 0, 0 });
        self.depth += 1;
    }

    /// Ends segment `index` of `count`: falls through or jumps.
    fn link(self: *Generator, index: usize, count: usize) !void {
        const random = self.random;
        var target = index + 1 + random.uintLessThan(usize, count - index);
        if (target >= count or random.uintLessThan(u8, 10) == 0) {
            target = 1 + random.uintLessThan(usize, count - 1);
            self.loops = self.loops or target <= index;
        }
        const conditional = random.boolean();
        const kind = random.uintLessThan(u8, 10);
        if (kind == 0) return;
        if (conditional) try self.push(if (random.boolean()) 0 else self.word());
        switch (kind) {
            // Static: the PUSH directly precedes the jump.
            1, 2, 3 => try self.pushSegment(target),
            // Dynamic: the destination passes through memory, so the compiler
            // cannot fold it (it folds constants through DUP, POP and ADD).
            4, 5, 6 => {
                try self.pushSegment(target);
                try self.code.appendSlice(self.allocator, &through_memory);
            },
            // Dynamic, one past a JUMPDEST: valid only if that is one too.
            7 => {
                try self.pushSegment(target);
                try self.code.appendSlice(self.allocator, &.{ 0x60, 0x01, 0x01 });
            },
            // Static and dynamic destinations outside the code.
            8 => try self.push(if (random.boolean()) 0xFFFF else random.int(u256) | (1 << 200)),
            else => {
                try self.push(@as(u256, 1) << random.intRangeAtMost(u8, 16, 255));
                try self.code.appendSlice(self.allocator, &through_memory);
            },
        }
        try self.byte(if (conditional) 0x57 else 0x56);
        self.depth = 0;
    }

    fn terminate(self: *Generator) !void {
        switch (self.random.uintLessThan(u8, 8)) {
            0 => try self.byte(0x00),
            1 => try self.byte(0xFE),
            2 => {},
            3 => {
                try self.push(self.small());
                try self.push(self.small());
                try self.byte(0xFD);
            },
            4 => {
                try self.push(self.small());
                try self.push(self.small());
                try self.byte(0xF3);
            },
            else => {
                // Store the top three items and return all of memory, so the
                // final stack and memory are part of the compared output.
                try self.need(3);
                for (0..3) |index| {
                    try self.push(0x400 + index * 32);
                    try self.byte(0x52);
                }
                try self.code.appendSlice(self.allocator, &.{ 0x59, 0x60, 0x00, 0xF3 });
            },
        }
    }

    fn program(self: *Generator) ![]const u8 {
        const count = 1 + self.random.uintLessThan(usize, max_segments);
        for (0..count) |index| {
            self.starts[index] = @intCast(self.code.items.len);
            if (index != 0) {
                try self.byte(0x5B);
                self.depth = 0;
            }
            for (0..self.random.uintLessThan(usize, 14)) |_| try self.operation();
            if (index + 1 != count) try self.link(index, count);
        }
        try self.terminate();
        // Empty code is not a program.
        if (self.code.items.len == 0) try self.byte(0x00);
        for (self.refs.items) |ref| {
            std.mem.writeInt(u16, self.code.items[ref.at..][0..2], self.starts[ref.segment], .big);
        }
        return self.code.items;
    }
};

/// `PUSH1 0 MSTORE PUSH1 0 MLOAD`: the top of the stack, read back from memory.
const through_memory = [_]u8{ 0x60, 0x00, 0x52, 0x60, 0x00, 0x51 };

const Coverage = struct {
    success: usize = 0,
    revert: usize = 0,
    halt: usize = 0,
    with_table: usize = 0,
    without_table: usize = 0,
};

fn runSeed(comptime fork: engines.Hardfork, seed: u64, programs: usize) !Coverage {
    const allocator = testing.allocator;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var calldata: [70]u8 = undefined;
    random.bytes(&calldata);
    var coverage: Coverage = .{};
    for (0..programs) |_| {
        var generator = Generator{ .allocator = allocator, .random = random, .options = engines.optionsFor(fork) };
        defer generator.deinit();
        const code = try generator.program();
        var loaded = (try support.Loaded.init(allocator, code, generator.options)) orelse return error.NotCompiled;
        defer loaded.deinit();
        if (loaded.assembly.tableLen() == 0) coverage.without_table += 1 else coverage.with_table += 1;

        // A looping program runs until its gas is gone; keep that short.
        const ample: u64 = if (generator.loops) 20_000 else 1_000_000;
        const status = try engines.expectAgreement(fork, allocator, &loaded, code, ample, &calldata);
        switch (status) {
            .success => coverage.success += 1,
            .revert => coverage.revert += 1,
            .halt => coverage.halt += 1,
        }
        // The same program starved at three random points.
        for (0..3) |_| {
            const gas = random.uintLessThan(u64, 600);
            _ = try engines.expectAgreement(fork, allocator, &loaded, code, gas, &calldata);
        }
    }
    return coverage;
}

test "differential: seeded random programs agree in the JIT, Frame and MinimalEvm" {
    var total: Coverage = .{};
    inline for (engines.forks, 0..) |fork, index| {
        const coverage = try runSeed(fork, 0x5EED_0000 + index, 220);
        try testing.expect(coverage.success >= 20);
        try testing.expect(coverage.halt >= 20);
        if (comptime fork.isAtLeast(.BYZANTIUM)) try testing.expect(coverage.revert >= 3);
        inline for (@typeInfo(Coverage).@"struct".field_names) |name| {
            @field(total, name) += @field(coverage, name);
        }
    }
    // Both code shapes are exercised: with and without a runtime jump table.
    try testing.expect(total.with_table >= 200);
    try testing.expect(total.without_table >= 200);
}

test "differential: a second seed family, straight-line programs only" {
    const allocator = testing.allocator;
    inline for (.{ engines.Hardfork.TANGERINE_WHISTLE, engines.Hardfork.SPURIOUS_DRAGON, engines.Hardfork.OSAKA }) |fork| {
        var prng = std.Random.DefaultPrng.init(0xA11CE + @as(u64, @backingInt(fork)));
        const random = prng.random();
        var successes: usize = 0;
        for (0..150) |_| {
            var generator = Generator{ .allocator = allocator, .random = random, .options = engines.optionsFor(fork) };
            defer generator.deinit();
            for (0..10 + random.uintLessThan(usize, 60)) |_| try generator.operation();
            try generator.terminate();
            if (generator.code.items.len == 0) try generator.byte(0x00);
            const code = generator.code.items;
            var loaded = (try support.Loaded.init(allocator, code, generator.options)) orelse return error.NotCompiled;
            defer loaded.deinit();
            try testing.expectEqual(@as(usize, 0), loaded.assembly.tableLen());
            const status = try engines.expectAgreement(fork, allocator, &loaded, code, 2_000_000, &.{ 1, 2, 3 });
            successes += @intFromBool(status == .success);
            const gas = random.uintLessThan(u64, 2000);
            _ = try engines.expectAgreement(fork, allocator, &loaded, code, gas, &.{ 1, 2, 3 });
        }
        try testing.expect(successes >= 30);
    }
}

/// Maps arbitrary bytes onto the subset (undefined opcodes become JUMPDEST),
/// so every string is eligible and control flow is unstructured:
/// jumps land in PUSH data, on truncated PUSHes and past the end, and
/// JUMPDEST bytes appear inside immediates.
fn mapBytes(random: std.Random, options: jit.Options, code: []u8) void {
    const pool = [_]u8{
        0x00, 0x01, 0x02, 0x03, 0x04, 0x06, 0x0A, 0x10, 0x14, 0x15, 0x16, 0x19, 0x1B, 0x1E, 0x20, 0x35,
        0x36, 0x50, 0x51, 0x52, 0x53, 0x56, 0x56, 0x57, 0x57, 0x58, 0x59, 0x5A, 0x5B, 0x5B, 0x5B, 0x5B,
        0x5E, 0x5F, 0x60, 0x60, 0x60, 0x60, 0x61, 0x62, 0x7F, 0x80, 0x80, 0x81, 0x90, 0x91, 0xF3, 0xFD,
        0xFE, 0x60, 0x60, 0x80,
    };
    for (code) |*byte| {
        // Small values make PUSH1 operands plausible jump targets and offsets.
        byte.* = if (random.boolean()) pool[random.uintLessThan(usize, pool.len)] else random.uintLessThan(u8, 48);
        const mapped = switch (byte.*) {
            0x0C...0x0F, 0x1F, 0x21...0x2F => 0x5B,
            else => byte.*,
        };
        byte.* = if (mapped == 0x5F and !options.push0) 0x60 else mapped;
    }
}

test "differential: arbitrary byte strings mapped onto the subset" {
    const allocator = testing.allocator;
    var with_table: usize = 0;
    inline for (engines.forks, 0..) |fork, index| {
        var prng = std.Random.DefaultPrng.init(0xB17E_0000 + index);
        const random = prng.random();
        const options = engines.optionsFor(fork);
        for (0..400) |_| {
            var buffer: [48]u8 = undefined;
            const code = buffer[0 .. 1 + random.uintLessThan(usize, buffer.len)];
            mapBytes(random, options, code);
            var loaded = (try support.Loaded.init(allocator, code, options)) orelse return error.NotCompiled;
            defer loaded.deinit();
            with_table += @intFromBool(loaded.assembly.tableLen() != 0);
            const gas = random.uintLessThan(u64, 3000);
            _ = try engines.expectAgreement(fork, allocator, &loaded, code, gas, &.{ 0xAA, 0xBB, 0xCC });
        }
    }
    try testing.expect(with_table >= 20);
}
