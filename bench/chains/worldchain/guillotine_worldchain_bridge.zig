//! C-ABI bridge exposing Guillotine's World Chain (`480`, Jovian) hosts across all
//! seven `EvmProfile` configurations for in-process head-to-head benchmarking and
//! 0-tolerance wei/gas/storage parity verification against `op-revm`.
//!
//! The workloads (`workloads.zig`) are the single source of truth: the comparator
//! reads each one through `gwc_workload` and builds the same state and transaction
//! for the peer EVM, including the `L1Block` storage the L1 attributes deposit writes.

const std = @import("std");
const chains = @import("chains");
const workloads = @import("workloads.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const wc = chains.worldchain;
const sc = wc.system_contracts;
const EvmProfile = chains.EvmProfile;

pub const Word = [32]u8;

pub const SlotWrite = extern struct {
    slot: Word,
    value: Word,
};

/// One workload as the comparator needs it. Pointers reference static bridge memory.
pub const WorkloadDesc = extern struct {
    name_ptr: [*]const u8,
    name_len: usize,
    chain_id: u64,
    block_number: u64,
    timestamp: u64,
    block_gas_limit: u64,
    base_fee: u64,
    max_fee_per_gas: u64,
    max_priority_fee_per_gas: u64,
    gas_limit: u64,
    warmup: u32,
    iters: u32,
    is_deposit: u8,
    sender: [20]u8,
    to: [20]u8,
    coinbase: [20]u8,
    l1_block: [20]u8,
    start_balance: Word,
    value: Word,
    mint: Word,
    probe_slot: Word,
    code_ptr: ?[*]const u8,
    code_len: usize,
    input_ptr: ?[*]const u8,
    input_len: usize,
    envelope_ptr: [*]const u8,
    envelope_len: usize,
    seeds_ptr: ?[*]const SlotWrite,
    seeds_len: usize,
    /// `L1Block` slots 1, 3, 7 and 8.
    l1_slots: [4]SlotWrite,
};

pub const BenchOutcome = extern struct {
    success: u8,
    gas_used: u64,
    sender_balance: Word,
    sequencer_vault: Word,
    base_vault: Word,
    l1_vault: Word,
    operator_vault: Word,
    slot0: Word,
    probe: Word,
    median_ns: f64,
    p95_ns: f64,
};

fn word(value: u256) Word {
    var out: Word = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

const MAX_SEEDS = 4;

const SEEDS: [workloads.ALL.len][MAX_SEEDS]SlotWrite = blk: {
    @setEvalBranchQuota(100_000);
    var out: [workloads.ALL.len][MAX_SEEDS]SlotWrite = undefined;
    for (workloads.ALL, 0..) |spec, i| {
        if (spec.seeds.len > MAX_SEEDS) @compileError("raise MAX_SEEDS");
        for (0..MAX_SEEDS) |j| {
            out[i][j] = if (j < spec.seeds.len)
                .{ .slot = word(spec.seeds[j].slot), .value = word(spec.seeds[j].value) }
            else
                .{ .slot = word(0), .value = word(0) };
        }
    }
    break :blk out;
};

fn describe(index: usize) WorkloadDesc {
    const spec = workloads.ALL[index];
    const l1 = workloads.L1_ATTRIBUTES.slots();
    var l1_slots: [4]SlotWrite = undefined;
    for (l1, 0..) |write, i| l1_slots[i] = .{ .slot = word(write.slot), .value = word(write.value) };
    return .{
        .name_ptr = spec.name.ptr,
        .name_len = spec.name.len,
        .chain_id = 480,
        .block_number = workloads.BLOCK_NUMBER,
        .timestamp = workloads.TIMESTAMP,
        .block_gas_limit = workloads.BLOCK_GAS_LIMIT,
        .base_fee = workloads.BASE_FEE,
        .max_fee_per_gas = workloads.MAX_FEE,
        .max_priority_fee_per_gas = workloads.PRIORITY_FEE,
        .gas_limit = spec.gas_limit,
        .warmup = spec.warmup,
        .iters = spec.iters,
        .is_deposit = @intFromBool(spec.deposit_mint != null),
        .sender = workloads.SENDER.bytes,
        .to = spec.to.bytes,
        .coinbase = sc.SEQUENCER_FEE_VAULT.bytes,
        .l1_block = sc.L1_BLOCK.bytes,
        .start_balance = word(workloads.START_BALANCE),
        .value = word(spec.value),
        .mint = word(spec.deposit_mint orelse 0),
        .probe_slot = word(spec.probe_slot),
        .code_ptr = if (spec.code.len > 0) spec.code.ptr else null,
        .code_len = spec.code.len,
        .input_ptr = if (spec.input.len > 0) spec.input.ptr else null,
        .input_len = spec.input.len,
        .envelope_ptr = spec.envelope.ptr,
        .envelope_len = spec.envelope.len,
        .seeds_ptr = if (spec.seeds.len > 0) &SEEDS[index] else null,
        .seeds_len = spec.seeds.len,
        .l1_slots = l1_slots,
    };
}

fn runProfile(comptime profile: EvmProfile, index: usize, out: *BenchOutcome) !void {
    var io_inst = std.Io.Threaded.init_single_threaded;
    const spec = workloads.ALL[index];
    const stats = try workloads.run(profile, io_inst.io(), allocator, spec, spec.warmup, spec.iters);
    const d = stats.digest;
    out.* = .{
        .success = @intFromBool(d.success),
        .gas_used = d.gas_used,
        .sender_balance = word(d.sender_balance),
        .sequencer_vault = word(d.sequencer_vault),
        .base_vault = word(d.base_vault),
        .l1_vault = word(d.l1_vault),
        .operator_vault = word(d.operator_vault),
        .slot0 = word(d.slot0),
        .probe = word(d.probe),
        .median_ns = stats.median_ns,
        .p95_ns = stats.p95_ns,
    };
}

/// Number of workloads.
export fn gwc_workload_count() usize {
    return workloads.ALL.len;
}

/// Number of `EvmProfile`s; `profile_id` is an index into `EvmProfile.ALL`.
export fn gwc_profile_count() usize {
    return EvmProfile.ALL.len;
}

/// Slug of profile `profile_id` (not NUL-terminated); returns its length, or 0 when out of range.
export fn gwc_profile_slug(profile_id: usize, out: *[*]const u8) usize {
    if (profile_id >= EvmProfile.ALL.len) return 0;
    const slug = EvmProfile.ALL[profile_id].slug();
    out.* = slug.ptr;
    return slug.len;
}

/// Describe workload `index`. Returns 0, or -1 when `index` is out of range.
export fn gwc_workload(index: usize, out: *WorkloadDesc) i32 {
    if (index >= workloads.ALL.len) return -1;
    out.* = describe(index);
    return 0;
}

/// Run workload `index` under profile `profile_id`. Returns 0 on success, -1 for an
/// index out of range, -2 when execution failed.
export fn gwc_bench(profile_id: usize, index: usize, out: *BenchOutcome) i32 {
    if (index >= workloads.ALL.len or profile_id >= EvmProfile.ALL.len) return -1;
    inline for (EvmProfile.ALL, 0..) |profile, id| {
        if (id == profile_id) {
            runProfile(profile, index, out) catch |err| {
                std.log.err("worldchain bridge: {s} failed: {s}", .{ workloads.ALL[index].name, @errorName(err) });
                return -2;
            };
            return 0;
        }
    }
    return -1;
}
