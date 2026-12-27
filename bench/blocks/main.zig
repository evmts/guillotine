//! 100-block Ethereum mainnet replay benchmark (`zig build bench-blocks`).
//!
//! Executes a pinned contiguous range of real Ethereum mainnet blocks (default:
//! 26,498,000..26,498,099, Osaka) offline against pre-fetched pre-state,
//! running EIP-4788 beacon root + EIP-2935 history pre-block system calls,
//! all legacy / EIP-2930 / EIP-1559 / EIP-4844 / EIP-7702 transactions,
//! EIP-4895 withdrawals, then EIP-7002 and EIP-7251 request system calls,
//! while verifying per-transaction status and gas against mainnet receipts.
const std = @import("std");
const builtin = @import("builtin");
const evm = @import("guillotine");
const voltaire = @import("voltaire");
const blocks_options = @import("blocks_options");

pub const std_options: std.Options = .{ .log_level = .err };

pub const EvmConfig = evm.EvmConfig{
    .eips = .{ .hardfork = .OSAKA },
    .enable_fusion = true,
    .fusion_profile = evm.getBuildConfig().fusion_profile,
    .fusion_trace = evm.getBuildConfig().fusion_trace,
    .enable_keccak_cache = blocks_options.keccak_cache,
    .track_state_dump = false,
    .dispatch_cache_entries = 24576,
    .dispatch_cache_bytes = 1024 * 1024 * 1024,
    .loop_quota = 300_000_000,
    .tracer_config = .disabled,
};
pub const EvmType = evm.Evm(EvmConfig);
const Executor = evm.block.ParallelExecutor;
const SpeculativeDb = evm.block.SpeculativeDb;
/// `EvmConfig` with Tier 2 native execution (`--jit`). Uses the production
/// `EvmConfig` JIT admission defaults (`ski_rental_ticks`, `capacity = 256`).
pub const JitEvmConfig = blk: {
    var config = EvmConfig;
    config.enable_jit = true;
    break :blk config;
};
pub const JitEvmType = evm.Evm(JitEvmConfig);
const KcEvmConfig = blk: {
    var config = EvmConfig;
    config.enable_keccak_cache = true;
    break :blk config;
};
const KcEvmType = evm.Evm(KcEvmConfig);
const JitKcEvmConfig = blk: {
    var config = JitEvmConfig;
    config.enable_keccak_cache = true;
    break :blk config;
};
const JitKcEvmType = evm.Evm(JitKcEvmConfig);
const NoFusionEvmConfig = blk: {
    var config = EvmConfig;
    config.enable_fusion = false;
    break :blk config;
};
const NoFusionEvmType = evm.Evm(NoFusionEvmConfig);
const Tier1OnlyEvmConfig = blk: {
    var config = EvmConfig;
    config.enable_cold_tier0 = false;
    break :blk config;
};
const Tier1OnlyEvmType = evm.Evm(Tier1OnlyEvmConfig);

/// The `Evm` a Block-STM worker runs, for the serial configuration `base`.
fn WorkerEvmOf(comptime base: evm.EvmConfig) type {
    return evm.Evm(blk: {
        var config = base;
        config.DatabaseType = SpeculativeDb;
        // A limit above 64 MiB turns off the frame memory pool, whose 16 MiB
        // reservations are unmapped on the hot path: every unmap flushes the TLB of
        // all worker threads. Gas still bounds memory far below either limit.
        config.memory_limit = 128 * 1024 * 1024;
        break :blk config;
    });
}
pub const WorkerEvm = WorkerEvmOf(EvmConfig);
pub const JitWorkerEvm = WorkerEvmOf(JitEvmConfig);
const KcWorkerEvm = WorkerEvmOf(KcEvmConfig);
const JitKcWorkerEvm = WorkerEvmOf(JitKcEvmConfig);
const NoFusionWorkerEvm = WorkerEvmOf(NoFusionEvmConfig);
const Tier1OnlyWorkerEvm = WorkerEvmOf(Tier1OnlyEvmConfig);

/// The tier promotion configuration of one run. `policy` starts from the
/// production `EvmConfig.tier_policy`; the `--jit-*` flags override single fields.
pub const JitRuntimeConfig = struct {
    policy: evm.TierPolicy = .{},
    /// Tier 3 (LLVM) promotion of Tier 2 programs; needs `-Dllvm-jit=true`.
    tier3: Tier3Opts = .{},
};

/// Tier 3 (LLVM) command-line options; all off by default.
pub const Tier3Opts = struct {
    /// `--llvm-jit-threshold`: runs of a Tier 2 program before LLVM recompiles it. 0 is off.
    threshold: u32 = 0,
    /// `--llvm-jit-workers`: background compile threads; 0 compiles on the executing thread.
    workers: u8 = 0,
    /// `--llvm-jit-only`: LLVM is the only native tier.
    only: bool = false,
    /// `--llvm-jit-cost-weighted`: one more required run per 64 bytes of bytecode.
    cost_weighted: bool = false,
    /// `--llvm-jit-opt`: none, fast, o1, o2 or o3.
    opt: []const u8 = "fast",
    /// `--llvm-jit-pipeline`: an LLVM pass pipeline that replaces `opt`.
    pipeline: ?[]const u8 = null,
    /// `--llvm-jit-codegen`: none, less, default or aggressive.
    codegen: []const u8 = "default",
    /// `--llvm-jit-carry`: stack items a block may receive as SSA values (0 to 32).
    carry: u8 = 32,
    /// `--llvm-jit-guess`: guarded direct branches for guessed dynamic JUMP destinations.
    guess: bool = false,

    fn active(self: Tier3Opts) bool {
        return self.threshold != 0 or self.only;
    }

    fn config(self: Tier3Opts, comptime llvm: type) !llvm.Config {
        if (!self.active()) return .{};
        const opt = std.meta.stringToEnum(llvm.OptLevel, self.opt) orelse return error.UnknownLlvmOptLevel;
        const codegen = std.meta.stringToEnum(@TypeOf(@as(llvm.engine.Config, .{}).codegen), self.codegen) orelse
            return error.UnknownLlvmCodegenLevel;
        const pipeline: ?[:0]const u8 = if (self.pipeline) |text|
            try std.heap.page_allocator.dupeSentinel(u8, text, 0)
        else
            null;
        return .{
            .mode = if (self.threshold == 0) .off else if (self.workers == 0) .sync else .background,
            .threshold = @max(self.threshold, 1),
            .bytes_per_hit = if (self.cost_weighted) 64 else 0,
            .workers = @max(self.workers, 1),
            .standalone = self.only,
            .engine = .{
                .opt = opt,
                .pipeline = pipeline,
                .codegen = codegen,
                .preserve_stack = false,
                .carry_depth = self.carry,
                .guess_jumps = self.guess,
            },
        };
    }
};

/// Give a JIT-enabled `vm` its compiled-program cache under the runtime policy
/// `cfg`. Does nothing for an `Evm` without the JIT.
pub fn configureJitEx(comptime Vm: type, vm: *Vm, cfg: JitRuntimeConfig) !void {
    if (comptime Vm.JitBridge == void) return;
    const Bridge = Vm.JitBridge;
    if (comptime !Bridge.supported) return error.JitUnsupported;
    if (cfg.tier3.active() and !Bridge.jit.llvm.enabled) return error.LlvmJitNotBuilt;
    try cfg.policy.validate();
    var cache_config = Bridge.jit.jit_cache.Config.fromPolicy(cfg.policy, Bridge.options);
    // The database stores code under its keccak256.
    cache_config.content_addressed = true;
    cache_config.record_compile_timing = comptime Vm.jit_audit_enabled;
    cache_config.tier3 = try cfg.tier3.config(Bridge.jit.llvm);
    vm.jit_bridge.deinit();
    vm.jit_bridge.cache = try Bridge.jit.JitCache.init(vm.allocator, cache_config);
}

/// Legacy helper configuring call-count or cost-weighted JIT mode.
pub fn configureJit(comptime Vm: type, vm: *Vm, threshold: u32, capacity: usize, cost_weighted: bool) !void {
    return configureJitEx(Vm, vm, .{ .policy = .{
        .admission = .call_count,
        .call_threshold = threshold,
        .cache_capacity = capacity,
        .bytes_per_hit = if (cost_weighted) 128 else 0,
        .min_code_bytes = if (cost_weighted) 64 else 0,
    } });
}

/// Create a worker `Evm` in `allocator`, with its JIT cache when `W` has one.
fn createWorker(
    comptime W: type,
    allocator: std.mem.Allocator,
    db: *SpeculativeDb,
    info: evm.BlockInfo,
    context: evm.TransactionContext,
    jit_cfg: JitRuntimeConfig,
) !*W {
    const vm = try allocator.create(W);
    errdefer allocator.destroy(vm);
    vm.* = try W.init(allocator, db, info, context, 0, voltaire.ZERO_ADDRESS);
    errdefer vm.deinit();
    // Tier 3 serves the serial `Evm` only: a compile service per worker
    // would compile every hot contract once per thread.
    var worker_cfg = jit_cfg;
    worker_cfg.tier3 = .{};
    try configureJitEx(W, vm, worker_cfg);
    return vm;
}
pub const Address = voltaire.Address.Address;
pub const Account = evm.Account;
pub const Authorization = voltaire.Authorization.Authorization;

pub const SYSTEM_ADDRESS = Address{ .bytes = .{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe } };
pub const BEACON_ROOTS_ADDRESS = Address{ .bytes = .{ 0x00, 0x0f, 0x3d, 0xf6, 0xd7, 0x32, 0x80, 0x7e, 0xf1, 0x31, 0x9f, 0xb7, 0xb8, 0xbb, 0x85, 0x22, 0xd0, 0xbe, 0xac, 0x02 } };
pub const HISTORY_STORAGE_ADDRESS = Address{ .bytes = .{ 0x00, 0x00, 0xf9, 0x08, 0x27, 0xf1, 0xc5, 0x3a, 0x10, 0xcb, 0x7a, 0x02, 0x33, 0x5b, 0x17, 0x53, 0x20, 0x00, 0x29, 0x35 } };
pub const WITHDRAWAL_REQUEST_ADDRESS = Address{ .bytes = .{ 0x00, 0x00, 0x09, 0x61, 0xef, 0x48, 0x0e, 0xb5, 0x5e, 0x80, 0xd1, 0x9a, 0xd8, 0x35, 0x79, 0xa6, 0x4c, 0x00, 0x70, 0x02 } };
pub const CONSOLIDATION_REQUEST_ADDRESS = Address{ .bytes = .{ 0x00, 0x00, 0xbb, 0xdd, 0xc7, 0xce, 0x48, 0x86, 0x42, 0xfb, 0x57, 0x9f, 0x8b, 0x00, 0xf3, 0xa5, 0x90, 0x00, 0x72, 0x51 } };

const JsonAccessListEntry = struct {
    address: []const u8,
    storage_keys: [][]const u8 = &.{},
};

const JsonAuthorization = struct {
    chain_id: []const u8,
    address: []const u8,
    nonce: u64,
    y_parity: u8,
    r: []const u8,
    s: []const u8,
};

const JsonTx = struct {
    type: u8 = 0,
    from: []const u8,
    to: []const u8 = "",
    nonce: u64,
    gas: u64,
    gas_price: []const u8 = "0x0",
    max_fee_per_gas: []const u8 = "",
    max_priority_fee_per_gas: []const u8 = "",
    max_fee_per_blob_gas: []const u8 = "",
    value: []const u8 = "0x0",
    input: HexBytes = .{},
    access_list: []JsonAccessListEntry = &.{},
    blob_versioned_hashes: [][]const u8 = &.{},
    authorization_list: []JsonAuthorization = &.{},
    expected_gas_used: u64,
    expected_status: bool,
};

const JsonWithdrawal = struct {
    address: []const u8,
    amount_gwei: u64,
};

const JsonBlock = struct {
    number: u64,
    hash: []const u8,
    parent_hash: []const u8,
    timestamp: u64,
    coinbase: []const u8,
    gas_limit: u64,
    gas_used: u64,
    base_fee: []const u8,
    prev_randao: []const u8,
    excess_blob_gas: u64 = 0,
    blob_gas_used: u64 = 0,
    parent_beacon_block_root: []const u8 = "",
    withdrawals: []JsonWithdrawal = &.{},
    transactions: []JsonTx = &.{},
};

const JsonAccount = struct {
    address: []const u8,
    balance: []const u8,
    nonce: u64,
    code_id: usize = 0,
    first_block: u32 = 0,
    first_tx: u32 = 0,
    exact_pre_start: bool = false,
    storage: []JsonSlot = &.{},
};

/// Longest JSON string or number the loader accepts: no contract code or
/// calldata hex string comes near it.
const max_json_value_len: usize = 256 * 1024 * 1024;

/// A JSON hex string, decoded while it is parsed. The decoded bytes are owned
/// by the allocator the parse runs with; the hex text is never kept.
const HexBytes = struct {
    bytes: []u8 = &.{},

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!HexBytes {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        // A string that spans two reads of the file is assembled here and freed
        // on return. One that lies whole in the read buffer is decoded in place.
        var spanning = std.array_list.Managed(u8).init(std.heap.smp_allocator);
        defer spanning.deinit();
        const whole = try source.allocNextIntoArrayListMax(&spanning, .alloc_if_needed, options.max_value_len.?);
        const bytes = parseHexBytes(allocator, whole orelse spanning.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.UnexpectedToken,
        };
        return .{ .bytes = bytes };
    }
};

/// Like `HexBytes`, but appends `evm.Database.code_pad_len` zero bytes past
/// `bytes.len` so `Database.set_code_borrowed` can reference `bundle.codes`
/// directly without copying 135+ MiB of bytecode into `Database.code_pool`.
const PaddedHexBytes = struct {
    bytes: []u8 = &.{},

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!PaddedHexBytes {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        var spanning = std.array_list.Managed(u8).init(std.heap.smp_allocator);
        defer spanning.deinit();
        const whole = try source.allocNextIntoArrayListMax(&spanning, .alloc_if_needed, options.max_value_len.?);
        const bytes = parseHexBytesPadded(allocator, whole orelse spanning.items, evm.Database.code_pad_len) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.UnexpectedToken,
        };
        return .{ .bytes = bytes };
    }
};

/// One pre-state storage slot: `[slot, value]` or
/// `[slot, value, first_block, first_tx]`, decoded while it is parsed.
const JsonSlot = struct {
    slot: u256,
    val: u256,
    first_block: ?u32 = null,
    first_tx: ?u32 = null,

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!JsonSlot {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        var out: JsonSlot = .{
            .slot = try parseJsonHexWord(allocator, source, options),
            .val = try parseJsonHexWord(allocator, source, options),
        };
        if (try source.peekNextTokenType() == .number) out.first_block = try std.json.innerParse(u32, allocator, source, options);
        if (try source.peekNextTokenType() == .number) out.first_tx = try std.json.innerParse(u32, allocator, source, options);
        if (try source.next() != .array_end) return error.UnexpectedToken;
        return out;
    }
};

fn parseJsonHexWord(
    allocator: std.mem.Allocator,
    source: anytype,
    options: std.json.ParseOptions,
) std.json.ParseError(@TypeOf(source.*))!u256 {
    const text: []const u8 = switch (try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?)) {
        inline .string, .allocated_string => |hex| hex,
        else => return error.UnexpectedToken,
    };
    return parseHexU256(text) catch return error.UnexpectedToken;
}

/// Top-level fields of the bundle the loader reads. Others are skipped.
const BundleField = enum {
    chain_id,
    start_block,
    end_block,
    total_transactions,
    total_gas_used,
    ancestor_hashes,
    codes,
    accounts,
    blocks,
};

const AccessEntry = evm.tx_runner.AccessListEntry;

const Tx = struct {
    tx_type: u8,
    from: Address,
    to: ?Address,
    nonce: u64,
    gas: u64,
    gas_price: u128 align(8),
    max_fee_per_gas: ?u128 align(8),
    max_priority_fee_per_gas: u128 align(8),
    max_fee_per_blob_gas: ?u256 align(8) = null,
    value: u256 align(8),
    input: []u8,
    access_list: []AccessEntry,
    blob_hashes: [][32]u8,
    authorizations: []Authorization,
    expected_gas_used: u64,
    expected_status: bool,
};

const Withdrawal = struct {
    address: Address,
    amount_wei: u256,
};

const Block = struct {
    number: u64,
    hash: [32]u8,
    parent_hash: [32]u8,
    timestamp: u64,
    coinbase: Address,
    gas_limit: u64,
    gas_used: u64,
    base_fee: u64,
    prev_randao: [32]u8,
    excess_blob_gas: u64,
    blob_gas_used: u64,
    blob_base_fee: u64,
    beacon_root: ?[32]u8,
    withdrawals: []Withdrawal,
    txs: []Tx,
};

const StorageSlot = struct {
    addr: [20]u8,
    slot: u256 align(4),
    val: u256 align(4),
    first_block: u32,
    first_tx: u32,
};

const PreAccount = struct {
    address: [20]u8,
    balance: u256 align(4),
    nonce: u64,
    code_id: u32,
    first_block: u32,
    first_tx: u32,
    exact_pre_start: bool,
};

pub const TruePrestate = struct {
    code_hashes: [][32]u8,
    accounts: []PreAccount,
    slots: []StorageSlot,
};

pub const Bundle = struct {
    chain_id: u64,
    start_block: u64,
    end_block: u64,
    total_txs: usize,
    total_gas_used: u64,
    ancestor_hashes: [256][32]u8,
    codes: [][]u8,
    codes_padded: bool = false,
    accounts: []PreAccount,
    slots: []StorageSlot,
    blocks: []Block,
    raw_account_count: usize = 0,
    prestate_allocator: ?std.mem.Allocator = null,

    pub fn releasePrestate(self: *Bundle) void {
        const alloc = self.prestate_allocator orelse return;
        if (self.accounts.len != 0) alloc.free(self.accounts);
        if (self.slots.len != 0) alloc.free(self.slots);
        self.accounts = &.{};
        self.slots = &.{};
        self.prestate_allocator = null;
    }
};

/// Most `--bundle` arguments one run accepts.
pub const max_bundles = 256;

pub const CliOpts = struct {
    /// The bundle to load: the last `--bundle`, or the stream's current one.
    bundle_path: []const u8 = ".cache/mainnet-blocks/26498000-26498099.json",
    /// Every `--bundle` in argument order. Two or more select the stream replay.
    bundle_paths: [max_bundles][]const u8 = @splat(""),
    bundle_count: usize = 0,
    /// Stream replay: leading blocks left out of the Realistic Warm window
    /// (null means the first bundle's blocks).
    realistic_warm_after: ?usize = null,
    iterations: usize = 3,
    threads: usize = 1,
    /// Microseconds an idle Block-STM worker polls before it parks (null keeps the pool default).
    spin_us: ?u64 = null,
    warmup: usize = 1,
    blob_update_fraction: u64 = 11684671,
    json_out: ?[]const u8 = null,
    dump_fusion_trace: ?[]const u8 = null,
    verbose_mismatches: usize = 15,
    /// Run hot contracts as native code (Tier 2).
    jit: bool = false,
    /// Runtime JIT admission configuration.
    jit_cfg: JitRuntimeConfig = .{},
    jit_mode_explicit: bool = false,
    jit_min_bytes_explicit: bool = false,
    /// Maximum native JIT code bytes retained in MiB (for summary reporting).
    jit_max_mb: usize = 0,
    /// Opt-in Keccak-256 memoization cache (off by default for fair Keccak-OFF runs).
    keccak_cache: bool = false,
    /// Disable bytecode fusion optimizations (interpreter ablation).
    no_fusion: bool = false,
    /// Disable Tier 0 cold baseline interpreter (always compile Tier 1 dispatch).
    no_tier0: bool = false,
    /// Route each transaction through Guillotine's validating `tx_runner.executeTx`
    /// (full sender nonce, balance, fee-cap, and blob-fee checks) instead of Direct-Tx.
    validating_tx: bool = false,
};

pub fn nowNs(io: std.Io) u64 {
    const ts = std.Io.Timestamp.now(io, .awake);
    return @intCast(@max(ts.nanoseconds, 0));
}

/// CPU time this process has used, over all threads. Unlike `nowNs` it does not
/// advance while the scheduler runs another process on the benchmark's core.
pub fn cpuNs(io: std.Io) u64 {
    const ts = std.Io.Timestamp.now(io, .cpu_process);
    return @intCast(@max(ts.nanoseconds, 0));
}

fn trimHex(s: []const u8) []const u8 {
    var t = std.mem.trim(u8, s, " \t\n\r");
    if (std.mem.startsWith(u8, t, "0x") or std.mem.startsWith(u8, t, "0X")) t = t[2..];
    return t;
}

fn parseHexU256(s: []const u8) !u256 {
    const h = trimHex(s);
    if (h.len == 0) return 0;
    return std.fmt.parseInt(u256, h, 16);
}

fn parseHexU64(s: []const u8) !u64 {
    const h = trimHex(s);
    if (h.len == 0) return 0;
    return std.fmt.parseInt(u64, h, 16);
}

fn parseHexBytes(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    return parseHexBytesPadded(allocator, s, 0);
}

fn parseHexBytesPadded(allocator: std.mem.Allocator, s: []const u8, pad_len: usize) ![]u8 {
    const h = trimHex(s);
    if (h.len == 0) {
        if (pad_len == 0) return allocator.alloc(u8, 0);
        const z = try allocator.alloc(u8, pad_len);
        @memset(z, 0);
        return z[0..0];
    }
    if (h.len % 2 == 1) {
        const padded = try std.heap.smp_allocator.alloc(u8, h.len + 1);
        defer std.heap.smp_allocator.free(padded);
        padded[0] = 48;
        @memcpy(padded[1..], h);
        const raw_len = padded.len / 2;
        const buf = try allocator.alloc(u8, raw_len + pad_len);
        _ = try std.fmt.hexToBytes(buf[0..raw_len], padded);
        if (pad_len > 0) @memset(buf[raw_len..], 0);
        return buf[0..raw_len];
    }
    const raw_len = h.len / 2;
    const buf = try allocator.alloc(u8, raw_len + pad_len);
    _ = try std.fmt.hexToBytes(buf[0..raw_len], h);
    if (pad_len > 0) @memset(buf[raw_len..], 0);
    return buf[0..raw_len];
}

fn parseAddress(s: []const u8) ![20]u8 {
    const h = trimHex(s);
    var out: [20]u8 = @splat(0);
    if (h.len == 0) return out;
    if (h.len > 40) return error.InvalidAddress;
    var padded: [40]u8 = @splat(48);
    @memcpy(padded[40 - h.len ..], h);
    _ = try std.fmt.hexToBytes(&out, &padded);
    return out;
}

fn parseBytes32(s: []const u8) ![32]u8 {
    const h = trimHex(s);
    var out: [32]u8 = @splat(0);
    if (h.len == 0) return out;
    if (h.len > 64) return error.InvalidBytes32;
    var padded: [64]u8 = @splat(48);
    @memcpy(padded[64 - h.len ..], h);
    _ = try std.fmt.hexToBytes(&out, &padded);
    return out;
}

fn fakeExponential(factor: u128, numerator: u128, denominator: u128) u64 {
    var i: u128 = 1;
    var output: u128 = 0;
    var numerator_accum: u128 = factor * denominator;
    while (numerator_accum > 0) {
        output += numerator_accum;
        numerator_accum = (numerator_accum * numerator) / (denominator * i);
        i += 1;
    }
    const res = output / denominator;
    return if (res > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(res);
}

fn parseCli(args: []const []const u8) !CliOpts {
    var opts = CliOpts{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--bundle")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            if (opts.bundle_count == max_bundles) return error.TooManyBundles;
            opts.bundle_path = args[i];
            opts.bundle_paths[opts.bundle_count] = args[i];
            opts.bundle_count += 1;
        } else if (std.mem.eql(u8, a, "--realistic-warm-after")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.realistic_warm_after = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, a, "--threads")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            const threads = try std.fmt.parseInt(usize, args[i], 10);
            opts.threads = if (threads == 0) try std.Thread.getCpuCount() else threads;
        } else if (std.mem.eql(u8, a, "--spin-us")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.spin_us = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--iterations")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.iterations = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, a, "--warmup")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.warmup = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, a, "--blob-fraction")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.blob_update_fraction = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--json")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.json_out = args[i];
        } else if (std.mem.eql(u8, a, "--dump-fusion-trace")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.dump_fusion_trace = args[i];
        } else if (std.mem.eql(u8, a, "--jit")) {
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-mode")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            const m = args[i];
            if (std.mem.eql(u8, m, "call")) {
                opts.jit_cfg.policy.admission = .call_count;
                if (!opts.jit_min_bytes_explicit) opts.jit_cfg.policy.min_code_bytes = 0;
            } else if (std.mem.eql(u8, m, "gas")) {
                opts.jit_cfg.policy.admission = .self_gas;
            } else if (std.mem.eql(u8, m, "ski")) {
                opts.jit_cfg.policy.admission = .ski_rental_ticks;
            } else {
                return error.InvalidArgument;
            }
            opts.jit_mode_explicit = true;
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-cost-weighted")) {
            opts.jit = true;
            opts.jit_cfg.policy.admission = .call_count;
            opts.jit_cfg.policy.bytes_per_hit = 128;
            if (!opts.jit_min_bytes_explicit) opts.jit_cfg.policy.min_code_bytes = 64;
            opts.jit_mode_explicit = true;
        } else if (std.mem.eql(u8, a, "--jit-threshold")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.policy.call_threshold = try std.fmt.parseInt(u32, args[i], 10);
            if (!opts.jit_mode_explicit) {
                opts.jit_cfg.policy.admission = .call_count;
                if (!opts.jit_min_bytes_explicit) opts.jit_cfg.policy.min_code_bytes = 0;
            }
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-capacity")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.policy.cache_capacity = try std.fmt.parseInt(usize, args[i], 10);
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-min-bytes")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.policy.min_code_bytes = try std.fmt.parseInt(u32, args[i], 10);
            opts.jit_min_bytes_explicit = true;
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-gas-min")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.policy.gas_min = try std.fmt.parseInt(u64, args[i], 10);
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-gas-per-byte")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.policy.gas_per_byte = try std.fmt.parseInt(u64, args[i], 10);
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-ski-mult")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.policy.ski_mult_x10 = try std.fmt.parseInt(u32, args[i], 10);
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-compile-floor")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.policy.compile_floor_bytes = try std.fmt.parseInt(u32, args[i], 10);
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-bg-workers") or std.mem.eql(u8, a, "--jit-async")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            const workers = try std.fmt.parseInt(u8, args[i], 10);
            opts.jit_cfg.policy.compile = if (workers == 0) .sync else .{ .background = workers };
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-async-mult")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.policy.async_ski_mult_x10 = try std.fmt.parseInt(u32, args[i], 10);
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--no-jit-templates")) {
            opts.jit_cfg.policy.enable_templates = false;
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-templates")) {
            opts.jit_cfg.policy.enable_templates = true;
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-max-mb")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            const mb = try std.fmt.parseInt(usize, args[i], 10);
            opts.jit_cfg.policy.max_native_bytes = std.math.mul(usize, mb, 1024 * 1024) catch return error.InvalidArgument;
            opts.jit_max_mb = mb;
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-max-code-bytes")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.policy.max_code_bytes = try std.fmt.parseInt(u32, args[i], 10);
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--jit-gas-shift")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.policy.gas_weight_shift = try std.fmt.parseInt(u6, args[i], 10);
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--llvm-jit-threshold")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.tier3.threshold = try std.fmt.parseInt(u32, args[i], 10);
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--llvm-jit-workers")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.tier3.workers = try std.fmt.parseInt(u8, args[i], 10);
        } else if (std.mem.eql(u8, a, "--llvm-jit-only")) {
            opts.jit_cfg.tier3.only = true;
            opts.jit = true;
        } else if (std.mem.eql(u8, a, "--llvm-jit-cost-weighted")) {
            opts.jit_cfg.tier3.cost_weighted = true;
        } else if (std.mem.eql(u8, a, "--llvm-jit-opt")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.tier3.opt = args[i];
        } else if (std.mem.eql(u8, a, "--llvm-jit-pipeline")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.tier3.pipeline = args[i];
        } else if (std.mem.eql(u8, a, "--llvm-jit-codegen")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.tier3.codegen = args[i];
        } else if (std.mem.eql(u8, a, "--llvm-jit-guess")) {
            opts.jit_cfg.tier3.guess = true;
        } else if (std.mem.eql(u8, a, "--llvm-jit-carry")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.jit_cfg.tier3.carry = try std.fmt.parseInt(u8, args[i], 10);
        } else if (std.mem.eql(u8, a, "--keccak-cache")) {
            opts.keccak_cache = true;
        } else if (std.mem.eql(u8, a, "--no-fusion")) {
            opts.no_fusion = true;
        } else if (std.mem.eql(u8, a, "--no-tier0")) {
            opts.no_tier0 = true;
        } else if (std.mem.eql(u8, a, "--validating-tx")) {
            opts.validating_tx = true;
        } else if (std.mem.eql(u8, a, "--verbose-mismatches")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.verbose_mismatches = try std.fmt.parseInt(usize, args[i], 10);
        } else {
            return error.UnknownArgument;
        }
    }
    if (opts.iterations == 0) return error.NoIterations;
    if ((opts.jit or opts.keccak_cache) and (opts.no_fusion or opts.no_tier0)) {
        return error.UnsupportedOptionCombination;
    }
    if (opts.no_fusion and opts.no_tier0) {
        return error.UnsupportedOptionCombination;
    }
    return opts;
}

/// Read the bundle at `opts.bundle_path` into `arena`.
///
/// The file is 0.8 GiB of JSON, most of it hex. It is parsed as a stream and
/// every value is decoded as it is read: contract code and calldata go straight
/// from the read buffer into `arena`, and each account and block is converted
/// and its JSON form dropped before the next one is read. The load therefore
/// holds the decoded bundle plus one account or block of scratch, never the
/// file text or a tree of the whole document.
pub fn loadBundle(arena: std.mem.Allocator, io: std.Io, opts: CliOpts) !Bundle {
    return loadBundleSplit(arena, null, io, opts);
}

fn loadBundleSplit(arena: std.mem.Allocator, prestate_alloc: ?std.mem.Allocator, io: std.Io, opts: CliOpts) !Bundle {
    const gpa = std.heap.smp_allocator;
    const pre_alloc = prestate_alloc orelse gpa;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var header = std.heap.ArenaAllocator.init(gpa);
    defer header.deinit();

    var file = try std.Io.Dir.cwd().openFile(io, opts.bundle_path, .{});
    defer file.close(io);
    const read_buffer = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(read_buffer);
    var file_reader = file.reader(io, read_buffer);
    var json = std.json.Reader.init(gpa, &file_reader.interface);
    defer json.deinit();
    const options: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
        .max_value_len = max_json_value_len,
        .allocate = .alloc_always,
    };

    var chain_id: ?u64 = null;
    var start_block: ?u64 = null;
    var end_block: ?u64 = null;
    var total_txs: ?usize = null;
    var total_gas_used: ?u64 = null;
    var ancestors: ?std.json.ArrayHashMap([]const u8) = null;
    var codes: ?[][]u8 = null;
    var accounts: std.ArrayList(PreAccount) = .empty;
    defer accounts.deinit(pre_alloc);
    var slots: std.ArrayList(StorageSlot) = .empty;
    defer slots.deinit(pre_alloc);
    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(gpa);
    var have_accounts = false;
    var have_blocks = false;

    if (try json.next() != .object_begin) return error.InvalidBundle;
    while (true) {
        _ = scratch.reset(.retain_capacity);
        const field = switch (try json.nextAllocMax(scratch.allocator(), .alloc_if_needed, 256)) {
            .object_end => break,
            inline .string, .allocated_string => |name| std.meta.stringToEnum(BundleField, name),
            else => return error.InvalidBundle,
        } orelse {
            try json.skipValue();
            continue;
        };
        switch (field) {
            .chain_id => chain_id = try std.json.innerParse(u64, scratch.allocator(), &json, options),
            .start_block => start_block = try std.json.innerParse(u64, scratch.allocator(), &json, options),
            .end_block => end_block = try std.json.innerParse(u64, scratch.allocator(), &json, options),
            .total_transactions => total_txs = try std.json.innerParse(usize, scratch.allocator(), &json, options),
            .total_gas_used => total_gas_used = try std.json.innerParse(u64, scratch.allocator(), &json, options),
            .ancestor_hashes => ancestors = try std.json.innerParse(std.json.ArrayHashMap([]const u8), header.allocator(), &json, options),
            .codes => codes = try loadCodes(arena, &json, options),
            .accounts => {
                try loadAccounts(pre_alloc, &scratch, &json, options, &accounts, &slots);
                have_accounts = true;
            },
            .blocks => {
                try loadBlocks(arena, gpa, &scratch, &json, options, opts, &blocks);
                have_blocks = true;
            },
        }
    }
    if (try json.next() != .end_of_document) return error.InvalidBundle;
    if (!have_accounts or !have_blocks) return error.InvalidBundle;

    const first_block = start_block orelse return error.InvalidBundle;
    const hashes = ancestors orelse return error.InvalidBundle;
    var ancestor_hashes: [256][32]u8 = @splat(@as([32]u8, @splat(0)));
    for (0..256) |idx| {
        if (first_block < idx + 1) break;
        var key_buf: [32]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{d}", .{first_block - 1 - idx}) catch return error.InvalidBundle;
        if (hashes.map.get(key)) |hex_hash| ancestor_hashes[idx] = try parseBytes32(hex_hash);
    }

    const raw_account_count = accounts.items.len;
    const out_accounts = if (prestate_alloc) |pa| try accounts.toOwnedSlice(pa) else try arena.dupe(PreAccount, accounts.items);
    errdefer if (prestate_alloc) |pa| pa.free(out_accounts);
    const out_slots = if (prestate_alloc) |pa| try slots.toOwnedSlice(pa) else try arena.dupe(StorageSlot, slots.items);
    errdefer if (prestate_alloc) |pa| pa.free(out_slots);
    return .{
        .chain_id = chain_id orelse return error.InvalidBundle,
        .start_block = first_block,
        .end_block = end_block orelse return error.InvalidBundle,
        .total_txs = total_txs orelse return error.InvalidBundle,
        .total_gas_used = total_gas_used orelse return error.InvalidBundle,
        .ancestor_hashes = ancestor_hashes,
        .codes = codes orelse return error.InvalidBundle,
        .codes_padded = true,
        .accounts = out_accounts,
        .slots = out_slots,
        .blocks = try arena.dupe(Block, blocks.items),
        .raw_account_count = raw_account_count,
        .prestate_allocator = prestate_alloc,
    };
}

/// The `codes` array: each hex string is decoded straight into `arena` with
/// `evm.Database.code_pad_len` trailing zero bytes for zero-copy borrowing.
fn loadCodes(arena: std.mem.Allocator, json: *std.json.Reader, options: std.json.ParseOptions) ![][]u8 {
    const parsed = try std.json.innerParse([]PaddedHexBytes, arena, json, options);
    // Code id 0 means "no code", so every bundle has at least that entry.
    if (parsed.len == 0) return error.InvalidBundle;
    const codes = try arena.alloc([]u8, parsed.len);
    for (parsed, codes) |code, *out| out.* = code.bytes;
    return codes;
}

/// The `accounts` array, one account at a time. `scratch` holds the JSON form
/// of the account being converted and is reset after each one.
fn loadAccounts(
    gpa: std.mem.Allocator,
    scratch: *std.heap.ArenaAllocator,
    json: *std.json.Reader,
    options: std.json.ParseOptions,
    accounts: *std.ArrayList(PreAccount),
    slots: *std.ArrayList(StorageSlot),
) !void {
    if (try json.next() != .array_begin) return error.InvalidBundle;
    while (try json.peekNextTokenType() != .array_end) {
        _ = scratch.reset(.retain_capacity);
        const ja = try std.json.innerParse(JsonAccount, scratch.allocator(), json, options);
        const addr = try parseAddress(ja.address);
        try accounts.append(gpa, .{
            .address = addr,
            .balance = try parseHexU256(ja.balance),
            .nonce = ja.nonce,
            .code_id = std.math.cast(u32, ja.code_id) orelse return error.InvalidBundle,
            .first_block = ja.first_block,
            .first_tx = ja.first_tx,
            .exact_pre_start = ja.exact_pre_start,
        });
        try slots.ensureUnusedCapacity(gpa, ja.storage.len);
        for (ja.storage) |slot| slots.appendAssumeCapacity(.{
            .addr = addr,
            .slot = slot.slot,
            .val = slot.val,
            .first_block = slot.first_block orelse ja.first_block,
            .first_tx = slot.first_tx orelse ja.first_tx,
        });
    }
    if (try json.next() != .array_end) return error.InvalidBundle;
}

/// The `blocks` array, one block at a time. Each block is converted into
/// `arena`; `scratch` holds its JSON form and is reset after each one.
fn loadBlocks(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    scratch: *std.heap.ArenaAllocator,
    json: *std.json.Reader,
    options: std.json.ParseOptions,
    opts: CliOpts,
    blocks: *std.ArrayList(Block),
) !void {
    if (try json.next() != .array_begin) return error.InvalidBundle;
    while (try json.peekNextTokenType() != .array_end) {
        _ = scratch.reset(.retain_capacity);
        const jblk = try std.json.innerParse(JsonBlock, scratch.allocator(), json, options);
        try blocks.append(gpa, try convertBlock(arena, jblk, opts));
    }
    if (try json.next() != .array_end) return error.InvalidBundle;
}

/// The run-time form of one parsed block, with every slice owned by `arena`.
fn convertBlock(arena: std.mem.Allocator, jblk: JsonBlock, opts: CliOpts) !Block {
    const withdrawals = try arena.alloc(Withdrawal, jblk.withdrawals.len);
    for (jblk.withdrawals, 0..) |jw, wi| {
        withdrawals[wi] = .{
            .address = .{ .bytes = try parseAddress(jw.address) },
            .amount_wei = @as(u256, jw.amount_gwei) * 1_000_000_000,
        };
    }

    const txs = try arena.alloc(Tx, jblk.transactions.len);
    for (jblk.transactions, 0..) |jtx, ti| txs[ti] = try convertTx(arena, jtx);

    return .{
        .number = jblk.number,
        .hash = try parseBytes32(jblk.hash),
        .parent_hash = try parseBytes32(jblk.parent_hash),
        .timestamp = jblk.timestamp,
        .coinbase = .{ .bytes = try parseAddress(jblk.coinbase) },
        .gas_limit = jblk.gas_limit,
        .gas_used = jblk.gas_used,
        .base_fee = try parseHexU64(jblk.base_fee),
        .prev_randao = try parseBytes32(jblk.prev_randao),
        .excess_blob_gas = jblk.excess_blob_gas,
        .blob_gas_used = jblk.blob_gas_used,
        .blob_base_fee = fakeExponential(1, jblk.excess_blob_gas, opts.blob_update_fraction),
        .beacon_root = if (jblk.parent_beacon_block_root.len > 0) try parseBytes32(jblk.parent_beacon_block_root) else null,
        .withdrawals = withdrawals,
        .txs = txs,
    };
}

/// The run-time form of one parsed transaction. Its calldata was decoded into
/// the block's scratch arena and is copied into `arena` here.
fn convertTx(arena: std.mem.Allocator, jtx: JsonTx) !Tx {
    const access_list = try arena.alloc(AccessEntry, jtx.access_list.len);
    for (jtx.access_list, 0..) |je, ei| {
        const keys = try arena.alloc(u256, je.storage_keys.len);
        for (je.storage_keys, 0..) |k, ki| keys[ki] = try parseHexU256(k);
        access_list[ei] = .{
            .address = .{ .bytes = try parseAddress(je.address) },
            .storage_keys = keys,
        };
    }

    const blob_hashes = try arena.alloc([32]u8, jtx.blob_versioned_hashes.len);
    for (jtx.blob_versioned_hashes, 0..) |h, hi| blob_hashes[hi] = try parseBytes32(h);

    const auths = try arena.alloc(Authorization, jtx.authorization_list.len);
    for (jtx.authorization_list, 0..) |ja, ai| {
        auths[ai] = .{
            .chain_id = try parseHexU64(ja.chain_id),
            .address = .{ .bytes = try parseAddress(ja.address) },
            .nonce = ja.nonce,
            .v = ja.y_parity,
            .r = try parseBytes32(ja.r),
            .s = try parseBytes32(ja.s),
        };
    }

    return .{
        .tx_type = jtx.type,
        .from = .{ .bytes = try parseAddress(jtx.from) },
        .to = if (jtx.to.len > 0) Address{ .bytes = try parseAddress(jtx.to) } else null,
        .nonce = jtx.nonce,
        .gas = jtx.gas,
        .gas_price = std.math.cast(u128, try parseHexU256(jtx.gas_price)) orelse return error.InvalidBundle,
        .max_fee_per_gas = if (jtx.max_fee_per_gas.len > 0) (std.math.cast(u128, try parseHexU256(jtx.max_fee_per_gas)) orelse return error.InvalidBundle) else null,
        .max_priority_fee_per_gas = if (jtx.max_priority_fee_per_gas.len > 0) (std.math.cast(u128, try parseHexU256(jtx.max_priority_fee_per_gas)) orelse return error.InvalidBundle) else 0,
        .max_fee_per_blob_gas = if (jtx.max_fee_per_blob_gas.len > 0) try parseHexU256(jtx.max_fee_per_blob_gas) else null,
        .value = try parseHexU256(jtx.value),
        .input = try arena.dupe(u8, jtx.input.bytes),
        .access_list = access_list,
        .blob_hashes = blob_hashes,
        .authorizations = auths,
        .expected_gas_used = jtx.expected_gas_used,
        .expected_status = jtx.expected_status,
    };
}

fn insertPreAccount(db: *evm.Database, codes: []const []u8, code_hashes: []const [32]u8, acc: PreAccount) !void {
    if (acc.balance == 0 and acc.nonce == 0 and acc.code_id == 0) return;
    var acct = Account.zero();
    acct.balance = acc.balance;
    acct.nonce = acc.nonce;
    if (acc.code_id > 0) {
        const code = codes[acc.code_id];
        if (code.len == 23 and code[0] == 0xef and code[1] == 0x01 and code[2] == 0x00) {
            var target: [20]u8 = undefined;
            @memcpy(&target, code[3..23]);
            acct.delegated_address = .{ .bytes = target };
        } else {
            acct.code_hash = code_hashes[acc.code_id];
        }
    }
    try db.set_account(acc.address, acct);
}

pub fn populateFromTruePrestate(db: *evm.Database, bundle: *const Bundle, pre: *const TruePrestate) !void {
    for (bundle.codes[1..], 1..) |code, idx| {
        if (code.len > 0) {
            if (bundle.codes_padded) {
                const padded: [:0]const u8 = code.ptr[0..code.len :0];
                try db.set_code_borrowed_hashed(pre.code_hashes[idx], padded);
            } else {
                _ = try db.set_code(code);
            }
        }
    }
    for (pre.accounts) |acc| {
        try insertPreAccount(db, bundle.codes, pre.code_hashes, acc);
    }
    for (pre.slots) |s| {
        if (s.val != 0) try db.set_storage(s.addr, s.slot, s.val);
    }
}

pub const ReplayStats = struct {
    elapsed_ns: u64,
    /// Process CPU time of the pass (`cpuNs`), summed over threads.
    cpu_ns: u64 = 0,
    realistic_warm_ns: u64 = 0,
    realistic_warm_gas: u64 = 0,
    reexecutions: u64,
    tx_count: usize,
    status_matches: usize,
    gas_matches: usize,
    exact_matches: usize,
    actual_gas_total: u64,
    expected_gas_total: u64,
    phases: Phases = .{},
};

pub fn runSystemCall(vm: anytype, target: Address, input: []const u8) !void {
    const acc = (try vm.database.get_account(target.bytes)) orelse return;
    if (std.mem.allEqual(u8, &acc.code_hash, 0) or std.mem.eql(u8, &acc.code_hash, &voltaire.EMPTY_CODE_HASH)) return;
    vm.resetForTx();
    vm.origin = SYSTEM_ADDRESS;
    vm.gas_price = 0;
    vm.context.gas_limit = 30_000_000;
    _ = vm.inner_call(.{ .call = .{
        .caller = SYSTEM_ADDRESS,
        .to = target,
        .value = 0,
        .input = input,
        .gas = 30_000_000,
    } });
    vm.resetForTx();
}

/// Osaka apply_body credits the entire withdrawal batch before either
/// request contract runs. Discovery and measured replay must see the same state.
fn finishBlock(vm: anytype, withdrawals: []const Withdrawal) !void {
    for (withdrawals) |w| {
        if (w.amount_wei == 0) continue;
        var acc = (try vm.database.get_account(w.address.bytes)) orelse Account.zero();
        acc.balance += w.amount_wei;
        try vm.database.set_account(w.address.bytes, acc);
    }
    try runSystemCall(vm, WITHDRAWAL_REQUEST_ADDRESS, &.{});
    try runSystemCall(vm, CONSOLIDATION_REQUEST_ADDRESS, &.{});
}

pub fn executeOneTx(
    allocator: std.mem.Allocator,
    db: anytype,
    vm: anytype,
    eips: evm.Eips,
    chain_id: u64,
    blk: *const Block,
    tx: *const Tx,
    recovered: []const ?Address,
) !Executor.Receipt {
    vm.resetForTx();

    const is_create = tx.to == null;
    const effective_price: u256 = if (tx.max_fee_per_gas) |max_fee| blk_p: {
        const cap = @as(u256, blk.base_fee) + @as(u256, tx.max_priority_fee_per_gas);
        break :blk_p @min(@as(u256, max_fee), cap);
    } else @as(u256, tx.gas_price);

    const tokens = eips.tokens_in_calldata(tx.input);
    var list_gas: u64 = 0;
    for (tx.access_list) |entry| {
        list_gas += 2400 + @as(u64, @intCast(entry.storage_keys.len)) * 1900;
    }
    list_gas += @as(u64, @intCast(tx.authorizations.len)) * 25_000;

    const intrinsic: u64 = @intCast(@as(u128, eips.intrinsic_gas_cost(is_create)) + eips.calldata_gas_cost(tokens, is_create, tx.input.len) + list_gas);
    const floor: u64 = eips.floor_gas_cost(tokens);
    const execution_gas: u64 = tx.gas -| intrinsic;

    const blob_fee: u256 = @as(u256, tx.blob_hashes.len) * 131_072 * @as(u256, blk.blob_base_fee);
    const upfront_cost: u256 = @as(u256, tx.gas) * effective_price + blob_fee;

    var sender = (try db.get_account(tx.from.bytes)) orelse Account.zero();
    sender.balance -|= upfront_cost;
    sender.nonce = tx.nonce + 1;
    try db.set_account(tx.from.bytes, sender);

    vm.origin = tx.from;
    vm.gas_price = effective_price;
    vm.context.gas_limit = tx.gas;
    vm.context.blob_versioned_hashes = tx.blob_hashes;
    vm.context.is_blob_transaction = tx.tx_type == 3;
    vm.context.max_fee_per_gas = if (tx.max_fee_per_gas) |f| @as(u256, f) else null;
    vm.context.max_priority_fee_per_gas = @as(u256, tx.max_priority_fee_per_gas);

    var auth_refund: u64 = 0;
    var success = false;
    var gas_left: u64 = 0;
    message: {
        if (tx.to) |to| {
            if (tx.authorizations.len == 0) {
                if (try vm.plainTransfer(tx.from, to, tx.value, execution_gas)) |result| {
                    success = result.success;
                    gas_left = result.gas_left;
                    break :message;
                }
            }
        }
        try vm.warmPrecompiles();
        try eips.pre_warm_transaction_addresses(&vm.access_list, tx.from, tx.to, blk.coinbase);
        for (tx.access_list) |entry| {
            try vm.access_list.pre_warm_addresses(&[_]Address{entry.address});
            for (entry.storage_keys) |k| _ = try vm.access_list.access_storage_slot(entry.address, k);
        }

        if (tx.authorizations.len > 0) {
            if (comptime @TypeOf(db) == *SpeculativeDb) {
                auth_refund = try Executor.applyAuthorizations(vm, db, eips, chain_id, tx.authorizations, recovered);
            } else {
                var unmetered: i64 = std.math.maxInt(i64);
                var proc = evm.AuthorizationProcessor{
                    .db = db,
                    .chain_id = chain_id,
                    .gas_remaining = &unmetered,
                    .eips = eips,
                };
                var applied = try proc.processAuthorizationListWithResults(allocator, tx.authorizations);
                defer applied.deinit(allocator);
                for (applied.results) |res| {
                    if (res.authority) |authority| try vm.access_list.pre_warm_addresses(&[_]Address{authority});
                }
                if (applied.refund > 0) auth_refund = @intCast(applied.refund);
            }
        }
        if (tx.to) |to| try vm.warmDelegatedTarget(to);

        if (tx.to) |to| {
            const res = vm.inner_call(.{ .call = .{
                .caller = tx.from,
                .to = to,
                .value = tx.value,
                .input = tx.input,
                .gas = execution_gas,
            } });
            success = res.success;
            gas_left = res.gas_left;
        } else {
            vm.tx_sender_nonce_incremented = true;
            const res = vm.inner_call(.{ .create = .{
                .caller = tx.from,
                .value = tx.value,
                .init_code = tx.input,
                .gas = execution_gas,
            } });
            success = res.success;
            gas_left = res.gas_left;
        }
    }
    if (vm.host_failure) |err| return err;

    var gas_used = tx.gas - gas_left;
    var refund_counter = auth_refund;
    if (success) refund_counter += vm.gas_refund_counter;
    gas_used -= @min(refund_counter, gas_used / 5);
    gas_used = @max(gas_used, floor);

    sender = (try db.get_account(tx.from.bytes)) orelse Account.zero();
    sender.balance += @as(u256, tx.gas - gas_used) * effective_price;
    try db.set_account(tx.from.bytes, sender);

    const tip: u256 = effective_price -| @as(u256, blk.base_fee);
    if (tip > 0 and gas_used > 0) {
        if (comptime @TypeOf(db) == *SpeculativeDb) {
            try db.deferReward(@as(u256, gas_used) * tip);
        } else {
            var cb = (try db.get_account(blk.coinbase.bytes)) orelse Account.zero();
            cb.balance += @as(u256, gas_used) * tip;
            try db.set_account(blk.coinbase.bytes, cb);
        }
    }

    if (success and vm.self_destruct.count() > 0) {
        var it = vm.self_destruct.iterator();
        while (it.next()) |entry| {
            try db.delete_account(entry.key_ptr.bytes);
        }
    }

    if (comptime @TypeOf(db) == *SpeculativeDb) {
        // A deferred tip, or a beneficiary that already holds state, cannot be pruned.
        if (!try db.beneficiaryNonEmpty()) try vm.touchForPruning(blk.coinbase);
    } else if (tip == 0 or gas_used == 0) {
        if (try db.get_account(blk.coinbase.bytes)) |cb_acc| {
            if (cb_acc.is_empty()) try db.delete_account(blk.coinbase.bytes);
        }
    }
    if (vm.consensus_touched.items.len > 0) try vm.pruneTouchedEmptyAccounts();
    return .{ .success = success, .gas_used = gas_used };
}

/// Untimed pre-pass: separates true pre-start-block accounts/slots from those created
/// mid-window by earlier transactions in the 100-block range.
pub fn discoverTruePrestate(allocator: std.mem.Allocator, bundle: *const Bundle, vm: *EvmType) !TruePrestate {
    var db = evm.Database.init(allocator);
    defer db.deinit();

    const code_hashes = try allocator.alloc([32]u8, bundle.codes.len);
    errdefer allocator.free(code_hashes);
    code_hashes[0] = @splat(0);
    for (bundle.codes[1..], 1..) |code, idx| {
        if (code.len == 0) {
            code_hashes[idx] = @splat(0);
        } else if (bundle.codes_padded) {
            const padded: [:0]const u8 = code.ptr[0..code.len :0];
            code_hashes[idx] = try db.set_code_borrowed(padded);
        } else {
            code_hashes[idx] = try db.set_code(code);
        }
    }

    // Sort lazy-load events into two flat u32 arrays instead of per-tx ArrayLists
    // so discovery leaves zero small-bin SmpAllocator freelist residue.
    var acc_order: std.ArrayList(u32) = .empty;
    defer acc_order.deinit(allocator);
    var slot_order: std.ArrayList(u32) = .empty;
    defer slot_order.deinit(allocator);

    var true_accounts: std.ArrayList(PreAccount) = .empty;
    errdefer true_accounts.deinit(allocator);
    var true_slots: std.ArrayList(StorageSlot) = .empty;
    errdefer true_slots.deinit(allocator);

    for (bundle.accounts, 0..) |acc, idx| {
        if (acc.exact_pre_start or (acc.first_block == 0 and acc.first_tx == 0)) {
            if (acc.balance != 0 or acc.nonce != 0 or acc.code_id != 0) {
                try insertPreAccount(&db, bundle.codes, code_hashes, acc);
                try true_accounts.append(allocator, acc);
            }
        } else {
            try acc_order.append(allocator, @intCast(idx));
        }
    }
    std.mem.sortUnstable(u32, acc_order.items, bundle.accounts, struct {
        fn lessThan(accs: []const PreAccount, a: u32, b: u32) bool {
            const ea = accs[a];
            const eb = accs[b];
            if (ea.first_block != eb.first_block) return ea.first_block < eb.first_block;
            if (ea.first_tx != eb.first_tx) return ea.first_tx < eb.first_tx;
            return a < b;
        }
    }.lessThan);

    for (bundle.slots, 0..) |sl, idx| {
        if (sl.first_block == 0 and sl.first_tx == 0) {
            if (sl.val != 0) {
                try db.set_storage(sl.addr, sl.slot, sl.val);
                try true_slots.append(allocator, sl);
            }
        } else {
            try slot_order.append(allocator, @intCast(idx));
        }
    }
    std.mem.sortUnstable(u32, slot_order.items, bundle.slots, struct {
        fn lessThan(sls: []const StorageSlot, a: u32, b: u32) bool {
            const ea = sls[a];
            const eb = sls[b];
            if (ea.first_block != eb.first_block) return ea.first_block < eb.first_block;
            if (ea.first_tx != eb.first_tx) return ea.first_tx < eb.first_tx;
            return a < b;
        }
    }.lessThan);
    var acc_cursor: usize = 0;
    var slot_cursor: usize = 0;

    const eips = evm.Eips{ .hardfork = .OSAKA };
    var block_hashes: [256][32]u8 = bundle.ancestor_hashes;
    vm.database = &db;

    for (bundle.blocks, 0..) |blk, bi| {
        if (bi > 0) {
            std.mem.copyBackwards([32]u8, block_hashes[1..], block_hashes[0..255]);
            block_hashes[0] = blk.parent_hash;
        }
        vm.block_info = .{
            .chain_id = bundle.chain_id,
            .number = blk.number,
            .parent_hash = blk.parent_hash,
            .timestamp = blk.timestamp,
            .difficulty = 0,
            .gas_limit = blk.gas_limit,
            .coinbase = blk.coinbase,
            .base_fee = blk.base_fee,
            .prev_randao = blk.prev_randao,
            .blob_base_fee = blk.blob_base_fee,
            .excess_blob_gas = blk.excess_blob_gas,
            .blob_gas_used = blk.blob_gas_used,
            .block_hashes = &block_hashes,
            .beacon_root = blk.beacon_root,
        };
        vm.context = .{
            .gas_limit = blk.gas_limit,
            .coinbase = blk.coinbase,
            .chain_id = bundle.chain_id,
            .blob_base_fee = blk.blob_base_fee,
        };
        if (blk.beacon_root) |root| try runSystemCall(vm, BEACON_ROOTS_ADDRESS, &root);
        try runSystemCall(vm, HISTORY_STORAGE_ADDRESS, &blk.parent_hash);

        for (blk.txs, 0..) |tx, ti| {
            while (acc_cursor < acc_order.items.len) {
                const acc = bundle.accounts[acc_order.items[acc_cursor]];
                if (acc.first_block < bi or (acc.first_block == bi and acc.first_tx < ti)) {
                    acc_cursor += 1;
                    continue;
                }
                if (acc.first_block != bi or acc.first_tx != ti) break;
                acc_cursor += 1;
                if ((try db.get_account(acc.address)) == null) {
                    if (acc.balance != 0 or acc.nonce != 0 or acc.code_id != 0) {
                        try insertPreAccount(&db, bundle.codes, code_hashes, acc);
                        try true_accounts.append(allocator, acc);
                    }
                }
            }
            while (slot_cursor < slot_order.items.len) {
                const sl = bundle.slots[slot_order.items[slot_cursor]];
                if (sl.first_block < bi or (sl.first_block == bi and sl.first_tx < ti)) {
                    slot_cursor += 1;
                    continue;
                }
                if (sl.first_block != bi or sl.first_tx != ti) break;
                slot_cursor += 1;
                if ((try db.get_storage(sl.addr, sl.slot)) == 0 and sl.val != 0) {
                    try db.set_storage(sl.addr, sl.slot, sl.val);
                    try true_slots.append(allocator, sl);
                }
            }
            _ = try executeOneTx(allocator, &db, vm, eips, bundle.chain_id, &blk, &tx, &.{});
        }

        try finishBlock(vm, blk.withdrawals);
    }

    return .{
        .code_hashes = code_hashes,
        .accounts = try true_accounts.toOwnedSlice(allocator),
        .slots = try true_slots.toOwnedSlice(allocator),
    };
}

fn ParallelContext(comptime W: type) type {
    return struct {
        workers: []?*W,
        jit_cfg: JitRuntimeConfig,
        block: *const Block,
        info: evm.BlockInfo,
        context: evm.TransactionContext,
        authorities: []const ?Address,
        offsets: []const usize,
        hints: []const ?u32,

        pub const Worker = struct {
            vm: *W,
            pub fn deinit(_: *Worker) void {}
        };

        pub fn initWorker(self: *@This(), allocator: std.mem.Allocator, db: *SpeculativeDb, idx: usize) !Worker {
            if (self.workers[idx] == null) {
                self.workers[idx] = try createWorker(W, allocator, db, self.info, self.context, self.jit_cfg);
            }
            const vm = self.workers[idx].?;
            vm.database = db;
            vm.block_info = self.info;
            vm.context = self.context;
            return .{ .vm = vm };
        }

        /// The latest lower transaction that writes an account this one reads.
        pub fn hint(self: *const @This(), idx: u32) ?u32 {
            return self.hints[idx];
        }

        pub fn execute(self: *@This(), worker: *Worker, db: *SpeculativeDb, idx: u32) !Executor.Receipt {
            worker.vm.database = db;
            const tx = &self.block.txs[idx];
            const offset = self.offsets[idx];
            return executeOneTx(worker.vm.allocator, db, worker.vm, EvmConfig.eips, self.info.chain_id, self.block, tx, self.authorities[offset..][0..tx.authorizations.len]);
        }
    };
}

/// Where one parallel replay spent its wall time.
const Phases = struct {
    reexecutions: u64 = 0,
    validations: u64 = 0,
    tuples: u64 = 0,
    recover_ns: u64 = 0,
    speculate_ns: u64 = 0,
    install_ns: u64 = 0,
    work: evm.block.Work = .{},
};

fn executeParallel(
    comptime W: type,
    pool: *Executor.WorkerPool,
    allocator: std.mem.Allocator,
    workers: []?*W,
    jit_cfg: JitRuntimeConfig,
    db: *evm.Database,
    vm: anytype,
    blk: *const Block,
    results: []Executor.Receipt,
    phases: *Phases,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const offsets = try scratch.alloc(usize, blk.txs.len);
    var tuples: std.ArrayList(Authorization) = .empty;
    for (blk.txs, offsets) |tx, *offset| {
        offset.* = tuples.items.len;
        try tuples.appendSlice(scratch, tx.authorizations);
    }
    // The envelope predicts account conflicts: a transaction writes its sender,
    // and its recipient when it carries value; it reads its sender and recipient.
    const hints = try scratch.alloc(?u32, blk.txs.len);
    var writers: std.AutoHashMapUnmanaged([20]u8, u32) = .empty;
    try writers.ensureTotalCapacity(scratch, @intCast(2 * blk.txs.len));
    for (blk.txs, hints, 0..) |tx, *hint, index| {
        hint.* = writers.get(tx.from.bytes);
        if (tx.to) |to| {
            if (writers.get(to.bytes)) |writer| hint.* = @max(hint.* orelse writer, writer);
            if (tx.value != 0) writers.putAssumeCapacity(to.bytes, @intCast(index));
        }
        writers.putAssumeCapacity(tx.from.bytes, @intCast(index));
    }
    const authorities = try scratch.alloc(?Address, tuples.items.len);
    const started = nowNs(pool.io);
    try Executor.recoverWithPool(pool, vm.block_info.chain_id, tuples.items, authorities);
    phases.recover_ns += nowNs(pool.io) -| started;
    phases.tuples += tuples.items.len;
    var ctx = ParallelContext(W){
        .workers = workers,
        .jit_cfg = jit_cfg,
        .block = blk,
        .info = vm.block_info,
        .context = vm.context,
        .authorities = authorities,
        .offsets = offsets,
        .hints = hints,
    };
    const stats = try Executor.runWithPool(pool, db, blk.coinbase.bytes, results, &ctx);
    phases.reexecutions += stats.reexecutions;
    phases.validations += stats.validations;
    phases.speculate_ns += stats.speculate_ns;
    phases.install_ns += stats.install_ns;
    phases.work.add(stats.work);
}

/// Compile every pre-state contract into each worker's private `DispatchCache`.
/// A replay shows one worker only the transactions it happens to claim, so
/// without this pass every timed run still analyzes most of the bytecode again.
fn Prewarm(comptime W: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        workers: []?*W,
        jit_cfg: JitRuntimeConfig,
        base: *evm.Database,
        info: evm.BlockInfo,
        context: evm.TransactionContext,
        failure_lock: std.atomic.Mutex = .unlocked,
        failure: ?anyerror = null,

        fn entry(context: *anyopaque, index: usize) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.warm(index) catch |err| {
                while (!self.failure_lock.tryLock()) std.atomic.spinLoopHint();
                defer self.failure_lock.unlock();
                if (self.failure == null) self.failure = err;
            };
        }

        fn warm(self: *Self, index: usize) !void {
            const allocator = self.allocator;
            const memory = try allocator.create(evm.block.MVMemory);
            defer allocator.destroy(memory);
            memory.* = evm.block.MVMemory.init(allocator);
            defer memory.deinit();
            var db = SpeculativeDb.start(allocator, memory, self.base, 0, self.info.coinbase.bytes);
            defer db.deinit();
            if (self.workers[index] == null) {
                self.workers[index] = try createWorker(W, allocator, &db, self.info, self.context, self.jit_cfg);
            }
            const vm = self.workers[index].?;
            vm.database = &db;
            vm.block_info = self.info;
            vm.context = self.context;
            var accounts = self.base.accounts.iterator();
            while (accounts.next()) |account| {
                const hash = account.value_ptr.code_hash;
                if (std.mem.allEqual(u8, &hash, 0) or std.mem.eql(u8, &hash, &voltaire.EMPTY_CODE_HASH)) continue;
                vm.resetForTx();
                // Two gas cannot pay for an instruction: the frame is analyzed, then halts.
                _ = vm.inner_call(.{ .call = .{
                    .caller = SYSTEM_ADDRESS,
                    .to = .{ .bytes = account.key_ptr.* },
                    .value = 0,
                    .input = &.{},
                    .gas = 2,
                } });
                if (db.failure) |err| return err;
            }
            vm.resetForTx();
        }
    };
}

fn prewarmWorkers(
    comptime W: type,
    pool: *Executor.WorkerPool,
    workers: []?*W,
    jit_cfg: JitRuntimeConfig,
    bundle: *const Bundle,
    pre: *const TruePrestate,
    vm: anytype,
) !void {
    var db = evm.Database.init(std.heap.smp_allocator);
    defer db.deinit();
    try populateFromTruePrestate(&db, bundle, pre);
    var job = Prewarm(W){
        .allocator = pool.allocator,
        .workers = workers,
        .jit_cfg = jit_cfg,
        .base = &db,
        .info = vm.block_info,
        .context = vm.context,
    };
    pool.dispatch(workers.len, &job, Prewarm(W).entry);
    if (job.failure) |err| return err;
}

fn writeStateMismatch(io: std.Io, expected: *const evm.Database, actual: *const evm.Database) !void {
    var buf: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &buf);
    const w = &stderr.interface;
    try w.print(
        "PostStateMismatch counts: accounts={d}/{d} storage={d}/{d} code={d}/{d} delegations={d}/{d} transient={d}/{d}\n",
        .{
            actual.accounts.count(),           expected.accounts.count(),
            actual.storage.count(),            expected.storage.count(),
            actual.code_storage.count(),       expected.code_storage.count(),
            actual.delegation_targets.count(), expected.delegation_targets.count(),
            actual.transientCount(),           expected.transientCount(),
        },
    );
    var shown: usize = 0;
    var accounts = expected.accounts.iterator();
    while (accounts.next()) |entry| {
        if (shown >= 5) break;
        const got = actual.accounts.get(entry.key_ptr.*);
        if (got == null or !std.meta.eql(got.?, entry.value_ptr.*)) {
            try w.print("  account diff {x}: exp={any} got={any}\n", .{ entry.key_ptr.*, entry.value_ptr.*, got });
            shown += 1;
        }
    }
    var extra_acc = actual.accounts.iterator();
    while (extra_acc.next()) |entry| {
        if (shown >= 10) break;
        if (expected.accounts.get(entry.key_ptr.*) == null) {
            try w.print("  account extra in actual {x}: {any}\n", .{ entry.key_ptr.*, entry.value_ptr.* });
            shown += 1;
        }
    }
    var slots = expected.storage.iterator();
    while (slots.next()) |entry| {
        if (shown >= 15) break;
        const got = actual.storage.get(entry.key_ptr.*);
        if (got == null or got.? != entry.value_ptr.*) {
            try w.print("  storage diff addr={x} slot={x}: exp={x} got={any}\n", .{ entry.key_ptr.address, entry.key_ptr.key, entry.value_ptr.*, got });
            shown += 1;
        }
    }
    var extra_slots = actual.storage.iterator();
    while (extra_slots.next()) |entry| {
        if (shown >= 20) break;
        if (expected.storage.get(entry.key_ptr.*) == null) {
            try w.print("  storage extra in actual addr={x} slot={x}: val={x}\n", .{ entry.key_ptr.address, entry.key_ptr.key, entry.value_ptr.* });
            shown += 1;
        }
    }
    var delegations = expected.delegation_targets.iterator();
    while (delegations.next()) |entry| {
        if (shown >= 25) break;
        const got = actual.delegation_targets.get(entry.key_ptr.*);
        if (got == null or !std.mem.eql(u8, &got.?, entry.value_ptr)) {
            try w.print("  delegation diff {x}: exp={x} got={any}\n", .{ entry.key_ptr.*, entry.value_ptr.*, got });
            shown += 1;
        }
    }
    var codes = expected.code_storage.iterator();
    while (codes.next()) |entry| {
        if (shown >= 30) break;
        const got = actual.code_storage.get(entry.key_ptr.*);
        if (got == null or !std.mem.eql(u8, got.?, entry.value_ptr.*)) {
            try w.print("  code diff hash={x}: exp_len={d} got_present={}\n", .{ entry.key_ptr.*, entry.value_ptr.len, got != null });
            shown += 1;
        }
    }
    var transient = expected.transient_storage.iterator();
    while (transient.next()) |entry| {
        if (shown >= 35) break;
        const got = actual.findBaseTransientSlot(entry.key_ptr.*);
        if (got == null or got.? != entry.value_ptr.value) {
            try w.print("  transient diff addr={x} slot={x}: exp={x} got={any}\n", .{ entry.key_ptr.address, entry.key_ptr.key, entry.value_ptr.value, got });
            shown += 1;
        }
    }
    try w.flush();
}

fn logStateMismatch(io: std.Io, expected: *const evm.Database, actual: *const evm.Database) void {
    writeStateMismatch(io, expected, actual) catch |err| {
        std.log.err("failed to write PostStateMismatch diagnostics: {s}", .{@errorName(err)});
    };
}

const StateDigest = struct {
    accounts: usize,
    storage: usize,
    code: usize,
    delegations: usize,
    transient: usize,
    sum: u256,

    fn eql(self: StateDigest, other: StateDigest) bool {
        return self.accounts == other.accounts and
            self.storage == other.storage and
            self.code == other.code and
            self.delegations == other.delegations and
            self.transient == other.transient and
            self.sum == other.sum;
    }

    /// `blake3-multiset:<sum as 64 hex digits>/<accounts>/<storage>/<code>/<delegations>/<transient>`.
    /// Two replays that report the same text ended in the same post-state, so an
    /// A/B run can compare the answer of both binaries and not only their gas.
    fn write(self: StateDigest, buffer: *[192]u8) ![]const u8 {
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, self.sum, .big);
        const hex = std.fmt.bytesToHex(bytes, .lower);
        return std.fmt.bufPrint(
            buffer,
            "blake3-multiset:{s}/{d}/{d}/{d}/{d}/{d}",
            .{ &hex, self.accounts, self.storage, self.code, self.delegations, self.transient },
        );
    }
};

fn mixEntryHash(sum: *u256, digest: [32]u8) void {
    sum.* +%= std.mem.readInt(u256, &digest, .little);
}

/// Allocation-free, order-independent 256-bit Blake3 multiset digest covering
/// every layer compared by `verifyState` (delegations, accounts, storage, code,
/// transient). Lets the harness drop the serial oracle database before running
/// JIT/parallel passes while preserving cryptographic post-state verification.
fn computeStateDigest(db: *const evm.Database) StateDigest {
    const Blake3 = std.crypto.hash.Blake3;
    var sum: u256 = 0;

    var delegations = db.delegation_targets.iterator();
    while (delegations.next()) |entry| {
        var h = Blake3.init(.{});
        h.update(&[_]u8{0x01});
        h.update(entry.key_ptr);
        h.update(entry.value_ptr);
        var out: [32]u8 = undefined;
        h.final(&out);
        mixEntryHash(&sum, out);
    }

    var accounts = db.accounts.iterator();
    while (accounts.next()) |entry| {
        const acc = entry.value_ptr.*;
        var h = Blake3.init(.{});
        var bal: [32]u8 = undefined;
        var nonce: [8]u8 = undefined;
        std.mem.writeInt(u256, &bal, acc.balance, .little);
        std.mem.writeInt(u64, &nonce, acc.nonce, .little);
        h.update(&[_]u8{0x02});
        h.update(entry.key_ptr);
        h.update(&bal);
        h.update(&acc.code_hash);
        h.update(&acc.storage_root);
        h.update(&nonce);
        if (acc.delegated_address) |deleg| {
            h.update(&[_]u8{1});
            h.update(&deleg.bytes);
        } else {
            h.update(&[_]u8{0});
        }
        var out: [32]u8 = undefined;
        h.final(&out);
        mixEntryHash(&sum, out);
    }

    var slots = db.storage.iterator();
    while (slots.next()) |entry| {
        var h = Blake3.init(.{});
        var kbuf: [32]u8 = undefined;
        var vbuf: [32]u8 = undefined;
        std.mem.writeInt(u256, &kbuf, entry.key_ptr.key, .little);
        std.mem.writeInt(u256, &vbuf, entry.value_ptr.*, .little);
        h.update(&[_]u8{0x03});
        h.update(&entry.key_ptr.address);
        h.update(&kbuf);
        h.update(&vbuf);
        var out: [32]u8 = undefined;
        h.final(&out);
        mixEntryHash(&sum, out);
    }

    var codes = db.code_storage.iterator();
    while (codes.next()) |entry| {
        var h = Blake3.init(.{});
        var lbuf: [8]u8 = undefined;
        std.mem.writeInt(u64, &lbuf, entry.value_ptr.len, .little);
        h.update(&[_]u8{0x04});
        h.update(entry.key_ptr);
        h.update(&lbuf);
        h.update(entry.value_ptr.*);
        var out: [32]u8 = undefined;
        h.final(&out);
        mixEntryHash(&sum, out);
    }

    if (db.transient_spilled) {
        var tr = db.transient_storage.iterator();
        while (tr.next()) |entry| {
            var h = Blake3.init(.{});
            var kbuf: [32]u8 = undefined;
            var vbuf: [32]u8 = undefined;
            std.mem.writeInt(u256, &kbuf, entry.key_ptr.key, .little);
            std.mem.writeInt(u256, &vbuf, entry.value_ptr.value, .little);
            h.update(&[_]u8{0x05});
            h.update(&entry.key_ptr.address);
            h.update(&kbuf);
            h.update(&vbuf);
            var out: [32]u8 = undefined;
            h.final(&out);
            mixEntryHash(&sum, out);
        }
    } else {
        for (0..db.transient_inline_len) |i| {
            var h = Blake3.init(.{});
            var kbuf: [32]u8 = undefined;
            var vbuf: [32]u8 = undefined;
            std.mem.writeInt(u256, &kbuf, db.transient_inline.keys[i], .little);
            std.mem.writeInt(u256, &vbuf, db.transient_inline.values[i], .little);
            h.update(&[_]u8{0x05});
            h.update(&db.transient_inline.addresses[i]);
            h.update(&kbuf);
            h.update(&vbuf);
            var out: [32]u8 = undefined;
            h.final(&out);
            mixEntryHash(&sum, out);
        }
    }

    return .{
        .accounts = db.accounts.count(),
        .storage = db.storage.count(),
        .code = db.code_storage.count(),
        .delegations = db.delegation_targets.count(),
        .transient = db.transientCount(),
        .sum = sum,
    };
}

fn runSerialOracle(
    io: std.Io,
    allocator: std.mem.Allocator,
    bundle: *const Bundle,
    true_pre: *const TruePrestate,
    oracle: *evm.Database,
    verbose_mismatches: usize,
) !void {
    try populateFromTruePrestate(oracle, bundle, true_pre);
    const oracle_vm = try allocator.create(EvmType);
    defer allocator.destroy(oracle_vm);
    oracle_vm.* = try EvmType.init(
        allocator,
        oracle,
        .{
            .chain_id = bundle.chain_id,
            .number = bundle.start_block,
            .timestamp = bundle.blocks[0].timestamp,
            .difficulty = 0,
            .gas_limit = bundle.blocks[0].gas_limit,
            .coinbase = bundle.blocks[0].coinbase,
            .base_fee = bundle.blocks[0].base_fee,
            .prev_randao = bundle.blocks[0].prev_randao,
        },
        .{ .gas_limit = bundle.blocks[0].gas_limit, .coinbase = bundle.blocks[0].coinbase, .chain_id = bundle.chain_id },
        0,
        voltaire.ZERO_ADDRESS,
    );
    defer oracle_vm.deinit();
    oracle_vm.dispatch_cache.byte_limit = 16 * 1024 * 1024;
    const reference = try replayAllBlocks(WorkerEvm, io, allocator, oracle, oracle_vm, bundle, &.{}, .{}, null, verbose_mismatches);
    if (reference.exact_matches != bundle.total_txs) return error.SerialOracleMismatch;
}

fn verifyStateDigest(
    io: std.Io,
    allocator: std.mem.Allocator,
    bundle: *const Bundle,
    true_pre: *const TruePrestate,
    expected: StateDigest,
    actual: *const evm.Database,
    verbose_mismatches: usize,
) !void {
    if (computeStateDigest(actual).eql(expected)) return;
    // Slow path on mismatch only: rebuild oracle to print full field-level diff.
    var oracle = evm.Database.init(allocator);
    defer oracle.deinit();
    try runSerialOracle(io, allocator, bundle, true_pre, &oracle, verbose_mismatches);
    try verifyState(io, &oracle, actual);
    return error.PostStateMismatch;
}

fn verifyState(io: std.Io, expected: *const evm.Database, actual: *const evm.Database) !void {
    if (actual.accounts.count() != expected.accounts.count() or
        actual.storage.count() != expected.storage.count() or
        actual.code_storage.count() != expected.code_storage.count() or
        actual.delegation_targets.count() != expected.delegation_targets.count() or
        !actual.transientEquals(expected))
    {
        logStateMismatch(io, expected, actual);
        return error.PostStateMismatch;
    }
    var delegations = expected.delegation_targets.iterator();
    while (delegations.next()) |entry| {
        const target = actual.delegation_targets.get(entry.key_ptr.*) orelse {
            logStateMismatch(io, expected, actual);
            return error.PostStateMismatch;
        };
        if (!std.mem.eql(u8, &target, entry.value_ptr)) {
            logStateMismatch(io, expected, actual);
            return error.PostStateMismatch;
        }
    }
    var accounts = expected.accounts.iterator();
    while (accounts.next()) |entry| {
        const account = actual.accounts.get(entry.key_ptr.*) orelse {
            logStateMismatch(io, expected, actual);
            return error.PostStateMismatch;
        };
        if (!std.meta.eql(account, entry.value_ptr.*)) {
            logStateMismatch(io, expected, actual);
            return error.PostStateMismatch;
        }
    }
    var slots = expected.storage.iterator();
    while (slots.next()) |entry| {
        const value = actual.storage.get(entry.key_ptr.*) orelse {
            logStateMismatch(io, expected, actual);
            return error.PostStateMismatch;
        };
        if (value != entry.value_ptr.*) {
            logStateMismatch(io, expected, actual);
            return error.PostStateMismatch;
        }
    }
    var codes = expected.code_storage.iterator();
    while (codes.next()) |entry| {
        const code = actual.code_storage.get(entry.key_ptr.*) orelse {
            logStateMismatch(io, expected, actual);
            return error.PostStateMismatch;
        };
        if (!std.mem.eql(u8, code, entry.value_ptr.*)) {
            logStateMismatch(io, expected, actual);
            return error.PostStateMismatch;
        }
    }
}

pub fn executeOneTxValidating(
    allocator: std.mem.Allocator,
    vm: anytype,
    tx: *const Tx,
) !Executor.Receipt {
    const Vm = @TypeOf(vm.*);
    var res = try evm.tx_runner.executeTxWithOptions(Vm, allocator, vm, .{
        .tx_type = tx.tx_type,
        .from = tx.from,
        .to = tx.to,
        .nonce = tx.nonce,
        .gas_limit = tx.gas,
        .gas_price = tx.gas_price,
        .max_fee_per_gas = if (tx.max_fee_per_gas) |f| @as(u256, f) else null,
        .max_priority_fee_per_gas = tx.max_priority_fee_per_gas,
        .max_fee_per_blob_gas = tx.max_fee_per_blob_gas,
        .value = tx.value,
        .input = tx.input,
        .access_list = tx.access_list,
        .blob_hashes = tx.blob_hashes,
        .authorizations = tx.authorizations,
        .disable_balance_check = false,
    }, .{
        .clone_output = false,
        .clone_logs = false,
    });
    defer res.deinit(allocator);
    return .{ .success = res.success, .gas_used = res.gas_used };
}

pub fn replayAllBlocks(
    comptime W: type,
    io: std.Io,
    allocator: std.mem.Allocator,
    db: *evm.Database,
    vm: anytype,
    bundle: *const Bundle,
    workers: []?*W,
    jit_cfg: JitRuntimeConfig,
    pool: ?*Executor.WorkerPool,
    log_mismatches: usize,
) !ReplayStats {
    return replayAllBlocksWithMode(W, io, allocator, db, vm, bundle, workers, jit_cfg, pool, log_mismatches, false);
}

pub fn replayAllBlocksWithMode(
    comptime W: type,
    io: std.Io,
    allocator: std.mem.Allocator,
    db: *evm.Database,
    vm: anytype,
    bundle: *const Bundle,
    workers: []?*W,
    jit_cfg: JitRuntimeConfig,
    pool: ?*Executor.WorkerPool,
    log_mismatches: usize,
    validating_tx: bool,
) !ReplayStats {
    const eips = evm.Eips{ .hardfork = .OSAKA };
    var block_hashes: [256][32]u8 = bundle.ancestor_hashes;

    var status_matches: usize = 0;
    var gas_matches: usize = 0;
    var exact_matches: usize = 0;
    var tx_count: usize = 0;
    var actual_gas_total: u64 = 0;
    var expected_gas_total: u64 = 0;
    var logged: usize = 0;
    var phases: Phases = .{};

    var err_buf: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &err_buf);

    const split_idx = bundle.blocks.len / 2;
    var t_split: u64 = 0;
    var realistic_warm_gas: u64 = 0;
    const t0 = nowNs(io);
    const cpu0 = cpuNs(io);

    for (bundle.blocks, 0..) |blk, bi| {
        if (comptime @TypeOf(vm.*).jit_audit_enabled) {
            if (vm.jit_audit) |rec| rec.current_block_idx = @intCast(bi);
        }
        if (bi == split_idx) t_split = nowNs(io);
        if (bi > 0) {
            std.mem.copyBackwards([32]u8, block_hashes[1..], block_hashes[0..255]);
            block_hashes[0] = blk.parent_hash;
        }

        vm.block_info = .{
            .chain_id = bundle.chain_id,
            .number = blk.number,
            .parent_hash = blk.parent_hash,
            .timestamp = blk.timestamp,
            .difficulty = 0,
            .gas_limit = blk.gas_limit,
            .coinbase = blk.coinbase,
            .base_fee = blk.base_fee,
            .prev_randao = blk.prev_randao,
            .blob_base_fee = blk.blob_base_fee,
            .excess_blob_gas = blk.excess_blob_gas,
            .blob_gas_used = blk.blob_gas_used,
            .block_hashes = &block_hashes,
            .beacon_root = blk.beacon_root,
        };
        vm.context = .{
            .gas_limit = blk.gas_limit,
            .coinbase = blk.coinbase,
            .chain_id = bundle.chain_id,
            .blob_base_fee = blk.blob_base_fee,
        };

        if (blk.beacon_root) |root| try runSystemCall(vm, BEACON_ROOTS_ADDRESS, &root);
        try runSystemCall(vm, HISTORY_STORAGE_ADDRESS, &blk.parent_hash);

        const receipts = if (pool != null) try allocator.alloc(Executor.Receipt, blk.txs.len) else null;
        defer if (receipts) |rs| allocator.free(rs);
        if (receipts) |rs| try executeParallel(W, pool.?, allocator, workers, jit_cfg, db, vm, &blk, rs, &phases);
        for (blk.txs, 0..) |tx, ti| {
            const r = if (receipts) |rs|
                rs[ti]
            else if (validating_tx)
                try executeOneTxValidating(allocator, vm, &tx)
            else
                try executeOneTx(allocator, db, vm, eips, bundle.chain_id, &blk, &tx, &.{});

            tx_count += 1;
            actual_gas_total += r.gas_used;
            if (bi >= split_idx) realistic_warm_gas += r.gas_used;
            expected_gas_total += tx.expected_gas_used;
            const s_ok = r.success == tx.expected_status;
            const g_ok = r.gas_used == tx.expected_gas_used;
            if (s_ok) status_matches += 1;
            if (g_ok) gas_matches += 1;
            if (s_ok and g_ok) {
                exact_matches += 1;
            } else if (logged < log_mismatches) {
                logged += 1;
                stderr.interface.print(
                    "  mismatch block={d} tx={d} type={d} status={}/{} gas={d}/{d} diff={d}\n",
                    .{ blk.number, ti, tx.tx_type, r.success, tx.expected_status, r.gas_used, tx.expected_gas_used, @as(i64, @intCast(r.gas_used)) - @as(i64, @intCast(tx.expected_gas_used)) },
                ) catch {};
                stderr.interface.flush() catch {};
            }
        }

        try finishBlock(vm, blk.withdrawals);
    }

    const t_end = nowNs(io);
    const elapsed_ns = t_end -| t0;
    const realistic_warm_ns = if (t_split > 0) t_end -| t_split else elapsed_ns;
    return .{
        .elapsed_ns = elapsed_ns,
        .cpu_ns = cpuNs(io) -| cpu0,
        .realistic_warm_ns = realistic_warm_ns,
        .realistic_warm_gas = realistic_warm_gas,
        .reexecutions = phases.reexecutions,
        .phases = phases,
        .tx_count = tx_count,
        .status_matches = status_matches,
        .gas_matches = gas_matches,
        .exact_matches = exact_matches,
        .actual_gas_total = actual_gas_total,
        .expected_gas_total = expected_gas_total,
    };
}

pub fn main(init: std.process.Init) void {
    runMain(init.io, init.minimal.args) catch |err| {
        var buf: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(init.io, &buf);
        stderr.interface.print("guillotine-bench-blocks: {s}\n", .{@errorName(err)}) catch std.process.exit(2);
        stderr.interface.flush() catch std.process.exit(2);
        std.process.exit(1);
    };
}

const WorkerCtx = struct {
    io: std.Io,
    opts: CliOpts,
    /// The loaded bundle, or null for a stream replay, which loads its own.
    bundle: ?*Bundle,
    err: ?anyerror = null,
};

fn runSelected(comptime Vm: type, comptime W: type, ctx: *WorkerCtx) !void {
    if (ctx.bundle) |bundle| return runBenchOnLargeStack(Vm, W, ctx.io, ctx.opts, bundle);
    return runStreamOnLargeStack(Vm, W, ctx.io, ctx.opts);
}

fn workerEntry(ctx: *WorkerCtx) void {
    const result = if (comptime blocks_options.minimal)
        runSelected(EvmType, WorkerEvm, ctx)
    else if (ctx.opts.jit and ctx.opts.keccak_cache)
        runSelected(JitKcEvmType, JitKcWorkerEvm, ctx)
    else if (ctx.opts.jit)
        runSelected(JitEvmType, JitWorkerEvm, ctx)
    else if (ctx.opts.keccak_cache)
        runSelected(KcEvmType, KcWorkerEvm, ctx)
    else if (ctx.opts.no_fusion)
        runSelected(NoFusionEvmType, NoFusionWorkerEvm, ctx)
    else if (ctx.opts.no_tier0)
        runSelected(Tier1OnlyEvmType, Tier1OnlyWorkerEvm, ctx)
    else
        runSelected(EvmType, WorkerEvm, ctx);
    result catch |err| {
        ctx.err = err;
    };
}

/// Result slot of the discovery thread.
const DiscoveryJob = struct {
    allocator: std.mem.Allocator,
    bundle: *const Bundle,
    db: *evm.Database,
    result: anyerror!TruePrestate = error.DiscoveryDidNotRun,
};

/// Run the untimed prestate-discovery pass on `job`'s own VM. Every
/// thread-local the pass warms (the Keccak cache table, allocator thread
/// caches) belongs to this thread and dies with it.
fn discoveryEntry(job: *DiscoveryJob) void {
    job.result = discoverWithOwnVm(job.allocator, job.bundle, job.db);
}

fn discoverWithOwnVm(allocator: std.mem.Allocator, bundle: *const Bundle, db: *evm.Database) !TruePrestate {
    const vm = try allocator.create(EvmType);
    defer allocator.destroy(vm);
    vm.* = try EvmType.init(
        allocator,
        db,
        .{
            .chain_id = bundle.chain_id,
            .number = bundle.start_block,
            .timestamp = bundle.blocks[0].timestamp,
            .difficulty = 0,
            .gas_limit = bundle.blocks[0].gas_limit,
            .coinbase = bundle.blocks[0].coinbase,
            .base_fee = bundle.blocks[0].base_fee,
            .prev_randao = bundle.blocks[0].prev_randao,
        },
        .{ .gas_limit = bundle.blocks[0].gas_limit, .coinbase = bundle.blocks[0].coinbase, .chain_id = bundle.chain_id },
        0,
        voltaire.ZERO_ADDRESS,
    );
    defer vm.deinit();
    vm.dispatch_cache.byte_limit = 16 * 1024 * 1024;
    return discoverTruePrestate(allocator, bundle, vm);
}

/// Discover the bundle's true prestate on a dedicated thread and join it before
/// returning, so the timed passes on the calling thread inherit none of the
/// discovery pass's thread-local state. `allocator` must be thread-safe.
pub fn discoverOnOwnThread(allocator: std.mem.Allocator, bundle: *const Bundle, db: *evm.Database) !TruePrestate {
    var job = DiscoveryJob{ .allocator = allocator, .bundle = bundle, .db = db };
    const thread = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, discoveryEntry, .{&job});
    thread.join();
    return job.result;
}

/// Wall time by phase and worker time by activity for one parallel replay.
fn printPhases(out: *std.Io.Writer, label: []const u8, stats: *const ReplayStats, workers: usize) !void {
    const ph = stats.phases;
    const total_ms = @as(f64, @floatFromInt(stats.elapsed_ns)) / 1e6;
    const recover_ms = @as(f64, @floatFromInt(ph.recover_ns)) / 1e6;
    const speculate_ms = @as(f64, @floatFromInt(ph.speculate_ns)) / 1e6;
    const install_ms = @as(f64, @floatFromInt(ph.install_ns)) / 1e6;
    try out.print(
        "Phases ({s}): total={d:.1} ms recover={d:.1} ms ({d} tuples) execute+validate={d:.1} ms " ++
            "({d} validations) install={d:.1} ms other={d:.1} ms\n",
        .{
            label,        total_ms,       recover_ms, ph.tuples,
            speculate_ms, ph.validations, install_ms, total_ms - recover_ms - speculate_ms - install_ms,
        },
    );
    const w = ph.work;
    const budget = @as(f64, @floatFromInt(ph.speculate_ns)) * @as(f64, @floatFromInt(workers));
    const share = if (budget > 0) 100.0 / budget else 0;
    try out.print(
        "Workers ({s}): execute={d:.1} ms ({d:.1}%) aborted={d:.1} ms ({d:.1}%, {d} runs) publish={d:.1} ms " ++
            "({d:.1}%) validate={d:.1} ms ({d:.1}%) idle={d:.1} ms ({d:.1}%, {d} parks) wake={d:.1} ms ({d:.1}%) join={d:.1} ms\n",
        .{
            label,
            @as(f64, @floatFromInt(w.execute_ns)) / 1e6,
            @as(f64, @floatFromInt(w.execute_ns)) * share,
            @as(f64, @floatFromInt(w.aborted_ns)) / 1e6,
            @as(f64, @floatFromInt(w.aborted_ns)) * share,
            w.aborted,
            @as(f64, @floatFromInt(w.publish_ns)) / 1e6,
            @as(f64, @floatFromInt(w.publish_ns)) * share,
            @as(f64, @floatFromInt(w.validate_ns)) / 1e6,
            @as(f64, @floatFromInt(w.validate_ns)) * share,
            @as(f64, @floatFromInt(w.idle_ns)) / 1e6,
            @as(f64, @floatFromInt(w.idle_ns)) * share,
            w.parks,
            @as(f64, @floatFromInt(w.wake_ns)) / 1e6,
            @as(f64, @floatFromInt(w.wake_ns)) * share,
            @as(f64, @floatFromInt(w.join_ns)) / 1e6,
        },
    );
}

/// Print the DispatchCache and JIT counters of `vm` and its workers. Returns the
/// DispatchCache misses summed over `vm` and the workers.
fn printEngineStats(comptime Vm: type, comptime W: type, out: *std.Io.Writer, opts: CliOpts, vm: *Vm, workers: []const ?*W) !u64 {
    var hits = vm.dispatch_cache.hits;
    var misses = vm.dispatch_cache.misses;
    var evictions = vm.dispatch_cache.evictions;
    var bytes = vm.dispatch_cache.bytes;
    for (workers) |slot| {
        if (slot) |worker| {
            hits += worker.dispatch_cache.hits;
            misses += worker.dispatch_cache.misses;
            evictions += worker.dispatch_cache.evictions;
            bytes += worker.dispatch_cache.bytes;
        }
    }
    try out.print("DispatchCache: hits={d} misses={d} evictions={d} bytes={d}\n", .{ hits, misses, evictions, bytes });
    if (comptime Vm.JitBridge != void) {
        var jit = vm.jit_bridge.stats;
        var compiled_count: usize = if (vm.jit_bridge.cache) |*c| c.compiled_count else 0;
        var compiles: u64 = if (vm.jit_bridge.cache) |*c| c.compiles else 0;
        var jit_evictions: u64 = if (vm.jit_bridge.cache) |*c| c.evictions else 0;
        var rejects: u64 = if (vm.jit_bridge.cache) |*c| c.admission_rejects else 0;
        var active_bg: usize = if (vm.jit_bridge.cache) |*c| c.active_bg_workers else 0;
        var async_failures: u64 = if (vm.jit_bridge.cache) |*c| c.async_compile_failures else 0;
        var tpl_compiles: u64 = if (vm.jit_bridge.cache) |*c| c.template_compiles else 0;
        var tpl_binds: u64 = if (vm.jit_bridge.cache) |*c| c.template_binds else 0;
        var tpl_widens: u64 = if (vm.jit_bridge.cache) |*c| c.template_widens else 0;
        var async_subs: u64 = if (vm.jit_bridge.cache) |*c| c.async_submissions else 0;
        var async_done: u64 = if (vm.jit_bridge.cache) |*c| c.async_completions else 0;
        for (workers) |slot| {
            if (slot) |worker| {
                jit.native_frames += worker.jit_bridge.stats.native_frames;
                jit.interpreted_frames += worker.jit_bridge.stats.interpreted_frames;
                jit.unhashed_frames += worker.jit_bridge.stats.unhashed_frames;
                jit.compile_failures += worker.jit_bridge.stats.compile_failures;
                if (worker.jit_bridge.cache) |*c| {
                    compiled_count += c.compiled_count;
                    compiles += c.compiles;
                    jit_evictions += c.evictions;
                    rejects += c.admission_rejects;
                    active_bg = @max(active_bg, c.active_bg_workers);
                    async_failures += c.async_compile_failures;
                    tpl_compiles += c.template_compiles;
                    tpl_binds += c.template_binds;
                    tpl_widens += c.template_widens;
                    async_subs += c.async_submissions;
                    async_done += c.async_completions;
                }
            }
        }
        try out.print("Tier 2 JIT: mode={s} cap={d} threshold={d} min_bytes={d} bg_workers={d} max_mb={d} gas_shift={d} keccak_cache={} compiled={d} compiles={d} tpl_compiles={d} tpl_binds={d} tpl_widens={d} async_q={d}/{d} evictions={d} rejects={d} native_frames={d} interpreted_frames={d} unhashed_frames={d} compile_failures={d}\n", .{
            @tagName(if (opts.jit_cfg.policy.call_threshold <= 1) evm.jit.AdmissionPolicy.call_count else opts.jit_cfg.policy.admission),
            opts.jit_cfg.policy.cache_capacity,
            @max(opts.jit_cfg.policy.call_threshold, 1),
            if (opts.jit_cfg.policy.call_threshold <= 1) @as(u32, 0) else opts.jit_cfg.policy.min_code_bytes,
            active_bg,
            opts.jit_max_mb,
            opts.jit_cfg.policy.gas_weight_shift,
            opts.keccak_cache,
            compiled_count,
            compiles,
            tpl_compiles,
            tpl_binds,
            tpl_widens,
            async_done,
            async_subs,
            jit_evictions,
            rejects,
            jit.native_frames,
            jit.interpreted_frames,
            jit.unhashed_frames,
            jit.compile_failures + async_failures,
        });
        if (vm.jit_bridge.cache) |*cache| {
            if (cache.tier3) |service| {
                cache.settleTier3();
                const t3 = cache.tier3_stats;
                const eng = service.stats();
                try out.print("Tier 3 LLVM: mode={s} standalone={} threshold={d} workers={d} opt={s} installed={d} failed={d} stale={d} deferred={d} compiles={d} emit_ms={d:.1} opt_ms={d:.1} codegen_ms={d:.1} object_bytes={d} bytecode_bytes={d}\n", .{
                    @tagName(service.config.mode),
                    service.config.standalone,
                    service.config.threshold,
                    service.config.workers,
                    opts.jit_cfg.tier3.pipeline orelse opts.jit_cfg.tier3.opt,
                    t3.installed,
                    t3.failed,
                    t3.stale,
                    t3.deferred,
                    eng.compiles,
                    @as(f64, @floatFromInt(eng.emit_ns)) / 1e6,
                    @as(f64, @floatFromInt(eng.opt_ns)) / 1e6,
                    @as(f64, @floatFromInt(eng.codegen_ns)) / 1e6,
                    eng.object_bytes,
                    eng.bytecode_bytes,
                });
            }
        }
    }
    return misses;
}

/// Replay the bundle on `Vm` (serial) and, with `--threads` above one, on
/// workers of type `W`. Discovery and the serial oracle always interpret.
fn runBenchOnLargeStack(comptime Vm: type, comptime W: type, io: std.Io, opts: CliOpts, bundle: *Bundle) !void {
    // Blocks of 2 MiB and more (schedule slabs, database tables) go on huge pages.
    var huge_pages = evm.HugePageAllocator.init(std.heap.smp_allocator);
    const allocator = huge_pages.allocator();
    var dummy_db = evm.Database.init(allocator);
    defer dummy_db.deinit();

    // Discovery runs on its own VM and its own thread, so the Cold pass starts
    // with a cold DispatchCache and cold thread-local state (Keccak cache).
    const raw_account_count = if (bundle.raw_account_count != 0) bundle.raw_account_count else bundle.accounts.len;
    const true_pre = try discoverOnOwnThread(allocator, bundle, &dummy_db);
    defer allocator.free(true_pre.code_hashes);
    defer allocator.free(true_pre.accounts);
    defer allocator.free(true_pre.slots);
    // Raw bundle prestate is now materialized in `true_pre`; free it before timed/oracle passes.
    bundle.releasePrestate();

    // Benchmark VM (starts cold on first warmup/run, warms DispatchCache across runs)
    const vm = try allocator.create(Vm);
    defer allocator.destroy(vm);
    vm.* = try Vm.init(
        allocator,
        &dummy_db,
        .{
            .chain_id = bundle.chain_id,
            .number = bundle.start_block,
            .timestamp = bundle.blocks[0].timestamp,
            .difficulty = 0,
            .gas_limit = bundle.blocks[0].gas_limit,
            .coinbase = bundle.blocks[0].coinbase,
            .base_fee = bundle.blocks[0].base_fee,
            .prev_randao = bundle.blocks[0].prev_randao,
        },
        .{ .gas_limit = bundle.blocks[0].gas_limit, .coinbase = bundle.blocks[0].coinbase, .chain_id = bundle.chain_id },
        0,
        voltaire.ZERO_ADDRESS,
    );
    defer vm.deinit();
    try configureJitEx(Vm, vm, opts.jit_cfg);

    var out_buf: [16384]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const out = &stdout.interface;

    var max_txs: usize = 0;
    for (bundle.blocks) |blk| max_txs = @max(max_txs, blk.txs.len);
    const count = if (opts.threads > 1) @min(opts.threads, @max(2, max_txs)) else 0;
    const workers = try allocator.alloc(?*W, count);
    defer allocator.free(workers);
    @memset(workers, null);
    defer for (workers) |slot| {
        if (slot) |worker| {
            // A worker VM lives in the allocator of the pool that created it.
            const owner = worker.allocator;
            worker.deinit();
            owner.destroy(worker);
        }
    };
    // One pool serves every block: its threads and Block-STM tables persist.
    // The pool, its Block-STM tables and the worker VMs use the C allocator.
    // `smp_allocator` maps and unmaps pages for every large block, and each
    // unmap interrupts every thread of the process to flush its TLB.
    const pool: ?*Executor.WorkerPool = if (count > 1) try Executor.WorkerPool.init(std.heap.c_allocator, io, count) else null;
    defer if (pool) |p| p.deinit();
    if (pool) |p| {
        if (opts.spin_us) |us| p.setSpinNs(std.math.mul(u64, us, std.time.ns_per_us) catch return error.InvalidArgument);
    }
    const verify_oracle = workers.len > 1 or opts.jit or opts.keccak_cache or opts.no_fusion or opts.no_tier0;
    var expected_digest: ?StateDigest = null;
    if (verify_oracle) {
        var oracle = evm.Database.init(allocator);
        defer oracle.deinit();
        try runSerialOracle(io, allocator, bundle, &true_pre, &oracle, opts.verbose_mismatches);
        expected_digest = computeStateDigest(&oracle);
    }

    var cold_stats: ReplayStats = undefined;
    var have_cold = false;
    // Where the Cold and Realistic Warm numbers come from. Decided before any replay runs.
    const cold_source = coldSource(opts.warmup, pool != null);

    for (0..opts.warmup) |w| {
        var db = evm.Database.init(allocator);
        defer db.deinit();
        try populateFromTruePrestate(&db, bundle, &true_pre);
        vm.database = &db;
        if (comptime EvmConfig.fusion_trace) {
            if (w == 0 and opts.dump_fusion_trace != null) {
                evm.fusion_trace.global.reset();
                evm.fusion_trace.global.active = true;
            }
        }
        const st = try replayAllBlocksWithMode(W, io, allocator, &db, vm, bundle, workers, opts.jit_cfg, pool, if (w == 0) opts.verbose_mismatches else 0, opts.validating_tx);
        if (comptime EvmConfig.fusion_trace) {
            if (w == 0) {
                if (opts.dump_fusion_trace) |trace_path| {
                    evm.fusion_trace.global.active = false;
                    try evm.fusion_trace.global.dumpFile(io, trace_path);
                }
            }
        }
        if (st.exact_matches != bundle.total_txs or st.actual_gas_total != bundle.total_gas_used) return error.ReceiptMismatch;
        if (expected_digest) |digest| try verifyStateDigest(io, allocator, bundle, &true_pre, digest, &db, opts.verbose_mismatches);
        if (w == 0) {
            cold_stats = st;
            have_cold = true;
        }
        vm.database = &dummy_db;
    }

    var cold_misses: u64 = 0;
    for (workers) |slot| {
        if (slot) |worker| cold_misses += worker.dispatch_cache.misses;
    }
    if (pool) |p| try prewarmWorkers(W, p, workers, opts.jit_cfg, bundle, &true_pre, vm);
    var warm_misses: u64 = 0;
    for (workers) |slot| {
        if (slot) |worker| warm_misses += worker.dispatch_cache.misses;
    }

    var times_ns = try allocator.alloc(u64, opts.iterations);
    defer allocator.free(times_ns);
    var last_stats: ReplayStats = undefined;
    var final_digest: ?StateDigest = null;
    var cpu_ns = try allocator.alloc(u64, opts.iterations);
    defer allocator.free(cpu_ns);

    for (0..opts.iterations) |iter| {
        var db = evm.Database.init(allocator);
        defer db.deinit();
        try populateFromTruePrestate(&db, bundle, &true_pre);
        vm.database = &db;
        // A contract can still cross the Tier 3 threshold in a timed replay.
        // Whatever the previous replay queued is installed before this one
        // starts, so no background compilation carries over into it.
        if (comptime Vm.JitBridge != void) {
            if (vm.jit_bridge.cache) |*cache| cache.settleTier3();
        }
        if (comptime EvmConfig.fusion_trace) {
            if (!have_cold and iter == 0 and opts.dump_fusion_trace != null) {
                evm.fusion_trace.global.reset();
                evm.fusion_trace.global.active = true;
            }
        }
        const st = try replayAllBlocksWithMode(W, io, allocator, &db, vm, bundle, workers, opts.jit_cfg, pool, if (!have_cold and iter == 0) opts.verbose_mismatches else 0, opts.validating_tx);
        if (comptime EvmConfig.fusion_trace) {
            if (!have_cold and iter == 0) {
                if (opts.dump_fusion_trace) |trace_path| {
                    evm.fusion_trace.global.active = false;
                    try evm.fusion_trace.global.dumpFile(io, trace_path);
                }
            }
        }
        if (st.exact_matches != bundle.total_txs or st.actual_gas_total != bundle.total_gas_used) return error.ReceiptMismatch;
        if (expected_digest) |digest| try verifyStateDigest(io, allocator, bundle, &true_pre, digest, &db, opts.verbose_mismatches);
        if (iter + 1 == opts.iterations) final_digest = computeStateDigest(&db);
        times_ns[iter] = st.elapsed_ns;
        cpu_ns[iter] = st.cpu_ns;
        last_stats = st;
        // With `--warmup 0` and no prewarmed worker, the first timed replay starts from the
        // same empty caches as a warmup pass: it is the cold pass. Before this, the last
        // (fully warmed) timed replay was reported as Cold.
        if (iter == 0 and cold_source == .first_timed_pass) {
            cold_stats = st;
            have_cold = true;
        }
        vm.database = &dummy_db;
    }

    // The cold pass is not a warm sample. It stays in the warm statistics only when it is the
    // one timed replay there is, and `warm_includes_cold_pass` says so.
    const warm_skip: usize = warmSkip(cold_source, opts.iterations);
    const warm_includes_cold = cold_source == .first_timed_pass and warm_skip == 0;
    const warm_ns = times_ns[warm_skip..];
    const warm_cpu_ns = cpu_ns[warm_skip..];
    std.mem.sort(u64, warm_ns, {}, std.sort.asc(u64));
    std.mem.sort(u64, warm_cpu_ns, {}, std.sort.asc(u64));
    const median_ns = warm_ns[warm_ns.len / 2];
    var sum_ns: u128 = 0;
    for (warm_ns) |t| sum_ns += t;
    const mean_ns: f64 = @as(f64, @floatFromInt(sum_ns)) / @as(f64, @floatFromInt(warm_ns.len));
    const median_ms: f64 = @as(f64, @floatFromInt(median_ns)) / 1_000_000.0;
    const mean_ms: f64 = mean_ns / 1_000_000.0;
    const min_ms: f64 = @as(f64, @floatFromInt(warm_ns[0])) / 1_000_000.0;
    // No cold pass was measured when workers were prewarmed before the first timed replay.
    // Then Cold and Realistic Warm are absent (`null`), never a warmed replay under that name.
    const rw_stats = if (have_cold) cold_stats else last_stats;
    const cold_ms: ?f64 = if (have_cold) @as(f64, @floatFromInt(cold_stats.elapsed_ns)) / 1_000_000.0 else null;
    const cold_mgas_per_sec: ?f64 = if (have_cold and cold_stats.elapsed_ns > 0) (@as(f64, @floatFromInt(last_stats.actual_gas_total)) * 1_000.0) / @as(f64, @floatFromInt(cold_stats.elapsed_ns)) else null;
    const realistic_warm_ms: ?f64 = if (have_cold) @as(f64, @floatFromInt(cold_stats.realistic_warm_ns)) / 1_000_000.0 else null;
    const realistic_warm_mgas: ?f64 = if (have_cold and cold_stats.realistic_warm_ns > 0) (@as(f64, @floatFromInt(cold_stats.realistic_warm_gas)) * 1_000.0) / @as(f64, @floatFromInt(cold_stats.realistic_warm_ns)) else null;
    var number_text: [5][32]u8 = undefined;
    const ms_per_block: f64 = if (bundle.blocks.len > 0) median_ms / @as(f64, @floatFromInt(bundle.blocks.len)) else 0.0;
    const mgas_per_sec: f64 = if (median_ns > 0) (@as(f64, @floatFromInt(last_stats.actual_gas_total)) * 1_000.0) / @as(f64, @floatFromInt(median_ns)) else 0.0;
    const txs_per_sec: f64 = if (median_ns > 0) (@as(f64, @floatFromInt(last_stats.tx_count)) * 1_000_000_000.0) / @as(f64, @floatFromInt(median_ns)) else 0.0;
    const reexec_pct: f64 = if (last_stats.tx_count > 0) 100.0 * @as(f64, @floatFromInt(last_stats.reexecutions)) / @as(f64, @floatFromInt(last_stats.tx_count)) else 0.0;

    try out.print("Threads: {d}   Re-executions: {d} ({d:.2}% of transactions)\n", .{ opts.threads, last_stats.reexecutions, reexec_pct });
    if (verify_oracle) try out.writeAll("Post-state matches serial replay (accounts, storage and code).\n");
    const misses = try printEngineStats(Vm, W, out, opts, vm, workers);
    if (pool != null) {
        if (have_cold) try printPhases(out, "cold run", &cold_stats, workers.len);
        try printPhases(out, "last run", &last_stats, workers.len);
    }
    if (pool != null) try out.print("Worker DispatchCache misses: cold run(s)={d} prewarm={d} timed runs={d}\n", .{
        cold_misses,
        warm_misses - cold_misses,
        misses - vm.dispatch_cache.misses - warm_misses,
    });
    try out.print(
        \\=== Guillotine 100-Block Ethereum Mainnet Replay ===
        \\Range:        {d}..{d} ({d} blocks, Osaka)
        \\Pre-state:    {d} true pre-start accounts (filtered from {d}), {d} slots, {d} contracts
        \\Transactions: {d} (exact status+gas match: {d}/{d}, status: {d}/{d}, gas: {d}/{d})
        \\Total gas:    {d} (expected mainnet: {d})
        \\Cold run:     {s} ms ({s} MGas/s) [{s}]
        \\RealWarm 2H:  {s} ms ({s} MGas/s)
        \\{s} median:  {d:.2} ms ({d:.2} ms/block, {d:.2} MGas/s, {d:.0} tx/s)
        \\{s} mean:    {d:.2} ms (min: {d:.2} ms, iters={d}, warmup={d})
        \\
    , .{
        bundle.start_block,
        bundle.end_block,
        bundle.blocks.len,
        true_pre.accounts.len,
        raw_account_count,
        true_pre.slots.len,
        bundle.codes.len - 1,
        last_stats.tx_count,
        last_stats.exact_matches,
        last_stats.tx_count,
        last_stats.status_matches,
        last_stats.tx_count,
        last_stats.gas_matches,
        last_stats.tx_count,
        last_stats.actual_gas_total,
        last_stats.expected_gas_total,
        try numberText(&number_text[0], "{d:.2}", cold_ms, "n/a"),
        try numberText(&number_text[1], "{d:.2}", cold_mgas_per_sec, "n/a"),
        @tagName(cold_source),
        try numberText(&number_text[2], "{d:.2}", realistic_warm_ms, "n/a"),
        try numberText(&number_text[3], "{d:.2}", realistic_warm_mgas, "n/a"),
        if (warm_includes_cold) "Timed" else "Warm",
        median_ms,
        ms_per_block,
        mgas_per_sec,
        txs_per_sec,
        if (warm_includes_cold) "Timed" else "Warm",
        mean_ms,
        min_ms,
        warm_ns.len,
        opts.warmup,
    });
    // Process CPU time separates the engine's work from time lost to other
    // processes on a shared host. With threads it sums over the workers.
    const cold_cpu_ms: ?f64 = if (have_cold) @as(f64, @floatFromInt(cold_stats.cpu_ns)) / 1_000_000.0 else null;
    try out.print("CPU time:     cold {s} ms, {s} median {d:.2} ms (min: {d:.2} ms)\n", .{
        try numberText(&number_text[4], "{d:.2}", cold_cpu_ms, "n/a"),
        if (warm_includes_cold) "timed" else "warm",
        @as(f64, @floatFromInt(warm_cpu_ns[warm_cpu_ns.len / 2])) / 1_000_000.0,
        @as(f64, @floatFromInt(warm_cpu_ns[0])) / 1_000_000.0,
    });
    try out.flush();

    if (opts.json_out) |path| {
        var digest_text: [192]u8 = undefined;
        const json_data = try std.fmt.allocPrint(
            allocator,
            "{{\"engine\":\"guillotine\",\"threads\":{d},\"jit\":{},\"reexecutions\":{d},\"start_block\":{d},\"end_block\":{d},\"blocks\":{d},\"transactions\":{d},\"exact_matches\":{d},\"status_matches\":{d},\"gas_matches\":{d},\"actual_gas_total\":{d},\"expected_gas_total\":{d},\"cold_ms\":{s},\"realistic_warm_ms\":{s},\"realistic_warm_gas\":{d},\"realistic_warm_mgas\":{s},\"warm_median_ms\":{d:.2},\"warm_mean_ms\":{d:.2},\"warm_min_ms\":{d:.2},\"ms_per_block\":{d:.2},\"mgas_per_sec\":{d:.2},\"txs_per_sec\":{d:.1},\"warmup\":{d},\"iterations\":{d},\"cold_source\":\"{s}\",\"warm_passes\":{d},\"warm_includes_cold_pass\":{},\"state_digest\":\"{s}\"}}\n",
            .{
                opts.threads,
                opts.jit,
                last_stats.reexecutions,
                bundle.start_block,
                bundle.end_block,
                bundle.blocks.len,
                last_stats.tx_count,
                last_stats.exact_matches,
                last_stats.status_matches,
                last_stats.gas_matches,
                last_stats.actual_gas_total,
                last_stats.expected_gas_total,
                try numberText(&number_text[0], "{d:.2}", cold_ms, "null"),
                try numberText(&number_text[2], "{d:.2}", realistic_warm_ms, "null"),
                rw_stats.realistic_warm_gas,
                try numberText(&number_text[3], "{d:.1}", realistic_warm_mgas, "null"),
                median_ms,
                mean_ms,
                min_ms,
                ms_per_block,
                mgas_per_sec,
                txs_per_sec,
                opts.warmup,
                opts.iterations,
                @tagName(cold_source),
                warm_ns.len,
                warm_includes_cold,
                try (final_digest orelse return error.NoTimedReplay).write(&digest_text),
            },
        );
        defer allocator.free(json_data);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json_data });
    }
}

/// One bundle's timed replay in a stream.
pub const Chunk = struct {
    start_block: u64,
    end_block: u64,
    blocks: usize,
    transactions: usize,
    exact_matches: usize,
    status_matches: usize,
    gas_matches: usize,
    gas: u64,
    expected_gas: u64,
    reexecutions: u64 = 0,
    /// Wall time including `settle_ns`.
    elapsed_ns: u64,
    cpu_ns: u64,
    /// Part of `elapsed_ns` spent after the last block waiting for background
    /// JIT compilations the bundle queued.
    settle_ns: u64 = 0,
};

/// Running totals of a stream replay. The Realistic Warm window is every
/// bundle that starts `warm_after` blocks or more into the stream.
pub const StreamTotals = struct {
    /// Null until the first bundle, which then sets it to its own block count.
    warm_after: ?usize = null,
    chunks: usize = 0,
    start_block: u64 = 0,
    end_block: u64 = 0,
    blocks: usize = 0,
    transactions: usize = 0,
    exact_matches: usize = 0,
    status_matches: usize = 0,
    gas_matches: usize = 0,
    gas: u64 = 0,
    expected_gas: u64 = 0,
    reexecutions: u64 = 0,
    elapsed_ns: u64 = 0,
    cpu_ns: u64 = 0,
    warm_blocks: usize = 0,
    warm_gas: u64 = 0,
    warm_ns: u64 = 0,

    /// Whether a bundle of `blocks` blocks starting at `start_block` may come
    /// next: it must continue the chain, and the Realistic Warm boundary must
    /// not fall inside it. Checked before the bundle is replayed.
    pub fn admit(self: *const StreamTotals, start_block: u64, blocks: usize) !void {
        if (self.chunks == 0) return;
        if (start_block != self.end_block + 1) return error.BundlesNotContiguous;
        const boundary = self.warm_after.?;
        if (self.blocks < boundary and self.blocks + blocks > boundary) return error.WarmBoundaryInsideBundle;
    }

    pub fn add(self: *StreamTotals, chunk: Chunk) !void {
        try self.admit(chunk.start_block, chunk.blocks);
        if (self.chunks == 0) {
            self.start_block = chunk.start_block;
            const boundary = self.warm_after orelse chunk.blocks;
            if (boundary != 0 and boundary < chunk.blocks) return error.WarmBoundaryInsideBundle;
            self.warm_after = boundary;
        }
        if (self.blocks >= self.warm_after.?) {
            self.warm_blocks += chunk.blocks;
            self.warm_gas += chunk.gas;
            self.warm_ns += chunk.elapsed_ns;
        }
        self.chunks += 1;
        self.end_block = chunk.end_block;
        self.blocks += chunk.blocks;
        self.transactions += chunk.transactions;
        self.exact_matches += chunk.exact_matches;
        self.status_matches += chunk.status_matches;
        self.gas_matches += chunk.gas_matches;
        self.gas += chunk.gas;
        self.expected_gas += chunk.expected_gas;
        self.reexecutions += chunk.reexecutions;
        self.elapsed_ns += chunk.elapsed_ns;
        self.cpu_ns += chunk.cpu_ns;
    }
};

/// Contract code that outlives its bundle. A stream replay frees each bundle
/// after its replay, while the persistent VM's caches may still serve frames
/// of that code, so every distinct code is kept once for the whole run.
pub const CodeStore = struct {
    arena: std.heap.ArenaAllocator,
    by_hash: std.AutoHashMapUnmanaged([32]u8, []u8) = .empty,
    bytes: usize = 0,

    pub fn init(backing: std.mem.Allocator) CodeStore {
        return .{ .arena = std.heap.ArenaAllocator.init(backing) };
    }

    pub fn deinit(self: *CodeStore) void {
        self.arena.deinit();
    }

    /// Point every entry of `codes` at the stored copy of the same code,
    /// adding the copy (padded as `Database.set_code_borrowed` needs) when the
    /// code is new. `hashes[i]` is the keccak256 of `codes[i]`.
    pub fn intern(self: *CodeStore, codes: [][]u8, hashes: []const [32]u8) !void {
        const allocator = self.arena.allocator();
        for (codes, hashes) |*code, hash| {
            if (code.len == 0) continue;
            const slot = try self.by_hash.getOrPut(allocator, hash);
            if (!slot.found_existing) {
                errdefer self.by_hash.removeByPtr(slot.key_ptr);
                const copy = try allocator.alloc(u8, code.len + evm.Database.code_pad_len);
                @memcpy(copy[0..code.len], code.*);
                @memset(copy[code.len..], 0);
                slot.value_ptr.* = copy[0..code.len];
                self.bytes += code.len;
            }
            code.* = slot.value_ptr.*;
        }
    }
};

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn mgasPerSec(gas: u64, ns: u64) f64 {
    return if (ns > 0) (@as(f64, @floatFromInt(gas)) * 1_000.0) / @as(f64, @floatFromInt(ns)) else 0.0;
}

/// Wait for every background compilation the replay queued and install the
/// results, on `vm` and on each worker.
fn settleJit(comptime Vm: type, comptime W: type, vm: *Vm, workers: []const ?*W) void {
    if (comptime Vm.JitBridge == void) return;
    if (vm.jit_bridge.cache) |*cache| {
        cache.waitIdle();
        cache.settleTier3();
    }
    for (workers) |slot| {
        const worker = slot orelse continue;
        if (worker.jit_bridge.cache) |*cache| {
            cache.waitIdle();
            cache.settleTier3();
        }
    }
}

/// Replay `opts.bundle_paths` in order as one cold pass over a contiguous
/// block range, holding one bundle in memory at a time.
///
/// One `Vm`, its DispatchCache, JIT cache, Keccak cache, worker pool and worker
/// VMs serve every bundle. Each bundle is loaded, has its true prestate
/// discovered on a separate thread and VM, is replayed once on a fresh
/// `Database` built from that prestate, is verified, and is freed. Only the
/// replay is timed. Background compilations are settled inside the timed
/// window of the bundle that queued them, so none of them runs for free
/// while the next bundle loads.
fn runStreamOnLargeStack(comptime Vm: type, comptime W: type, io: std.Io, opts: CliOpts) !void {
    var huge_pages = evm.HugePageAllocator.init(std.heap.smp_allocator);
    const allocator = huge_pages.allocator();
    var dummy_db = evm.Database.init(allocator);
    defer dummy_db.deinit();

    var out_buf: [16384]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const out = &stdout.interface;

    const paths = opts.bundle_paths[0..opts.bundle_count];
    var codes = CodeStore.init(allocator);
    defer codes.deinit();
    const chunks = try allocator.alloc(Chunk, paths.len);
    defer allocator.free(chunks);
    var totals = StreamTotals{ .warm_after = opts.realistic_warm_after };

    var vm_slot: ?*Vm = null;
    defer if (vm_slot) |vm| {
        vm.deinit();
        allocator.destroy(vm);
    };
    const workers = try allocator.alloc(?*W, if (opts.threads > 1) opts.threads else 0);
    defer allocator.free(workers);
    @memset(workers, null);
    defer for (workers) |slot| {
        if (slot) |worker| {
            const owner = worker.allocator;
            worker.deinit();
            owner.destroy(worker);
        }
    };
    // The pool and worker VMs use the C allocator, as in `runBenchOnLargeStack`.
    const pool: ?*Executor.WorkerPool = if (workers.len > 1) try Executor.WorkerPool.init(std.heap.c_allocator, io, workers.len) else null;
    defer if (pool) |p| p.deinit();
    if (pool) |p| {
        if (opts.spin_us) |us| p.setSpinNs(std.math.mul(u64, us, std.time.ns_per_us) catch return error.InvalidArgument);
    }
    const verify_oracle = workers.len > 1 or opts.jit or opts.keccak_cache or opts.no_fusion or opts.no_tier0;
    var chain_id: u64 = 0;

    if (comptime EvmConfig.fusion_trace) {
        if (opts.dump_fusion_trace != null) {
            evm.fusion_trace.global.reset();
        }
    }

    for (paths, chunks, 0..) |path, *chunk, index| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var one = opts;
        one.bundle_path = path;
        var bundle = try loadBundleSplit(arena.allocator(), std.heap.smp_allocator, io, one);
        defer bundle.releasePrestate();
        if (bundle.blocks.len == 0) return error.InvalidBundle;
        if (index == 0) chain_id = bundle.chain_id;
        if (bundle.chain_id != chain_id) return error.BundleChainMismatch;
        try totals.admit(bundle.start_block, bundle.blocks.len);

        const true_pre = try discoverOnOwnThread(allocator, &bundle, &dummy_db);
        defer allocator.free(true_pre.code_hashes);
        defer allocator.free(true_pre.accounts);
        defer allocator.free(true_pre.slots);
        bundle.releasePrestate();
        try codes.intern(bundle.codes[1..], true_pre.code_hashes[1..]);

        if (vm_slot == null) {
            const fresh = try allocator.create(Vm);
            errdefer allocator.destroy(fresh);
            fresh.* = try Vm.init(
                allocator,
                &dummy_db,
                .{
                    .chain_id = bundle.chain_id,
                    .number = bundle.start_block,
                    .timestamp = bundle.blocks[0].timestamp,
                    .difficulty = 0,
                    .gas_limit = bundle.blocks[0].gas_limit,
                    .coinbase = bundle.blocks[0].coinbase,
                    .base_fee = bundle.blocks[0].base_fee,
                    .prev_randao = bundle.blocks[0].prev_randao,
                },
                .{ .gas_limit = bundle.blocks[0].gas_limit, .coinbase = bundle.blocks[0].coinbase, .chain_id = bundle.chain_id },
                0,
                voltaire.ZERO_ADDRESS,
            );
            errdefer fresh.deinit();
            try configureJitEx(Vm, fresh, opts.jit_cfg);
            vm_slot = fresh;
        }
        const vm = vm_slot.?;

        var expected_digest: ?StateDigest = null;
        if (verify_oracle) {
            var oracle = evm.Database.init(allocator);
            defer oracle.deinit();
            try runSerialOracle(io, allocator, &bundle, &true_pre, &oracle, opts.verbose_mismatches);
            expected_digest = computeStateDigest(&oracle);
        }

        var db = evm.Database.init(allocator);
        defer db.deinit();
        try populateFromTruePrestate(&db, &bundle, &true_pre);
        vm.database = &db;
        defer vm.database = &dummy_db;
        if (comptime EvmConfig.fusion_trace) {
            if (opts.dump_fusion_trace != null) evm.fusion_trace.global.active = true;
        }
        const st = try replayAllBlocksWithMode(W, io, allocator, &db, vm, &bundle, workers, opts.jit_cfg, pool, opts.verbose_mismatches, opts.validating_tx);
        if (comptime EvmConfig.fusion_trace) {
            if (opts.dump_fusion_trace != null) evm.fusion_trace.global.active = false;
        }
        const settle_t0 = nowNs(io);
        const settle_cpu0 = cpuNs(io);
        settleJit(Vm, W, vm, workers);
        const settle_ns = nowNs(io) -| settle_t0;
        const settle_cpu_ns = cpuNs(io) -| settle_cpu0;
        if (st.exact_matches != bundle.total_txs or st.actual_gas_total != bundle.total_gas_used) return error.ReceiptMismatch;
        if (expected_digest) |digest| try verifyStateDigest(io, allocator, &bundle, &true_pre, digest, &db, opts.verbose_mismatches);

        chunk.* = .{
            .start_block = bundle.start_block,
            .end_block = bundle.end_block,
            .blocks = bundle.blocks.len,
            .transactions = st.tx_count,
            .exact_matches = st.exact_matches,
            .status_matches = st.status_matches,
            .gas_matches = st.gas_matches,
            .gas = st.actual_gas_total,
            .expected_gas = st.expected_gas_total,
            .reexecutions = st.reexecutions,
            .elapsed_ns = st.elapsed_ns + settle_ns,
            .cpu_ns = st.cpu_ns + settle_cpu_ns,
            .settle_ns = settle_ns,
        };
        try totals.add(chunk.*);
        try out.print(
            "Chunk {d:>2}/{d} {d}..{d}: {d} blocks, {d} txs, {d} gas, {d:.2} ms ({d:.1} MGas/s), cpu {d:.2} ms | cumulative {d} blocks, {d:.2} ms ({d:.1} MGas/s) | settle {d:.2} ms\n",
            .{
                index + 1,                                 paths.len,                chunk.start_block,
                chunk.end_block,                           chunk.blocks,             chunk.transactions,
                chunk.gas,                                 nsToMs(chunk.elapsed_ns), mgasPerSec(chunk.gas, chunk.elapsed_ns),
                nsToMs(chunk.cpu_ns),                      totals.blocks,            nsToMs(totals.elapsed_ns),
                mgasPerSec(totals.gas, totals.elapsed_ns), nsToMs(chunk.settle_ns),
            },
        );
        try out.flush();
    }

    const vm = vm_slot orelse return error.InvalidBundle;
    if (comptime EvmConfig.fusion_trace) {
        if (opts.dump_fusion_trace) |trace_path| {
            try evm.fusion_trace.global.dumpFile(io, trace_path);
        }
    }
    const warm_after = totals.warm_after orelse 0;
    // A boundary at or past the last bundle leaves nothing to time.
    if (totals.warm_blocks == 0) return error.WarmWindowEmpty;
    const cold_ms = nsToMs(totals.elapsed_ns);
    const cold_mgas = mgasPerSec(totals.gas, totals.elapsed_ns);
    const warm_ms = nsToMs(totals.warm_ns);
    const warm_mgas = mgasPerSec(totals.warm_gas, totals.warm_ns);
    const reexec_pct: f64 = if (totals.transactions > 0) 100.0 * @as(f64, @floatFromInt(totals.reexecutions)) / @as(f64, @floatFromInt(totals.transactions)) else 0.0;

    try out.print("Threads: {d}   Re-executions: {d} ({d:.2}% of transactions)\n", .{ opts.threads, totals.reexecutions, reexec_pct });
    if (verify_oracle) try out.writeAll("Post-state of every bundle matches its serial replay (accounts, storage and code).\n");
    _ = try printEngineStats(Vm, W, out, opts, vm, workers);
    try out.print(
        \\=== Guillotine {d}-Block Ethereum Mainnet Stream Replay ===
        \\Range:        {d}..{d} ({d} blocks in {d} bundles, Osaka)
        \\Contracts:    {d} distinct codes, {d} bytes
        \\Transactions: {d} (exact status+gas match: {d}/{d}, status: {d}/{d}, gas: {d}/{d})
        \\Total gas:    {d} (expected mainnet: {d})
        \\Cold run:     {d:.2} ms ({d:.2} MGas/s)
        \\RealWarm:     {d:.2} ms ({d:.2} MGas/s) over the {d} blocks after the first {d}
        \\CPU time:     cold {d:.2} ms
        \\
    , .{
        totals.blocks,         totals.start_block,  totals.end_block,      totals.blocks,        totals.chunks,
        codes.by_hash.count(), codes.bytes,         totals.transactions,   totals.exact_matches, totals.transactions,
        totals.status_matches, totals.transactions, totals.gas_matches,    totals.transactions,  totals.gas,
        totals.expected_gas,   cold_ms,             cold_mgas,             warm_ms,              warm_mgas,
        totals.warm_blocks,    warm_after,          nsToMs(totals.cpu_ns),
    });
    try out.flush();

    const path = opts.json_out orelse return;
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(allocator);
    const head = try std.fmt.allocPrint(
        allocator,
        "{{\"engine\":\"guillotine\",\"threads\":{d},\"jit\":{},\"keccak_cache\":{},\"reexecutions\":{d},\"bundles\":{d},\"start_block\":{d},\"end_block\":{d},\"blocks\":{d},\"transactions\":{d},\"exact_matches\":{d},\"status_matches\":{d},\"gas_matches\":{d},\"actual_gas_total\":{d},\"expected_gas_total\":{d},\"cold_ms\":{d:.2},\"cold_cpu_ms\":{d:.2},\"cold_mgas\":{d:.2},\"realistic_warm_after_blocks\":{d},\"realistic_warm_blocks\":{d},\"realistic_warm_ms\":{d:.2},\"realistic_warm_gas\":{d},\"realistic_warm_mgas\":{d:.1},\"distinct_codes\":{d},\"code_bytes\":{d},\"chunks\":[",
        .{
            opts.threads,        opts.jit,             opts.keccak_cache,     totals.reexecutions,
            totals.chunks,       totals.start_block,   totals.end_block,      totals.blocks,
            totals.transactions, totals.exact_matches, totals.status_matches, totals.gas_matches,
            totals.gas,          totals.expected_gas,  cold_ms,               nsToMs(totals.cpu_ns),
            cold_mgas,           warm_after,           totals.warm_blocks,    warm_ms,
            totals.warm_gas,     warm_mgas,            codes.by_hash.count(), codes.bytes,
        },
    );
    defer allocator.free(head);
    try json.appendSlice(allocator, head);
    for (chunks, 0..) |chunk, index| {
        const item = try std.fmt.allocPrint(
            allocator,
            "{s}{{\"start_block\":{d},\"end_block\":{d},\"blocks\":{d},\"transactions\":{d},\"exact_matches\":{d},\"gas\":{d},\"ms\":{d:.2},\"cpu_ms\":{d:.2},\"settle_ms\":{d:.2}}}",
            .{ if (index == 0) "" else ",", chunk.start_block, chunk.end_block, chunk.blocks, chunk.transactions, chunk.exact_matches, chunk.gas, nsToMs(chunk.elapsed_ns), nsToMs(chunk.cpu_ns), nsToMs(chunk.settle_ns) },
        );
        defer allocator.free(item);
        try json.appendSlice(allocator, item);
    }
    try json.appendSlice(allocator, "]}\n");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json.items });
}

fn runMain(io: std.Io, process_args: std.process.Args) !void {
    if (builtin.mode != .fast) return error.ReleaseFastRequired;
    var huge_arena_backing = evm.HugePageAllocator.init(std.heap.smp_allocator);
    var arena = std.heap.ArenaAllocator.init(huge_arena_backing.allocator());
    defer arena.deinit();
    const args = try process_args.toSlice(arena.allocator());
    const opts = try parseCli(args);

    var bundle: ?Bundle = if (opts.bundle_count > 1) null else try loadBundleSplit(arena.allocator(), std.heap.smp_allocator, io, opts);
    defer if (bundle) |*loaded| loaded.releasePrestate();
    var ctx = WorkerCtx{ .io = io, .opts = opts, .bundle = if (bundle) |*loaded| loaded else null };
    const thread = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, workerEntry, .{&ctx});
    thread.join();
    if (ctx.err) |err| return err;
}

test "synthetic 2-block Osaka replay verifies serial vs parallel and verifyState" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const sender_a = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xa1} };
    const sender_b = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xa2} };
    const receiver = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xb1} };
    const counter = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc1} };
    const coinbase = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xcb} };

    // PUSH0 SLOAD PUSH1 1 ADD PUSH0 SSTORE STOP
    var code_empty = [_]u8{};
    var code_counter = [_]u8{ 0x5f, 0x54, 0x60, 0x01, 0x01, 0x5f, 0x55, 0x00 };
    // SELFBALANCE PUSH0 SSTORE STOP. Each request contract records the
    // balance visible during its end-of-block call, before the next block.
    var code_request = [_]u8{ 0x47, 0x5f, 0x55, 0x00 };
    var codes = [_][]u8{ &code_empty, &code_counter, &code_request };

    var pre_accounts = [_]PreAccount{
        .{ .address = sender_a.bytes, .balance = 10_000_000_000, .nonce = 0, .code_id = 0, .first_block = 0, .first_tx = 0, .exact_pre_start = true },
        .{ .address = sender_b.bytes, .balance = 10_000_000_000, .nonce = 0, .code_id = 0, .first_block = 0, .first_tx = 0, .exact_pre_start = true },
        .{ .address = counter.bytes, .balance = 0, .nonce = 1, .code_id = 1, .first_block = 0, .first_tx = 0, .exact_pre_start = true },
        .{ .address = WITHDRAWAL_REQUEST_ADDRESS.bytes, .balance = 0, .nonce = 1, .code_id = 2, .first_block = 0, .first_tx = 0, .exact_pre_start = true },
        .{ .address = CONSOLIDATION_REQUEST_ADDRESS.bytes, .balance = 0, .nonce = 1, .code_id = 2, .first_block = 0, .first_tx = 0, .exact_pre_start = true },
    };

    var empty_input = [_]u8{};
    var txs_blk0 = [_]Tx{
        .{
            .tx_type = 2,
            .from = sender_a,
            .to = receiver,
            .nonce = 0,
            .gas = 21_000,
            .gas_price = 20,
            .max_fee_per_gas = 20,
            .max_priority_fee_per_gas = 5,
            .max_fee_per_blob_gas = null,
            .value = 1_000,
            .input = &empty_input,
            .access_list = &.{},
            .blob_hashes = &.{},
            .authorizations = &.{},
            .expected_gas_used = 21_000,
            .expected_status = true,
        },
        .{
            .tx_type = 2,
            .from = sender_b,
            .to = counter,
            .nonce = 0,
            .gas = 100_000,
            .gas_price = 20,
            .max_fee_per_gas = 20,
            .max_priority_fee_per_gas = 5,
            .max_fee_per_blob_gas = null,
            .value = 0,
            .input = &empty_input,
            .access_list = &.{},
            .blob_hashes = &.{},
            .authorizations = &.{},
            .expected_gas_used = 45_216,
            .expected_status = true,
        },
    };
    var txs_blk1 = [_]Tx{
        .{
            .tx_type = 2,
            .from = sender_a,
            .to = counter,
            .nonce = 1,
            .gas = 100_000,
            .gas_price = 20,
            .max_fee_per_gas = 20,
            .max_priority_fee_per_gas = 5,
            .max_fee_per_blob_gas = null,
            .value = 0,
            .input = &empty_input,
            .access_list = &.{},
            .blob_hashes = &.{},
            .authorizations = &.{},
            .expected_gas_used = 28_116,
            .expected_status = true,
        },
    };
    var withdrawals_blk0 = [_]Withdrawal{
        .{ .address = WITHDRAWAL_REQUEST_ADDRESS, .amount_wei = 1_000_000_000 },
        .{ .address = CONSOLIDATION_REQUEST_ADDRESS, .amount_wei = 2_000_000_000 },
    };
    // First observed in block 1. Discovery must recognize both slots as
    // outputs of block 0 rather than loading them from the initial state.
    var slots = [_]StorageSlot{
        .{ .addr = WITHDRAWAL_REQUEST_ADDRESS.bytes, .slot = 0, .val = 1_000_000_000, .first_block = 1, .first_tx = 0 },
        .{ .addr = CONSOLIDATION_REQUEST_ADDRESS.bytes, .slot = 0, .val = 2_000_000_000, .first_block = 1, .first_tx = 0 },
    };
    var withdrawals_blk1 = [_]Withdrawal{
        .{ .address = CONSOLIDATION_REQUEST_ADDRESS, .amount_wei = 4_000_000_000 },
        .{ .address = WITHDRAWAL_REQUEST_ADDRESS, .amount_wei = 0 },
        .{ .address = WITHDRAWAL_REQUEST_ADDRESS, .amount_wei = 3_000_000_000 },
        .{ .address = CONSOLIDATION_REQUEST_ADDRESS, .amount_wei = 1_000_000_000 },
        .{ .address = receiver, .amount_wei = 500_000_000_000 },
    };
    var blocks = [_]Block{
        .{
            .number = 100,
            .hash = @splat(0xaa),
            .parent_hash = @splat(0x99),
            .timestamp = 1_750_000_000,
            .coinbase = coinbase,
            .gas_limit = 30_000_000,
            .gas_used = 0,
            .base_fee = 10,
            .prev_randao = @splat(0x11),
            .excess_blob_gas = 0,
            .blob_gas_used = 0,
            .blob_base_fee = 1,
            .beacon_root = null,
            .withdrawals = &withdrawals_blk0,
            .txs = &txs_blk0,
        },
        .{
            .number = 101,
            .hash = @splat(0xbb),
            .parent_hash = @splat(0xaa),
            .timestamp = 1_750_000_012,
            .coinbase = coinbase,
            .gas_limit = 30_000_000,
            .gas_used = 0,
            .base_fee = 10,
            .prev_randao = @splat(0x22),
            .excess_blob_gas = 0,
            .blob_gas_used = 0,
            .blob_base_fee = 1,
            .beacon_root = null,
            .withdrawals = &withdrawals_blk1,
            .txs = &txs_blk1,
        },
    };
    const bundle = Bundle{
        .chain_id = 1,
        .start_block = 100,
        .end_block = 101,
        .total_txs = 3,
        .total_gas_used = 21_000 + 45_216 + 28_116,
        .ancestor_hashes = @splat(@splat(0)),
        .codes = &codes,
        .accounts = &pre_accounts,
        .slots = &slots,
        .blocks = &blocks,
    };

    var dummy_db = evm.Database.init(allocator);
    defer dummy_db.deinit();
    const disc_vm = try allocator.create(EvmType);
    defer allocator.destroy(disc_vm);
    disc_vm.* = try EvmType.init(allocator, &dummy_db, .{ .chain_id = 1, .number = 100, .timestamp = 1_750_000_000, .difficulty = 0, .gas_limit = 30_000_000, .coinbase = coinbase, .base_fee = 10, .prev_randao = @splat(0) }, .{ .gas_limit = 30_000_000, .coinbase = coinbase, .chain_id = 1 }, 0, voltaire.ZERO_ADDRESS);
    defer disc_vm.deinit();
    const true_pre = try discoverTruePrestate(allocator, &bundle, disc_vm);
    defer allocator.free(true_pre.code_hashes);
    defer allocator.free(true_pre.accounts);
    defer allocator.free(true_pre.slots);
    try std.testing.expectEqual(@as(usize, 0), true_pre.slots.len);

    // Serial replay (oracle)
    var serial_db = evm.Database.init(allocator);
    defer serial_db.deinit();
    try populateFromTruePrestate(&serial_db, &bundle, &true_pre);
    const serial_vm = try allocator.create(EvmType);
    defer allocator.destroy(serial_vm);
    serial_vm.* = try EvmType.init(allocator, &serial_db, .{ .chain_id = 1, .number = 100, .timestamp = 1_750_000_000, .difficulty = 0, .gas_limit = 30_000_000, .coinbase = coinbase, .base_fee = 10, .prev_randao = @splat(0) }, .{ .gas_limit = 30_000_000, .coinbase = coinbase, .chain_id = 1 }, 0, voltaire.ZERO_ADDRESS);
    defer serial_vm.deinit();
    const serial_stats = try replayAllBlocks(WorkerEvm, io, allocator, &serial_db, serial_vm, &bundle, &.{}, .{}, null, 0);
    try std.testing.expectEqual(@as(usize, 3), serial_stats.tx_count);
    try std.testing.expectEqual(@as(usize, 3), serial_stats.status_matches);
    try std.testing.expectEqual(@as(u256, 2), try serial_db.get_storage(counter.bytes, 0));
    try std.testing.expectEqual(@as(u256, 1_000 + 500_000_000_000), try serial_db.get_balance(receiver.bytes));

    try std.testing.expectEqual(@as(u256, 4_000_000_000), try serial_db.get_storage(WITHDRAWAL_REQUEST_ADDRESS.bytes, 0));
    try std.testing.expectEqual(@as(u256, 7_000_000_000), try serial_db.get_storage(CONSOLIDATION_REQUEST_ADDRESS.bytes, 0));

    // Parallel replay (2 workers) + exact verifyState parity against serial oracle
    var par_db = evm.Database.init(allocator);
    defer par_db.deinit();
    try populateFromTruePrestate(&par_db, &bundle, &true_pre);
    const par_vm = try allocator.create(NoFusionEvmType);
    defer allocator.destroy(par_vm);
    par_vm.* = try NoFusionEvmType.init(allocator, &par_db, .{ .chain_id = 1, .number = 100, .timestamp = 1_750_000_000, .difficulty = 0, .gas_limit = 30_000_000, .coinbase = coinbase, .base_fee = 10, .prev_randao = @splat(0) }, .{ .gas_limit = 30_000_000, .coinbase = coinbase, .chain_id = 1 }, 0, voltaire.ZERO_ADDRESS);
    defer par_vm.deinit();
    var workers = [_]?*NoFusionWorkerEvm{ null, null };
    defer for (workers) |slot| {
        if (slot) |w| {
            const owner = w.allocator;
            w.deinit();
            owner.destroy(w);
        }
    };
    const pool = try Executor.WorkerPool.init(allocator, io, 2);
    defer pool.deinit();
    const par_stats = try replayAllBlocks(NoFusionWorkerEvm, io, allocator, &par_db, par_vm, &bundle, &workers, .{}, pool, 0);
    try std.testing.expectEqual(serial_stats.actual_gas_total, par_stats.actual_gas_total);
    try std.testing.expectEqual(serial_stats.status_matches, par_stats.status_matches);
    try verifyState(io, &serial_db, &par_db);
}

/// Which replay the Cold and Realistic Warm numbers describe.
const ColdSource = enum {
    /// The first `--warmup` pass: a fresh VM and empty caches, before any worker is prewarmed.
    warmup_pass,
    /// `--warmup 0`, one thread: the first timed replay starts just as cold.
    first_timed_pass,
    /// `--warmup 0` with worker threads: `prewarmWorkers` ran before the first timed replay,
    /// so no replay of this process started cold.
    unavailable,
};

fn coldSource(warmup: usize, workers_prewarmed: bool) ColdSource {
    if (warmup > 0) return .warmup_pass;
    return if (workers_prewarmed) .unavailable else .first_timed_pass;
}

/// How many leading timed replays the warm statistics leave out: the cold pass, unless it is
/// the only timed replay.
fn warmSkip(source: ColdSource, iterations: usize) usize {
    return if (source == .first_timed_pass and iterations > 1) 1 else 0;
}

/// `value` printed with `fmt`, or `missing` when the replay measured no such value.
fn numberText(buffer: *[32]u8, comptime fmt: []const u8, value: ?f64, missing: []const u8) ![]const u8 {
    const number = value orelse return missing;
    return std.fmt.bufPrint(buffer, fmt, .{number});
}

// These inputs exhaust the predicates used by coldSource and warmSkip:
// zero vs positive warmup, prewarmed vs fresh, and one vs multiple timed passes.
test "only a fresh first timed replay can be excluded from a nonempty timed sample" {
    comptime {
        for ([_]usize{ 0, 1, std.math.maxInt(usize) }) |warmup| {
            for ([_]bool{ false, true }) |prewarmed| {
                for ([_]usize{ 1, 2, std.math.maxInt(usize) }) |iterations| {
                    const source = coldSource(warmup, prewarmed);
                    const skip = warmSkip(source, iterations);
                    const fresh = warmup == 0 and !prewarmed;
                    if ((source == .first_timed_pass) != fresh or
                        (source == .warmup_pass) != (warmup > 0) or
                        skip >= iterations or skip != @as(usize, @intFromBool(fresh and iterations > 1)))
                        @compileError("invalid cold replay partition");
                }
            }
        }
    }
}

test "coldSource names the replay that started cold" {
    try std.testing.expectEqual(ColdSource.warmup_pass, coldSource(1, false));
    try std.testing.expectEqual(ColdSource.warmup_pass, coldSource(3, true));
    try std.testing.expectEqual(ColdSource.first_timed_pass, coldSource(0, false));
    try std.testing.expectEqual(ColdSource.unavailable, coldSource(0, true));
}

test "warmSkip keeps the cold pass out of the warm statistics when another timed replay exists" {
    try std.testing.expectEqual(@as(usize, 1), warmSkip(.first_timed_pass, 3));
    try std.testing.expectEqual(@as(usize, 1), warmSkip(.first_timed_pass, 2));
    try std.testing.expectEqual(@as(usize, 0), warmSkip(.first_timed_pass, 1));
    try std.testing.expectEqual(@as(usize, 0), warmSkip(.warmup_pass, 3));
    try std.testing.expectEqual(@as(usize, 0), warmSkip(.unavailable, 3));
}

test "numberText prints a measured value and never invents a missing one" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("968.07", try numberText(&buffer, "{d:.2}", 968.07, "null"));
    try std.testing.expectEqualStrings("2665.3", try numberText(&buffer, "{d:.1}", 2665.3, "null"));
    try std.testing.expectEqualStrings("null", try numberText(&buffer, "{d:.2}", null, "null"));
    try std.testing.expectEqualStrings("n/a", try numberText(&buffer, "{d:.2}", null, "n/a"));
}

test "StateDigest.write names the sum and every count" {
    var buffer: [192]u8 = undefined;
    const digest: StateDigest = .{ .accounts = 1, .storage = 2, .code = 3, .delegations = 4, .transient = 5, .sum = 0xab };
    const text = try digest.write(&buffer);
    try std.testing.expectEqualStrings("blake3-multiset:00000000000000000000000000000000000000000000000000000000000000ab/1/2/3/4/5", text);
    const largest: StateDigest = .{
        .accounts = std.math.maxInt(usize),
        .storage = std.math.maxInt(usize),
        .code = std.math.maxInt(usize),
        .delegations = std.math.maxInt(usize),
        .transient = std.math.maxInt(usize),
        .sum = std.math.maxInt(u256),
    };
    try std.testing.expect((try largest.write(&buffer)).len <= buffer.len);
}

test "computeStateDigest is order-independent and detects single-bit mutations in every layer" {
    const allocator = std.testing.allocator;
    const addr_a: [20]u8 = @splat(0x11);
    const addr_b: [20]u8 = @splat(0x22);

    var db1 = evm.Database.init(allocator);
    defer db1.deinit();
    var db2 = evm.Database.init(allocator);
    defer db2.deinit();

    // Populate in opposite orders; digests must be identical.
    var acc_a = Account.zero();
    acc_a.balance = 100;
    acc_a.nonce = 3;
    var acc_b = Account.zero();
    acc_b.balance = 200;
    acc_b.delegated_address = .{ .bytes = addr_a };
    _ = try db1.set_code(&.{ 0x60, 0x01, 0x00 });
    try db1.set_account(addr_a, acc_a);
    try db1.set_account(addr_b, acc_b);
    try db1.set_storage(addr_a, 1, 42);
    try db1.set_storage(addr_b, 2, 99);
    try db1.set_transient_storage(addr_a, 7, 123);

    try db2.set_transient_storage(addr_a, 7, 123);
    try db2.set_storage(addr_b, 2, 99);
    try db2.set_storage(addr_a, 1, 42);
    try db2.set_account(addr_b, acc_b);
    try db2.set_account(addr_a, acc_a);
    _ = try db2.set_code(&.{ 0x60, 0x01, 0x00 });

    const d1 = computeStateDigest(&db1);
    try std.testing.expect(d1.eql(computeStateDigest(&db2)));

    // Single-bit storage mutation must change the digest.
    try db2.set_storage(addr_a, 1, 43);
    try std.testing.expect(!d1.eql(computeStateDigest(&db2)));
    try db2.set_storage(addr_a, 1, 42);
    try std.testing.expect(d1.eql(computeStateDigest(&db2)));

    // Single-bit transient mutation must change the digest.
    try db2.set_transient_storage(addr_a, 7, 124);
    try std.testing.expect(!d1.eql(computeStateDigest(&db2)));
}

fn testChunk(start_block: u64, blocks: usize, gas: u64, elapsed_ns: u64) Chunk {
    return .{
        .start_block = start_block,
        .end_block = start_block + blocks - 1,
        .blocks = blocks,
        .transactions = blocks,
        .exact_matches = blocks,
        .status_matches = blocks,
        .gas_matches = blocks,
        .gas = gas,
        .expected_gas = gas,
        .elapsed_ns = elapsed_ns,
        .cpu_ns = elapsed_ns,
    };
}

test "StreamTotals sums bundles and times the blocks after the warmup prefix" {
    var totals = StreamTotals{ .warm_after = 1000 };
    try totals.add(testChunk(100, 500, 10, 7));
    try totals.add(testChunk(600, 500, 20, 11));
    try totals.add(testChunk(1100, 1000, 30, 13));
    try totals.add(testChunk(2100, 500, 40, 17));

    try std.testing.expectEqual(@as(u64, 100), totals.start_block);
    try std.testing.expectEqual(@as(u64, 2599), totals.end_block);
    try std.testing.expectEqual(@as(usize, 2500), totals.blocks);
    try std.testing.expectEqual(@as(u64, 100), totals.gas);
    try std.testing.expectEqual(@as(u64, 48), totals.elapsed_ns);
    try std.testing.expectEqual(@as(usize, 1500), totals.warm_blocks);
    try std.testing.expectEqual(@as(u64, 70), totals.warm_gas);
    try std.testing.expectEqual(@as(u64, 30), totals.warm_ns);
}

test "StreamTotals warmup prefix defaults to the first bundle" {
    var totals = StreamTotals{};
    try totals.add(testChunk(0, 500, 10, 7));
    try totals.add(testChunk(500, 500, 20, 11));
    try std.testing.expectEqual(@as(?usize, 500), totals.warm_after);
    try std.testing.expectEqual(@as(usize, 500), totals.warm_blocks);
    try std.testing.expectEqual(@as(u64, 11), totals.warm_ns);
}

test "StreamTotals rejects a gap, an overlap and a warmup boundary inside a bundle" {
    var gap = StreamTotals{};
    try gap.add(testChunk(0, 500, 1, 1));
    try std.testing.expectError(error.BundlesNotContiguous, gap.admit(501, 500));
    try std.testing.expectError(error.BundlesNotContiguous, gap.admit(400, 500));
    try gap.admit(500, 500);

    var inside = StreamTotals{ .warm_after = 750 };
    try inside.add(testChunk(0, 500, 1, 1));
    try std.testing.expectError(error.WarmBoundaryInsideBundle, inside.add(testChunk(500, 500, 1, 1)));

    var first = StreamTotals{ .warm_after = 100 };
    try std.testing.expectError(error.WarmBoundaryInsideBundle, first.add(testChunk(0, 500, 1, 1)));
}

test "CodeStore keeps one padded copy per code hash across bundles" {
    var store = CodeStore.init(std.testing.allocator);
    defer store.deinit();

    var a1 = [_]u8{ 0x60, 0x01, 0x00 };
    var b1 = [_]u8{0x00};
    var empty = [_]u8{};
    var first = [_][]u8{ &a1, &empty, &b1 };
    const hash_a: [32]u8 = @splat(0xaa);
    const hash_b: [32]u8 = @splat(0xbb);
    try store.intern(&first, &.{ hash_a, @splat(0), hash_b });

    // The stored copy is not the bundle's buffer, and it carries the padding.
    try std.testing.expect(first[0].ptr != &a1);
    try std.testing.expectEqualSlices(u8, &a1, first[0]);
    for (first[0].ptr[first[0].len..][0..evm.Database.code_pad_len]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    try std.testing.expectEqual(@as(usize, 0), first[1].len);

    // A later bundle with the same code gets the same copy.
    var a2 = [_]u8{ 0x60, 0x01, 0x00 };
    var second = [_][]u8{&a2};
    try store.intern(&second, &.{hash_a});
    try std.testing.expect(second[0].ptr == first[0].ptr);
    try std.testing.expectEqual(@as(u32, 2), store.by_hash.count());
    try std.testing.expectEqual(@as(usize, 4), store.bytes);
}

test "parseCli collects every --bundle in order" {
    const one = try parseCli(&.{ "bench", "--bundle", "a.json" });
    try std.testing.expectEqual(@as(usize, 1), one.bundle_count);
    try std.testing.expectEqualStrings("a.json", one.bundle_path);

    const many = try parseCli(&.{ "bench", "--bundle", "a.json", "--bundle", "b.json", "--realistic-warm-after", "1000" });
    try std.testing.expectEqual(@as(usize, 2), many.bundle_count);
    try std.testing.expectEqualStrings("a.json", many.bundle_paths[0]);
    try std.testing.expectEqualStrings("b.json", many.bundle_paths[1]);
    try std.testing.expectEqual(@as(?usize, 1000), many.realistic_warm_after);

    try std.testing.expectEqual(@as(usize, 0), (try parseCli(&.{"bench"})).bundle_count);
}
