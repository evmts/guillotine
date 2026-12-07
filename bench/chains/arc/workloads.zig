//! Arc (`5042`, Zero8) benchmark workloads and the single execution path shared by
//! the multi-profile sweep (`bench_arc.zig`) and the cross-EVM C-ABI bridge
//! (`guillotine_arc_bridge.zig`).
//!
//! Every workload runs against the Arc Mainnet genesis system contracts: the real
//! `FiatTokenProxy` + `NativeFiatTokenV2_2` bytecode at `0x3600...0000` over the
//! NativeCoinAuthority and NativeCoinControl precompiles.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

const arc = chains.arc;
const contracts = arc.system_contracts;
const usdc = arc.usdc;
const host_common = chains.host_common;
const ArcHost = chains.ArcHost;
const Address = voltaire.Address;
const Database = evm.Database;

pub const SENDER = Address.fromU256(0xA11CE);
pub const RECIPIENT = Address.fromU256(0xB0B);
pub const FRESH = Address.fromU256(0xF4E5);
pub const SPENDER = Address.fromU256(0x5BE4DE5);
pub const CONTRACT = Address.fromU256(0xC0DE);
pub const VALIDATOR = Address.fromU256(0xFEE);
pub const TOKEN = contracts.NATIVE_FIAT_TOKEN;

pub const BLOCK_NUMBER: u64 = 34_927_732;
pub const BLOCK_TIMESTAMP: u64 = 1_796_550_599;
pub const BLOCK_GAS_LIMIT: u64 = 30_000_000;
pub const BASE_FEE: u64 = 20_000_000_000;
pub const MAX_FEE: u64 = 40_000_000_000;
pub const PRIORITY_FEE: u64 = 5_000_000_000;
/// Native balance of every funded account: 1,000 USDC.
pub const FUNDED_BALANCE: u256 = 1_000 * usdc.ONE_USDC_NATIVE;
/// `FiatTokenV1.allowed` mapping base slot.
pub const ALLOWED_MAPPING_SLOT: u256 = 10;

/// 200-iteration arithmetic + Osaka CLZ compute loop storing a checksum into slot 0.
pub const COMPUTE_CLZ_CODE = [_]u8{
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x1e, 0x81, 0x01, 0x90, 0x91, 0x01, 0x90,
    0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// 64 keccak256 mapping-slot derivations XOR-folded into slot 0.
pub const KECCAK_MAPPING_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60,
    0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01,
    0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// 64 constant-product swap quotes `dx * 997 * y / (x * 1000 + dx * 997)` summed into slot 0.
pub const AMM_QUOTE_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84,
    0x80, 0x61, 0x03, 0xe8, 0x61, 0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61,
    0x03, 0xe8, 0x02, 0x01, 0x90, 0x04, 0x91, 0x50, 0x50, 0x90, 0x91, 0x01, 0x90, 0x60,
    0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

pub const P256_VECTOR_HEX =
    "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
    "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
    "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
    "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
    "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e";

/// One transaction to execute, plus the state around it that both EVMs must agree on.
pub const TxSpec = struct {
    /// 0 = legacy, 2 = EIP-1559.
    tx_type: u8 = 2,
    sender: Address = SENDER,
    to: Address,
    value: u256 = 0,
    gas_limit: u64 = 200_000,
    input: []const u8 = &.{},
    /// Runtime code installed at `to` before the run (generic contract workloads).
    code: []const u8 = &.{},
    /// Transaction executed and committed once before measurement (e.g. an `approve`).
    setup: ?Setup = null,
    /// Account whose native balance is reported; funded with `watch_prefund` first.
    watch: Address = RECIPIENT,
    watch_prefund: u256 = 0,
    /// Storage slot reported after the transaction.
    probe_address: Address = CONTRACT,
    probe_slot: u256 = 0,

    pub const Setup = struct {
        sender: Address,
        to: Address,
        input: []const u8,
    };
};

/// Everything consensus-relevant a run produces; compared with 0 tolerance.
pub const Digest = struct {
    success: bool,
    gas_used: u64,
    fee_paid: u256,
    sender_balance: u256,
    watch_balance: u256,
    validator_balance: u256,
    probe_value: u256,
    total_supply: u256,
    output_hash: [32]u8,
    log_count: u32,
    logs_hash: [32]u8,
};

pub const Workload = enum {
    native_usdc_transfer,
    usdc_erc20_transfer,
    usdc_erc20_transfer_new_account,
    usdc_erc20_approve,
    usdc_erc20_transfer_from,
    usdc_erc20_balance_of,
    usdc_erc20_transfer_insufficient,
    compute_clz_loop,
    keccak_mapping,
    amm_quote,
    p256_verify,

    pub const ALL = [_]Workload{
        .native_usdc_transfer,
        .usdc_erc20_transfer,
        .usdc_erc20_transfer_new_account,
        .usdc_erc20_approve,
        .usdc_erc20_transfer_from,
        .usdc_erc20_balance_of,
        .usdc_erc20_transfer_insufficient,
        .compute_clz_loop,
        .keccak_mapping,
        .amm_quote,
        .p256_verify,
    };

    pub fn name(self: Workload) []const u8 {
        return switch (self) {
            .native_usdc_transfer => "native_usdc_transfer_18dec",
            .usdc_erc20_transfer => "usdc_erc20_transfer_6dec",
            .usdc_erc20_transfer_new_account => "usdc_erc20_transfer_new_account",
            .usdc_erc20_approve => "usdc_erc20_approve",
            .usdc_erc20_transfer_from => "usdc_erc20_transfer_from",
            .usdc_erc20_balance_of => "usdc_erc20_balance_of_6dec",
            .usdc_erc20_transfer_insufficient => "usdc_erc20_transfer_reverts",
            .compute_clz_loop => "compute_clz_loop_200",
            .keccak_mapping => "keccak_mapping_slot_64",
            .amm_quote => "amm_constant_product_64",
            .p256_verify => "p256_verify_eip7951",
        };
    }

    /// True when the transaction is expected to revert.
    pub fn expectsFailure(self: Workload) bool {
        return self == .usdc_erc20_transfer_insufficient;
    }
};

/// Calldata buffers a `TxSpec` borrows from.
pub const Scratch = struct {
    input: [160]u8 = @splat(0),
    setup: [100]u8 = @splat(0),
};

fn put(buffer: []u8, bytes: []const u8) []const u8 {
    @memcpy(buffer[0..bytes.len], bytes);
    return buffer[0..bytes.len];
}

/// Storage slot of `allowed[owner][spender]` in the USDC proxy.
pub fn allowanceSlot(owner: Address, spender: Address) u256 {
    var preimage: [64]u8 = undefined;
    std.mem.writeInt(u256, preimage[0..32], owner.toU256(), .big);
    std.mem.writeInt(u256, preimage[32..64], ALLOWED_MAPPING_SLOT, .big);
    var inner: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&preimage, &inner, .{});
    std.mem.writeInt(u256, preimage[0..32], spender.toU256(), .big);
    preimage[32..64].* = inner;
    var outer: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&preimage, &outer, .{});
    return std.mem.readInt(u256, &outer, .big);
}

/// Build the `TxSpec` of `workload`; calldata lives in `scratch`.
pub fn specFor(workload: Workload, scratch: *Scratch) !TxSpec {
    const allowance = allowanceSlot(SENDER, SPENDER);
    return switch (workload) {
        .native_usdc_transfer => .{
            .to = RECIPIENT,
            .value = usdc.ONE_USDC_NATIVE,
            .gas_limit = 100_000,
            .watch_prefund = usdc.ONE_USDC_NATIVE,
        },
        .usdc_erc20_transfer => .{
            .to = TOKEN,
            .input = put(&scratch.input, &usdc.encodeTransfer(RECIPIENT, 2_288_228)),
            .watch_prefund = usdc.ONE_USDC_NATIVE,
        },
        .usdc_erc20_transfer_new_account => .{
            .to = TOKEN,
            .input = put(&scratch.input, &usdc.encodeTransfer(FRESH, 1_000_000)),
            .watch = FRESH,
        },
        .usdc_erc20_approve => .{
            .to = TOKEN,
            .input = put(&scratch.input, &usdc.encodeApprove(SPENDER, 5_000_000)),
            .probe_address = TOKEN,
            .probe_slot = allowance,
        },
        .usdc_erc20_transfer_from => .{
            .sender = SPENDER,
            .to = TOKEN,
            .input = put(&scratch.input, &usdc.encodeTransferFrom(SENDER, RECIPIENT, 2_500_000)),
            .setup = .{
                .sender = SENDER,
                .to = TOKEN,
                .input = put(&scratch.setup, &usdc.encodeApprove(SPENDER, 5_000_000)),
            },
            .watch_prefund = usdc.ONE_USDC_NATIVE,
            .probe_address = TOKEN,
            .probe_slot = allowance,
        },
        .usdc_erc20_balance_of => .{
            .to = TOKEN,
            .input = put(&scratch.input, &usdc.encodeBalanceOf(RECIPIENT)),
            .watch_prefund = 5 * usdc.ONE_USDC_NATIVE + 1_999_999_999_999,
        },
        .usdc_erc20_transfer_insufficient => .{
            .to = TOKEN,
            .input = put(&scratch.input, &usdc.encodeTransfer(RECIPIENT, 1_000_000_000_000)),
        },
        .compute_clz_loop => .{ .to = CONTRACT, .gas_limit = 1_000_000, .code = &COMPUTE_CLZ_CODE },
        .keccak_mapping => .{ .to = CONTRACT, .gas_limit = 1_000_000, .code = &KECCAK_MAPPING_CODE },
        .amm_quote => .{ .to = CONTRACT, .gas_limit = 1_000_000, .code = &AMM_QUOTE_CODE },
        .p256_verify => blk: {
            _ = try std.fmt.hexToBytes(scratch.input[0..160], P256_VECTOR_HEX);
            break :blk .{ .to = arc.precompiles.P256_VERIFY_ADDRESS, .input = scratch.input[0..160] };
        },
    };
}

fn seedEoa(db: *Database, address: Address, balance: u256) !void {
    try db.set_account(address.bytes, .{
        .balance = balance,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
}

fn balanceOf(db: *Database, address: Address) !u256 {
    return if (try db.get_account(address.bytes)) |account| account.balance else 0;
}

fn transaction(spec: TxSpec, sender: Address, to: Address, input: []const u8, nonce: u64) host_common.Transaction {
    const legacy = spec.tx_type == 0;
    return .{
        .kind = if (legacy) .legacy else .eip1559,
        .sender = sender,
        .to = to,
        .nonce = nonce,
        .gas_limit = spec.gas_limit,
        .fee = if (legacy)
            .{ .legacy = MAX_FEE }
        else
            .{ .dynamic = .{ .max_fee_per_gas = MAX_FEE, .max_priority_fee_per_gas = PRIORITY_FEE } },
        .input = input,
    };
}

/// `keccak256` over every log as `address ++ topic count ++ topics ++ data length ++ data`.
fn hashLogs(vm: anytype) [32]u8 {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    for (0..vm.logs.items.len) |i| {
        const log = vm.logAt(i);
        hasher.update(&log.address.bytes);
        hasher.update(&.{@as(u8, @intCast(log.topics.len))});
        for (log.topics) |topic| {
            var word: [32]u8 = undefined;
            std.mem.writeInt(u256, &word, topic, .big);
            hasher.update(&word);
        }
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(log.data.len), .big);
        hasher.update(&len);
        hasher.update(log.data);
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub const RunResult = struct {
    digest: Digest,
    median_ns: f64,
    mean_ns: f64,
    p95_ns: f64,
};

fn summarize(samples: []u64, digest: Digest) RunResult {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const n = samples.len;
    const median: f64 = if (n % 2 == 1)
        @floatFromInt(samples[n / 2])
    else
        @as(f64, @floatFromInt(samples[n / 2 - 1] + samples[n / 2])) / 2.0;
    var sum: u128 = 0;
    for (samples) |s| sum += s;
    const p95_idx = @min(n - 1, (n * 95 + 99) / 100 - 1);
    return .{
        .digest = digest,
        .median_ns = median,
        .mean_ns = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(n)),
        .p95_ns = @floatFromInt(samples[p95_idx]),
    };
}

/// Execute `spec` `warmup + iters` times on `ArcHost(.mainnet, .ZERO8, profile)`, each
/// time from the same state, and return the digest of the last run with timing stats.
pub fn run(
    comptime profile: chains.EvmProfile,
    allocator: std.mem.Allocator,
    io: std.Io,
    spec: TxSpec,
    warmup: usize,
    iters: usize,
) !RunResult {
    var db = Database.init(allocator);
    defer db.deinit();
    try chains.hosts.arc.installMainnetGenesis(&db);
    try seedEoa(&db, SENDER, FUNDED_BALANCE);
    try seedEoa(&db, SPENDER, FUNDED_BALANCE);
    if (spec.watch_prefund != 0) try seedEoa(&db, spec.watch, spec.watch_prefund);
    if (spec.code.len > 0) {
        const hash = try db.set_code(spec.code);
        try db.set_account(spec.to.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = hash,
            .storage_root = @splat(0),
        });
    }

    var host = try ArcHost(.mainnet, .ZERO8, profile).init(allocator, &db, .{
        .chain_id = 5_042,
        .number = BLOCK_NUMBER,
        .timestamp = BLOCK_TIMESTAMP,
        .gas_limit = BLOCK_GAS_LIMIT,
        .coinbase = VALIDATOR,
        .base_fee = BASE_FEE,
    });
    defer host.deinit();

    if (spec.setup) |setup| {
        var prepared = try host.execute(transaction(spec, setup.sender, setup.to, setup.input, 0));
        defer prepared.deinit(allocator);
        if (!prepared.success) return error.BenchmarkSetupFailed;
    }
    const nonce = (try db.get_account(spec.sender.bytes)).?.nonce;
    var tx = transaction(spec, spec.sender, spec.to, spec.input, nonce);
    tx.value = spec.value;

    const count = @max(@as(usize, 1), iters);
    const samples = try allocator.alloc(u64, count);
    defer allocator.free(samples);
    var digest: Digest = undefined;

    var i: usize = 0;
    while (i < warmup + count) : (i += 1) {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        var res = try host.execute(tx);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        defer res.deinit(allocator);

        var output_hash: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(res.output, &output_hash, .{});
        digest = .{
            .success = res.success,
            .gas_used = res.gas_used,
            .fee_paid = res.base_fee_paid + res.priority_fee_paid,
            .sender_balance = try balanceOf(&db, spec.sender),
            .watch_balance = try balanceOf(&db, spec.watch),
            .validator_balance = try balanceOf(&db, VALIDATOR),
            .probe_value = try db.get_storage(spec.probe_address.bytes, spec.probe_slot),
            .total_supply = try db.get_storage(contracts.NATIVE_COIN_AUTHORITY.bytes, contracts.TOTAL_SUPPLY_SLOT),
            .output_hash = output_hash,
            .log_count = @intCast(host.inner.vm.logs.items.len),
            .logs_hash = hashLogs(&host.inner.vm),
        };
        try db.revert_to_snapshot(snap);
        if (i >= warmup) samples[i - warmup] = dt;
    }
    return summarize(samples, digest);
}
