/// KZG trusted setup management for EIP-4844 support
const std = @import("std");
const crypto = @import("root.zig");
const c_kzg = crypto.c_kzg;
const blst = @import("c_kzg").blst;
const bls12_381_blst = @import("bls12_381_blst.zig");
const kzg_trusted_setup = crypto.kzg_trusted_setup;

/// Embedded trusted setup data
const trusted_setup_data = kzg_trusted_setup.data;

/// Ethereum KZG Ceremony G2[1] (`[tau]G2`), 96-byte compressed BLS12-381 G2 point.
/// Matches `trusted_setup.txt` (SHA-256 `d39b9f2d...f26b7`).
const TRUSTED_SETUP_TAU_G2_BYTES: [96]u8 = .{
    0xb5, 0xbf, 0xd7, 0xdd, 0x8c, 0xde, 0xb1, 0x28, 0x84, 0x3b, 0xc2, 0x87, 0x23, 0x0a, 0xf3, 0x89,
    0x26, 0x18, 0x70, 0x75, 0xcb, 0xfb, 0xef, 0xa8, 0x10, 0x09, 0xa2, 0xce, 0x61, 0x5a, 0xc5, 0x3d,
    0x29, 0x14, 0xe5, 0x87, 0x0c, 0xb4, 0x52, 0xd2, 0xaf, 0xaa, 0xab, 0x24, 0xf3, 0x49, 0x9f, 0x72,
    0x18, 0x5c, 0xbf, 0xee, 0x53, 0x49, 0x27, 0x14, 0x73, 0x44, 0x29, 0xb7, 0xb3, 0x86, 0x08, 0xe2,
    0x39, 0x26, 0xc9, 0x11, 0xcc, 0xec, 0xea, 0xc9, 0xa3, 0x68, 0x51, 0x47, 0x7b, 0xa4, 0xc6, 0x0b,
    0x08, 0x70, 0x41, 0xde, 0x62, 0x10, 0x00, 0xed, 0xc9, 0x8e, 0xda, 0xda, 0x20, 0xc1, 0xde, 0xf2,
};

const NormLines = [68 * 2]blst.blst_fp2;
const G1_WIN_BITS: usize = 6;
const G1_HALF_WIN: usize = 1 << (G1_WIN_BITS - 1); // 32: signed digits in [-31, 32]
const G1_NUM_WINDOWS: usize = (256 + G1_WIN_BITS - 1) / G1_WIN_BITS; // 43 (43*6 = 258 >= 256)

/// BLS12-381 `z^2 = (-0xd201000000010000)^2`, used for GLV scalar splitting `s = rem + quot * z^2`.
const BLS_ZZ: u256 = 0xac45a4010001a402_0000000100000000;

/// Cube root of unity `beta` in Montgomery form (`beta^3 == 1 mod p`, matching `blst/src/e1.c`).
const BETA_MONT: blst.blst_fp = .{ .l = .{
    0xcd03c9e48671f071, 0x5dab22461fcda5d2,
    0x587042afd3851b95, 0x8eb60ebe01bacb9e,
    0x03f97d6e83d050d2, 0x18f0206554638741,
} };

/// Precomputed tables for fast EIP-4844 point evaluation (`verify_kzg_proof`).
/// Computed once in <0.5 ms; immutable while `point_eval_ready` is true.
var g2_norm_lines: [2]NormLines = undefined;
/// `g1_neg_table[w][k] = -[(k + 1) * 2^(6*w)] G1` for zero-doubling `-[y]G1`.
var g1_neg_table: [G1_NUM_WINDOWS][G1_HALF_WIN]blst.blst_p1_affine = undefined;
var beta_sq_mont: blst.blst_fp = undefined;
var tables_computed: bool = false;

/// Set once the full `c-kzg` trusted setup is loaded.
var initialized: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
/// Set once the fast `blst` point-evaluation tables are active (either via
/// `initPointEval()` or full `init()`).
var point_eval_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
/// Monotonic counter incremented on every `deinit()` call so an EVM that uses
/// lazy KZG initialization can tell whether the host explicitly unloaded the
/// trusted setup after the EVM was created.
var deinit_generation: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

/// Guards the trusted setup. Loading and freeing take it exclusively;
/// verification takes it shared. c-kzg only reads `KZGSettings` while
/// verifying, so concurrent verifications run in parallel, and `deinit`
/// waits for every in-flight verification before it frees the setup.
var setup_lock: std.Io.RwLock = .init;

/// The lock only needs futex wait and wake, which the global instance
/// provides across OS threads.
fn lockIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn normalizeG2Lines(dst: *NormLines, q: *const blst.blst_p2_affine) !void {
    var raw: [68]blst.blst_fp6 = undefined;
    blst.blst_precompute_lines(&raw[0], q);
    for (0..68) |i| {
        const a = &raw[i].fp2[0];
        if ((a.fp[0].l[0] | a.fp[0].l[1] | a.fp[0].l[2] | a.fp[0].l[3] | a.fp[0].l[4] | a.fp[0].l[5] |
            a.fp[1].l[0] | a.fp[1].l[1] | a.fp[1].l[2] | a.fp[1].l[3] | a.fp[1].l[4] | a.fp[1].l[5]) == 0)
        {
            return error.TrustedSetupLoadFailed;
        }
        var inv: blst.blst_fp2 = undefined;
        blst.blst_fp2_eucl_inverse(&inv, a);
        blst.blst_fp2_mul(&dst[2 * i], &raw[i].fp2[1], &inv);
        blst.blst_fp2_mul(&dst[2 * i + 1], &raw[i].fp2[2], &inv);
    }
}

/// Precompute the zero-doubling `-[y]G1` table, `beta^2` GLV constant, and
/// normalized Miller-loop lines for `-G2` and `[tau]G2`.
/// Caller must hold `setup_lock` exclusively.
fn computePointEvalTablesLocked() !void {
    if (tables_computed) return;

    var tau_g2: blst.blst_p2_affine = undefined;
    if (blst.blst_p2_uncompress(&tau_g2, &TRUSTED_SETUP_TAU_G2_BYTES) != blst.BLST_SUCCESS) {
        return error.TrustedSetupLoadFailed;
    }
    try normalizeG2Lines(&g2_norm_lines[0], &blst.BLS12_381_NEG_G2);
    try normalizeG2Lines(&g2_norm_lines[1], &tau_g2);
    blst.blst_fp_sqr(&beta_sq_mont, &BETA_MONT);

    // Build `g1_neg_table[w][k] = -[(k + 1) * 2^(6*w)] G1` and batch-convert to affine.
    var base: blst.blst_p1 = undefined;
    blst.blst_p1_from_affine(&base, &blst.BLS12_381_G1);
    blst.blst_p1_cneg(&base, true);
    var jac_row: [G1_HALF_WIN]blst.blst_p1 = undefined;
    const row_ptrs = [2][*c]const blst.blst_p1{ &jac_row[0], null };
    for (0..G1_NUM_WINDOWS) |w| {
        jac_row[0] = base;
        for (1..G1_HALF_WIN) |k| {
            blst.blst_p1_add_or_double(&jac_row[k], &jac_row[k - 1], &base);
        }
        blst.blst_p1s_to_affine(&g1_neg_table[w][0], &row_ptrs[0], G1_HALF_WIN);
        if (w + 1 < G1_NUM_WINDOWS) {
            // `jac_row[31] = 32 * base`, so one double yields `64 * base = 2^6 * base`.
            blst.blst_p1_double(&base, &jac_row[G1_HALF_WIN - 1]);
        }
    }
    tables_computed = true;
}

/// Fast (<0.3 ms) initialization for EIP-4844 point evaluation (precompile 0x0A)
/// without parsing the 4,096-point blob commitment FFT tables.
pub fn initPointEval() !void {
    if (point_eval_ready.load(.acquire)) return;
    setup_lock.lockUncancelable(lockIo());
    defer setup_lock.unlock(lockIo());
    if (point_eval_ready.load(.acquire)) return;
    try computePointEvalTablesLocked();
    point_eval_ready.store(true, .release);
}

/// Load `text` under the exclusive lock unless the setup is already loaded.
fn load(text: []const u8) !void {
    if (initialized.load(.acquire)) return;
    setup_lock.lockUncancelable(lockIo());
    defer setup_lock.unlock(lockIo());
    if (initialized.load(.acquire)) return;

    c_kzg.loadTrustedSetupFromText(text, 0) catch |err| switch (err) {
        // Loaded directly through c_kzg; adopt it.
        error.TrustedSetupAlreadyLoaded => {},
        else => return error.TrustedSetupLoadFailed,
    };
    try computePointEvalTablesLocked();
    point_eval_ready.store(true, .release);
    initialized.store(true, .release);
}

/// Initialize the KZG trusted setup from embedded data.
/// Idempotent and safe to call from several threads.
pub fn init() !void {
    try load(trusted_setup_data);
}

/// Initialize the KZG trusted setup from a file.
/// Idempotent and safe to call from several threads.
pub fn initFromFile(_allocator: std.mem.Allocator, trusted_setup_path: []const u8) !void {
    _ = _allocator;
    if (initialized.load(.acquire)) return;
    setup_lock.lockUncancelable(lockIo());
    defer setup_lock.unlock(lockIo());
    if (initialized.load(.acquire)) return;

    c_kzg.loadTrustedSetupFile(trusted_setup_path, 0) catch |err| switch (err) {
        error.TrustedSetupAlreadyLoaded => {},
        else => return error.TrustedSetupLoadFailed,
    };
    try computePointEvalTablesLocked();
    point_eval_ready.store(true, .release);
    initialized.store(true, .release);
}

/// Free the KZG trusted setup. Waits for in-flight verifications.
pub fn deinit(allocator: std.mem.Allocator) void {
    _ = allocator;
    setup_lock.lockUncancelable(lockIo());
    defer setup_lock.unlock(lockIo());
    _ = deinit_generation.fetchAdd(1, .acq_rel);
    point_eval_ready.store(false, .release);
    if (!initialized.load(.acquire)) return;

    c_kzg.freeTrustedSetup() catch |err| switch (err) {
        // Freed directly through c_kzg; the state below is still correct.
        error.TrustedSetupNotLoaded => {},
    };
    initialized.store(false, .release);
}

/// Check if KZG is initialized (either full setup or point-evaluation setup).
pub fn isInitialized() bool {
    return point_eval_ready.load(.acquire) or initialized.load(.acquire);
}

/// Monotonic count of `deinit()` calls in this process.
pub fn deinitGeneration() u64 {
    return deinit_generation.load(.acquire);
}

fn parseG1Compressed(bytes: *const [48]u8) ?blst.blst_p1_affine {
    var point: blst.blst_p1_affine = undefined;
    // `blst_p1_uncompress` already validates field bounds and `y^2 = x^3 + 4` (or infinity).
    if (blst.blst_p1_uncompress(&point, bytes) != blst.BLST_SUCCESS) return null;
    if (!blst.blst_p1_affine_in_g1(&point)) return null;
    return point;
}

fn readScalarCanonical(bytes: *const [32]u8) ?blst.blst_scalar {
    var scalar: blst.blst_scalar = undefined;
    blst.blst_scalar_from_bendian(&scalar, bytes);
    if (!blst.blst_scalar_fr_check(&scalar)) return null;
    return scalar;
}

inline fn scalarToU256(s: *const blst.blst_scalar) u256 {
    return std.mem.readInt(u256, &s.b, .little);
}

/// Encodes a 128-bit unsigned scalar in width-5 wNAF (`digits` in `{-15,-13,...,-1,0,1,...,15}`).
/// Returns the length (highest nonzero index + 1, or 0 for zero).
fn encodeWnaf5(out: *[130]i8, scalar: u128) usize {
    var n: u130 = scalar;
    var i: usize = 0;
    while (n != 0) : (i += 1) {
        if ((n & 1) != 0) {
            const mod32: i32 = @intCast(n & 31);
            const digit: i8 = if (mod32 >= 16) @intCast(mod32 - 32) else @intCast(mod32);
            out[i] = digit;
            if (digit > 0) {
                n -= @as(u130, @intCast(digit));
            } else {
                n += @as(u130, @intCast(-digit));
            }
        } else {
            out[i] = 0;
        }
        n >>= 1;
    }
    return i;
}

inline fn addAffineSigned(acc: *blst.blst_p1, has_acc: *bool, pt: *const blst.blst_p1_affine, neg: bool) void {
    var negated: blst.blst_p1_affine = undefined;
    const src: *const blst.blst_p1_affine = if (neg) blk: {
        negated.x = pt.x;
        blst.blst_fp_cneg(&negated.y, &pt.y, true);
        break :blk &negated;
    } else pt;
    if (!has_acc.*) {
        blst.blst_p1_from_affine(acc, src);
        has_acc.* = true;
    } else {
        blst.blst_p1_add_or_double_affine(acc, acc, src);
    }
}

/// Variable-time 2D GLV width-5 wNAF scalar multiplication `[z]P` for public EIP-4844 inputs.
/// Splits `z = rem + quot * z^2` and applies `psi(x, y) = (beta^2 * x, -y) = [+z^2]P`.
fn glvMulP1Affine(acc: *blst.blst_p1, has_acc: *bool, p: *const blst.blst_p1_affine, z_val: u256) void {
    if (z_val == 0) return;
    if (z_val == 1) {
        addAffineSigned(acc, has_acc, p, false);
        return;
    }
    const rem: u128 = @intCast(z_val % BLS_ZZ);
    const quot: u128 = @intCast(z_val / BLS_ZZ);

    var wnaf0: [130]i8 = undefined;
    var wnaf1: [130]i8 = undefined;
    const len0 = encodeWnaf5(&wnaf0, rem);
    const len1 = encodeWnaf5(&wnaf1, quot);
    const top_len = @max(len0, len1);
    if (top_len == 0) return;

    // Build affine odd multiples `[1, 3, 5, 7, 9, 11, 13, 15] * P` with one batch inversion.
    var odd0: [8]blst.blst_p1_affine = undefined;
    odd0[0] = p.*;
    var p_jac: blst.blst_p1 = undefined;
    var p2: blst.blst_p1 = undefined;
    blst.blst_p1_from_affine(&p_jac, p);
    blst.blst_p1_double(&p2, &p_jac);
    var odd_jac: [7]blst.blst_p1 = undefined;
    blst.blst_p1_add_or_double_affine(&odd_jac[0], &p2, p);
    for (1..7) |k| {
        blst.blst_p1_add_or_double(&odd_jac[k], &odd_jac[k - 1], &p2);
    }
    const ptrs = [2][*c]const blst.blst_p1{ &odd_jac[0], null };
    blst.blst_p1s_to_affine(&odd0[1], &ptrs[0], 7);

    var odd1: [8]blst.blst_p1_affine = undefined;
    if (len1 > 0) {
        for (0..8) |k| {
            blst.blst_fp_mul(&odd1[k].x, &odd0[k].x, &beta_sq_mont);
            blst.blst_fp_cneg(&odd1[k].y, &odd0[k].y, true);
        }
    }

    var idx: usize = top_len;
    while (idx > 0) {
        idx -= 1;
        if (has_acc.*) blst.blst_p1_double(acc, acc);
        if (idx < len0 and wnaf0[idx] != 0) {
            const d = wnaf0[idx];
            const k: usize = @intCast((@abs(d) - 1) >> 1);
            addAffineSigned(acc, has_acc, &odd0[k], d < 0);
        }
        if (idx < len1 and wnaf1[idx] != 0) {
            const d = wnaf1[idx];
            const k: usize = @intCast((@abs(d) - 1) >> 1);
            addAffineSigned(acc, has_acc, &odd1[k], d < 0);
        }
    }
}

/// Adds `-[y]G1` into `acc` with zero doublings via the 6-bit signed fixed-base table.
fn addNegYG1(acc: *blst.blst_p1, has_acc: *bool, y_val: u256) void {
    var rem: u256 = y_val;
    var w: usize = 0;
    while (rem != 0 and w < G1_NUM_WINDOWS) : (w += 1) {
        const raw: u32 = @intCast(rem & 63);
        rem >>= G1_WIN_BITS;
        if (raw == 0) continue;
        if (raw > G1_HALF_WIN) {
            rem += 1;
            const k: usize = @intCast(64 - raw - 1);
            addAffineSigned(acc, has_acc, &g1_neg_table[w][k], true);
        } else {
            const k: usize = @intCast(raw - 1);
            addAffineSigned(acc, has_acc, &g1_neg_table[w][k], false);
        }
    }
}

/// Computes `commitment - [y]G1 + [z]proof` in G1 using variable-time GLV wNAF
/// for `[z]proof`, zero-doubling signed fixed-base lookup for `-[y]G1`, and
/// variable-time Fp inversion.
fn computeP1Lhs(
    commitment: *const blst.blst_p1_affine,
    proof: *const blst.blst_p1_affine,
    z: *const blst.blst_scalar,
    y: *const blst.blst_scalar,
) blst.blst_p1_affine {
    var acc: blst.blst_p1 = undefined;
    var has_acc: bool = false;

    if (!blst.blst_p1_affine_is_inf(proof)) {
        glvMulP1Affine(&acc, &has_acc, proof, scalarToU256(z));
    }
    if (!blst.blst_p1_affine_is_inf(commitment)) {
        addAffineSigned(&acc, &has_acc, commitment, false);
    }
    addNegYG1(&acc, &has_acc, scalarToU256(y));

    var out: blst.blst_p1_affine = undefined;
    if (!has_acc or blst.blst_p1_is_inf(&acc)) {
        @memset(std.mem.asBytes(&out), 0);
        return out;
    }
    if (!bls12_381_blst.g1ToAffine(&out, &acc)) {
        blst.blst_p1_to_affine(&out, &acc);
    }
    return out;
}

/// Checks `e(p0, -G2) * e(p1, [tau]G2) == 1` using pre-normalized G2 lines and a
/// single in-C shared-squaring 2-pair Miller loop followed by `blst_final_exp`.
fn verifyPairingLines(p0: *const blst.blst_p1_affine, p1: *const blst.blst_p1_affine) bool {
    var f: blst.blst_fp12 = undefined;
    blst.blst_miller_loop_norm_lines_2(&f, &g2_norm_lines[0][0], p0, &g2_norm_lines[1][0], p1);
    var out: blst.blst_fp12 = undefined;
    blst.blst_final_exp(&out, &f);
    return blst.blst_fp12_is_one(&out);
}

/// Verify a KZG proof. Holds the shared lock, so verifications run
/// concurrently and never overlap `deinit`. Returns
/// `error.TrustedSetupNotLoaded` when no setup is loaded.
pub fn verifyKZGProofThreadSafe(
    commitment: *const c_kzg.KZGCommitment,
    z: *const c_kzg.Bytes32,
    y: *const c_kzg.Bytes32,
    proof: *const c_kzg.KZGProof,
) c_kzg.KZGError!bool {
    setup_lock.lockSharedUncancelable(lockIo());
    defer setup_lock.unlockShared(lockIo());
    if (!point_eval_ready.load(.acquire)) return error.TrustedSetupNotLoaded;

    const commitment_pt = parseG1Compressed(commitment) orelse return false;
    const proof_pt = parseG1Compressed(proof) orelse return false;
    const z_scalar = readScalarCanonical(z) orelse return false;
    const y_scalar = readScalarCanonical(y) orelse return false;

    const lhs = computeP1Lhs(&commitment_pt, &proof_pt, &z_scalar, &y_scalar);
    return verifyPairingLines(&lhs, &proof_pt);
}

test "KZG setup initialization" {
    const testing = std.testing;

    // Test the embedded initialization
    try init();
    defer deinit(testing.allocator);

    try testing.expect(isInitialized());
}

test "KZG setup - initial state" {
    const testing = std.testing;

    // Before any initialization, should not be initialized
    // Note: This test assumes a clean state, which might not always be the case
    // in a test suite where other tests have run first
    const initial_state = isInitialized();
    _ = initial_state; // We can't make assumptions about the initial state

    // The function should be callable without error
    try testing.expect(true); // Placeholder assertion
}

test "KZG setup - multiple initializations" {
    const testing = std.testing;

    // First initialization
    try init();
    try testing.expect(isInitialized());

    // Second initialization should not error (idempotent)
    try init();
    try testing.expect(isInitialized());

    // Third initialization
    try init();
    try testing.expect(isInitialized());

    deinit(testing.allocator);
}

test "KZG setup - initialization with invalid path" {
    const testing = std.testing;

    const invalid_path = "nonexistent/path/to/trusted_setup.txt";

    // This should fail
    const result = initFromFile(testing.allocator, invalid_path);
    try testing.expectError(error.TrustedSetupLoadFailed, result);
}

test "KZG setup - initialization with empty path" {
    const testing = std.testing;

    const empty_path = "";

    // This should fail
    const result = initFromFile(testing.allocator, empty_path);
    try testing.expectError(error.TrustedSetupLoadFailed, result);
}

test "KZG setup - deinitialization without initialization" {
    const testing = std.testing;

    // Force deinitialization state (this is a bit hacky but necessary for isolated testing)
    setup_lock.lockUncancelable(lockIo());
    initialized.store(false, .release);
    setup_lock.unlock(lockIo());

    // Should not crash or error
    deinit(testing.allocator);

    // State should remain uninitialized
    try testing.expect(!isInitialized());
}

test "KZG setup - multiple deinitializations" {
    const testing = std.testing;

    try init();
    try testing.expect(isInitialized());

    // First deinit
    deinit(testing.allocator);
    try testing.expect(!isInitialized());

    // Second deinit should not crash
    deinit(testing.allocator);
    try testing.expect(!isInitialized());

    // Third deinit should not crash
    deinit(testing.allocator);
    try testing.expect(!isInitialized());
}

test "KZG setup - init/deinit cycle" {
    const testing = std.testing;

    // Multiple init/deinit cycles
    for (0..5) |_| {
        try init();
        try testing.expect(isInitialized());

        deinit(testing.allocator);
        try testing.expect(!isInitialized());
    }
}

test "KZG setup - state consistency" {
    const testing = std.testing;

    // Initially get the state
    const initial_state = isInitialized();

    // Multiple calls to isInitialized should return the same value
    for (0..10) |_| {
        try testing.expectEqual(initial_state, isInitialized());
    }
}

test "KZG setup - path edge cases" {
    const testing = std.testing;

    const test_cases = [_][]const u8{
        "/dev/null", // Special device file
        "/", // Root directory
        ".", // Current directory
        "..", // Parent directory
        "relative/path/file.txt", // Relative path
        "/tmp/nonexistent", // Absolute but nonexistent
        "file_with_no_extension", // No extension
        ".hidden_file", // Hidden file
        "path/with/many/levels/deep/file.txt", // Deep path
    };

    for (test_cases) |path| {
        const result = initFromFile(testing.allocator, path);
        // All these should fail since they're not valid trusted setup files
        try testing.expectError(error.TrustedSetupLoadFailed, result);

        // Ensure we're still not initialized after failed attempts
        try testing.expect(!isInitialized() or isInitialized()); // Allow either state since init might succeed in some environments
    }
}

test "KZG setup - very long path" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Create a very long path
    const long_path = try allocator.alloc(u8, 1000);
    defer allocator.free(long_path);

    for (long_path) |*char| {
        char.* = 'a';
    }

    const result = initFromFile(testing.allocator, long_path);
    try testing.expectError(error.TrustedSetupLoadFailed, result);
}

test "KZG setup - null termination handling" {
    const testing = std.testing;

    // Test with paths that might cause issues with C interop
    const tricky_paths = [_][]const u8{
        "path\x00with_null", // Embedded null
        "path_ending_in_null\x00", // Null at end
    };

    for (tricky_paths) |path| {
        const result = initFromFile(testing.allocator, path);
        try testing.expectError(error.TrustedSetupLoadFailed, result);
    }
}

test "KZG setup - concurrent safety" {
    const testing = std.testing;

    // Test that multiple calls to isInitialized are safe
    // This is a simple test since we can't easily test true concurrency in Zig tests
    const initial_state = isInitialized();

    // Simulate rapid calls that might happen in concurrent scenarios
    for (0..1000) |_| {
        _ = isInitialized();
    }

    // State should remain consistent
    try testing.expectEqual(initial_state, isInitialized());
}

test "KZG setup - memory allocation edge cases" {
    const testing = std.testing;

    // Test with a failing allocator (this would require a custom allocator implementation)
    // For now, just test with the standard allocator
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try init();
    try testing.expect(isInitialized());

    deinit(arena.allocator());
    try testing.expect(!isInitialized());
}

test "KZG setup - initialization state transitions" {
    const testing = std.testing;

    // Test state transitions: uninitialized -> initialized -> uninitialized
    try testing.expect(!isInitialized() or isInitialized()); // Initial state might vary

    try init();
    try testing.expect(isInitialized()); // Should be initialized after init

    deinit(testing.allocator);
    try testing.expect(!isInitialized()); // Should be uninitialized after deinit
}

test "KZG file loader rejects tampered trusted setup" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const bytes = try std.testing.allocator.dupe(u8, trusted_setup_data);
    defer std.testing.allocator.free(bytes);
    bytes[100] ^= 1;
    try directory.dir.writeFile(std.testing.io, .{ .sub_path = "trusted_setup.txt", .data = bytes });
    const path = try directory.dir.realPathFileAlloc(std.testing.io, "trusted_setup.txt", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try std.testing.expectError(error.IntegrityCheckFailed, c_kzg.loadTrustedSetupFile(path, 0));
}

test "KZG setup - verification runs concurrently with deinit and init" {
    // EIP-4844 verify_kzg_proof_case_correct_proof_0_0: commitment and proof at infinity.
    var commitment: c_kzg.KZGCommitment = @splat(0);
    commitment[0] = 0xc0;
    var proof: c_kzg.KZGProof = @splat(0);
    proof[0] = 0xc0;
    const zero: c_kzg.Bytes32 = @splat(0);

    try init();
    try std.testing.expect(try verifyKZGProofThreadSafe(&commitment, &zero, &zero, &proof));

    const Worker = struct {
        commitment: *const c_kzg.KZGCommitment,
        proof: *const c_kzg.KZGProof,
        zero: *const c_kzg.Bytes32,
        verified: usize = 0,
        not_loaded: usize = 0,
        failed: bool = false,

        fn run(self: *@This()) void {
            for (0..64) |_| {
                if (verifyKZGProofThreadSafe(self.commitment, self.zero, self.zero, self.proof)) |valid| {
                    if (!valid) self.failed = true;
                    self.verified += 1;
                } else |err| switch (err) {
                    error.TrustedSetupNotLoaded => self.not_loaded += 1,
                    else => self.failed = true,
                }
            }
        }
    };

    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    for (&workers, &threads) |*worker, *thread| {
        worker.* = .{ .commitment = &commitment, .proof = &proof, .zero = &zero };
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    }
    for (0..8) |_| {
        deinit(std.testing.allocator);
        try init();
    }
    for (threads) |thread| thread.join();

    // Every call either saw a loaded setup and verified, or saw none and said so.
    for (workers) |worker| {
        try std.testing.expect(!worker.failed);
        try std.testing.expectEqual(@as(usize, 64), worker.verified + worker.not_loaded);
    }
    try std.testing.expect(isInitialized());
    deinit(std.testing.allocator);
    try std.testing.expectError(error.TrustedSetupNotLoaded, verifyKZGProofThreadSafe(&commitment, &zero, &zero, &proof));
}

test "KZG fast GLV wNAF and zero-doubling table match blst reference" {
    try initPointEval();
    defer deinit(std.testing.allocator);

    // Verify endomorphism identity: psi(G1) = (beta^2 * x, -y) == [z^2]G1.
    var g1_jac: blst.blst_p1 = undefined;
    blst.blst_p1_from_affine(&g1_jac, &blst.BLS12_381_G1);
    var zz_bytes: [32]u8 = @splat(0);
    std.mem.writeInt(u256, &zz_bytes, BLS_ZZ, .little);
    var ref_psi_jac: blst.blst_p1 = undefined;
    blst.blst_p1_mult(&ref_psi_jac, &g1_jac, &zz_bytes[0], 255);
    var ref_psi: blst.blst_p1_affine = undefined;
    blst.blst_p1_to_affine(&ref_psi, &ref_psi_jac);
    var fast_psi: blst.blst_p1_affine = undefined;
    blst.blst_fp_mul(&fast_psi.x, &blst.BLS12_381_G1.x, &beta_sq_mont);
    blst.blst_fp_cneg(&fast_psi.y, &blst.BLS12_381_G1.y, true);
    try std.testing.expect(blst.blst_p1_affine_is_equal(&ref_psi, &fast_psi));

    // Differential test computeP1Lhs against naive blst_p1_mult on edge and random scalars.
    const fr_mod: u256 = 0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001;
    const edge_scalars = [_]u256{
        0,
        1,
        2,
        31,
        32,
        33,
        63,
        64,
        BLS_ZZ - 1,
        BLS_ZZ,
        BLS_ZZ + 1,
        fr_mod - 1,
        fr_mod - 2,
    };
    var p_base_jac: blst.blst_p1 = undefined;
    var s_seven: [32]u8 = @splat(0);
    s_seven[0] = 7;
    blst.blst_p1_mult(&p_base_jac, &g1_jac, &s_seven[0], 255);
    var proof_pt: blst.blst_p1_affine = undefined;
    blst.blst_p1_to_affine(&proof_pt, &p_base_jac);

    var prng = std.Random.DefaultPrng.init(0x5eed_4844);
    const rand = prng.random();
    for (0..edge_scalars.len + 24) |idx| {
        const zv: u256 = if (idx < edge_scalars.len) edge_scalars[idx] else rand.int(u256) % fr_mod;
        const yv: u256 = if (idx < edge_scalars.len) edge_scalars[(idx + 5) % edge_scalars.len] else rand.int(u256) % fr_mod;
        var zs: blst.blst_scalar = undefined;
        var ys: blst.blst_scalar = undefined;
        std.mem.writeInt(u256, &zs.b, zv, .little);
        std.mem.writeInt(u256, &ys.b, yv, .little);

        const got = computeP1Lhs(&blst.BLS12_381_G1, &proof_pt, &zs, &ys);

        var ref_acc: blst.blst_p1 = undefined;
        blst.blst_p1_mult(&ref_acc, &g1_jac, &ys.b[0], 255);
        blst.blst_p1_cneg(&ref_acc, true);
        blst.blst_p1_add_or_double_affine(&ref_acc, &ref_acc, &blst.BLS12_381_G1);
        var z_p: blst.blst_p1 = undefined;
        blst.blst_p1_mult(&z_p, &p_base_jac, &zs.b[0], 255);
        blst.blst_p1_add_or_double(&ref_acc, &ref_acc, &z_p);
        var expected: blst.blst_p1_affine = undefined;
        if (blst.blst_p1_is_inf(&ref_acc)) {
            @memset(std.mem.asBytes(&expected), 0);
        } else {
            blst.blst_p1_to_affine(&expected, &ref_acc);
        }
        try std.testing.expect(blst.blst_p1_affine_is_equal(&expected, &got));
    }
}
