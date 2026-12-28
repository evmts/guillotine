//! Comptime `EvmConfig` builder and optimizer for multi-chain execution.
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). Translates a
//! chain's `ChainSpec` plus an `EvmProfile` into a fully specialized `evm.EvmConfig`
//! and concrete `evm.Evm(config)` type with zero runtime dispatch overhead.

const std = @import("std");
const builtin = @import("builtin");
const evm = @import("evm");
const primitives = @import("voltaire");
const precompiles = @import("precompiles");

const chain_spec = evm.chains.chain_spec;
pub const ChainSpec = chain_spec.ChainSpec;
pub const EvmProfile = chain_spec.EvmProfile;
pub const PrecompileEntry = chain_spec.PrecompileEntry;
pub const RawPrecompileFn = chain_spec.RawPrecompileFn;

const EipOverride = @typeInfo(@FieldType(evm.Eips, "overrides")).pointer.child;
const PrecompileOverride = evm.PrecompileOverride;
const PrecompileOutput = evm.PrecompileOutput;

/// Convert `ChainSpec.eip_overrides` into `evm.Eips.overrides` at comptime.
pub fn buildEipOverrides(comptime spec: ChainSpec) []const EipOverride {
    const table = comptime blk: {
        var out: [spec.eip_overrides.len]EipOverride = undefined;
        for (spec.eip_overrides, 0..) |entry, i| {
            out[i] = .{ .eip = entry.eip, .enabled = entry.enabled };
        }
        break :blk out;
    };
    return &table;
}

fn adaptPrecompile(
    comptime raw: RawPrecompileFn,
) fn (std.mem.Allocator, []const u8, u64) anyerror!PrecompileOutput {
    return struct {
        fn run(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) anyerror!PrecompileOutput {
            const result = raw(allocator, input, gas_limit) catch |err| switch (err) {
                error.OutOfGas,
                error.InvalidInput,
                error.InvalidPoint,
                error.InvalidPairing,
                error.InvalidSignature,
                => return PrecompileOutput{ .output = &.{}, .gas_used = gas_limit, .success = false },
                else => return err,
            };
            evm.invariant.assert(result.gas_used <= gas_limit, "chains.adaptPrecompile: gas_used exceeds gas_limit");
            return PrecompileOutput{
                .output = result.output,
                .gas_used = result.gas_used,
                .success = true,
            };
        }
    }.run;
}

/// Convert `ChainSpec.precompile_entries` into `evm.PrecompileOverride` entries at comptime.
pub fn buildPrecompileOverrides(comptime spec: ChainSpec) []const PrecompileOverride {
    const table = comptime blk: {
        var out: [spec.precompile_entries.len]PrecompileOverride = undefined;
        for (spec.precompile_entries, 0..) |entry, i| {
            out[i] = .{
                .address = entry.address,
                .execute = &adaptPrecompile(entry.execute.*),
            };
        }
        break :blk out;
    };
    return &table;
}

/// Build a comptime-specialized `evm.EvmConfig` for `spec` and `profile`.
///
/// Tuning rules by profile:
/// - `portable`: safe defaults, state-dump tracking on, default 256-entry dispatch cache.
/// - `optimized`: disables state-dump bookkeeping, sizes dispatch cache to the chain's
///   contract diversity, disables unused L1 beacon/deposit/withdrawal system contracts,
///   and disables loop quota in ReleaseFast.
/// - `keccak_cached`: `optimized` + bounded thread-local Keccak-256 memoization cache.
/// - `jit_balanced`: `optimized` + Tier 2 native JIT with deterministic `.self_gas` admission.
/// - `jit_aggressive`: `optimized` + eager Tier 2 native JIT (`call_count`, threshold 2, no min size).
/// - `tier1_only`: `optimized` with Tier 0 cold baseline disabled (ablation).
/// - `no_fusion`: `optimized` with opcode superinstruction fusion disabled (ablation).
pub fn buildEvmConfig(comptime spec: ChainSpec, comptime profile: EvmProfile) evm.EvmConfig {
    comptime spec.validate();
    const is_portable = profile == .portable;
    const use_jit = profile == .jit_balanced or profile == .jit_aggressive;
    const is_aggressive = profile == .jit_aggressive;
    const jit_threshold: u32 = if (is_aggressive) 2 else 16;

    return evm.EvmConfig{
        .eips = .{
            .hardfork = spec.hardfork,
            .overrides = buildEipOverrides(spec),
            .blob_schedule_override = spec.blob_schedule,
        },
        .enable_precompiles = true,
        .enable_fusion = profile != .no_fusion,
        .fusion_profile = if (profile == .no_fusion) .off else spec.fusion_profile,
        .track_state_dump = is_portable,
        .dispatch_cache_entries = if (is_portable) 256 else spec.recommended_dispatch_entries,
        .dispatch_cache_bytes = if (is_portable) 32 * 1024 * 1024 else spec.recommended_dispatch_bytes,
        .enable_cold_tier0 = profile != .tier1_only,
        .max_bytecode_size = spec.max_bytecode_size,
        .max_initcode_size = spec.max_initcode_size,
        .block_gas_limit = spec.block_gas_limit,
        .memory_limit = spec.safeMemoryLimit(),
        .precompile_overrides = buildPrecompileOverrides(spec),
        .disabled_precompiles = spec.disabled_precompiles,
        .cold_account_access_cost = spec.cold_account_access_cost,
        .cold_sload_cost = spec.cold_sload_cost,
        .forbid_create_in_delegated = spec.forbid_create_in_delegated,
        .loop_quota = if (builtin.mode == .debug or builtin.mode == .safe) 1_000_000 else null,
        .enable_beacon_roots = spec.enable_beacon_roots,
        .enable_historical_block_hashes = spec.enable_historical_block_hashes,
        .enable_validator_deposits = spec.enable_validator_deposits,
        .enable_validator_withdrawals = spec.enable_validator_withdrawals,
        .tracer_config = .disabled,
        .enable_jit = use_jit,
        .enable_keccak_cache = profile == .keccak_cached,
        .tier_policy = .{
            .call_threshold = jit_threshold,
            .cache_capacity = spec.recommended_jit_capacity,
            .admission = if (is_aggressive) .call_count else .self_gas,
            .min_code_bytes = if (is_aggressive) 0 else 256,
        },
    };
}

/// Concrete `evm.Evm` type specialized for `spec` and `profile`.
pub fn EvmFor(comptime spec: ChainSpec, comptime profile: EvmProfile) type {
    return evm.Evm(buildEvmConfig(spec, profile));
}

const testing = std.testing;

test "buildEvmConfig applies chain limits, disabled precompiles, and profile tuning" {
    const kzg = comptime primitives.Address.fromU256(0x0A);
    const spec = comptime ChainSpec{
        .name = "test-chain",
        .chain_id = 137,
        .native_symbol = "POL",
        .family = .custom_l1,
        .hardfork = .OSAKA,
        .eip_overrides = &.{.{ .eip = 4844, .enabled = false }},
        .max_bytecode_size = 32_768,
        .max_initcode_size = 49_152,
        .block_gas_limit = 60_000_000,
        .disabled_precompiles = &.{kzg},
        .recommended_dispatch_entries = 16_384,
        .recommended_jit_capacity = 8_192,
    };

    const portable = comptime buildEvmConfig(spec, .portable);
    try testing.expect(portable.track_state_dump);
    try testing.expectEqual(@as(usize, 256), portable.dispatch_cache_entries);
    try testing.expectEqual(@as(u32, 32_768), portable.max_bytecode_size);
    try testing.expectEqual(@as(u64, 60_000_000), portable.block_gas_limit);
    try testing.expect(!portable.eips.is_eip_active(4844));
    try testing.expect(!portable.enable_beacon_roots);

    const opt = comptime buildEvmConfig(spec, .optimized);
    try testing.expect(!opt.track_state_dump);
    try testing.expectEqual(@as(usize, 16_384), opt.dispatch_cache_entries);
    try testing.expect(opt.enable_fusion);
    try testing.expect(opt.enable_cold_tier0);
    try testing.expect(!opt.enable_jit);

    const jit = comptime buildEvmConfig(spec, .jit_aggressive);
    try testing.expect(jit.enable_jit);
    try testing.expectEqual(@as(u32, 2), jit.tier_policy.call_threshold);
    try testing.expectEqual(@as(usize, 8_192), jit.tier_policy.cache_capacity);

    const kc = comptime buildEvmConfig(spec, .keccak_cached);
    try testing.expect(kc.enable_keccak_cache);

    const no_fus = comptime buildEvmConfig(spec, .no_fusion);
    try testing.expect(!no_fus.enable_fusion);

    const t1 = comptime buildEvmConfig(spec, .tier1_only);
    try testing.expect(!t1.enable_cold_tier0);

    const SpecializedEvm = EvmFor(spec, .optimized);
    try testing.expect(SpecializedEvm.isDisabledPrecompile(kzg));
    try testing.expect(!SpecializedEvm.isBuiltinPrecompileActive(kzg));
}
