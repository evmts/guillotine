//! Thin C-ABI bridge exposing unmodified Guillotine `Evm` + `tx_runner` to
//! `alloy-rs/evm2`'s Criterion benchmark harness (`crates/cli/benches/evm.rs`).
//!
//! Fairness invariants:
//! - Uses Guillotine's production `tx_runner.executeTx` (full intrinsic gas,
//!   nonce, balance, refund, coinbase credit, EIP-161 pruning, DB commit).
//! - Gas checks and balance checks are ENABLED.
//! - Every timed transaction iteration runs against a fresh mutable `Database`
//!   cloned outside the timer (matching `evm2`'s `b.iter_batched` setup).
//! - 10-block mainnet replay creates a fresh `Evm` with an EMPTY `DispatchCache`
//!   (100% cold) inside the timer on every iteration.
const std = @import("std");
const evm = @import("guillotine");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const Address = voltaire.Address;
const Authorization = voltaire.Authorization.Authorization;
const tx_runner = evm.tx_runner;

const GStorageEntry = extern struct {
    slot: [32]u8,
    value: [32]u8,
};

const GAccount = extern struct {
    address: [20]u8,
    balance: [32]u8,
    nonce: u64,
    code_ptr: ?[*]const u8,
    code_len: usize,
    storage_ptr: ?[*]const GStorageEntry,
    storage_len: usize,
};

const GBlockEnv = extern struct {
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    base_fee: u64,
    blob_base_fee: u64,
    chain_id: u64,
    coinbase: [20]u8,
    prev_randao: [32]u8,
    difficulty: [32]u8,
    parent_beacon_root: [32]u8,
    has_parent_beacon_root: u8,
    parent_hash: [32]u8,
    has_parent_hash: u8,
    block_hash: [32]u8,
};

const GAccessListEntry = extern struct {
    address: [20]u8,
    keys_ptr: ?[*]const [32]u8,
    keys_len: usize,
};

const GAuthorization = extern struct {
    chain_id: [32]u8,
    address: [20]u8,
    nonce: u64,
    y_parity: u8,
    r: [32]u8,
    s: [32]u8,
};

const GTx = extern struct {
    tx_type: u8,
    from: [20]u8,
    to: [20]u8,
    has_to: u8,
    nonce: u64,
    has_nonce: u8,
    gas_limit: u64,
    gas_price: [32]u8,
    max_fee_per_gas: [32]u8,
    has_max_fee: u8,
    max_priority_fee_per_gas: [32]u8,
    value: [32]u8,
    input_ptr: ?[*]const u8,
    input_len: usize,
    access_list_ptr: ?[*]const GAccessListEntry,
    access_list_len: usize,
    blob_hashes_ptr: ?[*]const [32]u8,
    blob_hashes_len: usize,
    max_fee_per_blob_gas: [32]u8,
    has_max_fee_per_blob_gas: u8,
    auths_ptr: ?[*]const GAuthorization,
    auths_len: usize,
};

const GWithdrawal = extern struct {
    address: [20]u8,
    amount_wei: [32]u8,
};

const GBlock = extern struct {
    env: GBlockEnv,
    txs_ptr: ?[*]const GTx,
    txs_len: usize,
    withdrawals_ptr: ?[*]const GWithdrawal,
    withdrawals_len: usize,
};

const GTxOutcome = extern struct {
    success: u8,
    gas_used: u64,
    gas_pre_refund: u64,
    output_ptr: ?[*]const u8,
    output_len: usize,
    logs_count: u64,
    logs_digest: [32]u8,
};

const GJitStats = extern struct {
    native_frames: u64,
    interpreted_frames: u64,
    compile_failures: u64,
};

const GBlockHash = extern struct {
    block_number: u64,
    hash: [32]u8,
};

// Spec IDs passed from Rust:
// 0 = ISTANBUL, 1 = BERLIN, 2 = CANCUN, 3 = PRAGUE, 4 = OSAKA
fn EvmFor(comptime fork: evm.Hardfork, comptime enable_jit: bool, comptime enable_cold_tier0: bool) type {
    return evm.Evm(.{
        .eips = .{ .hardfork = fork },
        .enable_fusion = true,
        .enable_cold_tier0 = enable_cold_tier0,
        .dispatch_cache_entries = 2048,
        .enable_jit = enable_jit,
        .enable_keccak_cache = true,
        .tier_policy = .eager,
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
    bi.parent_hash = env.parent_hash;
    bi.timestamp = env.timestamp;
    bi.difficulty = readU256BE(env.difficulty);
    bi.gas_limit = env.gas_limit;
    bi.coinbase = Address{ .bytes = env.coinbase };
    bi.base_fee = env.base_fee;
    bi.prev_randao = env.prev_randao;
    bi.blob_base_fee = env.blob_base_fee;
    return bi;
}

const OwnedSlot = struct { slot: u256, value: u256 };

const OwnedPreAccount = struct {
    address: [20]u8,
    balance: u256,
    nonce: u64,
    code: []const u8,
    slots: []OwnedSlot,
};

const OwnedPrestate = struct {
    accounts: []OwnedPreAccount,

    fn fromRaw(raw_ptr: ?[*]const GAccount, raw_len: usize) !OwnedPrestate {
        const accounts = try allocator.alloc(OwnedPreAccount, raw_len);
        var built: usize = 0;
        errdefer {
            for (accounts[0..built]) |a| {
                if (a.code.len > 0) allocator.free(a.code);
                if (a.slots.len > 0) allocator.free(a.slots);
            }
            allocator.free(accounts);
        }
        const raw = if (raw_len > 0) raw_ptr.?[0..raw_len] else &[_]GAccount{};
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

fn computeLogsDigest(logs: anytype) [32]u8 {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    for (logs) |entry| {
        hasher.update(&entry.address.bytes);
        var len_be: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_be, entry.topics.len, .big);
        hasher.update(&len_be);
        for (entry.topics) |topic| {
            var t_be: [32]u8 = undefined;
            std.mem.writeInt(u256, &t_be, topic, .big);
            hasher.update(&t_be);
        }
        std.mem.writeInt(u64, &len_be, entry.data.len, .big);
        hasher.update(&len_be);
        hasher.update(entry.data);
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

const OwnedTx = struct {
    tx: tx_runner.Transaction,
    input: []const u8,
    access_list: []tx_runner.AccessListEntry,
    access_keys: [][]u256,
    blob_hashes: []const [32]u8,
    auths: []Authorization,

    fn fromRaw(raw: GTx) !OwnedTx {
        const input = if (raw.input_len > 0) try allocator.dupe(u8, raw.input_ptr.?[0..raw.input_len]) else &[_]u8{};
        errdefer if (input.len > 0) allocator.free(input);

        const access_list = try allocator.alloc(tx_runner.AccessListEntry, raw.access_list_len);
        errdefer allocator.free(access_list);
        const access_keys = try allocator.alloc([]u256, raw.access_list_len);
        var built_al: usize = 0;
        errdefer {
            for (access_keys[0..built_al]) |ks| if (ks.len > 0) allocator.free(ks);
            allocator.free(access_keys);
        }
        if (raw.access_list_len > 0) {
            for (raw.access_list_ptr.?[0..raw.access_list_len], 0..) |entry, i| {
                const ks = try allocator.alloc(u256, entry.keys_len);
                if (entry.keys_len > 0) {
                    for (entry.keys_ptr.?[0..entry.keys_len], 0..) |k, j| ks[j] = readU256BE(k);
                }
                access_keys[i] = ks;
                access_list[i] = .{ .address = Address{ .bytes = entry.address }, .storage_keys = ks };
                built_al += 1;
            }
        }

        const blob_hashes = if (raw.blob_hashes_len > 0)
            try allocator.dupe([32]u8, raw.blob_hashes_ptr.?[0..raw.blob_hashes_len])
        else
            &[_][32]u8{};
        errdefer if (blob_hashes.len > 0) allocator.free(blob_hashes);

        const auths = try allocator.alloc(Authorization, raw.auths_len);
        errdefer allocator.free(auths);
        if (raw.auths_len > 0) {
            for (raw.auths_ptr.?[0..raw.auths_len], 0..) |a, i| {
                const cid_u256 = readU256BE(a.chain_id);
                auths[i] = .{
                    .chain_id = if (cid_u256 <= std.math.maxInt(u64)) @intCast(cid_u256) else std.math.maxInt(u64),
                    .address = Address{ .bytes = a.address },
                    .nonce = a.nonce,
                    .v = a.y_parity,
                    .r = a.r,
                    .s = a.s,
                };
            }
        }

        const tx = tx_runner.Transaction{
            .tx_type = raw.tx_type,
            .from = Address{ .bytes = raw.from },
            .to = if (raw.has_to != 0) Address{ .bytes = raw.to } else null,
            .nonce = if (raw.has_nonce != 0) raw.nonce else null,
            .gas_limit = raw.gas_limit,
            .gas_price = readU256BE(raw.gas_price),
            .max_fee_per_gas = if (raw.has_max_fee != 0) readU256BE(raw.max_fee_per_gas) else null,
            .max_priority_fee_per_gas = readU256BE(raw.max_priority_fee_per_gas),
            .value = readU256BE(raw.value),
            .input = input,
            .access_list = access_list,
            .blob_hashes = blob_hashes,
            .max_fee_per_blob_gas = if (raw.has_max_fee_per_blob_gas != 0) readU256BE(raw.max_fee_per_blob_gas) else null,
            .authorizations = auths,
            .disable_balance_check = false,
        };
        return .{
            .tx = tx,
            .input = input,
            .access_list = access_list,
            .access_keys = access_keys,
            .blob_hashes = blob_hashes,
            .auths = auths,
        };
    }

    fn deinit(self: *OwnedTx) void {
        if (self.input.len > 0) allocator.free(self.input);
        for (self.access_keys) |ks| if (ks.len > 0) allocator.free(ks);
        allocator.free(self.access_keys);
        allocator.free(self.access_list);
        if (self.blob_hashes.len > 0) allocator.free(self.blob_hashes);
        allocator.free(self.auths);
    }
};

fn TxBenchHandle(comptime fork: evm.Hardfork, comptime enable_jit: bool) type {
    const EvmType = EvmFor(fork, enable_jit, false);
    return struct {
        const Self = @This();
        prestate: OwnedPrestate,
        block: evm.BlockInfo,
        owned_tx: OwnedTx,
        dummy_db: *evm.Database,
        vm: *EvmType,
        jit_stats: GJitStats,

        fn create(env: GBlockEnv, accounts_ptr: ?[*]const GAccount, accounts_len: usize, raw_tx: GTx) !*Self {
            var prestate = try OwnedPrestate.fromRaw(accounts_ptr, accounts_len);
            errdefer prestate.deinit();
            var owned_tx = try OwnedTx.fromRaw(raw_tx);
            errdefer owned_tx.deinit();
            const block = makeBlockInfo(env);

            const dummy_db = try allocator.create(evm.Database);
            errdefer allocator.destroy(dummy_db);
            dummy_db.* = evm.Database.init(allocator);
            errdefer dummy_db.deinit();

            const tx_ctx = evm.TransactionContext{
                .gas_limit = owned_tx.tx.gas_limit,
                .coinbase = block.coinbase,
                .chain_id = @intCast(block.chain_id),
                .blob_base_fee = block.blob_base_fee,
            };
            const vm = try allocator.create(EvmType);
            errdefer allocator.destroy(vm);
            vm.* = try EvmType.init(allocator, dummy_db, block, tx_ctx, owned_tx.tx.gas_price, owned_tx.tx.from);
            errdefer vm.deinit();

            // Pre-warm Tier 1 DispatchCache (and Tier 2 JitCache when enable_jit=true)
            // on a temporary cloned DB, keeping first-use analysis outside the timer —
            // identical to evm2's `legacy_jump_table()` / `compiler.jit()` in PreparedBench::load.
            var warm_db = evm.Database.init(allocator);
            defer warm_db.deinit();
            try prestate.seedDatabase(&warm_db);
            vm.database = &warm_db;
            var warm_res = try tx_runner.executeTx(EvmType, allocator, vm, owned_tx.tx);
            warm_res.deinit(allocator);
            vm.database = dummy_db;

            var stats = GJitStats{ .native_frames = 0, .interpreted_frames = 0, .compile_failures = 0 };
            if (comptime enable_jit) {
                stats.native_frames = vm.jit_bridge.stats.native_frames;
                stats.interpreted_frames = vm.jit_bridge.stats.interpreted_frames;
                stats.compile_failures = vm.jit_bridge.stats.compile_failures;
            }

            const h = try allocator.create(Self);
            h.* = .{
                .prestate = prestate,
                .block = block,
                .owned_tx = owned_tx,
                .dummy_db = dummy_db,
                .vm = vm,
                .jit_stats = stats,
            };
            return h;
        }

        fn destroy(self: *Self) void {
            self.vm.deinit();
            allocator.destroy(self.vm);
            self.dummy_db.deinit();
            allocator.destroy(self.dummy_db);
            self.owned_tx.deinit();
            self.prestate.deinit();
            allocator.destroy(self);
        }

        fn runOn(self: *Self, runner: *TxRunnerHandle, out_opt: ?*GTxOutcome) i32 {
            self.vm.database = &runner.db;
            self.vm.setBlockInfo(self.block);
            // Always clone output and logs symmetrically with evm2's `TxResult` (which always
            // materializes owned `output: Bytes` and `logs: Vec<Log>` during timed runs).
            var res = tx_runner.executeTxWithOptions(EvmType, allocator, self.vm, self.owned_tx.tx, .{
                .clone_output = true,
                .clone_logs = true,
            }) catch {
                self.vm.database = self.dummy_db;
                return -1;
            };
            self.vm.database = self.dummy_db;
            if (out_opt) |out| {
                runner.result = res;
                runner.has_result = true;
                out.success = if (res.success) 1 else 0;
                out.gas_used = res.gas_used;
                out.gas_pre_refund = res.gas_used + res.refund;
                out.output_ptr = if (res.output.len > 0) res.output.ptr else null;
                out.output_len = res.output.len;
                out.logs_count = res.logs.len;
                if (res.logs.len > 0) {
                    out.logs_digest = computeLogsDigest(res.logs);
                } else {
                    out.logs_digest = .{ 0xc5, 0xd2, 0x46, 0x01, 0x86, 0xf7, 0x23, 0x3c, 0x92, 0x7e, 0x7d, 0xb2, 0xdc, 0xc7, 0x03, 0xc0, 0xe5, 0x00, 0xb6, 0x53, 0xca, 0x82, 0x27, 0x3b, 0x7b, 0xfa, 0xd8, 0x04, 0x5d, 0x85, 0xa4, 0x70 };
                }
            } else {
                res.deinit(allocator);
            }
            return 0;
        }
    };
}

const TxPreparedOpaque = struct {
    spec_id: u8,
    enable_jit: u8,
    inner: *anyopaque,
    prestate: *const OwnedPrestate,
    jit_stats: GJitStats,
};

const TxRunnerHandle = struct {
    db: evm.Database,
    result: tx_runner.TxResult,
    has_result: bool,
};

export fn guillotine_bench_tx_prepared_new(
    spec_id: u8,
    enable_jit: u8,
    env: *const GBlockEnv,
    accounts_ptr: ?[*]const GAccount,
    accounts_len: usize,
    raw_tx: *const GTx,
    out_jit_stats: ?*GJitStats,
) ?*anyopaque {
    const use_jit = enable_jit != 0;
    const Pair = struct { inner: *anyopaque, prestate: *const OwnedPrestate, stats: GJitStats };
    const created: Pair = blk: {
        inline for ([_]struct { id: u8, fork: evm.Hardfork }{
            .{ .id = 0, .fork = .ISTANBUL },
            .{ .id = 1, .fork = .BERLIN },
            .{ .id = 2, .fork = .CANCUN },
            .{ .id = 3, .fork = .PRAGUE },
            .{ .id = 4, .fork = .OSAKA },
        }) |entry| {
            if (spec_id == entry.id) {
                if (use_jit) {
                    const H = TxBenchHandle(entry.fork, true);
                    const h = H.create(env.*, accounts_ptr, accounts_len, raw_tx.*) catch return null;
                    break :blk .{ .inner = h, .prestate = &h.prestate, .stats = h.jit_stats };
                } else {
                    const H = TxBenchHandle(entry.fork, false);
                    const h = H.create(env.*, accounts_ptr, accounts_len, raw_tx.*) catch return null;
                    break :blk .{ .inner = h, .prestate = &h.prestate, .stats = h.jit_stats };
                }
            }
        }
        return null;
    };
    const wrapper = allocator.create(TxPreparedOpaque) catch return null;
    wrapper.* = .{
        .spec_id = spec_id,
        .enable_jit = enable_jit,
        .inner = created.inner,
        .prestate = created.prestate,
        .jit_stats = created.stats,
    };
    if (out_jit_stats) |s| s.* = created.stats;
    return wrapper;
}

export fn guillotine_bench_tx_prepared_free(ptr: ?*anyopaque) void {
    const wrapper: *TxPreparedOpaque = @ptrCast(@alignCast(ptr orelse return));
    const use_jit = wrapper.enable_jit != 0;
    inline for ([_]struct { id: u8, fork: evm.Hardfork }{
        .{ .id = 0, .fork = .ISTANBUL },
        .{ .id = 1, .fork = .BERLIN },
        .{ .id = 2, .fork = .CANCUN },
        .{ .id = 3, .fork = .PRAGUE },
        .{ .id = 4, .fork = .OSAKA },
    }) |entry| {
        if (wrapper.spec_id == entry.id) {
            if (use_jit) {
                const H = TxBenchHandle(entry.fork, true);
                const h: *H = @ptrCast(@alignCast(wrapper.inner));
                h.destroy();
            } else {
                const H = TxBenchHandle(entry.fork, false);
                const h: *H = @ptrCast(@alignCast(wrapper.inner));
                h.destroy();
            }
            break;
        }
    }
    allocator.destroy(wrapper);
}

export fn guillotine_bench_tx_runner_new(prepared_ptr: ?*anyopaque) ?*anyopaque {
    const wrapper: *TxPreparedOpaque = @ptrCast(@alignCast(prepared_ptr orelse return null));
    const runner = allocator.create(TxRunnerHandle) catch return null;
    errdefer allocator.destroy(runner);
    runner.* = .{
        .db = evm.Database.init(allocator),
        .result = undefined,
        .has_result = false,
    };
    errdefer runner.db.deinit();
    wrapper.prestate.seedDatabase(&runner.db) catch return null;
    return runner;
}

export fn guillotine_bench_tx_runner_run(prepared_ptr: ?*anyopaque, runner_ptr: ?*anyopaque, out: ?*GTxOutcome) i32 {
    const wrapper: *TxPreparedOpaque = @ptrCast(@alignCast(prepared_ptr orelse return -1));
    const runner: *TxRunnerHandle = @ptrCast(@alignCast(runner_ptr orelse return -1));
    const use_jit = wrapper.enable_jit != 0;
    inline for ([_]struct { id: u8, fork: evm.Hardfork }{
        .{ .id = 0, .fork = .ISTANBUL },
        .{ .id = 1, .fork = .BERLIN },
        .{ .id = 2, .fork = .CANCUN },
        .{ .id = 3, .fork = .PRAGUE },
        .{ .id = 4, .fork = .OSAKA },
    }) |entry| {
        if (wrapper.spec_id == entry.id) {
            if (use_jit) {
                const H = TxBenchHandle(entry.fork, true);
                const h: *H = @ptrCast(@alignCast(wrapper.inner));
                return h.runOn(runner, out);
            } else {
                const H = TxBenchHandle(entry.fork, false);
                const h: *H = @ptrCast(@alignCast(wrapper.inner));
                return h.runOn(runner, out);
            }
        }
    }
    return -1;
}

export fn guillotine_bench_tx_runner_free(runner_ptr: ?*anyopaque) void {
    const runner: *TxRunnerHandle = @ptrCast(@alignCast(runner_ptr orelse return));
    if (runner.has_result) runner.result.deinit(allocator);
    runner.db.deinit();
    allocator.destroy(runner);
}

/// 100% COLD single-transaction execution (ZERO pre-analysis beforehand):
/// Creates a brand-new `Evm` with an EMPTY `DispatchCache` (using Guillotine's
/// default Tier 0 + block-by-block Tier 1), executes the full transaction, and
/// destroys the `Evm` — ALL inside the timed call.
export fn guillotine_bench_tx_cold_run(prepared_ptr: ?*anyopaque, runner_ptr: ?*anyopaque, out: ?*GTxOutcome) i32 {
    const wrapper: *TxPreparedOpaque = @ptrCast(@alignCast(prepared_ptr orelse return -1));
    const runner: *TxRunnerHandle = @ptrCast(@alignCast(runner_ptr orelse return -1));
    inline for ([_]struct { id: u8, fork: evm.Hardfork }{
        .{ .id = 0, .fork = .ISTANBUL },
        .{ .id = 1, .fork = .BERLIN },
        .{ .id = 2, .fork = .CANCUN },
        .{ .id = 3, .fork = .PRAGUE },
        .{ .id = 4, .fork = .OSAKA },
    }) |entry| {
        if (wrapper.spec_id == entry.id) {
            const ColdEvm = EvmFor(entry.fork, false, true);
            const H = TxBenchHandle(entry.fork, false);
            const h: *H = @ptrCast(@alignCast(wrapper.inner));
            const tx_ctx = evm.TransactionContext{
                .gas_limit = h.owned_tx.tx.gas_limit,
                .coinbase = h.block.coinbase,
                .chain_id = @intCast(h.block.chain_id),
                .blob_base_fee = h.block.blob_base_fee,
            };
            var vm: ColdEvm = undefined;
            vm.initInPlace(allocator, &runner.db, h.block, tx_ctx, h.owned_tx.tx.gas_price, h.owned_tx.tx.from) catch return -1;
            defer vm.deinit();
            var res = tx_runner.executeTxWithOptions(ColdEvm, allocator, &vm, h.owned_tx.tx, .{
                .clone_output = true,
                .clone_logs = true,
            }) catch return -1;
            if (out) |o| {
                runner.result = res;
                runner.has_result = true;
                o.success = if (res.success) 1 else 0;
                o.gas_used = res.gas_used;
                o.gas_pre_refund = res.gas_used + res.refund;
                o.output_ptr = if (res.output.len > 0) res.output.ptr else null;
                o.output_len = res.output.len;
                o.logs_count = res.logs.len;
                if (res.logs.len > 0) {
                    o.logs_digest = computeLogsDigest(res.logs);
                } else {
                    o.logs_digest = .{ 0xc5, 0xd2, 0x46, 0x01, 0x86, 0xf7, 0x23, 0x3c, 0x92, 0x7e, 0x7d, 0xb2, 0xdc, 0xc7, 0x03, 0xc0, 0xe5, 0x00, 0xb6, 0x53, 0xca, 0x82, 0x27, 0x3b, 0x7b, 0xfa, 0xd8, 0x04, 0x5d, 0x85, 0xa4, 0x70 };
                }
            } else {
                res.deinit(allocator);
            }
            return 0;
        }
    }
    return -1;
}

/// Compile raw EVM bytecode once from scratch via Guillotine Tier 2 JIT (zero cache).
export fn guillotine_bench_jit_compile(spec_id: u8, code_ptr: ?[*]const u8, code_len: usize) i32 {
    const code = if (code_len > 0) code_ptr.?[0..code_len] else &[_]u8{};
    inline for ([_]struct { id: u8, fork: evm.Hardfork }{
        .{ .id = 0, .fork = .ISTANBUL },
        .{ .id = 1, .fork = .BERLIN },
        .{ .id = 2, .fork = .CANCUN },
        .{ .id = 3, .fork = .PRAGUE },
        .{ .id = 4, .fork = .OSAKA },
    }) |entry| {
        if (spec_id == entry.id) {
            const EvmType = EvmFor(entry.fork, true, false);
            const Bridge = EvmType.JitBridge;
            var cache = Bridge.jit.JitCache.init(allocator, .{
                .capacity = 4,
                .hot_threshold = 1,
                .options = Bridge.options,
            }) catch return -1;
            defer cache.deinit();
            const key: [32]u8 = @splat(0x42);
            const prog = cache.lookup(&key, code) catch return -1;
            return if (prog != null) 1 else 0;
        }
    }
    return -1;
}

// ---------------------------------------------------------------------------
// 10-Block Mainnet Replay Support (`mainnet_25347446_25347455`)
// ---------------------------------------------------------------------------

const OwnedBlock = struct {
    env: GBlockEnv,
    txs: []OwnedTx,
    withdrawals: []tx_runner.Withdrawal,
};

const ReplayPrestateHandle = struct {
    spec_id: u8,
    prestate: OwnedPrestate,
    block_hashes: []const GBlockHash,
    blocks: []OwnedBlock,
};

const ReplayDbHandle = struct {
    db: evm.Database,
    hashes: std.AutoHashMapUnmanaged(u64, [32]u8),
};

export fn guillotine_bench_replay_prepared_new(
    spec_id: u8,
    accounts_ptr: ?[*]const GAccount,
    accounts_len: usize,
    hashes_ptr: ?[*]const GBlockHash,
    hashes_len: usize,
    blocks_ptr: ?[*]const GBlock,
    blocks_len: usize,
) ?*anyopaque {
    var prestate = OwnedPrestate.fromRaw(accounts_ptr, accounts_len) catch return null;
    errdefer prestate.deinit();

    const hashes = if (hashes_len > 0)
        allocator.dupe(GBlockHash, hashes_ptr.?[0..hashes_len]) catch return null
    else
        &[_]GBlockHash{};
    errdefer if (hashes.len > 0) allocator.free(hashes);

    const blocks = allocator.alloc(OwnedBlock, blocks_len) catch return null;
    var built_blocks: usize = 0;
    errdefer {
        for (blocks[0..built_blocks]) |*b| {
            for (b.txs) |*t| t.deinit();
            allocator.free(b.txs);
            allocator.free(b.withdrawals);
        }
        allocator.free(blocks);
    }

    const raw_blocks = if (blocks_len > 0) blocks_ptr.?[0..blocks_len] else &[_]GBlock{};
    for (raw_blocks, 0..) |rb, bi| {
        const txs = allocator.alloc(OwnedTx, rb.txs_len) catch return null;
        var built_txs: usize = 0;
        errdefer {
            for (txs[0..built_txs]) |*t| t.deinit();
            allocator.free(txs);
        }
        if (rb.txs_len > 0) {
            for (rb.txs_ptr.?[0..rb.txs_len], 0..) |rt, ti| {
                txs[ti] = OwnedTx.fromRaw(rt) catch return null;
                built_txs += 1;
            }
        }
        const withdrawals = allocator.alloc(tx_runner.Withdrawal, rb.withdrawals_len) catch return null;
        if (rb.withdrawals_len > 0) {
            for (rb.withdrawals_ptr.?[0..rb.withdrawals_len], 0..) |rw, wi| {
                withdrawals[wi] = .{
                    .address = Address{ .bytes = rw.address },
                    .amount_wei = readU256BE(rw.amount_wei),
                };
            }
        }
        blocks[bi] = .{
            .env = rb.env,
            .txs = txs,
            .withdrawals = withdrawals,
        };
        built_blocks += 1;
    }

    const h = allocator.create(ReplayPrestateHandle) catch return null;
    h.* = .{
        .spec_id = spec_id,
        .prestate = prestate,
        .block_hashes = hashes,
        .blocks = blocks,
    };
    return h;
}

export fn guillotine_bench_replay_prepared_free(ptr: ?*anyopaque) void {
    const h: *ReplayPrestateHandle = @ptrCast(@alignCast(ptr orelse return));
    for (h.blocks) |*b| {
        for (b.txs) |*t| t.deinit();
        allocator.free(b.txs);
        allocator.free(b.withdrawals);
    }
    allocator.free(h.blocks);
    if (h.block_hashes.len > 0) allocator.free(h.block_hashes);
    h.prestate.deinit();
    allocator.destroy(h);
}

export fn guillotine_bench_replay_db_clone(prepared_ptr: ?*anyopaque) ?*anyopaque {
    const h: *ReplayPrestateHandle = @ptrCast(@alignCast(prepared_ptr orelse return null));
    const dbh = allocator.create(ReplayDbHandle) catch return null;
    errdefer allocator.destroy(dbh);
    dbh.* = .{
        .db = evm.Database.init(allocator),
        .hashes = .{},
    };
    errdefer {
        dbh.hashes.deinit(allocator);
        dbh.db.deinit();
    }
    h.prestate.seedDatabase(&dbh.db) catch return null;
    for (h.block_hashes) |bh| {
        dbh.hashes.put(allocator, bh.block_number, bh.hash) catch return null;
    }
    return dbh;
}

export fn guillotine_bench_replay_db_free(db_ptr: ?*anyopaque) void {
    const dbh: *ReplayDbHandle = @ptrCast(@alignCast(db_ptr orelse return));
    dbh.hashes.deinit(allocator);
    dbh.db.deinit();
    allocator.destroy(dbh);
}

const BEACON_ROOTS_ADDR = Address{ .bytes = .{ 0x00, 0x0F, 0x3d, 0xf6, 0xD7, 0x32, 0x80, 0x7E, 0xf1, 0x31, 0x9f, 0xB7, 0xB8, 0xBb, 0x85, 0x22, 0xd0, 0xBe, 0xac, 0x02 } };
const HISTORY_STORAGE_ADDR = Address{ .bytes = .{ 0x00, 0x00, 0xF9, 0x08, 0x27, 0xF1, 0xC5, 0x3a, 0x10, 0xcb, 0x7A, 0x02, 0x33, 0x5B, 0x17, 0x53, 0x20, 0x00, 0x29, 0x35 } };
const WITHDRAWAL_REQ_ADDR = Address{ .bytes = .{ 0x00, 0x00, 0x09, 0x61, 0xEf, 0x48, 0x0E, 0xb5, 0x5e, 0x80, 0xD1, 0x9a, 0xd8, 0x35, 0x79, 0xA6, 0x4c, 0x00, 0x70, 0x02 } };
const CONSOLIDATION_REQ_ADDR = Address{ .bytes = .{ 0x00, 0x00, 0xBB, 0xdD, 0xC7, 0xCE, 0x48, 0x86, 0x42, 0xfb, 0x57, 0x9F, 0x8B, 0x00, 0xf3, 0xA5, 0x90, 0x00, 0x72, 0x51 } };

fn executeReplayFor(
    comptime fork: evm.Hardfork,
    h: *ReplayPrestateHandle,
    dbh: *ReplayDbHandle,
    out_txs_ptr: ?[*]GTxOutcome,
    out_txs_cap: usize,
    out_block_gas_ptr: ?[*]u64,
) i32 {
    const EvmType = EvmFor(fork, false, true);
    if (h.blocks.len == 0) return 0;

    const init_bi = makeBlockInfo(h.blocks[0].env);
    const tx_ctx = evm.TransactionContext{
        .gas_limit = init_bi.gas_limit,
        .coinbase = init_bi.coinbase,
        .chain_id = @intCast(init_bi.chain_id),
        .blob_base_fee = init_bi.blob_base_fee,
    };
    const vm = allocator.create(EvmType) catch return -1;
    defer allocator.destroy(vm);
    vm.initInPlace(allocator, &dbh.db, init_bi, tx_ctx, 0, voltaire.ZERO_ADDRESS) catch return -1;
    defer vm.deinit();

    var tx_cursor: usize = 0;
    var recent_hashes: [256][32]u8 = @splat(@as([32]u8, @splat(0)));

    for (h.blocks, 0..) |*blk, b_idx| {
        var bi = makeBlockInfo(blk.env);
        for (0..256) |k| {
            if (bi.number <= k) {
                recent_hashes[k] = @splat(0);
            } else {
                recent_hashes[k] = dbh.hashes.get(bi.number - 1 - k) orelse @as([32]u8, @splat(0));
            }
        }
        bi.block_hashes = &recent_hashes;
        vm.setBlockInfo(bi);

        if (bi.number > 0) {
            if (comptime fork.isAtLeast(.CANCUN)) {
                if (blk.env.has_parent_beacon_root != 0) {
                    tx_runner.runSystemCall(EvmType, vm, BEACON_ROOTS_ADDR, &blk.env.parent_beacon_root) catch |err| {
                        if (err != error.SystemContractMissing) return -2;
                    };
                }
            }
            if (comptime fork.isAtLeast(.PRAGUE)) {
                if (blk.env.has_parent_hash != 0) {
                    tx_runner.runSystemCall(EvmType, vm, HISTORY_STORAGE_ADDR, &blk.env.parent_hash) catch |err| {
                        if (err != error.SystemContractMissing) return -3;
                    };
                }
            }
        }

        var block_gas: u64 = 0;
        for (blk.txs) |*otx| {
            const want_logs = out_txs_ptr != null;
            var res = tx_runner.executeTxWithOptions(EvmType, allocator, vm, otx.tx, .{
                .clone_output = false,
                .clone_logs = want_logs,
            }) catch return -4;
            block_gas += res.gas_used;
            if (out_txs_ptr) |out_arr| {
                if (tx_cursor < out_txs_cap) {
                    out_arr[tx_cursor] = .{
                        .success = if (res.success) 1 else 0,
                        .gas_used = res.gas_used,
                        .gas_pre_refund = res.gas_used + res.refund,
                        .output_ptr = null,
                        .output_len = 0,
                        .logs_count = res.logs.len,
                        .logs_digest = computeLogsDigest(res.logs),
                    };
                }
                tx_cursor += 1;
            }
            res.deinit(allocator);
        }

        if (out_block_gas_ptr) |bg| bg[b_idx] = block_gas;

        if (comptime fork.isAtLeast(.SHANGHAI)) {
            tx_runner.applyWithdrawals(&dbh.db, blk.withdrawals) catch return -5;
        }
        if (comptime fork.isAtLeast(.PRAGUE)) {
            tx_runner.runSystemCall(EvmType, vm, WITHDRAWAL_REQ_ADDR, &.{}) catch |err| {
                if (err != error.SystemContractMissing) return -6;
            };
            tx_runner.runSystemCall(EvmType, vm, CONSOLIDATION_REQ_ADDR, &.{}) catch |err| {
                if (err != error.SystemContractMissing) return -7;
            };
        }

        dbh.hashes.put(allocator, bi.number, blk.env.block_hash) catch return -8;
    }
    return 0;
}

export fn guillotine_bench_replay_execute(
    prepared_ptr: ?*anyopaque,
    db_ptr: ?*anyopaque,
    out_txs_ptr: ?[*]GTxOutcome,
    out_txs_cap: usize,
    out_block_gas_ptr: ?[*]u64,
) i32 {
    const h: *ReplayPrestateHandle = @ptrCast(@alignCast(prepared_ptr orelse return -1));
    const dbh: *ReplayDbHandle = @ptrCast(@alignCast(db_ptr orelse return -1));
    inline for ([_]struct { id: u8, fork: evm.Hardfork }{
        .{ .id = 0, .fork = .ISTANBUL },
        .{ .id = 1, .fork = .BERLIN },
        .{ .id = 2, .fork = .CANCUN },
        .{ .id = 3, .fork = .PRAGUE },
        .{ .id = 4, .fork = .OSAKA },
    }) |entry| {
        if (h.spec_id == entry.id) {
            return executeReplayFor(entry.fork, h, dbh, out_txs_ptr, out_txs_cap, out_block_gas_ptr);
        }
    }
    return -1;
}
