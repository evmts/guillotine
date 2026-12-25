//! Per-block replay for the block-subset pilot: one hardfork per binary.
//!
//!   subset-replay-FORK BUNDLE check
//!       replay every block once, compare its gas with the header, count slowdown events
//!   subset-replay-FORK BUNDLE time REPS SEED DELAY,DELAY,...
//!       time every block under the baseline, an A/A control and each slowdown, REPS times each
//!
//! Every replay starts from the block's own pre-state in a fresh Database (untimed) on one VM whose
//! dispatch cache is already warm. The arms of one repetition run in a new random order.
const std = @import("std");
const evm = @import("guillotine");
const voltaire = @import("voltaire");
const slowdown = evm.slowdown;

pub const std_options: std.Options = .{ .log_level = .err };

const fork = @field(evm.Hardfork, @import("subset_options").fork);
const Vm = evm.Evm(.{
    .eips = .{ .hardfork = fork },
    .track_state_dump = false,
    .dispatch_cache_entries = 24576,
    .dispatch_cache_bytes = 1024 * 1024 * 1024,
    .loop_quota = 300_000_000,
    .tracer_config = .disabled,
    // Tier 0 is a second interpreter without the slowdown hooks.
    .enable_cold_tier0 = false,
});
const Address = voltaire.Address.Address;
const Access = evm.tx_runner.AccessListEntry;
/// Baseline, A/A control, then one arm per slowdown class.
const arms = 2 + slowdown.class_count;

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(self: *Reader, len: usize) ![]const u8 {
        if (len > self.bytes.len - self.at) return error.TruncatedBundle;
        defer self.at += len;
        return self.bytes[self.at..][0..len];
    }
    fn int(self: *Reader, comptime T: type) !T {
        return std.mem.readInt(T, (try self.take(@divExact(@typeInfo(T).int.bits, 8)))[0..@divExact(@typeInfo(T).int.bits, 8)], .little);
    }
    fn blob(self: *Reader) ![]const u8 {
        return self.take(try self.int(u32));
    }
    fn array(self: *Reader, comptime len: usize) ![len]u8 {
        return (try self.take(len))[0..len].*;
    }
};

const Code = struct { hash: [32]u8, bytes: [:0]const u8 };
const Slot = struct { address: [20]u8, key: u256, value: u256 };
const Holder = struct { address: [20]u8, account: evm.Account };
const Block = struct {
    info: @FieldType(Vm, "block_info"),
    gas_used: u64,
    codes: []const Code,
    accounts: []const Holder,
    slots: []const Slot,
    txs: []const evm.tx_runner.Transaction,
};

fn loadBlock(arena: std.mem.Allocator, in: *Reader) !Block {
    const number = try in.int(u64);
    const gas_used = try in.int(u64);
    const timestamp = try in.int(u64);
    const gas_limit = try in.int(u64);
    const coinbase = Address{ .bytes = try in.array(20) };
    const base_fee = try in.int(u256);
    const difficulty = try in.int(u256);
    const randao = try in.array(32);
    const parent = try in.array(32);
    const blob_base_fee = try in.int(u64);
    const hashes = try arena.alloc([32]u8, 256);
    for (hashes) |*hash| hash.* = try in.array(32);

    const codes = try arena.alloc(Code, try in.int(u32));
    for (codes) |*code| {
        const hash = try in.array(32);
        const bytes = try arena.dupeSentinel(u8, try in.blob(), 0);
        var actual: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(bytes, &actual, .{});
        if (!std.mem.eql(u8, &actual, &hash)) return error.CodeHashMismatch;
        code.* = .{ .hash = hash, .bytes = bytes };
    }
    const accounts = try arena.alloc(Holder, try in.int(u32));
    for (accounts) |*entry| {
        entry.address = try in.array(20);
        entry.account = evm.Account.zero();
        entry.account.balance = try in.int(u256);
        entry.account.nonce = try in.int(u64);
        entry.account.code_hash = try in.array(32);
    }
    const slots = try arena.alloc(Slot, try in.int(u32));
    for (slots) |*slot| slot.* = .{ .address = try in.array(20), .key = try in.int(u256), .value = try in.int(u256) };

    const txs = try arena.alloc(evm.tx_runner.Transaction, try in.int(u32));
    for (txs) |*tx| {
        const kind = try in.int(u8);
        const from = Address{ .bytes = try in.array(20) };
        const has_to = try in.int(u8) == 1;
        const to = Address{ .bytes = try in.array(20) };
        const nonce = try in.int(u64);
        const gas = try in.int(u64);
        const price = try in.int(u256);
        const max_fee = try in.int(u256);
        const max_tip = try in.int(u256);
        const max_blob_fee = try in.int(u256);
        const value = try in.int(u256);
        const input = try arena.dupe(u8, try in.blob());
        const list = try arena.alloc(Access, try in.int(u32));
        for (list) |*entry| {
            const address = Address{ .bytes = try in.array(20) };
            const keys = try arena.alloc(@typeInfo(@FieldType(Access, "storage_keys")).pointer.child, try in.int(u32));
            for (keys) |*key| key.* = try in.int(u256);
            entry.* = .{ .address = address, .storage_keys = keys };
        }
        const blobs = try arena.alloc([32]u8, try in.int(u32));
        for (blobs) |*hash| hash.* = try in.array(32);
        const dynamic = kind >= 2;
        tx.* = .{
            .tx_type = kind,
            .from = from,
            .to = if (has_to) to else null,
            .nonce = nonce,
            .gas_limit = gas,
            .gas_price = price,
            .max_fee_per_gas = if (dynamic) max_fee else null,
            .max_priority_fee_per_gas = if (dynamic) max_tip else 0,
            .max_fee_per_blob_gas = if (kind == 3) max_blob_fee else null,
            .value = value,
            .input = input,
            .access_list = list,
            .blob_hashes = blobs,
        };
    }
    return .{
        .info = .{
            .chain_id = 1,
            .number = number,
            .parent_hash = parent,
            .timestamp = timestamp,
            .difficulty = difficulty,
            .gas_limit = gas_limit,
            .coinbase = coinbase,
            .base_fee = @intCast(base_fee),
            .prev_randao = randao,
            .blob_base_fee = blob_base_fee,
            .block_hashes = hashes,
        },
        .gas_used = gas_used,
        .codes = codes,
        .accounts = accounts,
        .slots = slots,
        .txs = txs,
    };
}

fn now() u64 {
    var time: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(.THREAD_CPUTIME_ID, &time) != 0) @panic("clock_gettime failed");
    return @as(u64, @intCast(time.sec)) * 1_000_000_000 + @as(u64, @intCast(time.nsec));
}

const Run = struct { ns: u64, gas: u64, failed: usize };

fn replay(allocator: std.mem.Allocator, vm: *Vm, block: *const Block, delays: *const [slowdown.class_count]u64) !Run {
    var db = evm.Database.init(allocator);
    defer db.deinit();
    for (block.codes) |code| try db.set_code_borrowed_hashed(code.hash, code.bytes);
    for (block.accounts) |entry| try db.set_account(entry.address, entry.account);
    for (block.slots) |slot| try db.set_storage(slot.address, slot.key, slot.value);
    vm.database = &db;
    vm.block_info = block.info;
    vm.context = .{
        .gas_limit = block.info.gas_limit,
        .coinbase = block.info.coinbase,
        .chain_id = 1,
        .blob_base_fee = block.info.blob_base_fee,
    };
    var gas: u64 = 0;
    var failed: usize = 0;
    slowdown.delay = delays.*;
    defer slowdown.delay = @splat(0);
    const start = now();
    for (block.txs, 0..) |tx, index| {
        var result = evm.tx_runner.executeTxWithOptions(Vm, allocator, vm, tx, .{ .clone_output = false, .clone_logs = false }) catch |err| {
            std.debug.print("block {d} tx {d}: {s}\n", .{ block.info.number, index, @errorName(err) });
            return err;
        };
        defer result.deinit(allocator);
        gas += result.gas_used;
        failed += @intFromBool(!result.success);
    }
    return .{ .ns = now() - start, .gas = gas, .failed = failed };
}

fn work(io: std.Io, args: []const []const u8) !void {
    const allocator = std.heap.smp_allocator;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (args.len < 3) return error.Usage;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .unlimited);
    var in = Reader{ .bytes = bytes };
    if (!std.mem.eql(u8, try in.take(8), "SUBSET01")) return error.BadBundle;
    const blocks = try arena.alloc(Block, try in.int(u32));
    for (blocks) |*block| block.* = try loadBlock(arena, &in);
    if (in.at != bytes.len) return error.TrailingBytes;

    var scratch = evm.Database.init(allocator);
    defer scratch.deinit();
    const vm = try allocator.create(Vm);
    defer allocator.destroy(vm);
    vm.* = try Vm.init(allocator, &scratch, blocks[0].info, .{ .gas_limit = blocks[0].info.gas_limit, .coinbase = blocks[0].info.coinbase, .chain_id = 1 }, 0, voltaire.ZERO_ADDRESS);
    defer vm.deinit();

    var buffer: [65536]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    const none: [slowdown.class_count]u64 = @splat(0);

    if (std.mem.eql(u8, args[2], "check")) {
        for (blocks) |*block| {
            slowdown.events = @splat(0);
            const counted = try replay(allocator, vm, block, &@as([slowdown.class_count]u64, @splat(slowdown.count_events)));
            const warm = try replay(allocator, vm, block, &none);
            try out.print("{{\"fork\":\"{t}\",\"block\":{d},\"txs\":{d},\"failed\":{d},\"gas\":{d},\"header_gas\":{d},\"ns\":{d},\"events\":{f}}}\n", .{
                fork, block.info.number, block.txs.len, counted.failed, counted.gas, block.gas_used, warm.ns, std.json.fmt(slowdown.events, .{}),
            });
            if (counted.gas != warm.gas) return error.NotDeterministic;
        }
        return out.flush();
    }
    if (!std.mem.eql(u8, args[2], "time") or args.len != 6) return error.Usage;
    const reps = try std.fmt.parseInt(usize, args[3], 10);
    var random_state = std.Random.DefaultPrng.init(try std.fmt.parseInt(u64, args[4], 10));
    const random = random_state.random();
    var table: [arms][slowdown.class_count]u64 = @splat(none);
    var items = std.mem.splitScalar(u8, args[5], ',');
    for (0..slowdown.class_count) |class| {
        table[2 + class][class] = try std.fmt.parseInt(u64, items.next() orelse return error.Usage, 10);
    }
    if (items.next() != null) return error.Usage;

    const samples = try arena.alloc([arms]u64, reps);
    for (blocks) |*block| {
        for (0..2) |_| _ = try replay(allocator, vm, block, &none);
        for (samples) |*row| {
            var order: [arms]usize = undefined;
            for (&order, 0..) |*slot, index| slot.* = index;
            random.shuffle(usize, &order);
            for (order) |arm| {
                const run = try replay(allocator, vm, block, &table[arm]);
                if (run.gas != block.gas_used) return error.GasMismatch;
                row[arm] = run.ns;
            }
        }
        try out.print("{{\"fork\":\"{t}\",\"block\":{d},\"ns\":[", .{ fork, block.info.number });
        for (samples, 0..) |row, index| try out.print("{s}{f}", .{ if (index == 0) "" else ",", std.json.fmt(row, .{}) });
        try out.writeAll("]}\n");
        try out.flush();
    }
}

const Job = struct { io: std.Io, args: []const []const u8, result: anyerror!void = {} };

fn entry_point(job: *Job) void {
    job.result = work(job.io, job.args);
}

pub fn main(init: std.process.Init) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    var args: std.ArrayList([]const u8) = .empty;
    var it = try init.minimal.args.iterateAllocator(arena_state.allocator());
    while (it.next()) |arg| try args.append(arena_state.allocator(), arg);
    // 1,024 nested frames need more than the default main-thread stack.
    var job = Job{ .io = init.io, .args = args.items };
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 * 1024 }, entry_point, .{&job});
    thread.join();
    return job.result;
}
