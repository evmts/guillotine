//! Native Zig CLI benchmark runner for `bench/cli-suite/`.
//! Supports `--measure-startup` and `--workload <path> --internal-runs <N>`.
const std = @import("std");
const evm = @import("guillotine");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const Address = voltaire.Address;
const tx_runner = evm.tx_runner;

const EvmOsaka = evm.Evm(.{
    .eips = .{ .hardfork = .OSAKA },
    .enable_cold_tier0 = false,
    .enable_fusion = true,
    .enable_keccak_cache = false,
    .dispatch_cache_entries = 2048,
    .enable_jit = false,
    .track_state_dump = false,
    .tracer_config = .disabled,
    .block_gas_limit = std.math.maxInt(i64),
    .memory_limit = 64 * 1024 * 1024,
    .loop_quota = 300_000_000,
});

const EvmCancun = evm.Evm(.{
    .eips = .{ .hardfork = .CANCUN },
    .enable_cold_tier0 = false,
    .enable_fusion = true,
    .enable_keccak_cache = false,
    .dispatch_cache_entries = 2048,
    .enable_jit = false,
    .track_state_dump = false,
    .tracer_config = .disabled,
    .block_gas_limit = std.math.maxInt(i64),
    .memory_limit = 64 * 1024 * 1024,
    .loop_quota = 300_000_000,
});

const JsonBlock = struct {
    number: []const u8,
    timestamp: []const u8,
    coinbase: []const u8,
    basefee: []const u8,
    prevrandao: []const u8,
    gas_limit: []const u8,
    chain_id: []const u8,
};

const JsonAccount = struct {
    address: []const u8,
    balance: []const u8,
    nonce: u64,
    code: []const u8,
    storage: [][2][]const u8,
};

const JsonTx = struct {
    caller: []const u8,
    to: []const u8,
    value: []const u8,
    input: []const u8,
    gas_limit: []const u8,
    gas_price: []const u8,
    nonce: u64,
};

const JsonWorkload = struct {
    name: []const u8,
    hardfork: []const u8,
    block: JsonBlock,
    accounts: []JsonAccount,
    tx: JsonTx,
};

fn trimHex(s: []const u8) []const u8 {
    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) return s[2..];
    return s;
}

fn parseU64(s: []const u8) !u64 {
    const h = trimHex(s);
    if (h.len == 0) return 0;
    return try std.fmt.parseInt(u64, h, 16);
}

fn parseU256(s: []const u8) !u256 {
    const h = trimHex(s);
    if (h.len == 0) return 0;
    return try std.fmt.parseInt(u256, h, 16);
}

fn parseFixed(comptime N: usize, s: []const u8) ![N]u8 {
    const h = trimHex(s);
    var out: [N]u8 = @splat(0);
    if (h.len == 0) return out;
    var tmp: [N * 2]u8 = @splat('0');
    if (h.len > N * 2) return error.HexTooLong;
    @memcpy(tmp[N * 2 - h.len ..], h);
    _ = try std.fmt.hexToBytes(&out, &tmp);
    return out;
}

fn parseBytes(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const h = trimHex(s);
    if (h.len == 0) return &.{};
    const out = try allocator.alloc(u8, h.len / 2);
    _ = try std.fmt.hexToBytes(out, h);
    return out;
}

const SlotKV = struct { slot: u256, value: u256 };

const PreparedAccount = struct {
    address: [20]u8,
    balance: u256,
    nonce: u64,
    code: []u8,
    slots: []SlotKV,
};

fn runForFork(comptime EvmType: type, io: std.Io, allocator: std.mem.Allocator, w: JsonWorkload, internal_runs: usize) !void {
    const pre_accounts = try allocator.alloc(PreparedAccount, w.accounts.len);
    for (w.accounts, 0..) |acc, i| {
        const slots = try allocator.alloc(SlotKV, acc.storage.len);
        for (acc.storage, 0..) |kv, j| {
            slots[j] = .{ .slot = try parseU256(kv[0]), .value = try parseU256(kv[1]) };
        }
        pre_accounts[i] = .{
            .address = try parseFixed(20, acc.address),
            .balance = try parseU256(acc.balance),
            .nonce = acc.nonce,
            .code = try parseBytes(allocator, acc.code),
            .slots = slots,
        };
    }

    var block = evm.BlockInfo.init();
    block.chain_id = try parseU64(w.block.chain_id);
    block.number = try parseU64(w.block.number);
    block.timestamp = try parseU64(w.block.timestamp);
    block.gas_limit = try parseU64(w.block.gas_limit);
    block.coinbase = Address{ .bytes = try parseFixed(20, w.block.coinbase) };
    block.base_fee = try parseU64(w.block.basefee);
    block.prev_randao = try parseFixed(32, w.block.prevrandao);

    const tx_input = try parseBytes(allocator, w.tx.input);
    const gas_price = try parseU256(w.tx.gas_price);
    const tx = tx_runner.Transaction{
        .tx_type = 0,
        .from = Address{ .bytes = try parseFixed(20, w.tx.caller) },
        .to = Address{ .bytes = try parseFixed(20, w.tx.to) },
        .nonce = w.tx.nonce,
        .gas_limit = try parseU64(w.tx.gas_limit),
        .gas_price = gas_price,
        .max_fee_per_gas = gas_price,
        .max_priority_fee_per_gas = gas_price,
        .value = try parseU256(w.tx.value),
        .input = tx_input,
        .disable_balance_check = false,
    };
    const tx_ctx = evm.TransactionContext{
        .gas_limit = tx.gas_limit,
        .coinbase = block.coinbase,
        .chain_id = @intCast(block.chain_id),
        .blob_base_fee = 0,
    };

    var dummy_db = evm.Database.init(allocator);
    defer dummy_db.deinit();
    var vm = try EvmType.init(allocator, &dummy_db, block, tx_ctx, tx.gas_price, tx.from);
    defer vm.deinit();

    const zero_hash: [32]u8 = @splat(0);
    const seedDb = struct {
        fn seed(db: *evm.Database, accs: []const PreparedAccount) !void {
            for (accs) |acc| {
                const code_hash = if (acc.code.len > 0) try db.set_code(acc.code) else zero_hash;
                try db.set_account(acc.address, .{
                    .balance = acc.balance,
                    .nonce = acc.nonce,
                    .code_hash = code_hash,
                    .storage_root = zero_hash,
                });
                for (acc.slots) |kv| try db.set_storage(acc.address, kv.slot, kv.value);
            }
        }
    }.seed;

    // Preflight run (also warms dispatch cache when internal_runs > 1)
    var success = false;
    var gas_used: u64 = 0;
    var sha_digest: [32]u8 = undefined;
    var total_ns: u64 = 0;

    if (internal_runs == 1) {
        var db = evm.Database.init(allocator);
        defer db.deinit();
        try seedDb(&db, pre_accounts);
        vm.database = &db;
        const t0 = std.Io.Clock.awake.now(io);
        var res = try tx_runner.executeTxWithOptions(EvmType, allocator, &vm, tx, .{ .clone_output = true, .clone_logs = false });
        total_ns = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        success = res.success;
        gas_used = res.gas_used;
        std.crypto.hash.sha2.Sha256.hash(res.output, &sha_digest, .{});
        res.deinit(allocator);
        vm.database = &dummy_db;
    } else {
        // Warmup 1 pass
        {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            try seedDb(&db, pre_accounts);
            vm.database = &db;
            var res = try tx_runner.executeTxWithOptions(EvmType, allocator, &vm, tx, .{ .clone_output = true, .clone_logs = false });
            success = res.success;
            gas_used = res.gas_used;
            std.crypto.hash.sha2.Sha256.hash(res.output, &sha_digest, .{});
            res.deinit(allocator);
            vm.database = &dummy_db;
        }
        var run_i: usize = 0;
        while (run_i < internal_runs) : (run_i += 1) {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            try seedDb(&db, pre_accounts);
            vm.database = &db;
            vm.setBlockInfo(block);
            const t0 = std.Io.Clock.awake.now(io);
            var res = try tx_runner.executeTxWithOptions(EvmType, allocator, &vm, tx, .{ .clone_output = false, .clone_logs = false });
            total_ns += @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
            if (res.success != success or res.gas_used != gas_used) return error.NonDeterministic;
            res.deinit(allocator);
            vm.database = &dummy_db;
        }
    }

    var sha_hex: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&sha_hex, "{x}", .{sha_digest}) catch unreachable;
    const per_run_ns = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(internal_runs));
    var out_buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(
        &out_buf,
        "{{\"engine\":\"guillotine-zig\",\"workload\":\"{s}\",\"internal_runs\":{d},\"success\":{},\"gas_used\":{d},\"output_sha256\":\"{s}\",\"exec_total_ns\":{d},\"exec_per_run_ns\":{d:.2}}}\n",
        .{ w.name, internal_runs, success, gas_used, sha_hex, total_ns, per_run_ns },
    ) catch unreachable;
    var wbuf: [2048]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    try stdout.interface.writeAll(line);
    try stdout.interface.flush();
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(allocator);
    var workload_path: ?[]const u8 = null;
    var internal_runs: usize = 1;
    var measure_startup = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--measure-startup")) {
            measure_startup = true;
        } else if (std.mem.eql(u8, args[i], "--workload")) {
            i += 1;
            workload_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--internal-runs")) {
            i += 1;
            internal_runs = try std.fmt.parseInt(usize, args[i], 10);
        }
    }

    if (measure_startup) {
        var wbuf: [256]u8 = undefined;
        var stdout = std.Io.File.stdout().writer(io, &wbuf);
        try stdout.interface.writeAll("{\"engine\":\"guillotine-zig\",\"startup_only\":true}\n");
        try stdout.interface.flush();
        return;
    }

    const path = workload_path orelse return error.MissingWorkload;
    const content = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
    const parsed = try std.json.parseFromSlice(JsonWorkload, allocator, content, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    if (std.mem.eql(u8, parsed.value.hardfork, "CANCUN")) {
        try runForFork(EvmCancun, io, allocator, parsed.value, internal_runs);
    } else {
        try runForFork(EvmOsaka, io, allocator, parsed.value, internal_runs);
    }
}
