//! Replay the four pinned user calls and compare their application state and fee credits to Nitro.
const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const Address = @import("voltaire").Address;
const arb = evm.layer2.arbitrum;
const robin = chains.robinhood;
const Fixture = @import("fixture.zig").Fixture;
pub const Workload = @import("fixture.zig").Workload;

const spec = chains.hosts.robinhood.messageSpec(.mainnet);

fn dispatch(ctx: ?*anyopaque, call: evm.StatefulPrecompileCall) !?evm.StatefulPrecompileOutput {
    const state: *const chains.hosts.robinhood.ReadOnlyContext = @ptrCast(@alignCast(ctx orelse return error.MissingContext));
    if (try state.query(call)) |result| return result;
    if (arb.precompiles.isArbitrumPrecompile(call.address)) return error.UnexpectedArbOSMethod;
    return null;
}

fn credit(db: *evm.Database, address: Address, amount: u256) !void {
    if (amount == 0) return;
    var account = (try db.get_account(address.bytes)) orelse evm.Account.zero();
    account.balance = try std.math.add(u256, account.balance, amount);
    try db.set_account(address.bytes, account);
}

const Result = struct { gas: u64, output: []const u8, fees: robin.fees.Credits };

fn replay(vm: anytype, state: *chains.hosts.robinhood.ReadOnlyContext, f: Fixture, cfg: chains.RobinhoodFeeState) !Result {
    const db = state.views.db;
    const eips = evm.Eips{ .hardfork = .OSAKA };
    const tokens = eips.tokens_in_calldata(f.input);
    const intrinsic = eips.intrinsic_gas_cost(false) + eips.calldata_gas_cost(tokens, false, f.input.len);
    const units = try robin.fees.posterUnits(std.heap.c_allocator, f.envelope, cfg.compression_level, f.estimate);
    const poster = robin.fees.gasForUnits(units, cfg.poster_price, f.gas_price);
    state.views.current_poster_fee = @as(u256, poster) * f.gas_price;
    try chains.hosts.robinhood.recordPosterUnits(db, units);
    const available = try std.math.sub(u64, f.gas_limit, try std.math.add(u64, intrinsic, poster));
    if (!f.estimate and available > cfg.per_tx_limit) return error.UnexpectedComputeLimit;
    if (cfg.collect_tips) return error.UnexpectedTipCollection;
    var sender = (try db.get_account(f.sender.bytes)) orelse return error.MissingSender;
    sender.balance = try std.math.sub(u256, sender.balance, @as(u256, f.gas_limit) * f.gas_price);
    sender.nonce = try std.math.add(u64, sender.nonce, 1);
    try db.set_account(f.sender.bytes, sender);
    vm.resetForTx();
    vm.origin = f.sender;
    vm.gas_price = f.gas_price;
    try eips.pre_warm_transaction_addresses(&vm.access_list, f.sender, f.to, f.block.coinbase);
    for (1..18) |i| try vm.access_list.pre_warm_addresses(&.{Address.fromU256(i)});
    try vm.access_list.pre_warm_addresses(&arb.precompiles.PRECOMPILE_ADDRESSES);
    var res = vm.runInnerWithRoots(.{ .call = .{
        .caller = f.sender,
        .to = f.to,
        .input = f.input,
        .value = f.value,
        .gas = available,
    } });
    defer if (res.trace) |*trace| trace.deinit();
    if (vm.host_failure) |err| return err;
    if (!res.success or res.gas_left > available) return error.MessageExecutionFailed;
    const raw = f.gas_limit - res.gas_left;
    const floor = if (cfg.calldata_floor) eips.floor_gas_cost(tokens) else 0;
    const gas = @max(floor, raw - eips.eip_3529_gas_refund_cap(raw, vm.gas_refund_counter));
    const fees = try robin.fees.credits(gas, poster, f.block.base_fee, cfg.minimum, cfg.infra_account.toU256() != 0);
    try credit(db, f.sender, @as(u256, f.gas_limit - gas) * f.gas_price);
    try credit(db, cfg.infra_account, fees.infra);
    try credit(db, cfg.network_account, fees.network);
    try credit(db, arb.chain_config.L1_PRICER_FUNDS_POOL_ADDRESS, fees.poster);
    try chains.hosts.robinhood.settleSingleResource(db, fees.poster, if (f.gas_price > 0) gas - poster else 0);
    return .{ .gas = gas, .output = res.output, .fees = fees };
}

pub const Stats = extern struct { gas: u64, median_ns: u64 };

pub fn measure(comptime profile: chains.EvmProfile, workload: Workload, io: std.Io) !Stats {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const f = try Fixture.parse(arena.allocator(), workload);
    var db = evm.Database.init(std.heap.c_allocator);
    defer db.deinit();
    try f.seed(arena.allocator(), &db);
    var oracle = evm.Database.init(std.heap.c_allocator);
    defer oracle.deinit();
    try f.seedExpected(arena.allocator(), &oracle);
    const fees = try chains.RobinhoodFeeState.read(&db, .mainnet);
    const expected = robin.fees.Credits{
        .infra = try f.feeCredit(fees.infra_account),
        .network = try f.feeCredit(fees.network_account),
        .poster = try f.feeCredit(arb.chain_config.L1_PRICER_FUNDS_POOL_ADDRESS),
    };
    const Vm = chains.evm_profiles.EvmFor(spec, profile);
    var vm = try Vm.init(std.heap.c_allocator, &db, f.block, .{
        .chain_id = f.block.chain_id,
        .gas_limit = f.gas_limit,
        .coinbase = f.block.coinbase,
    }, f.gas_price, f.sender);
    defer vm.deinit();
    var state = chains.hosts.robinhood.ReadOnlyContext{
        .id = .{ .chain = f.block.chain_id, .block = f.number, .version = @backingInt(fees.version) },
        .views = .{ .db = &db, .block_base_fee = f.block.base_fee, .current_poster_fee = 0, .current_redeemer = Address.fromU256(0) },
    };
    vm.setStatefulPrecompileDispatcher(.{ .context = &state, .execute = dispatch });
    const warmup = 24;
    var samples: [41]u64 = undefined;
    for (0..warmup + samples.len) |i| {
        const mark = try db.create_snapshot();
        const start = std.Io.Clock.awake.now(io);
        const result = try replay(&vm, &state, f, fees);
        const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        if (result.gas != f.gas_used) {
            std.log.err("{s}/{s}: Nitro gas {d}, Guillotine gas {d}", .{
                @tagName(workload), profile.slug(), f.gas_used, result.gas,
            });
            return error.GasMismatch;
        }
        if (!std.mem.eql(u8, f.output, result.output)) return error.OutputMismatch;
        if (!std.meta.eql(expected, result.fees)) return error.FeeMismatch;
        try Fixture.checkState(&db, &oracle);
        try db.revert_to_snapshot(mark);
        db.clear_transient_storage();
        if (i >= warmup) samples[i - warmup] = @intCast(@max(0, elapsed));
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return .{ .gas = f.gas_used, .median_ns = samples[samples.len / 2] };
}
