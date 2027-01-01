//! Reuse break-even runner: how many calls of one contract pay for compiling it?
//!
//! Two engines from the pinned Guillotine tree, driven through `Evm.simulate`:
//!   interp : the fused interpreter (`enable_jit = false`)
//!   jit    : Tier 2 native code, compiled on the first call (`TierPolicy.eager`)
//!
//! A sample builds a new machine, warms it with an unrelated contract, then
//! times `reuse` consecutive calls of the target. The first call pays for block
//! analysis (interp) or compilation (jit); state is rolled back after every
//! call, so each call does the same work. Every call's status, gas and output
//! are compared with the expected values inside the timed region, identically
//! for both engines. The build script places this file over
//! `bench/compare/runners/guillotine/main.zig`, so the project's own
//! `bench-compare-fast-build` step links it; no engine source is changed.
const std = @import("std");
const builtin = @import("builtin");
const evm = @import("guillotine");

pub const std_options: std.Options = .{ .log_level = .err };

const reuse_counts = [_]u32{ 1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024 };
const Engine = enum { interp, jit };

fn EvmFor(comptime engine: Engine) type {
    return evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_fusion = true,
        .track_state_dump = false,
        .loop_quota = 300_000_000,
        .tracer_config = .disabled,
        .enable_jit = engine == .jit,
        .tier_policy = .eager,
    });
}

const Account = struct {
    address: []const u8,
    balance: []const u8,
    nonce: u64,
    code: []const u8,
    storage: [][]const []const u8,
};
const Block = struct {
    number: []const u8,
    timestamp: []const u8,
    coinbase: []const u8,
    basefee: []const u8,
    prevrandao: []const u8,
    gas_limit: []const u8,
    chain_id: []const u8,
};
const AccessEntry = struct { address: []const u8, storage_keys: [][]const u8 };
const Tx = struct {
    caller: []const u8,
    to: []const u8,
    value: []const u8,
    input: []const u8,
    gas_limit: []const u8,
    gas_price: []const u8,
    access_list: []AccessEntry = &.{},
};
const Workload = struct {
    name: []const u8,
    block: Block,
    accounts: []Account,
    tx: Tx,
    /// `probe` only: candidate calldata, each run in place of `tx.input`.
    inputs: [][]const u8 = &.{},
};

const Options = struct {
    command: []const u8,
    corpus: []const u8 = "",
    seed: u64 = 1,
    rounds_small: u32 = 11,
    rounds_large: u32 = 5,
    prime: bool = true,
};

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        var buf: [512]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(init.io, &buf);
        stderr.interface.print("reuse-breakeven: {s}\n", .{@errorName(err)}) catch std.process.exit(2);
        stderr.interface.flush() catch std.process.exit(2);
        std.process.exit(1);
    };
}

fn parseOptions(args: []const [:0]const u8) !Options {
    if (args.len < 2) return error.MissingCommand;
    var opts = Options{ .command = args[1] };
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--no-prime")) {
            opts.prime = false;
            continue;
        }
        if (i + 1 >= args.len) return error.MissingArgument;
        const value = args[i + 1];
        if (std.mem.eql(u8, args[i], "--corpus")) {
            opts.corpus = value;
        } else if (std.mem.eql(u8, args[i], "--seed")) {
            opts.seed = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, args[i], "--rounds-small")) {
            opts.rounds_small = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, args[i], "--rounds-large")) {
            opts.rounds_large = try std.fmt.parseInt(u32, value, 10);
        } else return error.UnknownArgument;
        i += 1;
    }
    if (opts.corpus.len == 0) return error.MissingCorpus;
    if (opts.rounds_small == 0 or opts.rounds_large == 0) return error.InvalidRounds;
    return opts;
}

fn digits(text: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, "0x")) text[2..] else text;
}

fn number(comptime T: type, text: []const u8) !T {
    const hex = digits(text);
    return if (hex.len == 0) 0 else std.fmt.parseInt(T, hex, 16);
}

fn bytes(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const hex = digits(text);
    if (hex.len % 2 != 0) return error.OddHexLength;
    const out = try allocator.alloc(u8, hex.len / 2);
    _ = try std.fmt.hexToBytes(out, hex);
    return out;
}

fn fixed(comptime n: usize, text: []const u8) ![n]u8 {
    var out: [n]u8 = undefined;
    const value = try number(@Int(.unsigned, n * 8), text);
    std.mem.writeInt(@Int(.unsigned, n * 8), &out, value, .big);
    return out;
}

const Expected = struct { success: bool, gas_left: u64, output: []const u8 };

/// One contract, its state and its call. Lives in the process arena.
const Prepared = struct {
    name: []const u8,
    database: *evm.Database,
    block: evm.BlockInfo,
    context: evm.TransactionContext,
    gas_price: u256,
    caller: evm.Primitives.Address,
    target: evm.Primitives.Address,
    value: u256,
    gas: u64,
    input: []const u8,
    inputs: [][]const u8,
    expected: Expected = .{ .success = false, .gas_left = 0, .output = &.{} },
};

/// Address of the priming contract; no corpus account uses it.
const prime_address: [20]u8 = @splat(0x9d);

/// About 24 KB of straight-line code that no corpus contract contains: compiling
/// or analysing it maps the scratch memory a long-lived machine already has.
fn primeCode(allocator: std.mem.Allocator) ![]u8 {
    const unit = [_]u8{ 0x60, 1, 0x60, 2, 0x01, 0x50, 0x5b };
    const code = try allocator.alloc(u8, unit.len * 3400 + 1);
    for (0..3400) |i| @memcpy(code[i * unit.len ..][0..unit.len], &unit);
    code[code.len - 1] = 0;
    return code;
}

fn prepare(arena: std.mem.Allocator, w: Workload, prime: []const u8) !Prepared {
    const database = try arena.create(evm.Database);
    database.* = evm.Database.init(std.heap.smp_allocator);
    for (w.accounts) |account| {
        const address = try fixed(20, account.address);
        if (std.mem.eql(u8, &address, &prime_address)) return error.PrimeAddressTaken;
        const code = try bytes(arena, account.code);
        try database.set_account(address, .{
            .balance = try number(u256, account.balance),
            .nonce = account.nonce,
            .code_hash = if (code.len > 0) try database.set_code(code) else @splat(0),
            .storage_root = @splat(0),
        });
        for (account.storage) |pair| {
            if (pair.len != 2) return error.InvalidStorageEntry;
            try database.set_storage(address, try number(u256, pair[0]), try number(u256, pair[1]));
        }
    }
    try database.set_account(prime_address, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try database.set_code(prime),
        .storage_root = @splat(0),
    });

    var block = evm.BlockInfo.init();
    block.number = try number(u64, w.block.number);
    block.timestamp = try number(u64, w.block.timestamp);
    block.coinbase = .{ .bytes = try fixed(20, w.block.coinbase) };
    block.base_fee = try number(u64, w.block.basefee);
    block.prev_randao = try fixed(32, w.block.prevrandao);
    block.gas_limit = try number(u64, w.block.gas_limit);
    block.chain_id = try number(u64, w.block.chain_id);

    const entries = try arena.alloc(evm.AccessListEntry, w.tx.access_list.len);
    for (entries, w.tx.access_list) |*entry, source| {
        const keys = try arena.alloc(u256, source.storage_keys.len);
        for (keys, source.storage_keys) |*key, text| key.* = try number(u256, text);
        entry.* = .{ .address = .{ .bytes = try fixed(20, source.address) }, .storage_keys = keys };
    }
    const inputs = try arena.alloc([]const u8, w.inputs.len);
    for (inputs, w.inputs) |*input, text| input.* = try bytes(arena, text);
    const gas = try number(u64, w.tx.gas_limit);
    return .{
        .name = w.name,
        .database = database,
        .block = block,
        .context = .{
            .gas_limit = gas,
            .coinbase = block.coinbase,
            .chain_id = @intCast(block.chain_id),
            .access_list = entries,
            .allow_gas_price_below_base_fee = true,
        },
        .gas_price = try number(u256, w.tx.gas_price),
        .caller = .{ .bytes = try fixed(20, w.tx.caller) },
        .target = .{ .bytes = try fixed(20, w.tx.to) },
        .value = try number(u256, w.tx.value),
        .gas = gas,
        .input = try bytes(arena, w.tx.input),
        .inputs = inputs,
    };
}

const Sample = struct { ns: u64, matched: bool, native: u64, interpreted: u64 };

fn Machine(comptime engine: Engine) type {
    return struct {
        const Self = @This();
        const Evm = EvmFor(engine);
        const allocator = std.heap.smp_allocator;
        evm: *Evm,

        fn create(p: *const Prepared) !Self {
            const machine = try allocator.create(Evm);
            errdefer allocator.destroy(machine);
            try machine.initInPlace(allocator, p.database, p.block, p.context, p.gas_price, p.caller);
            return .{ .evm = machine };
        }

        fn destroy(self: Self) void {
            self.evm.deinit();
            allocator.destroy(self.evm);
        }

        fn call(self: Self, p: *const Prepared, to: evm.Primitives.Address, input: []const u8) Evm.CallResult {
            return self.evm.simulate(.{ .call = .{
                .caller = p.caller,
                .to = to,
                .value = if (std.mem.eql(u8, &to.bytes, &prime_address)) 0 else p.value,
                .input = input,
                .gas = p.gas,
            } });
        }

        fn capture(p: *const Prepared, arena: std.mem.Allocator, input: []const u8) !Expected {
            const self = try create(p);
            defer self.destroy();
            var result = self.call(p, p.target, input);
            defer result.deinit(allocator);
            return .{
                .success = result.success,
                .gas_left = result.gas_left,
                .output = try arena.dupe(u8, result.output),
            };
        }

        fn sample(io: std.Io, p: *const Prepared, reuse: u32, prime: bool) !Sample {
            const self = try create(p);
            defer self.destroy();
            if (prime) {
                var primed = self.call(p, .{ .bytes = prime_address }, &.{});
                defer primed.deinit(allocator);
                if (!primed.success) return error.PrimeFailed;
            }
            const before = self.frames();
            var matched = true;
            const start = std.Io.Clock.awake.now(io);
            for (0..reuse) |_| {
                var result = self.call(p, p.target, p.input);
                matched = matched and result.success == p.expected.success and
                    result.gas_left == p.expected.gas_left and
                    std.mem.eql(u8, result.output, p.expected.output);
                result.deinit(allocator);
            }
            const ns = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
            const after = self.frames();
            return .{
                .ns = @intCast(@max(0, ns)),
                .matched = matched,
                .native = after[0] - before[0],
                .interpreted = after[1] - before[1],
            };
        }

        /// Native and interpreted frames of deployed code, from the JIT bridge.
        fn frames(self: Self) [2]u64 {
            if (comptime engine == .interp) return .{ 0, 0 };
            const stats = self.evm.jit_bridge.stats;
            return .{ stats.native_frames, stats.interpreted_frames };
        }
    };
}

/// The interp and jit samples of one cell run back to back, in an order drawn
/// per round, so slow drift hits both engines alike.
const Cell = struct { contract: u32, reuse: u32 };

fn printHex(out: *std.Io.Writer, data: []const u8) !void {
    try out.writeAll("\"0x");
    for (data) |byte| try out.print("{x:0>2}", .{byte});
    try out.writeAll("\"");
}

fn run(init: std.process.Init) !void {
    if (builtin.mode != .fast) return error.ReleaseFastRequired;
    const arena = init.arena.allocator();
    const opts = try parseOptions(try init.minimal.args.toSlice(arena));
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, opts.corpus, arena, .limited(512 * 1024 * 1024));
    const workloads = try std.json.parseFromSliceLeaky([]Workload, arena, text, .{ .ignore_unknown_fields = true });
    const prime = try primeCode(arena);
    const contracts = try arena.alloc(Prepared, workloads.len);
    for (contracts, workloads) |*p, w| p.* = try prepare(arena, w, prime);

    const buf = try arena.alloc(u8, 1 << 16);
    var stdout = std.Io.File.stdout().writer(init.io, buf);
    const out = &stdout.interface;
    if (std.mem.eql(u8, opts.command, "probe")) {
        try probe(arena, out, contracts);
    } else if (std.mem.eql(u8, opts.command, "check")) {
        try check(init.io, arena, out, contracts);
    } else if (std.mem.eql(u8, opts.command, "measure")) {
        try measure(init.io, arena, out, contracts, opts);
    } else return error.UnknownCommand;
    try out.flush();
}

/// One interpreted call per candidate input: used to pick calldata by gas only.
fn probe(arena: std.mem.Allocator, out: *std.Io.Writer, contracts: []Prepared) !void {
    for (contracts) |*p| for (p.inputs, 0..) |input, index| {
        const got = try Machine(.interp).capture(p, arena, input);
        try out.print("{{\"name\":\"{s}\",\"input\":{d},\"success\":{},\"gas\":{d},\"output_bytes\":{d}}}\n", .{
            p.name, index, got.success, p.gas - got.gas_left, got.output.len,
        });
    };
}

/// Status, gas and output of both engines, for comparison with revm, plus one
/// warm interpreted call time (corpus size cap) and the native frame counts.
fn check(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, contracts: []Prepared) !void {
    for (contracts) |*p| {
        inline for (.{ Engine.interp, Engine.jit }) |engine| {
            const got = try Machine(engine).capture(p, arena, p.input);
            p.expected = got;
            const s = try Machine(engine).sample(io, p, 32, true);
            try out.print("{{\"name\":\"{s}\",\"engine\":\"{s}\",\"success\":{},\"gas\":{d},\"stable\":{},\"native\":{d}," ++
                "\"interpreted\":{d},\"ns_per_call\":{d},\"output\":", .{
                p.name, @tagName(engine), got.success, p.gas - got.gas_left, s.matched, s.native, s.interpreted, s.ns / 32,
            });
            try printHex(out, got.output);
            try out.writeAll("}\n");
        }
    }
}

fn measure(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, contracts: []Prepared, opts: Options) !void {
    // The interpreter supplies the expected result; `check` ties it to revm.
    for (contracts) |*p| p.expected = try Machine(.interp).capture(p, arena, p.input);

    var pairs = try arena.alloc(Cell, contracts.len * reuse_counts.len);
    for (0..contracts.len) |c| for (reuse_counts, 0..) |reuse, r| {
        pairs[c * reuse_counts.len + r] = .{ .contract = @intCast(c), .reuse = reuse };
    };
    var prng = std.Random.DefaultPrng.init(opts.seed);
    const random = prng.random();
    // One unrecorded round over the cheap cells settles the CPU and allocator.
    for (0..opts.rounds_small + 1) |round| {
        random.shuffle(Cell, pairs);
        for (pairs) |pair| {
            const limit = if (pair.reuse <= 32) opts.rounds_small else opts.rounds_large;
            const jit_first = random.boolean();
            if (round > limit or (round == 0 and pair.reuse > 32)) continue;
            const p = &contracts[pair.contract];
            for (0..2) |slot| {
                const engine: Engine = if ((slot == 0) == jit_first) .jit else .interp;
                const s = switch (engine) {
                    inline else => |tag| try Machine(tag).sample(io, p, pair.reuse, opts.prime),
                };
                if (round == 0) continue;
                try out.print("{{\"c\":\"{s}\",\"e\":\"{s}\",\"n\":{d},\"r\":{d},\"ns\":{d},\"ok\":{},\"nat\":{d},\"int\":{d}}}\n", .{
                    p.name, @tagName(engine), pair.reuse, round, s.ns, s.matched, s.native, s.interpreted,
                });
            }
        }
    }
}
