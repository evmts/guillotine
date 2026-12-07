//! Native Zig benchmark suite for Guillotine's Arbitrum Nitro / ArbOS L2 engine
//! (`src/layer2/arbitrum/`: host, transactions, gas_model, precompiles, arbos_state).
const std = @import("std");
const evm = @import("evm");
const voltaire = @import("voltaire");
const arb_host = @import("layer2_host").arbitrum_host;

pub const std_options: std.Options = .{ .log_level = .err };

const Address = voltaire.Address;
const Database = evm.Database;
const arb = evm.layer2.arbitrum;
const ArbOsState = arb.ArbOsState;
const sys = arb.precompiles_sys;
const ops = arb.precompiles_ops;
const abi = arb.abi;
const gas_model = arb.gas_model;
const Host = arb_host.Host;
const Outcome = arb_host.Outcome;

const ETHER: u256 = 1_000_000_000_000_000_000;
const ZERO32: [32]u8 = @splat(0);
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);

/// CALLDATACOPY(0, 0, CALLDATASIZE); STATICCALL(GAS, target, 0, CALLDATASIZE, 0, 32);
/// SSTORE(0, success); SSTORE(1, MLOAD(0)); STOP.
fn precompileCaller(target: u8) [33]u8 {
    return [_]u8{
        0x36, 0x60, 0x00,   0x60, 0x00, 0x37,
        0x60, 0x20, 0x60,   0x00, 0x36, 0x60,
        0x00, 0x60, target, 0x5a, 0xfa, 0x5b,
        0x5b, 0x60, 0x00,   0x55, 0x60, 0x00,
        0x51, 0x60, 0x01,   0x55, 0x3d, 0x60,
        0x02, 0x55, 0x00,
    };
}

/// Simple compute loop contract: sums 1..200 and stores result in slot 0.
const compute_contract = [_]u8{
    0x60, 0x00, // PUSH1 0 (sum)
    0x60, 0xc8, // PUSH1 200 (i)
    0x5b, // JUMPDEST (pc=4)
    0x80, // DUP1
    0x91, // SWAP2
    0x01, // ADD (sum += i)
    0x90, // SWAP1
    0x60, 0x01, // PUSH1 1
    0x90, // SWAP1
    0x03, // SUB (i -= 1)
    0x80, // DUP1
    0x60, 0x04, // PUSH1 4
    0x57, // JUMPI
    0x50, // POP i
    0x60, 0x00, // PUSH1 0
    0x55, // SSTORE(0, sum)
    0x00, // STOP
};

const BenchRow = struct {
    name: []const u8,
    category: []const u8,
    tx_type: []const u8,
    gas_used: u64,
    poster_gas: u64,
    median_ns: f64,
    mean_ns: f64,
    min_ns: f64,
    p95_ns: f64,
    samples: usize,
    verified_ok: bool,
};

fn statsFromSamples(samples: []u64) struct { median: f64, mean: f64, min: f64, p95: f64 } {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const n = samples.len;
    const median: f64 = if (n % 2 == 1)
        @floatFromInt(samples[n / 2])
    else
        @as(f64, @floatFromInt(samples[n / 2 - 1] + samples[n / 2])) / 2.0;
    var sum: u128 = 0;
    for (samples) |s| sum += s;
    const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(n));
    const min: f64 = @floatFromInt(samples[0]);
    const p95_idx = @min(n - 1, (n * 95 + 99) / 100 - 1);
    const p95: f64 = @floatFromInt(samples[p95_idx]);
    return .{ .median = median, .mean = mean, .min = min, .p95 = p95 };
}

fn benchHostTx(
    io: std.Io,
    allocator: std.mem.Allocator,
    name: []const u8,
    category: []const u8,
    tx_type: []const u8,
    setupFn: *const fn (std.mem.Allocator, *Database, *ArbOsState) anyerror!arb_host.Transaction,
    verifyFn: *const fn (*Database, *ArbOsState, arb_host.Result) anyerror!void,
) !BenchRow {
    const warmup: usize = 5;
    const n_samples: usize = 40;
    var samples: [n_samples]u64 = undefined;
    var last_res = arb_host.Result{ .outcome = .success };

    var idx: usize = 0;
    while (idx < warmup + n_samples) : (idx += 1) {
        var db = Database.init(allocator);
        defer db.deinit();
        var arbos = ArbOsState.init(allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
        defer arbos.deinit();
        arbos.network_fee_account = Address.fromU256(0xFEE);
        arbos.l2_block_number = 250_000_000;
        const tx = try setupFn(allocator, &db, &arbos);
        var host = Host.init(allocator, &db, &arbos);
        defer host.deinit();

        const t0 = std.Io.Clock.awake.now(io);
        const res = try host.execute(tx);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        try verifyFn(&db, &arbos, res);
        last_res = res;
        if (idx >= warmup) {
            samples[idx - warmup] = dt;
        }
    }
    const st = statsFromSamples(&samples);
    return .{
        .name = name,
        .category = category,
        .tx_type = tx_type,
        .gas_used = last_res.gas_used,
        .poster_gas = last_res.poster_gas,
        .median_ns = st.median,
        .mean_ns = st.mean,
        .min_ns = st.min,
        .p95_ns = st.p95,
        .samples = n_samples,
        .verified_ok = true,
    };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;

    var rows: [6]BenchRow = undefined;

    // 1. Arbitrum Internal startBlock (0x6a)
    rows[0] = try benchHostTx(
        io,
        allocator,
        "arb_internal_start_block",
        "arbos_system",
        "0x6a_internal",
        struct {
            fn setup(a: std.mem.Allocator, db: *Database, arbos: *ArbOsState) !arb_host.Transaction {
                _ = db;
                _ = arbos;
                const sel = abi.selector("startBlock(uint256,uint64,uint64,uint64)");
                const input = try abi.encodeCall(a, sel, &.{ 20_000_000_000, 21_500_000, 250_000_001, 1_733_000_000 });
                return .{
                    .arb_type = .internal,
                    .sender = arb.chain_config.ARBOS_ADDRESS,
                    .to = arb.chain_config.ARBOS_ADDRESS,
                    .input = input,
                };
            }
        }.setup,
        struct {
            fn verify(_: *Database, arbos: *ArbOsState, res: arb_host.Result) !void {
                if (res.outcome != .success) return error.Failed;
                if (arbos.l2_block_number != 250_000_001) return error.WrongBlockNumber;
            }
        }.verify,
    );

    // 2. Arbitrum L1->L2 Deposit (0x64)
    rows[1] = try benchHostTx(
        io,
        allocator,
        "arb_deposit_eth",
        "deposit",
        "0x64_deposit",
        struct {
            fn setup(_: std.mem.Allocator, db: *Database, _: *ArbOsState) !arb_host.Transaction {
                try db.set_account(SENDER.bytes, .{ .balance = 0, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });
                return .{
                    .arb_type = .deposit,
                    .sender = SENDER,
                    .to = RECIPIENT,
                    .value = ETHER,
                };
            }
        }.setup,
        struct {
            fn verify(db: *Database, _: *ArbOsState, res: arb_host.Result) !void {
                if (res.outcome != .success) return error.Failed;
                if ((try db.get_balance(RECIPIENT.bytes)) != ETHER) return error.WrongBalance;
            }
        }.verify,
    );

    // 3. Arbitrum Submit Retryable + Auto-Redeem (0x69)
    rows[2] = try benchHostTx(
        io,
        allocator,
        "arb_submit_retryable_autoredeem",
        "retryable",
        "0x69_submit_retryable",
        struct {
            fn setup(_: std.mem.Allocator, db: *Database, arbos: *ArbOsState) !arb_host.Transaction {
                try db.set_account(SENDER.bytes, .{ .balance = 2 * ETHER, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });
                try db.set_account(CONTRACT.bytes, .{
                    .balance = 0,
                    .code_hash = try db.set_code(&compute_contract),
                    .storage_root = ZERO32,
                    .nonce = 1,
                });
                return .{
                    .arb_type = .submit_retryable,
                    .sender = SENDER,
                    .to = CONTRACT,
                    .gas_limit = 500_000,
                    .max_fee_per_gas = arbos.l2_base_fee,
                    .ticket_id = @as([32]u8, @splat(0x42)),
                    .deposit_value = ETHER,
                    .max_submission_fee = ETHER / 10,
                };
            }
        }.setup,
        struct {
            fn verify(db: *Database, _: *ArbOsState, res: arb_host.Result) !void {
                if (res.outcome != .success) return error.Failed;
                // sum(1..200) = 200 * 201 / 2 = 20100
                if ((try db.get_storage(CONTRACT.bytes, 0)) != 20100) return error.WrongSum;
            }
        }.verify,
    );

    // 4. Arbitrum User Tx with L1 Poster Gas + Compute Contract
    rows[3] = try benchHostTx(
        io,
        allocator,
        "arb_user_tx_poster_gas_compute",
        "execution",
        "signed_user_tx",
        struct {
            fn setup(a: std.mem.Allocator, db: *Database, arbos: *ArbOsState) !arb_host.Transaction {
                try db.set_account(SENDER.bytes, .{ .balance = 5 * ETHER, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });
                try db.set_account(CONTRACT.bytes, .{
                    .balance = 0,
                    .code_hash = try db.set_code(&compute_contract),
                    .storage_root = ZERO32,
                    .nonce = 1,
                });
                const env = try a.alloc(u8, 256);
                for (env, 0..) |*b, j| b.* = @intCast((j * 37 + 13) & 0xff);
                return .{
                    .arb_type = null,
                    .sender = SENDER,
                    .to = CONTRACT,
                    .gas_limit = 1_000_000,
                    .max_fee_per_gas = arbos.l2_base_fee * 2,
                    .nonce = 0,
                    .envelope = env,
                };
            }
        }.setup,
        struct {
            fn verify(db: *Database, _: *ArbOsState, res: arb_host.Result) !void {
                if (res.outcome != .success or res.poster_gas == 0) return error.Failed;
                if ((try db.get_storage(CONTRACT.bytes, 0)) != 20100) return error.WrongSum;
            }
        }.verify,
    );

    // 5. Arbitrum Precompile Call: ArbSys (0x64) arbBlockNumber()
    rows[4] = try benchHostTx(
        io,
        allocator,
        "arb_precompile_arbsys",
        "precompile",
        "signed_user_tx",
        struct {
            fn setup(a: std.mem.Allocator, db: *Database, arbos: *ArbOsState) !arb_host.Transaction {
                try db.set_account(SENDER.bytes, .{ .balance = ETHER, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });
                const code = precompileCaller(0x64);
                try db.set_account(CONTRACT.bytes, .{
                    .balance = 0,
                    .code_hash = try db.set_code(&code),
                    .storage_root = ZERO32,
                    .nonce = 1,
                });
                const input = try abi.encodeCall(a, sys.SEL_ARB_BLOCK_NUMBER, &.{});
                return .{
                    .sender = SENDER,
                    .to = CONTRACT,
                    .input = input,
                    .gas_limit = 300_000,
                    .max_fee_per_gas = arbos.l2_base_fee,
                    .nonce = 0,
                };
            }
        }.setup,
        struct {
            fn verify(db: *Database, _: *ArbOsState, res: arb_host.Result) !void {
                if (res.outcome != .success) return error.Failed;
                if ((try db.get_storage(CONTRACT.bytes, 1)) != 250_000_000) return error.WrongBlock;
            }
        }.verify,
    );

    // 6. Arbitrum Precompile Call: ArbGasInfo (0x6c) getPricesInWei()
    rows[5] = try benchHostTx(
        io,
        allocator,
        "arb_precompile_arbgasinfo",
        "precompile",
        "signed_user_tx",
        struct {
            fn setup(a: std.mem.Allocator, db: *Database, arbos: *ArbOsState) !arb_host.Transaction {
                try db.set_account(SENDER.bytes, .{ .balance = ETHER, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });
                const code = precompileCaller(0x6c);
                try db.set_account(CONTRACT.bytes, .{
                    .balance = 0,
                    .code_hash = try db.set_code(&code),
                    .storage_root = ZERO32,
                    .nonce = 1,
                });
                const input = try abi.encodeCall(a, ops.SEL_GET_PRICES_IN_WEI, &.{});
                return .{
                    .sender = SENDER,
                    .to = CONTRACT,
                    .input = input,
                    .gas_limit = 300_000,
                    .max_fee_per_gas = arbos.l2_base_fee,
                    .nonce = 0,
                };
            }
        }.setup,
        struct {
            fn verify(db: *Database, _: *ArbOsState, res: arb_host.Result) !void {
                if (res.outcome != .success) return error.Failed;
                if ((try db.get_storage(CONTRACT.bytes, 2)) != 192) return error.WrongSize;
            }
        }.verify,
    );

    // 7. Microbenchmark: gas_model poster L1 gas estimation on 4KB payload
    var payload_4k: [4096]u8 = undefined;
    for (&payload_4k, 0..) |*b, j| b.* = @intCast((j * 131 + 7) & 0xff);
    var gm_arbos = ArbOsState.init(allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer gm_arbos.deinit();
    var gm_samples: [100]u64 = undefined;
    var last_poster: u64 = 0;
    for (0..100) |s_i| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u64 = 0;
        for (0..1000) |_| {
            const fee = try gas_model.calculateL1PosterFeeWei(&gm_arbos, &payload_4k);
            acc +%= gas_model.l1PosterGas(fee, gm_arbos.l2_base_fee);
        }
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
        const fee_once = try gas_model.calculateL1PosterFeeWei(&gm_arbos, &payload_4k);
        last_poster = gas_model.l1PosterGas(fee_once, gm_arbos.l2_base_fee);
        gm_samples[s_i] = dt / 1000;
    }
    const gm_st = statsFromSamples(&gm_samples);

    var wbuf: [16384]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    const w = &stdout.interface;
    try w.writeAll("{\"suite\":\"guillotine-arbitrum-l2\",\"results\":[\n");
    for (rows, 0..) |r, i| {
        try w.print(
            "  {{\"name\":\"{s}\",\"category\":\"{s}\",\"tx_type\":\"{s}\",\"gas_used\":{d},\"poster_gas\":{d},\"median_ns\":{d:.2},\"mean_ns\":{d:.2},\"min_ns\":{d:.2},\"p95_ns\":{d:.2},\"samples\":{d},\"verified_ok\":{}}},\n",
            .{ r.name, r.category, r.tx_type, r.gas_used, r.poster_gas, r.median_ns, r.mean_ns, r.min_ns, r.p95_ns, r.samples, r.verified_ok },
        );
        _ = i;
    }
    try w.print(
        "  {{\"name\":\"arb_gas_model_poster_4kb\",\"category\":\"micro\",\"tx_type\":\"gas_model\",\"gas_used\":{d},\"poster_gas\":{d},\"median_ns\":{d:.2},\"mean_ns\":{d:.2},\"min_ns\":{d:.2},\"p95_ns\":{d:.2},\"samples\":100,\"verified_ok\":true}}\n",
        .{ last_poster, last_poster, gm_st.median, gm_st.mean, gm_st.min, gm_st.p95 },
    );
    try w.writeAll("]}\n");
    try stdout.interface.flush();
}
