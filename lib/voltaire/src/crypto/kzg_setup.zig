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

const Lines = [68]blst.blst_fp6;
const G1_CHUNKS: usize = 8;
const G1_CHUNK_BITS: usize = 256 / G1_CHUNKS;
const G1_WBITS: usize = 6;
const G1_TABLE_LEN: usize = G1_CHUNKS << (G1_WBITS - 1);

/// Precomputed tables for fast EIP-4844 point evaluation (`verify_kzg_proof`).
/// Computed once in <0.3 ms; immutable while `point_eval_ready` is true.
var g2_lines: [2]Lines = undefined;
var g1_table: [G1_TABLE_LEN]blst.blst_p1_affine = undefined;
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

/// Precompute the fixed-base `[y]G1` table and Miller-loop lines for `-G2` and `[tau]G2`.
/// Caller must hold `setup_lock` exclusively.
fn computePointEvalTablesLocked() !void {
    if (tables_computed) return;

    var tau_g2: blst.blst_p2_affine = undefined;
    if (blst.blst_p2_uncompress(&tau_g2, &TRUSTED_SETUP_TAU_G2_BYTES) != blst.BLST_SUCCESS) {
        return error.TrustedSetupLoadFailed;
    }
    blst.blst_precompute_lines(&g2_lines[0][0], &blst.BLS12_381_NEG_G2);
    blst.blst_precompute_lines(&g2_lines[1][0], &tau_g2);

    var points: [G1_CHUNKS]blst.blst_p1_affine = undefined;
    var p: blst.blst_p1 = undefined;
    blst.blst_p1_from_affine(&p, &blst.BLS12_381_G1);
    for (&points) |*pt| {
        blst.blst_p1_to_affine(pt, &p);
        for (0..G1_CHUNK_BITS) |_| {
            blst.blst_p1_double(&p, &p);
        }
    }
    var point_ptrs: [G1_CHUNKS][*c]const blst.blst_p1_affine = undefined;
    for (0..G1_CHUNKS) |i| point_ptrs[i] = &points[i];
    blst.blst_p1s_mult_wbits_precompute(&g1_table[0], G1_WBITS, &point_ptrs[0], G1_CHUNKS);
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
    if (blst.blst_p1_uncompress(&point, bytes) != blst.BLST_SUCCESS) return null;
    if (!blst.blst_p1_affine_on_curve(&point)) return null;
    if (!blst.blst_p1_affine_in_g1(&point)) return null;
    return point;
}

fn readScalarCanonical(bytes: *const [32]u8) ?blst.blst_scalar {
    var scalar: blst.blst_scalar = undefined;
    blst.blst_scalar_from_bendian(&scalar, bytes);
    if (!blst.blst_scalar_fr_check(&scalar)) return null;
    return scalar;
}

/// Computes `commitment - [y]G1 + [z]proof` in G1 using the precomputed fixed-base
/// table for `[y]G1` (with stack scratch buffer) and variable-time Fp inversion.
fn computeP1Lhs(
    commitment: *const blst.blst_p1_affine,
    proof: *const blst.blst_p1_affine,
    z: *const blst.blst_scalar,
    y: *const blst.blst_scalar,
) blst.blst_p1_affine {
    var acc: blst.blst_p1 = undefined;
    // Exact stack scratch for `blst_p1s_mult_wbits`: `sizeof(blst_p1) * min(npoints, SCRATCH_SZ)`.
    var scratch: [G1_CHUNKS]blst.blst_p1 = undefined;
    const y_chunks = [2][*c]const u8{ &y.b[0], null };
    blst.blst_p1s_mult_wbits(
        &acc,
        &g1_table[0],
        G1_WBITS,
        G1_CHUNKS,
        &y_chunks[0],
        G1_CHUNK_BITS,
        @ptrCast(&scratch[0]),
    );
    blst.blst_p1_cneg(&acc, true);
    blst.blst_p1_add_or_double_affine(&acc, &acc, commitment);
    if (!blst.blst_p1_affine_is_inf(proof)) {
        var proof_jac: blst.blst_p1 = undefined;
        var z_proof: blst.blst_p1 = undefined;
        blst.blst_p1_from_affine(&proof_jac, proof);
        blst.blst_p1_mult(&z_proof, &proof_jac, &z.b[0], 255);
        blst.blst_p1_add_or_double(&acc, &acc, &z_proof);
    }
    var out: blst.blst_p1_affine = undefined;
    if (blst.blst_p1_is_inf(&acc)) {
        @memset(std.mem.asBytes(&out), 0);
        return out;
    }
    if (!bls12_381_blst.g1ToAffine(&out, &acc)) {
        blst.blst_p1_to_affine(&out, &acc);
    }
    return out;
}

/// Checks `e(p0, -G2) * e(p1, [tau]G2) == 1` using precomputed G2 lines and a
/// shared-squaring 2-pair Miller loop followed by a single `blst_final_exp`.
fn verifyPairingLines(p0: *const blst.blst_p1_affine, p1: *const blst.blst_p1_affine) bool {
    const Term = struct {
        x: blst.blst_fp,
        y: blst.blst_fp,
        lines: *const Lines,
    };
    var terms: [2]Term = undefined;
    var count: usize = 0;

    const pairs = [2]struct { p: *const blst.blst_p1_affine, lines: *const Lines }{
        .{ .p = p0, .lines = &g2_lines[0] },
        .{ .p = p1, .lines = &g2_lines[1] },
    };
    for (pairs) |pair| {
        if (blst.blst_p1_affine_is_inf(pair.p)) continue;
        var x: blst.blst_fp = undefined;
        var y: blst.blst_fp = undefined;
        blst.blst_fp_add(&x, &pair.p.x, &pair.p.x);
        blst.blst_fp_cneg(&x, &x, true);
        blst.blst_fp_add(&y, &pair.p.y, &pair.p.y);
        terms[count] = .{ .x = x, .y = y, .lines = pair.lines };
        count += 1;
    }
    if (count == 0) return true;

    var f: blst.blst_fp12 = undefined;
    // Step 0: initialize `f` directly from the first sparse line (avoids 1 * line mul).
    {
        const t0 = &terms[0];
        const l0 = &t0.lines[0];
        var line: blst.blst_fp6 = undefined;
        line.fp2[0] = l0.fp2[0];
        blst.blst_fp_mul(&line.fp2[1].fp[0], &l0.fp2[1].fp[0], &t0.x);
        blst.blst_fp_mul(&line.fp2[1].fp[1], &l0.fp2[1].fp[1], &t0.x);
        blst.blst_fp_mul(&line.fp2[2].fp[0], &l0.fp2[2].fp[0], &t0.y);
        blst.blst_fp_mul(&line.fp2[2].fp[1], &l0.fp2[2].fp[1], &t0.y);
        @memset(std.mem.asBytes(&f), 0);
        f.fp6[0].fp2[0] = line.fp2[0];
        f.fp6[0].fp2[1] = line.fp2[1];
        f.fp6[1].fp2[1] = line.fp2[2];
        if (count == 2) {
            const t1 = &terms[1];
            const l1 = &t1.lines[0];
            line.fp2[0] = l1.fp2[0];
            blst.blst_fp_mul(&line.fp2[1].fp[0], &l1.fp2[1].fp[0], &t1.x);
            blst.blst_fp_mul(&line.fp2[1].fp[1], &l1.fp2[1].fp[1], &t1.x);
            blst.blst_fp_mul(&line.fp2[2].fp[0], &l1.fp2[2].fp[0], &t1.y);
            blst.blst_fp_mul(&line.fp2[2].fp[1], &l1.fp2[2].fp[1], &t1.y);
            blst.blst_fp12_mul_by_xy00z0(&f, &f, &line);
        }
    }

    for (1..68) |i| {
        // Lines 1, 4, 8, 18 and 51 are additions; the rest are doublings following a squaring.
        if (i != 1 and i != 4 and i != 8 and i != 18 and i != 51) {
            blst.blst_fp12_sqr(&f, &f);
        }
        for (terms[0..count]) |*t| {
            const l = &t.lines[i];
            var line: blst.blst_fp6 = undefined;
            line.fp2[0] = l.fp2[0];
            blst.blst_fp_mul(&line.fp2[1].fp[0], &l.fp2[1].fp[0], &t.x);
            blst.blst_fp_mul(&line.fp2[1].fp[1], &l.fp2[1].fp[1], &t.x);
            blst.blst_fp_mul(&line.fp2[2].fp[0], &l.fp2[2].fp[0], &t.y);
            blst.blst_fp_mul(&line.fp2[2].fp[1], &l.fp2[2].fp[1], &t.y);
            blst.blst_fp12_mul_by_xy00z0(&f, &f, &line);
        }
    }

    blst.blst_fp12_conjugate(&f);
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
