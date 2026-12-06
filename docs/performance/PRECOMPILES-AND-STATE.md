# Precompiles, Crypto, and Hot-Path State Architecture

> **Status:** Implemented on `main` (verified across `e2a19f64`, `a6fdbea3`, `26535097`, and `75dce574`)
> **Scope:** `lib/voltaire/src/crypto/`, `lib/voltaire/src/precompiles/`, `src/core/`, `src/evm.zig`, `src/tx_runner.zig`, `src/storage/`, `bench/blocks/main.zig`

---

## 1. Precompile & Crypto Backends

All precompiles (`0x01`–`0x11`, `0x100`) and core cryptographic hot paths pass 100% of EEST (`66,652 / 66,652`), `test-precompiles`, `test-modexp`, and `precompiles_fuzz.zig`.

### 1.1 `ECRECOVER` (`0x01`) & EIP-7702 Recovery (`26.62 µs` M3 Max)

`lib/voltaire/src/crypto/secp256k1.zig` executes `recoverFromScalars()` directly without a redundant second `verifySignature()` pass (preserving `r, s ∈ [1, n-1]`, `r < p`, quadratic residue, `Q ≠ ∞`, and `Q.isOnCurve()`), using:
- Specialized `4×64` secp256k1 field arithmetic with Solinas reduction (`2^256 ≡ 0x1000003D1 mod p`), `5×62`-bit Safegcd modular inversion, and order-`n` scalar reduction.
- 4-dimensional GLV endomorphism (`λ² + λ + 1 ≡ 0 mod n`) with precomputed odd-multiple affine tables for `G` and `φ(G)` and an on-the-fly wNAF table for `R` and `φ(R)` (128 mixed Jacobian-affine doublings).
- Allocation-free 41-byte stack-buffer EIP-7702 `Authorization.signingHash`.

### 1.2 `SHA256` (`0x02`) (`959 ns` M3 Max)

`lib/voltaire/src/precompiles/sha256.zig` calls `std.crypto.hash.sha2.Sha256.hash`, emitting hardware ARMv8 SHA2 (`sha256h`/`sha256su0`) and x86 SHA-NI instructions under `-Dcpu=native` directly into the output slice.

### 1.3 `BLS12-381` (`0x0B–0x11`, EIP-2537) (`3.67 µs` M3 Max) & `KZG` (`0x0A`) (`<0.3 ms` verify, lazy init)

- `lib/voltaire/src/crypto/bls12_381_blst.zig` calls directly into the linked `libblst.a` assembly kernels for all 7 EIP-2537 operations, enforcing strict EIP-2537 64-byte top-16-zero padding, `< BLS12_381_P` bounds, point-at-infinity, on-curve checks (`G1ADD`/`G2ADD` without subgroup check), and subgroup membership (`G1MSM`/`G2MSM`/`PAIRING`).
- EIP-4844 KZG (`0x0A`) uses a custom `<0.3 ms` `blst` point-evaluation verifier with **lazy `kzg_setup.initPointEval()`** initialization in `Evm` and `MinimalEvm` (`1,105×` faster cold CLI startup).

### 1.4 `BN254` (`0x06–0x08`) (`458.90 µs` pairing on M3 Max) & `P256VERIFY` (`0x100`) (`45.3 µs` M3 Max / `47.0 µs` x86_64)

- Pure-Zig BN254 multi-Miller loop with ARM64 NEON acceleration (`75dce574`) and `ark-bn254` (`lto = "thin"`) support.
- `P256VERIFY` (`0x100`, EIP-7951) uses pluggable assembly-backed `aws-lc-rs` with a pure-Zig fallback (`3.7×` speedup).

### 1.5 `MODEXP` (`0x05`) (`944.88 µs` M3 Max), Barrett `MULMOD` & Keccak-256

- `lib/voltaire/src/crypto/modexp.zig` uses CIOS Montgomery multiplication, dedicated symmetric Montgomery squaring (`montSqr`), fixed-window exponentiation with stack scratch for `<= 512`-byte moduli, and comptime unrolled fast paths for 256/512/2048-bit limbs.
- `src/core/barrett_mulmod.zig` accelerates 256-bit `MULMOD` via Barrett reduction (`75dce574`).
- Keccak-256 combines Round-0 Keccak optimizations (`75dce574`), ARMv8.2 SHA3 (`keccak_fast.zig`), small-input (`<= 64 B`) stack fast paths (`handlers_keccak.zig`), and an opt-in thread-local `KeccakCache` (`EvmConfig.enable_keccak_cache`, `src/instructions/keccak_cache.zig`).

---

## 2. EVM Hot-Path, Nested Calls, and 100-Block Replay Optimizations

1. **Per-transaction reuse (`src/tx_runner.zig`, `bench/blocks/main.zig`):** `Evm.resetForTx()` keeps `DispatchCache`, `FrameStackPool`, and `FrameMemoryPool` warm, skips clearing unused `call_stack` entries past `depth`, retains the fork's precompile prefix in `AccessList` (`O(1)` tail-pop revert), and compiles out touched-state tracking when `EvmConfig.track_state_dump = false`.
2. **Plain 21k EOA transfer fast path (`Evm.plainTransfer`):** For plain 21,000-gas value transfers (`28.2%` of mainnet txs across blocks `26,498,000`–`26,498,099`) with empty calldata, no access list, no EIP-7702 authorizations, and an EOA target, bypasses `AccessList`, `Journal`, `FrameMemoryPool`, arena reset, and `inner_call` while preserving exact EIP-161 empty-account rules and Osaka/Prague fee validation.
3. **Read-only `STATICCALL` & warm nested `CALL(value=0)` / `DELEGATECALL` fast paths (`src/evm.zig`):** `STATICCALL` bypasses journal, database, log, and destruction checkpoints (`innerReadonly`) and keeps `<= 32`-byte return data in an inline buffer (`loop_staticcall` `21.46 µs` M3 Max / `22.49 µs` Linux x86_64). Warm nested `CALL(value=0)` and `DELEGATECALL` run through native register-ABI paths.
4. **Native `preserve_none` `TLOAD`/`TSTORE` & warm-slot cache (`src/storage/`):** Deduplicated transient undo log, fast transient cache, `WarmSlotCache` shared with Tier 2 JIT, and direct-mapped `Database.cachedCode` + `DispatchCache.hints` eliminate redundant hash lookups across hot DeFi contracts.
5. **Fast `simulate()` ephemeral views (`src/evm.zig`):** Skips clean overlay tables on reads/clears and avoids allocating empty result metadata slices when no logs or selfdestructs occur (`counter` `542 ns`, `fiat_token` `500 ns`, `seaport` `709 ns` warm on M3 Max).
