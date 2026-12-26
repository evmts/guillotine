//! Cost of single opcodes in the real execution kernel. perf/opbench.py writes the programs.
//!
//!   python3 tools/gpu-evm/perf/opbench.py > programs.txt
//!   dev.sh run perf/opbench.zig shaders/exec_interp.metal -- programs.txt [lib=FILE] [lanes=N] [txs=N] [only=TEXT]
//!
//! A line of the program file: NAME COPIES HEX. Every transaction runs the program once. The cost of
//! a copy is the time of the whole batch minus the time of the first program, per copy and
//! transaction, for the whole GPU. A core cycle count assumes 20 cores at 1.578 GHz.
const std = @import("std");
const gpu = @import("gpu");
const execlib = @import("execlib.zig");
const Clock = @import("clock.zig").Clock;
const types = gpu.types;

const Options = struct {
    programs: []const u8 = "",
    lib: []const u8 = "",
    only: []const u8 = "",
    lanes: u32 = 10240,
    txs: u32 = 32768,
    reps: u32 = 5,
};

fn parse(args: []const [:0]const u8) !Options {
    var o: Options = .{};
    if (args.len == 0) return error.BadArgument;
    o.programs = args[0];
    for (args[1..]) |arg| {
        const eq = std.mem.findScalar(u8, arg, '=') orelse return error.BadArgument;
        const text = arg[eq + 1 ..];
        const name = arg[0..eq];
        if (std.mem.eql(u8, name, "lib")) o.lib = text //
        else if (std.mem.eql(u8, name, "only")) o.only = text //
        else if (std.mem.eql(u8, name, "lanes")) o.lanes = try std.fmt.parseInt(u32, text, 10) //
        else if (std.mem.eql(u8, name, "txs")) o.txs = try std.fmt.parseInt(u32, text, 10) //
        else if (std.mem.eql(u8, name, "reps")) o.reps = try std.fmt.parseInt(u32, text, 10) //
        else return error.BadArgument;
    }
    return o;
}

const Program = struct { name: []const u8, copies: f64, code: []const u8 };

fn load(a: std.mem.Allocator, text: []const u8, only: []const u8) ![]Program {
    var out: std.ArrayList(Program) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const name = words.next() orelse continue;
        const copies = try std.fmt.parseFloat(f64, words.next() orelse return error.BadProgram);
        const hex = words.next() orelse return error.BadProgram;
        if (out.items.len != 0 and std.mem.find(u8, name, only) == null) continue;
        const code = try std.fmt.hexToBytes(try a.alloc(u8, hex.len / 2), hex);
        try out.append(a, .{ .name = name, .copies = copies, .code = code });
    }
    return out.items;
}

/// Address `n` of a family of accounts.
fn address(family: u8, n: u32) types.Address {
    var out: types.Address = @splat(family);
    std.mem.writeInt(u32, out[16..20], n, .big);
    return out;
}

/// Senders, the programs, a contract that stops at once (0x5757..), and an account without code.
fn world(a: std.mem.Allocator, senders: u32, programs: []const Program) ![]types.Account {
    const out = try a.alloc(types.Account, senders + programs.len + 2);
    for (out[0..senders], 0..) |*account, i| {
        account.* = .{ .address = address(0x11, @intCast(i)), .balance = 1 << 80 };
    }
    const slots = try a.alloc(types.Slot, 64);
    for (slots, 0..) |*slot, i| slot.* = .{ .key = i, .value = i + 1 };
    for (out[senders..][0..programs.len], programs, 0..) |*account, program, i| {
        const at = address(0x22, @intCast(i));
        account.* = .{ .address = at, .nonce = 1, .balance = 1 << 80, .code = program.code, .storage = slots };
    }
    out[out.len - 2] = .{ .address = @splat(0x57), .nonce = 1, .code = &.{0x00} };
    out[out.len - 1] = .{ .address = @splat(0x58), .balance = 1 };
    return out;
}

const Runner = struct {
    gpa: std.mem.Allocator,
    dev: *gpu.device.Device,
    clock: *Clock,
    lib: gpu.device.Library,
    exec: gpu.device.Pipeline,
    state: *const gpu.state.State,
    o: Options,

    /// Runs program `n` once in every transaction.
    fn time(self: *Runner, n: usize) !struct { ns: f64, clock: f64, status: u32, steps: u64 } {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const txs = try a.alloc(types.Transaction, self.o.txs);
        const order = try a.alloc(u32, self.o.txs);
        var data: [256]u8 = undefined;
        for (&data, 0..) |*b, i| b.* = @intCast(i);
        const to = address(0x22, @intCast(n));
        for (txs, order, 0..) |*tx, *at, i| {
            tx.* = .{ .from = address(0x11, @intCast(i)), .to = to, .gas_limit = 8_000_000, .data = &data };
            at.* = @intCast(i);
        }
        const encoded = try execlib.encode(a, txs);
        var bench: execlib.Bench = try .init(self.gpa, self.dev, .{
            .clock = self.clock,
            .lib = self.lib,
            .exec = self.exec,
            .state = self.state,
            .block = .{},
            .encoded = &encoded,
            .order = order,
            .lanes = self.o.lanes,
            .caps = .{ .logs = 1024, .journal = 512 },
        });
        defer bench.deinit();
        const pass = try bench.best(self.o.lanes, self.o.reps);
        const first = bench.results()[0];
        return .{ .ns = @floatFromInt(pass.ns), .clock = @floatFromInt(pass.clock), .status = first.status, .steps = first.steps };
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const o = try parse(args[1..]);
    var dev = try gpu.device.Device.init(init.gpa);
    defer dev.deinit();
    const cwd = std.Io.Dir.cwd();
    const metallib = if (o.lib.len == 0) @embedFile("metallib") else //
        try cwd.readFileAlloc(init.io, o.lib, a, .unlimited);
    var lib = try dev.library(metallib);
    defer lib.deinit();
    var exec = dev.pipeline(lib, "exec", &.{ 2, 0 }) catch |err| {
        std.log.err("{s}", .{dev.diagnostics()});
        return err;
    };
    defer exec.deinit();
    const programs = try load(a, try cwd.readFileAlloc(init.io, o.programs, a, .unlimited), o.only);
    var state = try gpu.state.State.init(init.gpa, dev, .{ .accounts = o.txs * 2, .slots = 1 << 16 });
    defer state.deinit();
    try state.load(try world(a, o.txs, programs));
    var clock: Clock = try .init(&dev);
    defer clock.deinit();
    var runner: Runner = .{
        .gpa = init.gpa,
        .dev = &dev,
        .clock = &clock,
        .lib = lib,
        .exec = exec,
        .state = &state,
        .o = o,
    };
    try report(init.io, &runner, programs);
}

/// The first program is the baseline: its time is subtracted from the others.
fn report(io: std.Io, runner: *Runner, programs: []const Program) !void {
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writer(io, &buffer);
    const out = &file.interface;
    const txs: f64 = @floatFromInt(runner.o.txs);
    var empty: f64 = 0;
    for (programs, 0..) |program, i| {
        const r = try runner.time(i);
        if (i == 0) empty = r.ns;
        const extra = (r.ns - if (i == 0) 0 else empty) / txs;
        const cost = extra / program.copies;
        const slow = if (r.clock > Clock.full_ns * 1.06) " SLOW CLOCK" else "";
        try out.print("{s:<26} {d:>8.3} ms, per copy {d:>9.4} ns, {d:>8.1} core cycles for 32 lanes, ", .{
            program.name, r.ns / 1e6, cost, cost * 32.0 * 20.0 * 1.578,
        });
        try out.print("{d} steps, status {d}{s}\n", .{ r.steps, r.status, slow });
        try out.flush();
    }
}
