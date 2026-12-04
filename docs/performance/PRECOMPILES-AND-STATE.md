# Precompiles, Crypto, and Hot-Path State Optimization Spec

> **Status:** Implemented on `main` (updated at `a6fdbea3` — `P256VERIFY` `47.0 µs` x86_64 / `45.3 µs` M3 Max [`3.7×` speedup, beats `evm2`], `KZG` `803.9 µs` [`1.47×`, beats `evm2`] with lazy setup init [`1,105×` faster cold CLI]; originally verified at `e2a19f64` — `precompile_ecrecover` `26.62 µs`, `precompile_sha256` `959 ns`, `precompile_bls12_381` `3.67 µs`, `precompile_bn254_pairing` `458.90 µs`, `precompile_modexp` `944.88 µs`, `loop_staticcall` `21.46 µs`, precompile geomean `1.68×` vs `revm`)
> **Scope:** `lib/voltaire/src/crypto/`, `lib/voltaire/src/precompiles/`, `src/evm.zig`, `src/tx_runner.zig`, `src/storage/`, `bench/blocks/main.zig`

---

## 1. Precompile & Crypto Dominance

On `main` (`50ea8e23`), Guillotine leads `revm` by `1.65×` and `evm2` by `1.55×` across all 20 non-precompile warm workloads, **but precompiles drag the 25-workload geomean down (`0.64×` vs `revm`, `0.48×` vs `evm2`)** and add hundreds of milliseconds to 100-block mainnet replay.

### 1.1 `ECRECOVER` (`0x01`) & EIP-7702 Recovery (`240 µs → ≤ 35 µs`)

**Current root causes in `lib/voltaire/src/crypto/secp256k1.zig`:**
1. **Redundant double verification bug (line 402):** `recoverFromScalars()` computes `Q = r⁻¹(sR - eG)` via `mulDoubleBase()` + `toAffine()`, and then immediately calls `verifySignature(hash.*, r, s, key)` (lines 448–461), which computes a **second** `unauditedInvmod` + full 256-bit `mulDoubleBase` + `toAffine` from scratch! Because `E(F_p)` has prime order `n` and `R` is already verified on-curve with `r, s ∈ [1, n-1]`, `s⁻¹(eG + rQ) = R` holds identically whenever `Q ≠ ∞`. Removing that redundant check cuts runtime in half immediately (`240 µs → ~120 µs`).
2. **Naive scalar & field arithmetic:** Currently uses generic `u256`/`u512` division `% SECP256K1_N`, binary-loop `unauditedInvmod`, and a plain 256-step Shamir loop without GLV endomorphism or a precomputed generator table.

**Required implementation in `lib/voltaire/src/crypto/secp256k1.zig`:**
1. Remove the redundant `verifySignature()` call inside `recoverFromScalars()` (preserve all consensus validity checks: `r, s ∈ [1, n-1]`, `r < p`, `y² = r³ + 7` quadratic residue check, `Q ≠ ∞` and `Q.isOnCurve()`).
2. **Specialized secp256k1 field arithmetic (`4×64` limbs with Solinas reduction `2^256 ≡ 0x1000003D1 mod p`):**
   - `feMul`, `feSqr`, `feAdd`, `feSub`, `feNeg` using `u128` carry chains and constant-time-safe Solinas fold (zero `% SECP256K1_P` division!).
   - Fast `feInv` via addition chain (255 squarings + 15 muls, or Safegcd / divsteps62) and `feSqrt` via addition chain for `(p + 1) / 4`.
   - Fast `scalarInv` mod `n` via binary extended GCD / Safegcd (no `u512` division loops) and `scalarMulmod` using secp256k1 order reduction `2^256 ≡ 0x14551231950B75FC4402DA1732FC9BEBF mod n`.
3. **GLV Endomorphism + Precomputed Generator Table (4-dimensional Strauss/Shamir):**
   - Split both 256-bit scalars `u1 = scalar_g`, `u2 = scalar_r` using the secp256k1 endomorphism `λ` (`β·x mod p`, `λ² + λ + 1 ≡ 0 mod n`) into four 128-bit signed half-scalars `(k1, k2, k3, k4)` with `|k_i| < 2^128`.
   - Use a comptime precomputed odd-multiple table for `G` and `φ(G)` (window `w = 5` or `w = 6`, 16–32 affine points in `.rodata`) and an on-the-fly wNAF table (`w = 4` or `w = 5`, 4–8 points) for `R` and `φ(R)`.
   - Run a **128-doubling** mixed Jacobian-affine loop (half the doublings of naive Shamir, and mixed additions cost only `7M + 4S` vs `11M + 5S`!).
4. **Target:** `precompile_ecrecover ≤ 35 µs` on Apple M3 Max (from `240 µs`, **7–8× speedup**), passing 100% of EEST `ecrecover` + EIP-7702 tests and `precompiles_fuzz.zig`!

### 1.2 `SHA256` (`0x02`) (`1.54 µs → ≤ 1.15 µs`)

**Current root cause:** `lib/voltaire/src/precompiles/sha256.zig` line 3 hardcodes `SHA256_Accel(1)`, which disables hardware acceleration (`if (vector_size == 1) hash_software_optimized(...)` in `sha256_accel.zig`).

**Required implementation:**
- Replace `SHA256_Accel(1).hash(...)` in `lib/voltaire/src/precompiles/sha256.zig` with Zig's standard `std.crypto.hash.sha2.Sha256.hash(input, output[0..32], .{})`, which natively emits ARMv8 SHA2 (`sha256h`/`sha256su0`) and x86 SHA-NI instructions in `ReleaseFast` with `-mcpu=native` (and fast portable code elsewhere).
- Write directly into the allocated 32-byte `output` slice (no intermediate stack copy).

### 1.3 `BLS12-381` (`0x0B–0x11`, EIP-2537) (`6.83 µs → ≤ 4.2 µs`)

**Current root cause:** `lib/voltaire/lib/blst.zig` **already compiles and links `libblst.a` (with hand-tuned `assembly.S`!)** into every Guillotine binary for EIP-4844 KZG, yet `lib/voltaire/src/crypto/crypto.zig` routes all 7 EIP-2537 BLS12-381 precompiles through Rust `ark-bls12-381` FFI (`bn254_wrapper.rs`).

**Required implementation:**
- Add direct Zig `extern "c"` bindings to `libblst` (`lib/voltaire/src/crypto/bls12_381_blst.zig`) using the already-linked `blst` symbols (`blst_fp_from_bendian`, `blst_p1_add_or_double`, `blst_p1_in_g1`, `blst_p1s_mult_pippenger`, `blst_p2_add_or_double`, `blst_p2_in_g2`, `blst_p2s_mult_pippenger`, `blst_pairing_*`, `blst_map_to_g1`, `blst_map_to_g2`).
- Enforce every EIP-2537 validation rule strictly before calling `blst`:
  - Top 16 bytes of every 64-byte padded Fp element MUST be zero.
  - Every Fp element MUST be strictly `< BLS12_381_P`.
  - `G1ADD` / `G2ADD` check on-curve ONLY (NO subgroup check, per EIP-2537!).
  - `G1MSM` / `G2MSM` / `PAIRING` check BOTH on-curve AND subgroup membership (using `blst_p1_in_g1` / `blst_p2_in_g2`).
  - Handle point-at-infinity (`all zeros`) and empty-pair / zero-scalar edge cases identically to EIP-2537.
- Keep `ark-bls12-381` fallback only on `wasm32` if `blst` assembly is unavailable (or use `blst`'s portable C mode which already builds for WASM in `lib/voltaire/lib/blst.zig`!).
- **Target:** `precompile_bls12_381 (G1ADD) ≤ 4.2 µs` (beating `evm2` `4.77 µs`, `revm` `4.96 µs`, `gevm` `4.25 µs`), passing 100% of EEST Prague/Osaka EIP-2537 tests and `test-precompiles`.

### 1.4 `BN254 Pairing` (`0x08`) (`1.22 ms → ≤ 650 µs`)

**Current root cause:** `lib/voltaire/src/precompiles/bn254_pairing.zig` calls pure-Zig `bn254.bn254Pairing`, while `lib/voltaire/src/crypto/bn254_wrapper.rs` already compiles and links `ark-bn254` (`bn254_ecpairing`). Furthermore, pure-Zig `bn254.zig` can be compared directly against `ark-bn254` (with `ark-ff/asm` + `lto = "thin"` enabled in `lib/voltaire/Cargo.toml` and `bench/native/Cargo.toml`).

**Required implementation:**
- Enable `ark-ff` assembly acceleration (where supported on x86_64/aarch64) and `lto = "thin"`, `codegen-units = 1` in `lib/voltaire/Cargo.toml` & `bench/native/Cargo.toml` for `libcrypto_wrappers.a`.
- Benchmark `bn254_arkworks.ecpairing` vs pure-Zig `bn254.bn254Pairing` (and check pure-Zig Fp/Fp2/Fp12 cyclotomic squaring + Karabiner/Granger-Scott decompression optimizations). Route `bn254_pairing.zig` to whichever passes 100% of EEST + `test-precompiles` AND achieves `≤ 650 µs` on `precompile_bn254_pairing`!

### 1.5 `MODEXP` (`0x05`) (`1.81 ms → ≤ 1.00 ms`)

**Current root cause:** `lib/voltaire/src/crypto/modexp.zig` beats `revm` (`2.41 ms`) at `1.81 ms`, but trails `evm2` (`1.06 ms`) on 256-byte odd modulus / 1024-bit exponent.

**Required implementation:**
- Optimize odd-modulus Montgomery multiplication in `lib/voltaire/src/crypto/modexp.zig`:
  - Specialized **CIOS Montgomery multiplication & dedicated Montgomery squaring** (`montSqr` exploiting symmetry `a_i * a_j` saves ~40% of multiplications during the 1,024 squarings of a 1024-bit exponent!).
  - Fixed-window (`w = 5` / `w = 6` for `exp_bits >= 512`) exponentiation with stack-allocated scratch limbs for `mod_limbs <= 64` (zero heap allocation for ≤ 512-byte moduli!).
  - Comptime unrolled fast paths for common limb widths (`n = 4` = 256-bit, `n = 8` = 512-bit, `n = 32` = 2048-bit RSA!).
- **Target:** `precompile_modexp ≤ 1.00 ms` (beating `evm2`'s `1.06 ms`), passing 100% of `test-modexp` and Osaka EIP-7823/7883 EEST tests.

---

## 2. EVM Hot-Path, Nested Calls, and 100-Block Replay Optimizations

### 2.1 `bench/blocks/main.zig` & `src/tx_runner.zig` Per-Tx Parity Fixes
1. **Eliminate 1,025-entry `call_stack` splat per tx:** In `bench/blocks/main.zig` (`resetEvmTxState`), remove `vm.call_stack = @splat(...)` (already proven unnecessary by Wave 2 P1-1 — `depth` bounds active entries).
2. **Use persistent precompile prefix on `AccessList`:** Add/expose `access_list.resetRetainingPrecompiles()` (or call the existing Wave 2 `clear()` that keeps the fork's precompile prefix!) and remove the 18-iteration `precompile: 0x01..last_precompile + P256VERIFY` warming loop in BOTH `bench/blocks/main.zig` AND `src/tx_runner.zig` (eliminates 532,080 hash insertions across 100 blocks!).
3. **Disable unused state-dump tracking in `bench/blocks/main.zig`:** Set `.track_state_dump = false` in `bench/blocks/main.zig`'s `EvmConfig`.

### 2.2 Plain EOA-to-EOA Transfer Fast Path (`src/evm.zig` & `src/tx_runner.zig`)
Across the pinned 100 Ethereum mainnet blocks, **`8,348 / 29,560` (`28.2%`)** of all transactions are simple 21,000-gas value transfers to an EOA (no code, no EIP-7702 delegation, empty calldata, no access list, no authorizations, non-precompile target).
- Add a fast path in `executeOneTx` / `tx_runner.executeTx` / `Evm.call`: when `!is_create`, `tx.input.len == 0`, `tx.access_list.len == 0`, `tx.authorizations.len == 0`, target is not a precompile, and target account has empty code & no delegation:
  - Skip `AccessList` reset/warming, `Journal`, `CreatedContracts`, `SelfDestruct`, `FrameMemoryPool.trim()`, `call_arena.resetRetainCapacity()`, and `inner_call` completely!
  - Perform exact sender debit + nonce increment, recipient credit (respecting EIP-161 empty-account rule when `value == 0` and target doesn't exist!), coinbase tip credit, and return `gas_used = 21,000` (with exact Osaka/Prague floor & fee checks!).

### 2.3 Read-Only `STATICCALL` Fast Path (`src/evm.zig`)
In `inner_call` (`src/evm.zig:1670–1751`), a `STATICCALL` (or any call when already `is_static`) **cannot modify accounts, storage, transient storage, logs, selfdestructs, created contracts, or gas refunds**!
- Skip `journal_mark`, `database_depth`, `destructions_mark`, `created_mark`, `logs_before`, and `database.commit_to_depth` / `revert_to_depth` on `STATICCALL`! Only preserve `access_list.checkpoint()` (reverted on failure) and `touched_mark` (for EIP-161 if needed — static calls cannot transfer value or write state, so only RIPEMD160 edge case matters on pre-Spurious-Dragon!).
- Inline small `return_data` (`[32]u8` inline buffer on `Evm`) so 32-byte returns (ERC-20 `balanceOf`, `allowance`, `STATICCALL` returning a `u256`) avoid `call_arena` / allocator copies.
- **Target:** `loop_staticcall ≤ 52 µs` (beating `evm2` `58 µs` and `evmone-baseline` `62 µs`).

### 2.4 Direct Account → Code + DispatchSchedule Fast Lookup (`src/evm.zig` & `src/storage/database.zig`)
- Across 100 blocks, `DispatchCache` sees `851,754` hits. Currently every call looks up `Database.get_account(addr)` → `Database.get_code(code_hash)` → `DispatchCache.get(code_hash)`.
- Add a tiny direct-mapped **256-slot address→(code_hash, code_slice, dispatch_schedule)** hot cache inside `Evm` (or embed an optional cached pointer on `Database` code entries), keyed by `addr` + invalidated on `CREATE`/`CREATE2`/`SELFDESTRUCT`/`EIP-7702` delegation/revert/new-block!
- Single O(1) indexed array probe on hot contracts (WETH, USDC, USDT, Uniswap routers/pools, Permit2) instead of 3 hash-map lookups per nested call.

### 2.5 Tiny-Tx `simulate()` Fast Path (`src/evm.zig`)
- In `Evm.simulate()` (used by `bench/compare/` and `eth_call`), when `track_state_dump == false` or no logs/selfdestructs/accesses are requested, avoid allocating/copying empty `accessed_addresses`/`accessed_storage` slices on `CallResult` (or keep `toOwnedResult` allocation-free when `output.len == 0` and no logs/selfdestructs occurred).
- **Target:** `counter`, `push0_proxy`, `fiat_token` drop from `1.17–1.25 µs` → **`≤ 0.90 µs`** (beating `gevm` `0.96 µs` and `evmone-baseline` `0.98 µs`).
