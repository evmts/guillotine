//! Polygon/Arc-style profile matrix, shared by the three built-in chain entry points.
const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const layer2_host = @import("layer2_host");
const voltaire = @import("voltaire");
const workloads = @import("workloads.zig");

pub const Chain = workloads.Chain;
const Fixture = workloads.Fixture;
const EvmProfile = chains.EvmProfile;
const Database = evm.Database;
const Address = voltaire.Address;
const word = workloads.word;
const hash = workloads.hash;

const arb = workloads.arb;
const op = evm.layer2.optimism;
const base = evm.layer2.base;
const base_spec = evm.layer2.OpSpecId.DENIM;
const l1_base_fee = 1_000_000_000;
const arb_l1_block = 22_000_000;

const warmup = 24;
const samples = 80;

pub const Digest = extern struct {
    success: u8,
    gas: u64,
    poster_gas: u64,
    nonce: u64,
    fee: [32]u8,
    sender: [32]u8,
    recipient: [32]u8,
    beneficiary: [32]u8,
    base_vault: [32]u8,
    l1_vault: [32]u8,
    operator_vault: [32]u8,
    storage: [32]u8,
    output: [32]u8,
    logs: [32]u8,
};

const Result = extern struct {
    digest: Digest,
    median_ns: f64,
};

fn specFor(comptime chain: Chain) chains.ChainSpec {
    var spec = chain.spec();
    switch (chain) {
        .ethereum => {},
        .base => {
            spec.precompile_entries = comptime blk: {
                const entries = op.precompiles.entries(base_spec);
                var overrides: [entries.len]evm.chains.chain_spec.PrecompileEntry = undefined;
                for (entries, 0..) |entry, i| overrides[i] = .{ .address = entry.address, .execute = entry.execute };
                const table = overrides;
                break :blk &table;
            };
        },
        .arbitrum => {
            spec.warm_addresses = &arb.precompiles.PRECOMPILE_ADDRESSES;
            spec.precompile_entries = &.{.{
                .address = op.precompiles.P256_VERIFY_ADDRESS,
                .execute = &op.precompiles.p256Verify,
            }};
        },
    }
    return spec;
}

fn txFor(chain: Chain, fixture: Fixture) chains.host_common.Transaction {
    return .{
        .sender = workloads.sender,
        .to = .{ .bytes = fixture.to },
        .value = fixture.value,
        .gas_limit = fixture.gas_limit,
        .input = fixture.data(),
        .fee = .{ .dynamic = .{
            .max_fee_per_gas = chain.baseFee() * 2 + chain.tip(),
            .max_priority_fee_per_gas = chain.tip(),
        } },
    };
}

// Deterministic typed envelope, with dummy signature words for DA pricing.
// Both EVM APIs take the already-decoded sender; neither verifies the signature.
fn envelopeFor(allocator: std.mem.Allocator, chain: Chain, tx: chains.host_common.Transaction) ![]u8 {
    const tx_codec = voltaire.Transaction;
    return tx_codec.encodeEip1559ForSigning(allocator, .{
        .chain_id = chain.spec().chain_id,
        .nonce = tx.nonce,
        .max_priority_fee_per_gas = chain.tip(),
        .max_fee_per_gas = tx.fee.cap(),
        .gas_limit = tx.gas_limit,
        .to = tx.to,
        .value = tx.value,
        .data = tx.input,
        .access_list = &.{},
        .v = 1,
        .r = hash("benchmark signature r"),
        .s = hash("benchmark signature s"),
    });
}

fn seed(db: *Database, fixture: Fixture) !void {
    try db.set_balance(workloads.sender.bytes, workloads.funded);
    for (fixture.contracts[0..fixture.contracts_len]) |account| {
        const code = try db.set_code(account.code[0..account.code_len]);
        try db.set_account(account.address, .{ .balance = 0, .nonce = 1, .code_hash = code, .storage_root = @splat(0) });
    }
    for (fixture.slots[0..fixture.slots_len]) |slot| {
        try db.set_storage(slot.address, workloads.int(&slot.key), workloads.int(&slot.initial));
    }
}

fn opInfo(chain: Chain) base.fees.L1BlockInfo {
    var info = base.fees.L1BlockInfo.empty();
    info.l2_block = chain.block();
    info.l1_base_fee = l1_base_fee;
    info.l1_base_fee_scalar = 1_368;
    info.l1_blob_base_fee = 2_000_000_000;
    info.l1_blob_base_fee_scalar = 810_949;
    info.operator_fee_scalar = 500;
    info.operator_fee_constant = 10_000;
    return info;
}

fn arbState(allocator: std.mem.Allocator) arb.ArbOsState {
    var state = arb.ArbOsState.init(allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    state.l1_base_fee_estimate = l1_base_fee;
    state.l1_reward_rate = 0;
    state.l1_block_number = arb_l1_block;
    state.l2_block_number = Chain.arbitrum.block();
    state.timestamp = Chain.arbitrum.timestamp();
    state.network_fee_account = workloads.beneficiary;
    return state;
}

const ReadOnly = struct {
    fn balance(_: ?*anyopaque, _: Address) anyerror!u256 {
        return error.UnexpectedBenchmarkPrecompileMethod;
    }
    fn code(_: ?*anyopaque, _: std.mem.Allocator, _: Address) anyerror![]u8 {
        return error.UnexpectedBenchmarkPrecompileMethod;
    }
    fn log(_: ?*anyopaque, _: Address, _: []const u256, _: []const u8) anyerror!void {
        return error.UnexpectedBenchmarkPrecompileMethod;
    }
    fn update(_: ?*anyopaque, _: Address, _: u256) anyerror!void {
        return error.UnexpectedBenchmarkPrecompileMethod;
    }
};

const Fees = struct {
    poster_gas: u64 = 0,
    extra: u256 = 0,
    l1_vault: Address = Address.fromU256(0),
    base_vault: Address = Address.fromU256(0),
    operator_vault: Address = Address.fromU256(0),

    fn forChain(chain: Chain) Fees {
        return switch (chain) {
            .ethereum => .{},
            .base => .{
                .l1_vault = op.constants.L1_FEE_VAULT_ADDRESS,
                .base_vault = op.constants.BASE_FEE_VAULT_ADDRESS,
                .operator_vault = op.constants.OPERATOR_FEE_VAULT_ADDRESS,
            },
            .arbitrum => .{
                .l1_vault = arb.chain_config.L1_PRICER_FUNDS_POOL_ADDRESS,
                .base_vault = workloads.beneficiary,
            },
        };
    }
};

fn credit(db: *Database, to: Address, amount: u256) !void {
    if (amount == 0) return;
    try db.set_balance(to.bytes, try db.get_balance(to.bytes) + amount);
}

fn debit(db: *Database, from: Address, amount: u256) !void {
    const balance = try db.get_balance(from.bytes);
    if (balance < amount) return error.InsufficientBalance;
    try db.set_balance(from.bytes, balance - amount);
}

fn execute(
    comptime chain: Chain,
    host: anytype,
    tx: chains.host_common.Transaction,
    envelope: []const u8,
    fees: *Fees,
) !chains.host_common.ExecutionReceipt {
    switch (comptime chain) {
        .ethereum => return host.execute(tx),
        .base => {
            var info = opInfo(chain);
            // Use the Base fee code for the DA and operator precharge. ChainHost
            // handles execution gas and routes the base fee to the Base vault.
            const extra = try info.txCost(envelope, tx.gas_limit, base_spec);
            try debit(host.database, tx.sender, extra);
            var receipt = try host.execute(tx);
            errdefer receipt.deinit(host.allocator);
            const settlement = try base.fees.settle(
                &info,
                base_spec,
                envelope,
                tx.gas_limit,
                receipt.gas_used,
                chain.baseFee(),
                receipt.effective_gas_price,
            );
            try credit(host.database, tx.sender, extra - settlement.l1_fee_vault - settlement.operator_fee_vault);
            try credit(host.database, fees.l1_vault, settlement.l1_fee_vault);
            try credit(host.database, fees.operator_vault, settlement.operator_fee_vault);
            fees.extra = settlement.l1_fee_vault + settlement.operator_fee_vault;
            return receipt;
        },
        .arbitrum => {
            var state = arbState(host.allocator);
            defer state.deinit();
            const model = arb.gas_model;
            fees.poster_gas = model.l1PosterGas(try model.calculateL1PosterFeeWei(&state, envelope), chain.baseFee());
            fees.extra = @as(u256, fees.poster_gas) * chain.baseFee();
            state.current_tx_l1_gas_fees = fees.extra;
            var context = arb.PrecompileContext{
                .arbos = &state,
                .direct_frame = .{ .caller = tx.sender, .origin = tx.sender, .value = tx.value },
                .host = .{
                    .get_balance = ReadOnly.balance,
                    .get_code = ReadOnly.code,
                    .emit_log = ReadOnly.log,
                    .burn_balance = ReadOnly.update,
                    .credit_balance = ReadOnly.update,
                },
            };
            const overrides = arb.precompiles.buildRuntimeOverrides(evm.RuntimePrecompileOverride, &context);
            host.vm.setPrecompileOverrides(&overrides);
            defer host.vm.setPrecompileOverrides(&.{});
            try debit(host.database, tx.sender, fees.extra);
            var adjusted = tx;
            adjusted.gas_limit = try std.math.sub(u64, tx.gas_limit, fees.poster_gas);
            var receipt = try host.execute(adjusted);
            errdefer receipt.deinit(host.allocator);
            try credit(host.database, fees.l1_vault, fees.extra);
            return receipt;
        },
    }
}

fn storageHash(db: *Database, fixture: Fixture) ![32]u8 {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    for (fixture.slots[0..fixture.slots_len]) |slot| {
        const value = try db.get_storage(slot.address, workloads.int(&slot.key));
        hasher.update(&word(value));
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

fn logsHash(logs: anytype) [32]u8 {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    for (logs) |log| {
        hasher.update(&log.address.bytes);
        hasher.update(&.{@intCast(log.topics.len)});
        for (log.topics) |topic| hasher.update(&word(topic));
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(log.data.len), .big);
        hasher.update(&len);
        hasher.update(log.data);
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

fn vmLogsHash(vm: anytype) [32]u8 {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    for (0..vm.logs.items.len) |i| {
        const log = vm.logAt(i);
        hasher.update(&log.address.bytes);
        hasher.update(&.{@intCast(log.topics.len)});
        for (log.topics) |topic| hasher.update(&word(topic));
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(log.data.len), .big);
        hasher.update(&len);
        hasher.update(log.data);
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

fn verifyNative(
    comptime chain: Chain,
    allocator: std.mem.Allocator,
    block: chains.host_common.Block,
    tx: chains.host_common.Transaction,
    envelope: []const u8,
    fixture: Fixture,
    expected: Digest,
) !void {
    // The native Base host manages its own checkpoint stack.
    var db = Database.init(allocator);
    defer db.deinit();
    try seed(&db, fixture);
    const gas = switch (comptime chain) {
        .ethereum => return error.UnexpectedNativeHost,
        .base => blk: {
            var host = layer2_host.Host.init(allocator, &db, .{
                .chain_id = block.chain_id,
                .number = block.number,
                .timestamp = block.timestamp,
                .gas_limit = block.gas_limit,
                .base_fee = chain.baseFee(),
                .coinbase = block.coinbase,
            });
            defer host.deinit();
            const out = try evm.layer2.executor.executeBase(&host, opInfo(chain), block.chain_id, block.timestamp, .{
                .sender = tx.sender,
                .to = tx.to,
                .input = tx.input,
                .envelope = envelope,
                .gas_limit = tx.gas_limit,
                .fee = .{ .dynamic = .{
                    .max_fee_per_gas = tx.fee.cap(),
                    .max_priority_fee_per_gas = chain.tip(),
                } },
                .base_fee = block.base_fee,
                .value = tx.value,
            }, block.coinbase);
            if (out.outcome != .success) return error.NativeHostExecutionFailed;
            break :blk out.gas_used;
        },
        .arbitrum => blk: {
            var state = arbState(allocator);
            defer state.deinit();
            var host = layer2_host.arbitrum_host.Host.init(allocator, &db, &state);
            defer host.deinit();
            const out = try host.execute(.{
                .sender = tx.sender,
                .to = tx.to,
                .input = tx.input,
                .envelope = envelope,
                .gas_limit = tx.gas_limit,
                .max_fee_per_gas = tx.fee.cap(),
                .value = tx.value,
            });
            if (out.outcome != .success or out.poster_gas != expected.poster_gas or
                !std.mem.eql(u8, &logsHash(host.logs.items), &expected.logs))
                return error.NativeHostExecutionFailed;
            break :blk out.gas_used;
        },
    };
    const fees = Fees.forChain(chain);
    if (gas != expected.gas or !std.mem.eql(u8, &try storageHash(&db, fixture), &expected.storage))
        return error.NativeHostGasOrStorageMismatch;
    const addresses = [_]Address{ tx.sender, workloads.recipient, workloads.beneficiary, fees.base_vault, fees.l1_vault, fees.operator_vault };
    const balances = [_][32]u8{ expected.sender, expected.recipient, expected.beneficiary, expected.base_vault, expected.l1_vault, expected.operator_vault };
    for (addresses, balances) |address, balance| {
        if (try db.get_balance(address.bytes) != workloads.int(&balance)) return error.NativeHostBalanceMismatch;
    }
}

fn run(comptime chain: Chain, comptime profile: EvmProfile, allocator: std.mem.Allocator, io: std.Io, fixture: Fixture) !Result {
    var db = Database.init(allocator);
    defer db.deinit();
    try seed(&db, fixture);
    const tx = txFor(chain, fixture);
    const envelope = try envelopeFor(allocator, chain, tx);
    defer allocator.free(envelope);
    const fee_slots = Fees.forChain(chain);
    const block = chains.host_common.Block{
        .chain_id = chain.spec().chain_id,
        .number = if (chain == .arbitrum) arb_l1_block else chain.block(),
        .timestamp = chain.timestamp(),
        .gas_limit = if (chain == .arbitrum) 1 << 50 else chain.spec().block_gas_limit,
        .base_fee = chain.baseFee(),
        .coinbase = if (chain == .arbitrum) arb.chain_config.BATCH_POSTER_ADDRESS else workloads.beneficiary,
        .base_fee_sink_override = if (chain == .ethereum) null else .{ .collector = fee_slots.base_vault },
    };
    var host = try chains.host_common.ChainHostWith(specFor(chain), profile, chains.host_common.NoHooks).init(allocator, &db, block);
    defer host.deinit();
    var times: [samples]u64 = undefined;
    var expected: Digest = undefined;
    for (0..warmup + samples) |i| {
        const snap = try db.create_snapshot();
        var fees = fee_slots;
        const t0 = std.Io.Clock.awake.now(io);
        var receipt = try execute(chain, &host, tx, envelope, &fees);
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        defer receipt.deinit(allocator);

        const digest = Digest{
            .success = @intFromBool(receipt.success),
            .gas = receipt.gas_used + fees.poster_gas,
            .poster_gas = fees.poster_gas,
            .nonce = try db.get_nonce(workloads.sender.bytes),
            .fee = word(receipt.base_fee_paid + receipt.priority_fee_paid + fees.extra),
            .sender = word(try db.get_balance(workloads.sender.bytes)),
            .recipient = word(try db.get_balance(workloads.recipient.bytes)),
            .beneficiary = word(try db.get_balance(workloads.beneficiary.bytes)),
            .base_vault = word(try db.get_balance(fees.base_vault.bytes)),
            .l1_vault = word(try db.get_balance(fees.l1_vault.bytes)),
            .operator_vault = word(try db.get_balance(fees.operator_vault.bytes)),
            .storage = try storageHash(&db, fixture),
            .output = hash(receipt.output),
            .logs = vmLogsHash(&host.vm),
        };
        try db.revert_to_snapshot(snap);
        if (i == 0) {
            try checkSemantics(chain, fixture, digest);
            if (chain != .ethereum and profile == .portable)
                try verifyNative(chain, allocator, block, tx, envelope, fixture, digest);
            expected = digest;
        } else if (!std.meta.eql(expected, digest)) {
            return error.RepeatedExecutionMismatch;
        }
        if (i >= warmup) times[i - warmup] = @intCast(@max(0, dt));
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    return .{ .digest = expected, .median_ns = (@as(f64, @floatFromInt(times[samples / 2 - 1])) +
        @as(f64, @floatFromInt(times[samples / 2]))) / 2 };
}

fn checkSemantics(chain: Chain, fixture: Fixture, digest: Digest) !void {
    if (digest.success != 1 or digest.nonce != 1) return error.BenchmarkTransactionFailed;
    if (workloads.funded - workloads.int(&digest.sender) != workloads.int(&digest.fee) + fixture.value)
        return error.BenchmarkFeeMismatch;
    switch (chain) {
        .ethereum => {},
        .base => if (workloads.int(&digest.l1_vault) == 0 or workloads.int(&digest.base_vault) == 0)
            return error.MissingBaseFees,
        .arbitrum => if (digest.poster_gas == 0 or workloads.int(&digest.l1_vault) != digest.poster_gas * chain.baseFee())
            return error.MissingArbitrumPosterFee,
    }
    const name = std.mem.span(fixture.name);
    const expected: ?u256 =
        if (std.mem.eql(u8, name, "p256verify")) 1 else if (std.mem.eql(u8, name, "modexp")) 3 // 3**257 mod 17
        else if (std.mem.eql(u8, name, "arbsys_block_number")) chain.block() else if (std.mem.eql(u8, name, "arbgasinfo_poster_fee")) workloads.int(&digest.l1_vault) else if (std.mem.eql(u8, name, "erc20_transfer")) 1 else null;
    if (expected) |value| {
        if (!std.mem.eql(u8, &digest.output, &hash(&word(value)))) return error.BenchmarkOutputMismatch;
    }
    if (fixture.value != 0 and (digest.gas - digest.poster_gas != 21_000 or
        workloads.int(&digest.recipient) != workloads.transfer)) return error.BenchmarkTransferMismatch;
    if (std.mem.eql(u8, name, "erc20_transfer") and !std.mem.eql(u8, &digest.storage, &hash(&(word(977) ++ word(63)))))
        return error.BenchmarkTokenBalancesMismatch;
    if (std.mem.eql(u8, name, "uniswap_v2_swap") and std.mem.eql(u8, &digest.logs, &hash("")))
        return error.BenchmarkSwapDidNotEmitLogs;
}

pub fn main(comptime chain: Chain, init: std.process.Init) !void {
    const fixtures = comptime workloads.fixtures(chain);
    var matrix: [fixtures.len][EvmProfile.ALL.len]Result = undefined;
    for (fixtures, &matrix) |fixture, *row| {
        inline for (EvmProfile.ALL, 0..) |profile, i| {
            row[i] = run(chain, profile, std.heap.smp_allocator, init.io, fixture) catch |err| {
                std.log.err("{s} / {s}: {s}", .{ std.mem.span(fixture.name), profile.slug(), @errorName(err) });
                return err;
            };
            if (i > 0 and !std.meta.eql(row[0].digest, row[i].digest)) {
                std.log.err("parity mismatch on {s} / {s}", .{ std.mem.span(fixture.name), profile.slug() });
                return error.ParityMismatch;
            }
        }
    }
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const w = &stdout.interface;
    try w.print("# {s} Multi-Config Guillotine Benchmark\n\n", .{chain.title()});
    try w.print("**0-tolerance parity:** {d}/{d} workloads × 7/7 profiles (gas, wei, nonce, storage, output, logs)\n\n", .{ fixtures.len, fixtures.len });
    try w.writeAll("| Workload | Gas | Poster gas | portable (ns) | optimized (ns) | keccak-cached (ns) | jit-balanced (ns) | jit-aggressive (ns) | tier1-only (ns) | no-fusion (ns) | Best vs portable |\n");
    try w.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (fixtures, &matrix) |fixture, *row| {
        try w.print("| `{s}` | {d} | {d} |", .{ std.mem.span(fixture.name), row[0].digest.gas, row[0].digest.poster_gas });
        var best = row[0].median_ns;
        for (row) |result| {
            try w.print(" {d:.0} |", .{result.median_ns});
            best = @min(best, result.median_ns);
        }
        try w.print(" **{d:.2}x** |\n", .{if (best > 0) row[0].median_ns / best else 1});
    }
    try w.flush();
}

pub fn Bridge(comptime chain: Chain) type {
    return struct {
        pub fn fixture(index: usize) callconv(.c) ?*const Fixture {
            const list = comptime workloads.fixtures(chain);
            return if (index < list.len) &list[index] else null;
        }

        pub fn envelope(index: usize, buffer: [*]u8, capacity: usize) callconv(.c) usize {
            const input = fixture(index) orelse return 0;
            const allocator = std.heap.smp_allocator;
            const bytes = envelopeFor(allocator, chain, txFor(chain, input.*)) catch |err| {
                std.log.err("benchmark envelope: {s}", .{@errorName(err)});
                return 0;
            };
            defer allocator.free(bytes);
            if (bytes.len > capacity) return 0;
            @memcpy(buffer[0..bytes.len], bytes);
            return bytes.len;
        }

        pub fn bench(index: usize, profile: u8, out: *Result) callconv(.c) i32 {
            const input = fixture(index) orelse return -1;
            var io = std.Io.Threaded.init_single_threaded;
            const measured = [_]EvmProfile{ .portable, .optimized, .keccak_cached, .jit_aggressive };
            inline for (measured, 0..) |p, i| {
                if (i == profile) {
                    out.* = run(chain, p, std.heap.smp_allocator, io.io(), input.*) catch |err| {
                        std.log.err("{s} / {s}: {s}", .{ std.mem.span(input.name), p.slug(), @errorName(err) });
                        return -2;
                    };
                    return 0;
                }
            }
            return -1;
        }
    };
}
