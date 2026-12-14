//! `chains`, `disasm` and `bench`: the chain registry, a bytecode disassembler
//! and an in-process execution microbenchmark.
const std = @import("std");
const builtin = @import("builtin");
const evm = @import("evm");
const exec = @import("exec.zig");
const framework = @import("framework.zig");
const value = @import("value.zig");

const Value = value.Value;
const Context = framework.Context;

fn feeSink(arena: std.mem.Allocator, spec: *const exec.ChainSpec) !Value {
    return switch (spec.base_fee_sink) {
        .burn => value.str("burn"),
        .sponsored_zero => value.str("sponsored_zero"),
        .collector => |address| value.str(try std.fmt.allocPrint(arena, "collector:{s}", .{
            (try value.hex(arena, &address.bytes)).string,
        })),
    };
}

fn chainRow(arena: std.mem.Allocator, spec: *const exec.ChainSpec) !Value {
    var row = value.object();
    try value.put(arena, &row, "name", value.str(spec.name));
    try value.put(arena, &row, "chain_id", try value.int(arena, spec.chain_id));
    try value.put(arena, &row, "family", value.str(@tagName(spec.family)));
    try value.put(arena, &row, "hardfork", value.str(@tagName(spec.hardfork)));
    try value.put(arena, &row, "block_gas_limit", try value.int(arena, spec.block_gas_limit));
    try value.put(arena, &row, "max_code_size", try value.int(arena, spec.max_bytecode_size));
    try value.put(arena, &row, "fee_sink", try feeSink(arena, spec));
    return row;
}

fn chainDetail(arena: std.mem.Allocator, spec: *const exec.ChainSpec) !Value {
    var out = try chainRow(arena, spec);
    try value.put(arena, &out, "native_symbol", value.str(spec.native_symbol));
    try value.put(arena, &out, "max_initcode_size", try value.int(arena, spec.max_initcode_size));
    try value.put(
        arena,
        &out,
        "tx_gas_limit_cap",
        if (spec.tx_gas_limit_cap) |cap| try value.int(arena, cap) else .null,
    );
    try value.put(arena, &out, "block_time_ms", try value.int(arena, spec.block_time_ms));
    try value.put(arena, &out, "gas_accounting", value.str(@tagName(spec.gas_accounting)));
    try value.put(arena, &out, "refunds_disabled", value.boolean(spec.disable_refunds));
    try value.put(arena, &out, "cold_account_access_cost", try value.int(arena, spec.cold_account_access_cost));
    try value.put(arena, &out, "cold_sload_cost", try value.int(arena, spec.cold_sload_cost));
    try value.put(arena, &out, "chain_precompiles", try value.int(arena, spec.precompile_entries.len));
    try value.put(arena, &out, "disabled_precompiles", try value.int(arena, spec.disabled_precompiles.len));
    var cli_fork = false;
    for (exec.forks) |fork| cli_fork = cli_fork or fork == spec.hardfork;
    try value.put(arena, &out, "cli_executable", value.boolean(cli_fork));
    return out;
}

/// `guillotine chains [chain]`.
pub fn chains(ctx: *Context) anyerror!Value {
    const arena = ctx.arena;
    if (ctx.str("chain")) |text| {
        const spec = exec.findChain(text) orelse
            return ctx.fail("UNKNOWN_CHAIN", "unknown chain '{s}'; run 'guillotine chains'", .{text});
        return chainDetail(arena, spec);
    }
    const all = ctx.flag("testnets");
    var rows = value.array(arena);
    var mainnets: u64 = 0;
    for (exec.chains()) |*spec| {
        const testnet = isTestnet(spec.name);
        if (!testnet) mainnets += 1;
        if (testnet and !all) continue;
        try value.push(&rows, try chainRow(arena, spec));
    }
    var out = value.object();
    try value.put(arena, &out, "count", try value.int(arena, rows.array.items.len));
    try value.put(arena, &out, "mainnets", try value.int(arena, mainnets));
    try value.put(arena, &out, "testnets", try value.int(arena, exec.chains().len - mainnets));
    try value.put(arena, &out, "chains", rows);
    return out;
}

/// True for the registry's test networks, which are named after their mainnet
/// (`polygon-amoy`, `op-sepolia`, `avalanche-fuji`).
fn isTestnet(name: []const u8) bool {
    const suffixes = [_][]const u8{ "-testnet", "-sepolia", "-amoy", "-fuji", "-chapel", "-chiado", "-moderato" };
    for (suffixes) |suffix| if (std.mem.endsWith(u8, name, suffix)) return true;
    return false;
}

fn opcodeName(arena: std.mem.Allocator, byte: u8) ![]const u8 {
    if (std.enums.fromInt(evm.Opcode, byte)) |opcode| return @tagName(opcode);
    return std.fmt.allocPrint(arena, "UNKNOWN_0x{x:0>2}", .{byte});
}

/// True for instructions after which execution never falls through.
fn endsBlock(byte: u8) bool {
    return switch (byte) {
        0x00, 0x56, 0x57, 0xf3, 0xfd, 0xfe, 0xff => true,
        else => false,
    };
}

const Disassembly = struct {
    instructions: Value,
    jumpdests: Value,
    blocks: Value,
};

fn blockValue(arena: std.mem.Allocator, start: usize, end: usize, count: u64) !Value {
    var block = value.object();
    try value.put(arena, &block, "start", try value.int(arena, start));
    try value.put(arena, &block, "end", try value.int(arena, end));
    try value.put(arena, &block, "instructions", try value.int(arena, count));
    return block;
}

/// Walk `code` once. A basic block starts at pc 0, at each JUMPDEST and after
/// each JUMP, JUMPI or terminating instruction; `end` is the pc of its last instruction.
fn disassemble(arena: std.mem.Allocator, code: []const u8) !Disassembly {
    var out = Disassembly{
        .instructions = value.array(arena),
        .jumpdests = value.array(arena),
        .blocks = value.array(arena),
    };
    var pc: usize = 0;
    var block_start: usize = 0;
    var block_count: u64 = 0;
    var last_pc: usize = 0;
    while (pc < code.len) {
        const byte = code[pc];
        if (byte == 0x5b) {
            try value.push(&out.jumpdests, try value.int(arena, pc));
            if (block_count > 0) {
                try value.push(&out.blocks, try blockValue(arena, block_start, last_pc, block_count));
                block_start = pc;
                block_count = 0;
            }
        }
        const push_size: usize = if (byte >= 0x60 and byte <= 0x7f) byte - 0x5f else 0;
        var row = value.object();
        try value.put(arena, &row, "pc", try value.int(arena, pc));
        try value.put(arena, &row, "op", value.str(try opcodeName(arena, byte)));
        const data_end = @min(code.len, pc + 1 + push_size);
        try value.put(
            arena,
            &row,
            "arg",
            if (push_size > 0) try value.hex(arena, code[pc + 1 .. data_end]) else value.str(""),
        );
        try value.push(&out.instructions, row);
        last_pc = pc;
        block_count += 1;
        pc += 1 + push_size;
        if (endsBlock(byte)) {
            try value.push(&out.blocks, try blockValue(arena, block_start, last_pc, block_count));
            block_start = pc;
            block_count = 0;
        }
    }
    if (block_count > 0) try value.push(&out.blocks, try blockValue(arena, block_start, last_pc, block_count));
    return out;
}

/// `guillotine disasm`.
pub fn disasm(ctx: *Context) anyerror!Value {
    const arena = ctx.arena;
    const code = try exec.parseHex(ctx, "code", ctx.str("code") orelse "");
    const listing = try disassemble(arena, code);
    var out = value.object();
    try value.put(arena, &out, "size", try value.int(arena, code.len));
    try value.put(arena, &out, "instruction_count", try value.int(arena, listing.instructions.array.items.len));
    try value.put(arena, &out, "jumpdests", listing.jumpdests);
    try value.put(arena, &out, "basic_blocks", listing.blocks);
    try value.put(arena, &out, "instructions", listing.instructions);
    return out;
}

/// `guillotine bench`.
pub fn bench(ctx: *Context) anyerror!Value {
    const req = try exec.request(ctx);
    const jit = ctx.flag("jit");
    inline for (exec.forks) |fork| {
        if (req.hardfork == fork) {
            if (jit) return benchWith(exec.Jit(fork), ctx, req, "jit");
            return benchWith(exec.Plain(fork), ctx, req, "interpreter");
        }
    }
    return ctx.fail("UNSUPPORTED_HARDFORK", "hardfork {s} is not compiled into the CLI", .{@tagName(req.hardfork)});
}

/// Time `iters` top-level calls on one EVM after `warmup` untimed ones. State
/// carries over between calls, as it does between transactions in a block.
fn benchWith(comptime E: type, ctx: *Context, req: exec.Request, tier: []const u8) !Value {
    const gpa = ctx.env.gpa;
    const arena = ctx.arena;
    const io = ctx.env.io;
    const iters = (try ctx.int("iters")) orelse 100;
    const warmup = (try ctx.int("warmup")) orelse 10;
    if (iters == 0 or iters > 10_000_000) return ctx.fail(
        "INVALID_ARGUMENT",
        "--iters must be between 1 and 10000000",
        .{},
    );

    const machine = try exec.Machine(E).create(gpa, req);
    defer machine.destroy(gpa);
    const params = exec.callParams(req);
    for (0..warmup) |_| {
        var result = machine.vm.call(params);
        result.deinit(gpa);
    }
    const samples = try arena.alloc(u64, iters);
    var gas_used: u64 = 0;
    var success = true;
    var deterministic = true;
    for (samples, 0..) |*sample, i| {
        const start = std.Io.Timestamp.now(io, .awake);
        var result = machine.vm.call(params);
        const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;
        sample.* = @intCast(@max(0, elapsed));
        const used = req.gas -| result.gas_left;
        if (i == 0) gas_used = used;
        deterministic = deterministic and used == gas_used;
        success = success and result.success;
        result.deinit(gpa);
    }
    return benchReport(arena, req, samples, .{
        .tier = tier,
        .warmup = warmup,
        .gas_used = gas_used,
        .success = success,
        .deterministic = deterministic,
    });
}

const BenchFacts = struct {
    tier: []const u8,
    warmup: u64,
    gas_used: u64,
    success: bool,
    deterministic: bool,
};

fn benchReport(arena: std.mem.Allocator, req: exec.Request, samples: []u64, facts: BenchFacts) !Value {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    var total: u128 = 0;
    for (samples) |sample| total += sample;
    const median = samples[samples.len / 2];
    const mean: u64 = @intCast(total / samples.len);
    const mgas_per_s = if (median == 0) 0 else @as(f64, @floatFromInt(facts.gas_used)) * 1000.0 / @as(
        f64,
        @floatFromInt(median),
    );

    var out = value.object();
    try value.put(arena, &out, "success", value.boolean(facts.success));
    try value.put(arena, &out, "iters", try value.int(arena, samples.len));
    try value.put(arena, &out, "warmup", try value.int(arena, facts.warmup));
    try value.put(arena, &out, "median_ns_per_op", try value.int(arena, median));
    try value.put(arena, &out, "mean_ns_per_op", try value.int(arena, mean));
    try value.put(arena, &out, "min_ns_per_op", try value.int(arena, samples[0]));
    try value.put(arena, &out, "max_ns_per_op", try value.int(arena, samples[samples.len - 1]));
    try value.put(arena, &out, "gas_used", try value.int(arena, facts.gas_used));
    try value.put(arena, &out, "mgas_per_s", value.float(@round(mgas_per_s * 100.0) / 100.0));
    try value.put(arena, &out, "deterministic_gas", value.boolean(facts.deterministic));
    try value.put(arena, &out, "tier", value.str(facts.tier));
    try value.put(arena, &out, "build_mode", value.str(@tagName(builtin.mode)));
    try value.put(arena, &out, "chain", value.str(req.chain.name));
    try value.put(arena, &out, "hardfork", value.str(@tagName(req.hardfork)));
    return out;
}

const testing = std.testing;
const empty_cli = framework.Cli{ .name = "guillotine", .version = "0", .description = "", .commands = &.{} };

fn infoContext(arena: std.mem.Allocator, pairs: []const [2][]const u8) !Context {
    var params: value.ObjectMap = .empty;
    for (pairs) |pair| {
        const item: Value = if (std.mem.eql(u8, pair[1], "true")) value.boolean(true) else value.str(pair[1]);
        try params.put(arena, pair[0], item);
    }
    return .{
        .arena = arena,
        .env = .{ .gpa = testing.allocator, .io = testing.io },
        .cli = &empty_cli,
        .params = params,
    };
}

test "chains lists only registered mainnets by default and includes testnets on request" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx = try infoContext(arena, &.{});
    const out = try chains(&ctx);
    // Check membership independently of the CLI's name-based testnet filter.
    const mainnet_ids = [_]i64{
        1,   8453, 10, 42161, 42170, 137,  5000,  999, 43114, 14,   56,
        100, 143,  25, 9745,  5042,  4217, 57073, 480, 196,   4663,
    };
    try testing.expectEqual(@as(i64, mainnet_ids.len), out.object.get("count").?.integer);
    try testing.expectEqual(@as(i64, mainnet_ids.len), out.object.get("mainnets").?.integer);
    const rows = out.object.get("chains").?.array.items;
    for (mainnet_ids) |id| {
        var matches: usize = 0;
        for (rows) |row| {
            if (row.object.get("chain_id").?.integer == id) matches += 1;
        }
        try testing.expectEqual(@as(usize, 1), matches);
    }
    try testing.expectEqualStrings("ethereum", rows[0].object.get("name").?.string);
    try testing.expectEqual(@as(i64, 1), rows[0].object.get("chain_id").?.integer);
    try testing.expectEqualStrings("ethereum_l1", rows[0].object.get("family").?.string);
    try testing.expectEqual(@as(i64, 36_000_000), rows[0].object.get("block_gas_limit").?.integer);
    try testing.expectEqual(@as(i64, 24_576), rows[0].object.get("max_code_size").?.integer);
    try testing.expectEqualStrings("burn", rows[0].object.get("fee_sink").?.string);

    var all_ctx = try infoContext(arena, &.{.{ "testnets", "true" }});
    const all = try chains(&all_ctx);
    try testing.expectEqual(@as(i64, @intCast(exec.chains().len)), all.object.get("count").?.integer);
    for (all.object.get("chains").?.array.items) |row| {
        if (row.object.get("chain_id").?.integer == 46_630) {
            try testing.expectEqualStrings("robinhood-testnet", row.object.get("name").?.string);
            break;
        }
    } else return error.TestExpectedEqual;
    try testing.expectEqual(
        all.object.get("count").?.integer,
        all.object.get("mainnets").?.integer + all.object.get("testnets").?.integer,
    );
}

test "chains inspects one chain by name or ID and rejects unknown ones" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var by_name = try infoContext(arena, &.{.{ "chain", "polygon" }});
    const polygon = try chains(&by_name);
    try testing.expectEqual(@as(i64, 137), polygon.object.get("chain_id").?.integer);
    try testing.expectEqualStrings("POL", polygon.object.get("native_symbol").?.string);
    try testing.expect(std.mem.startsWith(u8, polygon.object.get("fee_sink").?.string, "collector:0x"));

    var by_id = try infoContext(arena, &.{.{ "chain", "8453" }});
    try testing.expectEqualStrings("base", (try chains(&by_id)).object.get("name").?.string);

    var unknown = try infoContext(arena, &.{.{ "chain", "atlantis" }});
    try testing.expectError(error.CommandFailed, chains(&unknown));
    try testing.expectEqualStrings("UNKNOWN_CHAIN", unknown.failure.?.code);
}

test "disasm lists opcodes, push data, jumpdests and basic blocks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // PUSH1 4 JUMP INVALID JUMPDEST PUSH2 0x5b5b STOP, then a truncated PUSH2.
    var ctx = try infoContext(arena_state.allocator(), &.{.{ "code", "0x600456fe5b615b5b0061aa" }});
    const out = try disasm(&ctx);
    try testing.expectEqual(@as(i64, 11), out.object.get("size").?.integer);
    try testing.expectEqual(@as(i64, 7), out.object.get("instruction_count").?.integer);
    const rows = out.object.get("instructions").?.array.items;
    try testing.expectEqualStrings("PUSH1", rows[0].object.get("op").?.string);
    try testing.expectEqualStrings("0x04", rows[0].object.get("arg").?.string);
    try testing.expectEqualStrings("JUMPDEST", rows[3].object.get("op").?.string);
    try testing.expectEqualStrings("0x5b5b", rows[4].object.get("arg").?.string);
    try testing.expectEqualStrings("0xaa", rows[6].object.get("arg").?.string);
    // The 0x5b bytes inside PUSH2 data are not jump destinations.
    const jumpdests = out.object.get("jumpdests").?.array.items;
    try testing.expectEqual(@as(usize, 1), jumpdests.len);
    try testing.expectEqual(@as(i64, 4), jumpdests[0].integer);
    const blocks = out.object.get("basic_blocks").?.array.items;
    try testing.expectEqual(@as(usize, 4), blocks.len);
    try testing.expectEqual(@as(i64, 2), blocks[0].object.get("end").?.integer);
    try testing.expectEqual(@as(i64, 4), blocks[2].object.get("start").?.integer);
    try testing.expectEqual(@as(i64, 3), blocks[2].object.get("instructions").?.integer);
}

test "disasm names undefined opcodes and rejects bad hex" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx = try infoContext(arena, &.{.{ "code", "0x0c" }});
    const out = try disasm(&ctx);
    try testing.expectEqualStrings(
        "UNKNOWN_0x0c",
        out.object.get("instructions").?.array.items[0].object.get("op").?.string,
    );
    var bad = try infoContext(arena, &.{.{ "code", "0x0" }});
    try testing.expectError(error.CommandFailed, disasm(&bad));
}

test "bench reports timing and gas for the measured call" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx = try exec.testContext(arena_state.allocator(), &empty_cli, &.{
        .{ "code", "0x602a60005260206000f3" }, .{ "iters", "5" }, .{ "warmup", "1" },
    });
    const out = try bench(&ctx);
    try testing.expect(out.object.get("success").?.bool);
    try testing.expectEqual(@as(i64, 5), out.object.get("iters").?.integer);
    try testing.expectEqual(@as(i64, 21_018), out.object.get("gas_used").?.integer);
    try testing.expect(out.object.get("deterministic_gas").?.bool);
    try testing.expect(out.object.get("min_ns_per_op").?.integer <= out.object.get("median_ns_per_op").?.integer);
    try testing.expect(out.object.get("median_ns_per_op").?.integer <= out.object.get("max_ns_per_op").?.integer);
    try testing.expectEqualStrings("interpreter", out.object.get("tier").?.string);
}

test "bench rejects zero iterations" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx = try exec.testContext(arena_state.allocator(), &empty_cli, &.{ .{ "code", "0x00" }, .{ "iters", "0" } });
    try testing.expectError(error.CommandFailed, bench(&ctx));
}
