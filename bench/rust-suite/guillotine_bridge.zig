//! Zero-overhead C-ABI bridge exposing all Guillotine execution modes to
//! `bench/rust-suite/` for in-process apples-to-apples Rust benchmarking.
//!
//! Fairness invariants:
//! - Uses Guillotine's production `tx_runner.executeTxWithOptions` (full
//!   intrinsic gas, nonce, balance, refund, coinbase credit, DB commit).
//! - Gas checks and balance checks are ENABLED.
//! - `gsuite_reset_db` runs outside the Rust timer to seed a fresh mutable
//!   `Database` (and for cold modes, reset empty caches without warming).
//! - `gsuite_exec` runs inside the Rust timer and returns `success`, `gas_used`,
//!   `output` bytes (for SHA-256 parity verification), and JIT frame counters.
const std = @import("std");
const evm = @import("guillotine");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const Address = voltaire.Address;
const tx_runner = evm.tx_runner;

pub const Mode = enum(u8) {
    t0_cold = 0,
    t1_nofusion_nocache = 1,
    t1_fused_nocache = 2,
    t1_fused_cached = 3,
    t2_jit_cold = 4,
    t2_jit_warm = 5,
};

pub const Spec = enum(u8) {
    cancun = 0,
    osaka = 1,
};

pub const GStorageEntry = extern struct {
    slot: [32]u8,
    value: [32]u8,
};

pub const GAccount = extern struct {
    address: [20]u8,
    balance: [32]u8,
    nonce: u64,
    code_ptr: ?[*]const u8,
    code_len: usize,
    storage_ptr: ?[*]const GStorageEntry,
    storage_len: usize,
};

pub const GBlockEnv = extern struct {
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    base_fee: u64,
    chain_id: u64,
    coinbase: [20]u8,
    prev_randao: [32]u8,
};

pub const GTx = extern struct {
    from: [20]u8,
    to: [20]u8,
    has_to: u8,
    nonce: u64,
    gas_limit: u64,
    gas_price: [32]u8,
    value: [32]u8,
    input_ptr: ?[*]const u8,
    input_len: usize,
};

pub const GTxOutcome = extern struct {
    success: u8,
    gas_used: u64,
    output_ptr: ?[*]const u8,
    output_len: usize,
    jit_native_frames: u64,
    jit_interpreted_frames: u64,
    jit_compile_failures: u64,
};

fn EvmFor(
    comptime fork: evm.Hardfork,
    comptime enable_cold_tier0: bool,
    comptime enable_fusion: bool,
    comptime enable_keccak_cache: bool,
    comptime enable_jit: bool,
) type {
    return evm.Evm(.{
        .eips = .{ .hardfork = fork },
        .enable_cold_tier0 = enable_cold_tier0,
        .enable_fusion = enable_fusion,
        .enable_keccak_cache = enable_keccak_cache,
        .dispatch_cache_entries = 2048,
        .enable_jit = enable_jit,
        .jit_hot_threshold = 0,
        .track_state_dump = false,
        .tracer_config = .disabled,
        .block_gas_limit = std.math.maxInt(i64),
        .memory_limit = 64 * 1024 * 1024,
        .loop_quota = 300_000_000,
    });
}

fn readU256BE(bytes: [32]u8) u256 {
    return std.mem.readInt(u256, &bytes, .big);
}

fn makeBlockInfo(env: GBlockEnv) evm.BlockInfo {
    var bi = evm.BlockInfo.init();
    bi.chain_id = env.chain_id;
    bi.number = env.number;
    bi.timestamp = env.timestamp;
    bi.difficulty = 0;
    bi.gas_limit = env.gas_limit;
    bi.coinbase = Address{ .bytes = env.coinbase };
    bi.base_fee = env.base_fee;
    bi.prev_randao = env.prev_randao;
    return bi;
}

const OwnedSlot = struct { slot: u256, value: u256 };

const OwnedAccount = struct {
    address: [20]u8,
    balance: u256,
    nonce: u64,
    code: []const u8,
    slots: []const OwnedSlot,
};

const OwnedPrestate = struct {
    accounts: []OwnedAccount,

    fn fromRaw(ptr: ?[*]const GAccount, len: usize) !OwnedPrestate {
        const accounts = try allocator.alloc(OwnedAccount, len);
        var built: usize = 0;
        errdefer {
            for (accounts[0..built]) |a| {
                if (a.code.len > 0) allocator.free(a.code);
                if (a.slots.len > 0) allocator.free(a.slots);
            }
            allocator.free(accounts);
        }
        if (len == 0) return .{ .accounts = accounts };
        const raw = ptr.?[0..len];
        for (raw, 0..) |acc, i| {
            const code = if (acc.code_len > 0)
                try allocator.dupe(u8, acc.code_ptr.?[0..acc.code_len])
            else
                &[_]u8{};
            errdefer if (code.len > 0) allocator.free(code);
            const slots = try allocator.alloc(OwnedSlot, acc.storage_len);
            if (acc.storage_len > 0) {
                for (acc.storage_ptr.?[0..acc.storage_len], 0..) |st, j| {
                    slots[j] = .{ .slot = readU256BE(st.slot), .value = readU256BE(st.value) };
                }
            }
            accounts[i] = .{
                .address = acc.address,
                .balance = readU256BE(acc.balance),
                .nonce = acc.nonce,
                .code = code,
                .slots = slots,
            };
            built += 1;
        }
        return .{ .accounts = accounts };
    }

    fn deinit(self: *OwnedPrestate) void {
        for (self.accounts) |a| {
            if (a.code.len > 0) allocator.free(a.code);
            if (a.slots.len > 0) allocator.free(a.slots);
        }
        allocator.free(self.accounts);
    }

    fn seedDatabase(self: *const OwnedPrestate, db: *evm.Database) !void {
        const zero_hash: [32]u8 = @splat(0);
        for (self.accounts) |acc| {
            const code_hash = if (acc.code.len > 0) try db.set_code(acc.code) else zero_hash;
            try db.set_account(acc.address, .{
                .balance = acc.balance,
                .nonce = acc.nonce,
                .code_hash = code_hash,
                .storage_root = zero_hash,
            });
            for (acc.slots) |kv| {
                try db.set_storage(acc.address, kv.slot, kv.value);
            }
        }
    }
};

fn HandleImpl(
    comptime fork: evm.Hardfork,
    comptime enable_cold_tier0: bool,
    comptime enable_fusion: bool,
    comptime enable_keccak_cache: bool,
    comptime enable_jit: bool,
    comptime is_cold: bool,
) type {
    const EvmType = EvmFor(fork, enable_cold_tier0, enable_fusion, enable_keccak_cache, enable_jit);
    return struct {
        const Self = @This();
        prestate: OwnedPrestate,
        block: evm.BlockInfo,
        tx: tx_runner.Transaction,
        tx_input: []const u8,
        tx_ctx: evm.TransactionContext,
        dummy_db: *evm.Database,
        run_db: *evm.Database,
        vm: *EvmType,
        last_output: ?[]u8 = null,

        fn create(env: GBlockEnv, accounts_ptr: ?[*]const GAccount, accounts_len: usize, raw_tx: GTx) !*Self {
            var prestate = try OwnedPrestate.fromRaw(accounts_ptr, accounts_len);
            errdefer prestate.deinit();

            const tx_input = if (raw_tx.input_len > 0)
                try allocator.dupe(u8, raw_tx.input_ptr.?[0..raw_tx.input_len])
            else
                &[_]u8{};
            errdefer if (tx_input.len > 0) allocator.free(tx_input);

            const block = makeBlockInfo(env);
            const gas_price = readU256BE(raw_tx.gas_price);
            const tx = tx_runner.Transaction{
                .tx_type = 0,
                .from = Address{ .bytes = raw_tx.from },
                .to = if (raw_tx.has_to != 0) Address{ .bytes = raw_tx.to } else null,
                .nonce = raw_tx.nonce,
                .gas_limit = raw_tx.gas_limit,
                .gas_price = gas_price,
                .max_fee_per_gas = gas_price,
                .max_priority_fee_per_gas = gas_price,
                .value = readU256BE(raw_tx.value),
                .input = tx_input,
                .disable_balance_check = false,
            };
            const tx_ctx = evm.TransactionContext{
                .gas_limit = tx.gas_limit,
                .coinbase = block.coinbase,
                .chain_id = @intCast(block.chain_id),
                .blob_base_fee = block.blob_base_fee,
            };

            const dummy_db = try allocator.create(evm.Database);
            errdefer allocator.destroy(dummy_db);
            dummy_db.* = evm.Database.init(allocator);
            errdefer dummy_db.deinit();

            const run_db = try allocator.create(evm.Database);
            errdefer allocator.destroy(run_db);
            run_db.* = evm.Database.init(allocator);
            errdefer run_db.deinit();

            const vm = try allocator.create(EvmType);
            errdefer allocator.destroy(vm);
            vm.* = try EvmType.init(allocator, dummy_db, block, tx_ctx, tx.gas_price, tx.from);
            errdefer vm.deinit();

            if (!is_cold) {
                // Pre-warm Tier 1 dispatch cache (and Tier 2 JIT cache for warm JIT)
                // on a disposable DB, matching evm2's PreparedBench::load.
                var warm_db = evm.Database.init(allocator);
                defer warm_db.deinit();
                try prestate.seedDatabase(&warm_db);
                vm.database = &warm_db;
                var warm_res = try tx_runner.executeTx(EvmType, allocator, vm, tx);
                warm_res.deinit(allocator);
                vm.database = dummy_db;
            }

            const h = try allocator.create(Self);
            h.* = .{
                .prestate = prestate,
                .block = block,
                .tx = tx,
                .tx_input = tx_input,
                .tx_ctx = tx_ctx,
                .dummy_db = dummy_db,
                .run_db = run_db,
                .vm = vm,
                .last_output = null,
            };
            return h;
        }

        fn resetDb(self: *Self) !void {
            if (self.last_output) |buf| {
                allocator.free(buf);
                self.last_output = null;
            }
            self.run_db.deinit();
            self.run_db.* = evm.Database.init(allocator);
            try self.prestate.seedDatabase(self.run_db);
            if (is_cold) {
                self.vm.deinit();
                self.vm.* = try EvmType.init(allocator, self.dummy_db, self.block, self.tx_ctx, self.tx.gas_price, self.tx.from);
            }
        }

        fn exec(self: *Self, out: *GTxOutcome) i32 {
            self.vm.database = self.run_db;
            self.vm.setBlockInfo(self.block);
            var native_before: u64 = 0;
            var interp_before: u64 = 0;
            var fail_before: u64 = 0;
            if (comptime enable_jit) {
                native_before = self.vm.jit_bridge.stats.native_frames;
                interp_before = self.vm.jit_bridge.stats.interpreted_frames;
                fail_before = self.vm.jit_bridge.stats.compile_failures;
            }
            var res = tx_runner.executeTxWithOptions(EvmType, allocator, self.vm, self.tx, .{
                .clone_output = true,
                .clone_logs = false,
            }) catch {
                self.vm.database = self.dummy_db;
                return -1;
            };
            self.vm.database = self.dummy_db;

            out.success = if (res.success) 1 else 0;
            out.gas_used = res.gas_used;
            if (res.output.len > 0) {
                const copy = allocator.dupe(u8, res.output) catch {
                    res.deinit(allocator);
                    return -2;
                };
                self.last_output = copy;
                out.output_ptr = copy.ptr;
                out.output_len = copy.len;
            } else {
                out.output_ptr = null;
                out.output_len = 0;
            }
            if (comptime enable_jit) {
                out.jit_native_frames = self.vm.jit_bridge.stats.native_frames - native_before;
                out.jit_interpreted_frames = self.vm.jit_bridge.stats.interpreted_frames - interp_before;
                out.jit_compile_failures = self.vm.jit_bridge.stats.compile_failures - fail_before;
            } else {
                out.jit_native_frames = 0;
                out.jit_interpreted_frames = 1;
                out.jit_compile_failures = 0;
            }
            res.deinit(allocator);
            return 0;
        }

        fn destroy(self: *Self) void {
            if (self.last_output) |buf| allocator.free(buf);
            self.vm.deinit();
            allocator.destroy(self.vm);
            self.run_db.deinit();
            allocator.destroy(self.run_db);
            self.dummy_db.deinit();
            allocator.destroy(self.dummy_db);
            if (self.tx_input.len > 0) allocator.free(self.tx_input);
            self.prestate.deinit();
            allocator.destroy(self);
        }
    };
}

const VTable = struct {
    reset_fn: *const fn (*anyopaque) i32,
    exec_fn: *const fn (*anyopaque, *GTxOutcome) i32,
    destroy_fn: *const fn (*anyopaque) void,
};

const OpaqueHandle = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
};

fn makeVTable(comptime T: type) *const VTable {
    return &struct {
        fn reset(raw: *anyopaque) i32 {
            const self: *T = @ptrCast(@alignCast(raw));
            self.resetDb() catch return -1;
            return 0;
        }
        fn exec(raw: *anyopaque, out: *GTxOutcome) i32 {
            const self: *T = @ptrCast(@alignCast(raw));
            return self.exec(out);
        }
        fn destroy(raw: *anyopaque) void {
            const self: *T = @ptrCast(@alignCast(raw));
            self.destroy();
        }
        const vt = VTable{ .reset_fn = reset, .exec_fn = exec, .destroy_fn = destroy };
    }.vt;
}

fn createTyped(
    comptime T: type,
    env: GBlockEnv,
    accounts_ptr: ?[*]const GAccount,
    accounts_len: usize,
    raw_tx: GTx,
) ?*OpaqueHandle {
    const inner = T.create(env, accounts_ptr, accounts_len, raw_tx) catch return null;
    const h = allocator.create(OpaqueHandle) catch {
        inner.destroy();
        return null;
    };
    h.* = .{ .ptr = inner, .vtable = makeVTable(T) };
    return h;
}

fn dispatchCreate(
    comptime fork: evm.Hardfork,
    mode: Mode,
    env: GBlockEnv,
    accounts_ptr: ?[*]const GAccount,
    accounts_len: usize,
    raw_tx: GTx,
) ?*OpaqueHandle {
    return switch (mode) {
        .t0_cold => createTyped(HandleImpl(fork, true, false, false, false, true), env, accounts_ptr, accounts_len, raw_tx),
        .t1_nofusion_nocache => createTyped(HandleImpl(fork, false, false, false, false, false), env, accounts_ptr, accounts_len, raw_tx),
        .t1_fused_nocache => createTyped(HandleImpl(fork, false, true, false, false, false), env, accounts_ptr, accounts_len, raw_tx),
        .t1_fused_cached => createTyped(HandleImpl(fork, false, true, true, false, false), env, accounts_ptr, accounts_len, raw_tx),
        .t2_jit_cold => createTyped(HandleImpl(fork, false, true, false, true, true), env, accounts_ptr, accounts_len, raw_tx),
        .t2_jit_warm => createTyped(HandleImpl(fork, false, true, false, true, false), env, accounts_ptr, accounts_len, raw_tx),
    };
}

export fn gsuite_prepare(
    spec_id: u8,
    mode_id: u8,
    env: *const GBlockEnv,
    accounts_ptr: ?[*]const GAccount,
    accounts_len: usize,
    raw_tx: *const GTx,
) ?*OpaqueHandle {
    const spec: Spec = switch (spec_id) {
        0 => .cancun,
        1 => .osaka,
        else => return null,
    };
    const mode: Mode = switch (mode_id) {
        0 => .t0_cold,
        1 => .t1_nofusion_nocache,
        2 => .t1_fused_nocache,
        3 => .t1_fused_cached,
        4 => .t2_jit_cold,
        5 => .t2_jit_warm,
        else => return null,
    };
    return switch (spec) {
        .cancun => dispatchCreate(.CANCUN, mode, env.*, accounts_ptr, accounts_len, raw_tx.*),
        .osaka => dispatchCreate(.OSAKA, mode, env.*, accounts_ptr, accounts_len, raw_tx.*),
    };
}

export fn gsuite_reset_db(handle: *OpaqueHandle) i32 {
    return handle.vtable.reset_fn(handle.ptr);
}

export fn gsuite_exec(handle: *OpaqueHandle, out: *GTxOutcome) i32 {
    return handle.vtable.exec_fn(handle.ptr, out);
}

export fn gsuite_destroy(handle: ?*OpaqueHandle) void {
    const h = handle orelse return;
    h.vtable.destroy_fn(h.ptr);
    allocator.destroy(h);
}
