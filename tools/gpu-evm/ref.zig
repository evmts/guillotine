//! CPU reference executors that judge the GPU and serve as the CPU side of the benchmarks.
//!
//! This file is the client of a library that tools/gpu-evm/ref/build.sh compiles once in ReleaseFast. Link it
//! with `GE_LINK=.scratch/ref/libguillotine_ref.dylib` (dev.sh). Files that do not use an executor need no
//! library.
//!
//! Semantics of a batch, the same for every kind:
//! - The transactions run one after the other on the current state, which stays for the next batch.
//! - An invalid transaction gets a receipt with the reason, uses no gas and changes nothing.
//! - Every valid transaction pays its fee to the coinbase before the next one starts.
//! - There is no cumulative block gas limit and there are no system calls. Each transaction alone has to fit
//!   into the block gas limit.
//! - Blob and set-code transactions get `unsupported_tx`, because types.Transaction has no blob hashes and no
//!   authorizations.
//!
//! Order of the checks. The first one that fails gives the status:
//!   1. bad_type          access list on a legacy transaction
//!   2. bad_gas_cap       gas limit above 2^24 (EIP-7825, from Osaka)
//!   3. bad_initcode      creation with more than 49152 bytes (EIP-3860)
//!   4. bad_block_gas     gas limit above the block gas limit
//!   5. bad_fee           legacy and access list: gas price below the base fee
//!   6. bad_tip           dynamic fee: priority fee above the maximum fee
//!   7. bad_fee           dynamic fee: maximum fee below the base fee
//!   8. bad_intrinsic     gas limit below the intrinsic gas or the calldata floor (EIP-7623, from Prague)
//!   9. bad_sender        the sender has code that is no delegation (EIP-3607)
//!  10. bad_nonce         the nonce is not the one of the account
//!  11. bad_nonce_max     the nonce is 2^64 - 1 (EIP-2681)
//!  12. bad_balance       the balance does not cover gas limit * maximum fee + value
//!
//! Statuses: Guillotine charges gas for whole basic blocks, so it names only the halts whose reason does not
//! depend on that (`invalid_jump`, `invalid_opcode`). All others are `halt`. `gas_refund` is the refund after
//! the EIP-3529 cap, before the calldata floor.

const std = @import("std");
const types = @import("types.zig");
const api = @import("ref/api.zig");

/// Batches as text files, the interface of the program tools/gpu-evm/revm.
pub const file = @import("ref/file.zig");

const Allocator = std.mem.Allocator;

/// The executor behind a `Reference`.
pub const Kind = api.Kind;
/// What a run cost.
pub const Stats = api.Stats;

comptime {
    sameValues(types.Fork, api.Fork);
    sameValues(types.Kind, api.TransactionKind);
    sameValues(types.Status, api.Status);
}

/// The library is compiled without types.zig. Its enums must agree with the ones of the module.
fn sameValues(comptime Host: type, comptime Library: type) void {
    for (std.enums.values(Library)) |value| {
        if (@backingInt(@field(Host, @tagName(value))) != @backingInt(value)) {
            @compileError("ref/api.zig and types.zig disagree about " ++ @tagName(value));
        }
    }
}

extern fn gref_engine(kind: u32, fork: u32) callconv(.c) ?*const api.Engine;

pub const Options = struct {
    kind: Kind = .serial,
    /// Threads of the parallel kinds, the calling thread included.
    threads: u32 = 1,
    /// Return data in the receipts.
    outputs: bool = true,
    /// Logs in the receipts.
    logs: bool = true,
    /// Tell a revert that used the whole gas limit from a halt. Without it such a revert is reported as `halt`.
    /// The time is not part of `last_ns`.
    reasons: bool = true,
};

pub const Error = error{
    OutOfMemory,
    /// The linked library was built without this kind and fork.
    ExecutorMissing,
    /// A `shards` run met transactions of different shards that depend on each other.
    NotIndependent,
    /// Any other error of the library, `Reference.failure` has its name.
    ReferenceFailed,
};

/// One executor and its state. Use it from one thread at a time. Several references may run at the same time.
pub const Reference = struct {
    allocator: Allocator,
    engine: *const api.Engine,
    handle: *anyopaque,
    /// Nanoseconds that the last `execute` spent in the executor: validation, execution and settlement of all
    /// transactions, without the conversion of the batch and the receipts.
    last_ns: u64 = 0,
    stats: Stats = .{},
    /// Name of the error behind the last `error.ReferenceFailed`.
    failure: []const u8 = "",

    /// The judge: one thread, `tx_runner.executeTx` of the repository, all details in the receipts.
    pub fn init(allocator: Allocator, fork: types.Fork) Error!Reference {
        return open(allocator, fork, .{});
    }

    pub fn open(allocator: Allocator, fork: types.Fork, options: Options) Error!Reference {
        const engine = gref_engine(@backingInt(options.kind), @backingInt(fork)) orelse
            return error.ExecutorMissing;
        var flags: u32 = 0;
        if (options.outputs) flags |= api.flag_outputs;
        if (options.logs) flags |= api.flag_logs;
        if (options.reasons) flags |= api.flag_reasons;
        var self: Reference = .{ .allocator = allocator, .engine = engine, .handle = undefined };
        var handle: ?*anyopaque = null;
        try self.check(engine.create(&.{ .threads = options.threads, .flags = flags }, &handle));
        self.handle = handle orelse return error.ReferenceFailed;
        return self;
    }

    pub fn deinit(self: *Reference) void {
        self.engine.destroy(self.handle);
        self.* = undefined;
    }

    /// Replaces the state. Code that was analyzed before stays analyzed.
    pub fn load(self: *Reference, accounts: []const types.Account) Error!void {
        var scratch: std.heap.ArenaAllocator = .init(self.allocator);
        defer scratch.deinit();
        const converted = try accountsOut(scratch.allocator(), accounts);
        try self.check(self.engine.load(self.handle, converted.ptr, converted.len));
    }

    /// Runs the transactions one after the other on the current state. The receipts and everything they point
    /// to live in `arena`.
    pub fn execute(
        self: *Reference,
        arena: Allocator,
        txs: []const types.Transaction,
        block: types.Block,
    ) Error![]types.Receipt {
        var scratch: std.heap.ArenaAllocator = .init(self.allocator);
        defer scratch.deinit();
        const converted = try transactionsOut(scratch.allocator(), txs);
        const batch: api.Batch = .{
            .transactions = converted.ptr,
            .count = converted.len,
            .block = blockOut(&block),
        };
        var outcome: api.Outcome = .{};
        try self.check(self.engine.execute(self.handle, &batch, &outcome));
        self.stats = outcome.stats;
        self.last_ns = outcome.stats.ns;
        const receipts = api.slice(api.Receipt, outcome.receipts, if (outcome.receipts == null) 0 else txs.len);
        if (receipts.len != txs.len) return error.ReferenceFailed;
        return receiptsIn(arena, receipts);
    }

    /// The whole state: sorted by address, storage sorted by key, without zero slots and without accounts that
    /// have no nonce, balance, code and storage.
    pub fn dump(self: *Reference, arena: Allocator) Error![]types.Account {
        var state: api.State = .{};
        try self.check(self.engine.dump(self.handle, &state));
        return accountsIn(arena, api.slice(api.Account, state.accounts, state.count));
    }

    fn check(self: *Reference, failure: api.Failure) Error!void {
        const name = std.mem.span(failure orelse return);
        self.failure = name;
        if (std.mem.eql(u8, name, "OutOfMemory")) return error.OutOfMemory;
        if (std.mem.eql(u8, name, "NotIndependent")) return error.NotIndependent;
        return error.ReferenceFailed;
    }
};

/// `Reference` on several threads with Block-STM. The results are the same.
pub const Parallel = struct {
    reference: Reference,
    /// See `Reference.last_ns`.
    last_ns: u64 = 0,

    pub fn init(allocator: Allocator, fork: types.Fork, threads: u32) Error!Parallel {
        return open(allocator, fork, .{ .kind = .parallel, .threads = threads });
    }

    pub fn open(allocator: Allocator, fork: types.Fork, options: Options) Error!Parallel {
        return .{ .reference = try .open(allocator, fork, options) };
    }

    pub fn deinit(self: *Parallel) void {
        self.reference.deinit();
        self.* = undefined;
    }

    pub fn load(self: *Parallel, accounts: []const types.Account) Error!void {
        return self.reference.load(accounts);
    }

    pub fn execute(
        self: *Parallel,
        arena: Allocator,
        txs: []const types.Transaction,
        block: types.Block,
    ) Error![]types.Receipt {
        const receipts = try self.reference.execute(arena, txs, block);
        self.last_ns = self.reference.last_ns;
        return receipts;
    }

    pub fn dump(self: *Parallel, arena: Allocator) Error![]types.Account {
        return self.reference.dump(arena);
    }
};

/// Number of performance cores, the useful thread count of the parallel kinds. Null when the system does not
/// tell.
pub fn performanceCores() ?u32 {
    var count: c_int = 0;
    var size: usize = @sizeOf(c_int);
    if (std.c.sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, null, 0) != 0) return null;
    return std.math.cast(u32, count);
}

/// The configuration of a kind in one line, for reports.
pub fn describe(kind: Kind) []const u8 {
    const common = "ReleaseFast, native CPU, fused dispatch (default profile), 24576 schedules / 1 GiB cache";
    const jit = common ++ ", Tier 2 native code (self_gas admission, synchronous)";
    return switch (kind) {
        .serial => "Guillotine tx_runner.executeTx, 1 thread, " ++ common,
        .serial_jit => "Guillotine tx_runner.executeTx, 1 thread, " ++ jit,
        .parallel => "Guillotine Block-STM (src/block), " ++ common,
        .parallel_jit => "Guillotine Block-STM (src/block), " ++ jit,
        .shards => "Guillotine, one Evm per thread on groups of senders, " ++ common,
        .shards_jit => "Guillotine, one Evm per thread on groups of senders, " ++ jit,
        .minimal => "Guillotine MinimalEvm, 1 thread, no logs",
        .revm => "revm 30.2.0, 1 thread, CacheDB, release build with thin LTO for the native CPU",
    };
}

fn accountsOut(arena: Allocator, accounts: []const types.Account) ![]api.Account {
    const out = try arena.alloc(api.Account, accounts.len);
    for (out, accounts) |*target, *account| {
        const slots = try arena.alloc(api.Slot, account.storage.len);
        for (slots, account.storage) |*slot, source| {
            slot.* = .{ .key = api.word(source.key), .value = api.word(source.value) };
        }
        target.* = .{
            .address = account.address,
            .nonce = account.nonce,
            .balance = api.word(account.balance),
            .code = .from(account.code),
            .slots = slots.ptr,
            .slot_count = slots.len,
        };
    }
    return out;
}

fn accountsIn(arena: Allocator, accounts: []const api.Account) ![]types.Account {
    const out = try arena.alloc(types.Account, accounts.len);
    for (out, accounts) |*target, *account| {
        const source = api.slice(api.Slot, account.slots, account.slot_count);
        const slots = try arena.alloc(types.Slot, source.len);
        for (slots, source) |*slot, item| slot.* = .{ .key = api.int(item.key), .value = api.int(item.value) };
        target.* = .{
            .address = account.address,
            .nonce = account.nonce,
            .balance = api.int(account.balance),
            .code = try arena.dupe(u8, account.code.get()),
            .storage = slots,
        };
    }
    return out;
}

fn transactionsOut(arena: Allocator, txs: []const types.Transaction) ![]api.Transaction {
    const out = try arena.alloc(api.Transaction, txs.len);
    for (out, txs) |*target, *tx| {
        const accesses = try arena.alloc(api.Access, tx.access_list.len);
        for (accesses, tx.access_list) |*access, source| {
            const keys = try arena.alloc(api.Word, source.keys.len);
            for (keys, source.keys) |*key, value| key.* = api.word(value);
            access.* = .{ .address = source.address, .keys = keys.ptr, .key_count = keys.len };
        }
        target.* = .{
            .kind = @backingInt(tx.kind),
            .from = tx.from,
            .to = tx.to orelse @splat(0),
            .creates = @intFromBool(tx.to == null),
            .nonce = tx.nonce,
            .gas_limit = tx.gas_limit,
            .max_fee = api.word(tx.max_fee),
            .priority_fee = api.word(tx.priority_fee),
            .value = api.word(tx.value),
            .data = .from(tx.data),
            .accesses = accesses.ptr,
            .access_count = accesses.len,
        };
    }
    return out;
}

fn blockOut(block: *const types.Block) api.Block {
    return .{
        .coinbase = block.coinbase,
        .number = block.number,
        .timestamp = block.timestamp,
        .gas_limit = block.gas_limit,
        .chain_id = block.chain_id,
        .base_fee = api.word(block.base_fee),
        .blob_base_fee = api.word(block.blob_base_fee),
        .prevrandao = api.word(block.prevrandao),
        .hashes = block.hashes.ptr,
        .hash_count = block.hashes.len,
    };
}

fn receiptsIn(arena: Allocator, receipts: []const api.Receipt) ![]types.Receipt {
    const out = try arena.alloc(types.Receipt, receipts.len);
    for (out, receipts) |*target, *receipt| {
        const source = api.slice(api.Log, receipt.logs, receipt.log_count);
        const logs = try arena.alloc(types.Log, source.len);
        for (logs, source) |*log, *item| {
            const topics = try arena.alloc(u256, item.topic_count);
            for (topics, item.topics[0..topics.len]) |*topic, value| topic.* = api.int(value);
            log.* = .{ .address = item.address, .topics = topics, .data = try arena.dupe(u8, item.data.get()) };
        }
        target.* = .{
            .status = @fromBackingInt(@intCast(receipt.status)),
            .gas_used = receipt.gas_used,
            .gas_refund = receipt.gas_refund,
            .output = try arena.dupe(u8, receipt.output.get()),
            .logs = logs,
            .created = if (receipt.has_created != 0) receipt.created else null,
        };
    }
    return out;
}
