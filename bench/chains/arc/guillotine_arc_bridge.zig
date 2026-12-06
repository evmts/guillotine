//! C-ABI bridge exposing Guillotine's Arc (`5042`, Zero8) hosts across multiple
//! `EvmProfile` configurations for in-process head-to-head benchmarking and
//! 0-tolerance wei/gas/storage/log parity verification against Arc-tuned `revm`.

const std = @import("std");
const chains = @import("chains");
const voltaire = @import("voltaire");
const workloads = @import("workloads.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const Address = voltaire.Address;

pub const ArcTxInput = extern struct {
    profile_id: u8, // 0=portable, 1=optimized, 2=keccak_cached, 3=jit_aggressive
    tx_type: u8, // 0=legacy, 2=EIP-1559
    has_setup: u8,
    reserved: u8 = 0,
    warmup: u32,
    iters: u32,
    gas_limit: u64,
    value: [32]u8, // big-endian native wei
    sender: [20]u8,
    to: [20]u8,
    input_ptr: ?[*]const u8,
    input_len: usize,
    code_ptr: ?[*]const u8,
    code_len: usize,
    setup_sender: [20]u8,
    setup_to: [20]u8,
    setup_input_ptr: ?[*]const u8,
    setup_input_len: usize,
    watch: [20]u8,
    watch_prefund: [32]u8, // big-endian native wei
    probe_address: [20]u8,
    probe_slot: [32]u8,
};

pub const ArcBenchOutcome = extern struct {
    success: u8,
    log_count: u32,
    gas_used: u64,
    median_ns: f64,
    fee_paid: [32]u8,
    sender_balance: [32]u8,
    watch_balance: [32]u8,
    validator_balance: [32]u8,
    probe_value: [32]u8,
    total_supply: [32]u8,
    output_hash: [32]u8,
    logs_hash: [32]u8,
};

fn word(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

fn slice(ptr: ?[*]const u8, len: usize) []const u8 {
    const base = ptr orelse return &.{};
    return base[0..len];
}

fn specFromRequest(req: *const ArcTxInput) workloads.TxSpec {
    return .{
        .tx_type = req.tx_type,
        .sender = .{ .bytes = req.sender },
        .to = .{ .bytes = req.to },
        .value = std.mem.readInt(u256, &req.value, .big),
        .gas_limit = req.gas_limit,
        .input = slice(req.input_ptr, req.input_len),
        .code = slice(req.code_ptr, req.code_len),
        .setup = if (req.has_setup != 0) .{
            .sender = .{ .bytes = req.setup_sender },
            .to = .{ .bytes = req.setup_to },
            .input = slice(req.setup_input_ptr, req.setup_input_len),
        } else null,
        .watch = .{ .bytes = req.watch },
        .watch_prefund = std.mem.readInt(u256, &req.watch_prefund, .big),
        .probe_address = .{ .bytes = req.probe_address },
        .probe_slot = std.mem.readInt(u256, &req.probe_slot, .big),
    };
}

fn runProfileBench(
    comptime profile: chains.EvmProfile,
    req: *const ArcTxInput,
    out: *ArcBenchOutcome,
) !void {
    var io_inst = std.Io.Threaded.init_single_threaded;
    const result = try workloads.run(profile, allocator, io_inst.io(), specFromRequest(req), req.warmup, req.iters);
    const digest = result.digest;
    out.* = .{
        .success = @intFromBool(digest.success),
        .log_count = digest.log_count,
        .gas_used = digest.gas_used,
        .median_ns = result.median_ns,
        .fee_paid = word(digest.fee_paid),
        .sender_balance = word(digest.sender_balance),
        .watch_balance = word(digest.watch_balance),
        .validator_balance = word(digest.validator_balance),
        .probe_value = word(digest.probe_value),
        .total_supply = word(digest.total_supply),
        .output_hash = digest.output_hash,
        .logs_hash = digest.logs_hash,
    };
}

/// Run one Arc transaction benchmark. Returns 0, -1 for an unknown profile, or -2 when
/// execution returned an error (which is logged).
export fn garc_bench_tx(req: *const ArcTxInput, out: *ArcBenchOutcome) i32 {
    const res = switch (req.profile_id) {
        0 => runProfileBench(.portable, req, out),
        1 => runProfileBench(.optimized, req, out),
        2 => runProfileBench(.keccak_cached, req, out),
        3 => runProfileBench(.jit_aggressive, req, out),
        else => return -1,
    };
    res catch |err| {
        std.log.err("garc_bench_tx failed: {s}", .{@errorName(err)});
        return -2;
    };
    return 0;
}
