//! C ABI over one long-lived Guillotine engine that is fed contracts it has not
//! seen. The suite bridge cannot do this: its Tier 1 handles run the workload
//! once inside `gsuite_prepare`, and its cold handles rebuild the whole engine
//! before every sample.
//!
//! Untimed by the caller: `fs_load` (copies the case, hashes and stores code) and
//! `fs_reset` (reseeds the database). Timed by the caller: `fs_call` only.
//! The dispatch cache lives as long as the engine, so the first `fs_call` after a
//! `fs_load` of new code pays for analysis and later calls do not.
const std = @import("std");
const evm = @import("evm");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const runner = evm.tx_runner;
const Address = voltaire.Address;

pub const Slot = extern struct { key: [32]u8, value: [32]u8 };

pub const RawAccount = extern struct {
    address: [20]u8,
    balance: [32]u8,
    nonce: u64,
    code: ?[*]const u8,
    code_len: usize,
    slots: ?[*]const Slot,
    slots_len: usize,
};

pub const RawCase = extern struct {
    number: u64,
    timestamp: u64,
    block_gas_limit: u64,
    base_fee: u64,
    chain_id: u64,
    coinbase: [20]u8,
    prevrandao: [32]u8,
    accounts: ?[*]const RawAccount,
    accounts_len: usize,
    from: [20]u8,
    to: [20]u8,
    nonce: u64,
    gas_limit: u64,
    gas_price: [32]u8,
    value: [32]u8,
    input: ?[*]const u8,
    input_len: usize,
};

pub const Outcome = extern struct {
    success: u8,
    gas_used: u64,
    output: ?[*]const u8,
    output_len: usize,
};

/// Return codes shared by every entry point.
const ok: i32 = 0;
const failed: i32 = -1;

fn word(bytes: [32]u8) u256 {
    return std.mem.readInt(u256, &bytes, .big);
}

fn slice(comptime T: type, ptr: ?[*]const T, len: usize) []const T {
    if (len == 0) return &.{};
    return ptr.?[0..len];
}

fn Engine(comptime fork: evm.Hardfork, comptime adaptive: bool) type {
    // Same limits as the suite bridge, so the two agree on warm speed.
    const Vm = evm.Evm(.{
        .eips = .{ .hardfork = fork },
        .enable_cold_tier0 = adaptive,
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
    return struct {
        const Self = @This();

        vm: Vm,
        idle: evm.Database,
        live: evm.Database,
        /// Owns every byte of the loaded case; reset as a whole by the next load.
        arena: std.heap.ArenaAllocator,
        accounts: []const RawAccount = &.{},
        block: evm.BlockInfo,
        tx: ?runner.Transaction = null,
        result: ?runner.TxResult = null,

        fn open() !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .vm = undefined,
                .idle = evm.Database.init(allocator),
                .live = evm.Database.init(allocator),
                .arena = .init(allocator),
                .block = evm.BlockInfo.init(),
            };
            errdefer self.idle.deinit();
            errdefer self.live.deinit();
            errdefer self.arena.deinit();
            const context = evm.TransactionContext{
                .gas_limit = self.block.gas_limit,
                .coinbase = self.block.coinbase,
                .chain_id = @intCast(self.block.chain_id),
                .blob_base_fee = self.block.blob_base_fee,
            };
            self.vm = try Vm.init(allocator, &self.idle, self.block, context, 0, .{ .bytes = @splat(0) });
            return self;
        }

        fn dropResult(self: *Self) void {
            if (self.result) |*held| held.deinit(allocator);
            self.result = null;
        }

        fn load(self: *Self, raw: *const RawCase) !void {
            self.dropResult();
            self.tx = null;
            self.accounts = &.{};
            if (!self.arena.reset(.retain_capacity)) return error.OutOfMemory;
            const arena = self.arena.allocator();
            const accounts = try arena.dupe(RawAccount, slice(RawAccount, raw.accounts, raw.accounts_len));
            for (accounts) |*account| {
                account.code = (try arena.dupe(u8, slice(u8, account.code, account.code_len))).ptr;
                account.slots = (try arena.dupe(Slot, slice(Slot, account.slots, account.slots_len))).ptr;
            }
            const input = try arena.dupe(u8, slice(u8, raw.input, raw.input_len));

            self.block = evm.BlockInfo.init();
            self.block.number = raw.number;
            self.block.timestamp = raw.timestamp;
            self.block.difficulty = 0;
            self.block.gas_limit = raw.block_gas_limit;
            self.block.base_fee = raw.base_fee;
            self.block.chain_id = raw.chain_id;
            self.block.coinbase = .{ .bytes = raw.coinbase };
            self.block.prev_randao = raw.prevrandao;

            const price = word(raw.gas_price);
            self.tx = .{
                .tx_type = 0,
                .from = Address{ .bytes = raw.from },
                .to = Address{ .bytes = raw.to },
                .nonce = raw.nonce,
                .gas_limit = raw.gas_limit,
                // A legacy transaction must leave the EIP-1559 caps unset, or
                // `validateTxEnvelope` answers `InvalidTransactionType`.
                .gas_price = price,
                .value = word(raw.value),
                .input = input,
                .disable_balance_check = false,
            };
            self.vm.origin = .{ .bytes = raw.from };
            self.vm.gas_price = price;
            self.vm.setBlockInfo(self.block);
            self.accounts = accounts;
            try self.reset();
        }

        fn reset(self: *Self) !void {
            self.dropResult();
            self.live.deinit();
            self.live = evm.Database.init(allocator);
            const zero: [32]u8 = @splat(0);
            for (self.accounts) |account| {
                const code = slice(u8, account.code, account.code_len);
                try self.live.set_account(account.address, .{
                    .balance = word(account.balance),
                    .nonce = account.nonce,
                    .code_hash = if (code.len > 0) try self.live.set_code(code) else zero,
                    .storage_root = zero,
                });
                for (slice(Slot, account.slots, account.slots_len)) |slot| {
                    try self.live.set_storage(account.address, word(slot.key), word(slot.value));
                }
            }
        }

        fn call(self: *Self, out: *Outcome) !void {
            const tx = self.tx orelse return error.NothingLoaded;
            self.vm.database = &self.live;
            defer self.vm.database = &self.idle;
            self.result = try runner.executeTxWithOptions(Vm, allocator, &self.vm, tx, .{
                .clone_output = true,
                .clone_logs = false,
            });
            const held = &self.result.?;
            out.* = .{
                .success = @intFromBool(held.success),
                .gas_used = held.gas_used,
                .output = held.output.ptr,
                .output_len = held.output.len,
            };
        }

        fn close(self: *Self) void {
            self.dropResult();
            self.vm.deinit();
            self.live.deinit();
            self.idle.deinit();
            self.arena.deinit();
            allocator.destroy(self);
        }
    };
}

/// One tag per compiled engine. `fork` 0 is Cancun and 1 is Osaka, `mode` 0 is the
/// default block-by-block tiering and 1 is the eager whole-contract schedule.
const Handle = union(enum) {
    cancun_adaptive: *Engine(.CANCUN, true),
    cancun_eager: *Engine(.CANCUN, false),
    osaka_adaptive: *Engine(.OSAKA, true),
    osaka_eager: *Engine(.OSAKA, false),
};

fn open(fork: u8, mode: u8) !*Handle {
    const handle = try allocator.create(Handle);
    errdefer allocator.destroy(handle);
    handle.* = switch (@as(u16, fork) << 8 | mode) {
        0x0000 => .{ .cancun_adaptive = try Engine(.CANCUN, true).open() },
        0x0001 => .{ .cancun_eager = try Engine(.CANCUN, false).open() },
        0x0100 => .{ .osaka_adaptive = try Engine(.OSAKA, true).open() },
        0x0101 => .{ .osaka_eager = try Engine(.OSAKA, false).open() },
        else => return error.UnknownEngine,
    };
    return handle;
}

export fn fs_open(fork: u8, mode: u8) ?*Handle {
    return open(fork, mode) catch |err| {
        std.log.err("fs_open({d}, {d}): {t}", .{ fork, mode, err });
        return null;
    };
}

export fn fs_load(handle: *Handle, raw: *const RawCase) i32 {
    switch (handle.*) {
        inline else => |engine| engine.load(raw) catch |err| {
            std.log.err("fs_load: {t}", .{err});
            return failed;
        },
    }
    return ok;
}

export fn fs_reset(handle: *Handle) i32 {
    switch (handle.*) {
        inline else => |engine| engine.reset() catch |err| {
            std.log.err("fs_reset: {t}", .{err});
            return failed;
        },
    }
    return ok;
}

export fn fs_call(handle: *Handle, out: *Outcome) i32 {
    switch (handle.*) {
        inline else => |engine| engine.call(out) catch |err| {
            std.log.err("fs_call: {t}", .{err});
            return failed;
        },
    }
    return ok;
}

export fn fs_close(handle: ?*Handle) void {
    const live = handle orelse return;
    switch (live.*) {
        inline else => |engine| engine.close(),
    }
    allocator.destroy(live);
}
