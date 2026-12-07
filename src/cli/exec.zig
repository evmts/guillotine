//! Shared execution setup for `sim`, `trace`, `diff` and `bench`: the options
//! they have in common, request parsing, the comptime EVM types per hardfork and
//! the conversion of a `CallResult` to output.
//!
//! `EvmConfig` is comptime, so each selectable hardfork is its own `Evm`
//! instantiation. `forks` lists the ones compiled into the CLI; `--chain` picks
//! the chain ID, block gas limit and default hardfork from the chain registry.
//! Chain-specific precompiles and fee rules live in the chain hosts
//! (`src/chains/`) and are not applied here: the CLI executes with Ethereum L1
//! rules of the selected hardfork.
const std = @import("std");
const evm = @import("evm");
const framework = @import("framework.zig");
const value = @import("value.zig");

const Value = value.Value;
const Context = framework.Context;
const Param = framework.Param;
pub const Address = evm.Primitives.Address;
pub const Hardfork = evm.Hardfork;
pub const ChainSpec = evm.chains.ChainSpec;
const ChainId = evm.chains.ChainId;

/// Hardforks compiled into the CLI, newest first.
pub const forks = [_]Hardfork{ .OSAKA, .PRAGUE, .CANCUN, .SHANGHAI };

/// Untraced interpreter (Tier 0 and Tier 1 dispatch).
pub fn Plain(comptime fork: Hardfork) type {
    return evm.Evm(.{ .eips = .{ .hardfork = fork } });
}

/// Interpreter plus the Tier 2 native JIT, compiling on the first call.
pub fn Jit(comptime fork: Hardfork) type {
    return evm.Evm(.{ .eips = .{ .hardfork = fork }, .enable_jit = true, .tier_policy = .eager });
}

/// Step capture, the MinimalEvm lockstep sidecar and the `CallTracer` inspector.
pub fn Traced(comptime fork: Hardfork) type {
    return evm.Evm(.{
        .eips = .{ .hardfork = fork },
        .InspectorType = evm.CallTracer,
        .tracer_config = .{
            .enabled = true,
            .enable_validation = true,
            .enable_step_capture = true,
            .enable_pc_tracking = true,
            .enable_gas_tracking = true,
        },
    });
}

/// Options shared by every command that executes bytecode.
pub const options = [_]Param{
    .{
        .name = "code",
        .description = "Bytecode as hex. Runtime code installed at --to, or init code with --create",
        .required = true,
    },
    .{ .name = "calldata", .description = "Call input data as hex", .default = "0x" },
    .{ .name = "caller", .description = "Sender address", .default = default_caller },
    .{ .name = "to", .description = "Address the code is installed at and called", .default = default_to },
    .{ .name = "value", .description = "Wei sent with the call (decimal or 0x hex)", .default = "0" },
    .{
        .name = "gas",
        .kind = .integer,
        .description = "Gas limit, including the 21000 intrinsic gas",
        .default = "1000000",
    },
    .{ .name = "chain", .description = "Chain name or numeric ID (see 'guillotine chains')", .default = "ethereum" },
    .{ .name = "hardfork", .description = "Hardfork: OSAKA, PRAGUE, CANCUN or SHANGHAI (default: the chain's)" },
    .{ .name = "storage", .kind = .list, .description = "Pre-set storage slot at --to as key=value (repeatable)" },
};

const default_caller = "0x1000000000000000000000000000000000000001";
const default_to = "0xc0de000000000000000000000000000000000000";
/// Balance the sender starts with, so any `--value` up to 2^128 wei can be sent.
pub const caller_balance: u256 = 1 << 128;
pub const block_number: u64 = 1;
pub const block_timestamp: u64 = 1_700_000_000;

pub const Slot = struct { key: u256, value: u256 };

pub const Request = struct {
    code: []const u8,
    calldata: []const u8,
    caller: Address,
    to: Address,
    value: u256,
    gas: u64,
    create: bool,
    storage: []const Slot,
    chain: *const ChainSpec,
    hardfork: Hardfork,
};

const chain_specs: [ChainId.ALL.len]ChainSpec = blk: {
    var specs: [ChainId.ALL.len]ChainSpec = undefined;
    for (ChainId.ALL, &specs) |id, *spec| spec.* = evm.chains.registry.specFor(id);
    break :blk specs;
};

/// Every chain in the registry, in registry order.
pub fn chains() []const ChainSpec {
    return &chain_specs;
}

/// Look a chain up by its registry name (`op-mainnet`) or numeric chain ID.
pub fn findChain(text: []const u8) ?*const ChainSpec {
    const id: ?u64 = if (std.fmt.parseInt(u64, text, 10)) |n| n else |_| null;
    for (&chain_specs) |*spec| {
        if (id) |n| {
            if (spec.chain_id == n) return spec;
        } else if (std.ascii.eqlIgnoreCase(spec.name, text)) return spec;
    }
    return null;
}

/// Decode `0x`-prefixed or bare hex. Fails the command on odd length or a non-hex digit.
pub fn parseHex(ctx: *Context, name: []const u8, text: []const u8) ![]u8 {
    const digits = if (std.mem.startsWith(u8, text, "0x") or std.mem.startsWith(u8, text, "0X")) text[2..] else text;
    if (digits.len % 2 != 0) return ctx.fail("INVALID_HEX", "--{s} has an odd number of hex digits", .{name});
    const bytes = try ctx.arena.alloc(u8, digits.len / 2);
    _ = std.fmt.hexToBytes(bytes, digits) catch
        return ctx.fail("INVALID_HEX", "--{s} is not valid hex", .{name});
    return bytes;
}

fn parseAddress(ctx: *Context, name: []const u8) !Address {
    const text = ctx.str(name) orelse return ctx.fail("MISSING_ARGUMENT", "missing --{s}", .{name});
    return Address.fromHex(text) catch
        ctx.fail("INVALID_ADDRESS", "--{s} must be a 20-byte 0x-prefixed hex address, got '{s}'", .{ name, text });
}

fn parseWord(ctx: *Context, name: []const u8, text: []const u8) !u256 {
    return std.fmt.parseInt(u256, text, 0) catch
        ctx.fail("INVALID_ARGUMENT", "--{s}: '{s}' is not a decimal or 0x hex 256-bit number", .{ name, text });
}

fn parseStorage(ctx: *Context) ![]const Slot {
    const entries = try ctx.list("storage");
    const slots = try ctx.arena.alloc(Slot, entries.len);
    for (entries, slots) |entry, *slot| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse
            return ctx.fail("INVALID_ARGUMENT", "--storage expects key=value, got '{s}'", .{entry});
        slot.* = .{
            .key = try parseWord(ctx, "storage", entry[0..eq]),
            .value = try parseWord(ctx, "storage", entry[eq + 1 ..]),
        };
    }
    return slots;
}

fn parseHardfork(ctx: *Context, chain: *const ChainSpec) !Hardfork {
    const text = ctx.str("hardfork") orelse return supportedFork(ctx, chain.hardfork);
    var upper: [32]u8 = undefined;
    if (text.len > upper.len) return ctx.fail("UNSUPPORTED_HARDFORK", "unknown hardfork '{s}'", .{text});
    const name = std.ascii.upperString(&upper, text);
    const fork = std.meta.stringToEnum(Hardfork, name) orelse
        return ctx.fail("UNSUPPORTED_HARDFORK", "unknown hardfork '{s}'", .{text});
    return supportedFork(ctx, fork);
}

fn supportedFork(ctx: *Context, fork: Hardfork) !Hardfork {
    for (forks) |compiled| if (compiled == fork) return fork;
    const message = "hardfork {s} is not compiled into the CLI; use OSAKA, PRAGUE, CANCUN or SHANGHAI";
    return ctx.fail("UNSUPPORTED_HARDFORK", message, .{
        @tagName(fork),
    });
}

/// Build the execution request from the shared options.
pub fn request(ctx: *Context) !Request {
    const chain_text = ctx.str("chain") orelse "ethereum";
    const chain = findChain(chain_text) orelse
        return ctx.fail("UNKNOWN_CHAIN", "unknown chain '{s}'; run 'guillotine chains'", .{chain_text});
    const code = try parseHex(ctx, "code", ctx.str("code") orelse "");
    if (code.len == 0) return ctx.fail("INVALID_ARGUMENT", "--code is empty", .{});
    const gas = (try ctx.int("gas")) orelse 1_000_000;
    if (gas > chain.block_gas_limit) {
        return ctx.fail("INVALID_ARGUMENT", "--gas {d} exceeds the {s} block gas limit {d}", .{
            gas, chain.name, chain.block_gas_limit,
        });
    }
    return .{
        .code = code,
        .calldata = try parseHex(ctx, "calldata", ctx.str("calldata") orelse ""),
        .caller = try parseAddress(ctx, "caller"),
        .to = try parseAddress(ctx, "to"),
        .value = try parseWord(ctx, "value", ctx.str("value") orelse "0"),
        .gas = gas,
        .create = ctx.flag("create"),
        .storage = try parseStorage(ctx),
        .chain = chain,
        .hardfork = try parseHardfork(ctx, chain),
    };
}

fn blockInfo(req: Request) evm.BlockInfo {
    return .{
        .chain_id = req.chain.chain_id,
        .number = block_number,
        .timestamp = block_timestamp,
        .difficulty = 0,
        .gas_limit = req.chain.block_gas_limit,
        .coinbase = Address.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @splat(0),
    };
}

/// The top-level call or creation the request describes.
pub fn callParams(req: Request) evm.CallParams {
    if (req.create) {
        return .{ .create = .{ .caller = req.caller, .value = req.value, .init_code = req.code, .gas = req.gas } };
    }
    return .{ .call = .{
        .caller = req.caller,
        .to = req.to,
        .value = req.value,
        .input = req.calldata,
        .gas = req.gas,
    } };
}

/// A database seeded from the request and an EVM of type `E` over it. Heap
/// allocate it: `vm` holds a pointer to `db`, and an `Evm` is about 72 KiB.
pub fn Machine(comptime E: type) type {
    return struct {
        db: evm.Database,
        vm: E,

        const Self = @This();

        pub fn create(gpa: std.mem.Allocator, req: Request) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            self.db = evm.Database.init(gpa);
            errdefer self.db.deinit();
            try seed(&self.db, req);
            const context = evm.TransactionContext{
                .gas_limit = req.gas,
                .coinbase = Address.ZERO_ADDRESS,
                .chain_id = @intCast(req.chain.chain_id),
            };
            try self.vm.initInPlace(gpa, &self.db, blockInfo(req), context, 0, req.caller);
            return self;
        }

        pub fn destroy(self: *Self, gpa: std.mem.Allocator) void {
            self.vm.deinit();
            self.db.deinit();
            gpa.destroy(self);
        }
    };
}

fn seed(db: *evm.Database, req: Request) !void {
    try db.set_account(req.caller.bytes, .{
        .balance = caller_balance,
        .nonce = 0,
        .code_hash = @splat(0),
        .storage_root = @splat(0),
    });
    if (req.create) return;
    try db.set_account(req.to.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(req.code),
        .storage_root = @splat(0),
    });
    for (req.storage) |slot| try db.set_storage(req.to.bytes, slot.key, slot.value);
}

fn logsValue(arena: std.mem.Allocator, logs: anytype) !Value {
    var out = value.array(arena);
    for (logs) |log| {
        var entry = value.object();
        try value.put(arena, &entry, "address", try value.hex(arena, &log.address.bytes));
        var topics = value.array(arena);
        for (log.topics) |topic| {
            try value.push(&topics, value.str(try std.fmt.allocPrint(arena, "0x{x:0>64}", .{topic})));
        }
        try value.put(arena, &entry, "topics", topics);
        try value.put(arena, &entry, "data", try value.hex(arena, log.data));
        try value.push(&out, entry);
    }
    return out;
}

/// The fields every executing command reports for a `CallResult`.
pub fn resultValue(arena: std.mem.Allocator, req: Request, result: anytype) !Value {
    var out = value.object();
    try value.put(arena, &out, "success", value.boolean(result.success));
    try value.put(arena, &out, "reverted", value.boolean(result.reverted));
    try value.put(arena, &out, "gas_used", try value.int(arena, req.gas -| result.gas_left));
    try value.put(arena, &out, "gas_left", try value.int(arena, result.gas_left));
    try value.put(arena, &out, "output", try value.hex(arena, result.output));
    try value.put(arena, &out, "logs", try logsValue(arena, result.logs));
    if (result.created_address) |created| {
        try value.put(arena, &out, "created_address", try value.hex(arena, &created.bytes));
    }
    if (!result.success and !result.reverted) {
        try value.put(arena, &out, "halt_reason", value.str(@tagName(result.halt_reason)));
    }
    if (result.error_info) |info| try value.put(arena, &out, "error", value.str(try arena.dupe(u8, info)));
    try value.put(arena, &out, "chain", value.str(req.chain.name));
    try value.put(arena, &out, "hardfork", value.str(@tagName(req.hardfork)));
    return out;
}

const testing = std.testing;

/// A `Context` over `arena` whose parameters are `pairs` plus the option defaults.
pub fn testContext(arena: std.mem.Allocator, cli: *const framework.Cli, pairs: []const [2][]const u8) !Context {
    var params: value.ObjectMap = .empty;
    for (options) |option| {
        if (option.default) |default| try params.put(arena, option.name, value.str(default));
    }
    for (pairs) |pair| {
        if (std.mem.eql(u8, pair[0], "storage")) {
            var list = value.array(arena);
            try value.push(&list, value.str(pair[1]));
            try params.put(arena, "storage", list);
            continue;
        }
        const item: Value = if (std.mem.eql(u8, pair[1], "true")) value.boolean(true) else value.str(pair[1]);
        try params.put(arena, pair[0], item);
    }
    return .{ .arena = arena, .env = .{ .gpa = testing.allocator, .io = testing.io }, .cli = cli, .params = params };
}

const empty_cli = framework.Cli{ .name = "guillotine", .version = "0", .description = "", .commands = &.{} };

test "request applies defaults and parses hex, storage and chain" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx = try testContext(arena, &empty_cli, &.{
        .{ "code", "0x6001" }, .{ "storage", "0x1=42" }, .{ "chain", "8453" }, .{ "value", "0x10" },
    });
    const req = try request(&ctx);
    try testing.expectEqualSlices(u8, &.{ 0x60, 0x01 }, req.code);
    try testing.expectEqual(@as(usize, 0), req.calldata.len);
    try testing.expectEqual(@as(u64, 1_000_000), req.gas);
    try testing.expectEqual(@as(u256, 16), req.value);
    try testing.expectEqualStrings("base", req.chain.name);
    try testing.expectEqual(Hardfork.OSAKA, req.hardfork);
    try testing.expectEqual(Slot{ .key = 1, .value = 42 }, req.storage[0]);
    try testing.expect(!req.create);
}

test "request rejects malformed input with a coded failure" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { pair: [2][]const u8, code: []const u8 }{
        .{ .pair = .{ "code", "0x600" }, .code = "INVALID_HEX" },
        .{ .pair = .{ "code", "0xzz" }, .code = "INVALID_HEX" },
        .{ .pair = .{ "code", "0x" }, .code = "INVALID_ARGUMENT" },
        .{ .pair = .{ "chain", "atlantis" }, .code = "UNKNOWN_CHAIN" },
        .{ .pair = .{ "hardfork", "frontier" }, .code = "UNSUPPORTED_HARDFORK" },
        .{ .pair = .{ "hardfork", "nonsense" }, .code = "UNSUPPORTED_HARDFORK" },
        .{ .pair = .{ "to", "0x12" }, .code = "INVALID_ADDRESS" },
        .{ .pair = .{ "storage", "1" }, .code = "INVALID_ARGUMENT" },
        .{ .pair = .{ "gas", "99999999999" }, .code = "INVALID_ARGUMENT" },
        .{ .pair = .{ "value", "lots" }, .code = "INVALID_ARGUMENT" },
    };
    for (cases) |case| {
        var ctx = try testContext(arena, &empty_cli, &.{ .{ "code", "0x00" }, case.pair });
        try testing.expectError(error.CommandFailed, request(&ctx));
        try testing.expectEqualStrings(case.code, ctx.failure.?.code);
    }
}

test "findChain resolves names case-insensitively and numeric IDs" {
    try testing.expectEqual(@as(u64, 10), findChain("OP-Mainnet").?.chain_id);
    try testing.expectEqualStrings("polygon", findChain("137").?.name);
    try testing.expect(findChain("0") == null);
    try testing.expectEqual(ChainId.ALL.len, chains().len);
}

test "hardfork option overrides the chain default" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx = try testContext(
        arena_state.allocator(),
        &empty_cli,
        &.{ .{ "code", "0x00" }, .{ "hardfork", "cancun" } },
    );
    try testing.expectEqual(Hardfork.CANCUN, (try request(&ctx)).hardfork);
}
