# Native Direct JIT Architecture Spec (Tier 2)

> **Status:** Implemented on `main` (AArch64 & x86_64 backends wired into `Evm` via `EvmConfig.enable_jit`, C ABI v4 `guillotine_evm_create_with_options`, and `@tevm/guillotine` `{ enableJit: true }`)
> **Scope:** `src/jit/`, `src/evm.zig`, `src/evm_config.zig`, `bench/compare/runners/guillotine/main.zig`, `test/jit/`

---

## 1. Strategic Advantage: Sub-Millisecond Native Compilation

LLVM-based EVM JITs (`evm2-jit` on LLVM 23, `revmc` on LLVM 22) deliver fast warm execution (`2–8×` over interpreters), **but pay `20 ms – 8.5 seconds` of compile latency per contract** (`seaport`: `8.53 s` on `evm2-jit`, `2.44 s` on `revmc`; `uniswap_v3_pool`: `3.33 s` / `1.54 s`; `snailtracer`: `1.94 s` / `6.57 s`).

Guillotine's `src/jit/` compiles EVM bytecode **directly to native AArch64 and x86_64 machine code with zero external compiler dependencies** in **`5.5 µs – 1.1 ms`** (`1,000×–13,000×` faster compilation than LLVM 22/23), making live on-demand JIT viable even inside block replay and RPC nodes.

### Why No LLVM in Production (Tier 3 Research-Only Policy)

Guillotine keeps an opt-in LLVM 23 backend in [`src/jit/tier3/`](../../src/jit/tier3/README.md) (`-Dllvm-jit=true`, off by default, `tier_policy.llvm_threshold = 0`) **strictly for benchmarking and research**. We **do not recommend using it**, and it **must not be included in default builds or upstream libraries** (`zevm`, `@tevm/guillotine`, `guillotine-rs`, or C ABI releases), for three reasons:

1. **Compile latency matters in real workloads:** LLVM is heavy and spends 55–135 ms/KiB (often 100 ms – 8.5 s per contract) on general-purpose optimizations that do not pay back in realistic mainnet/L2 replay (where frames average ~1.4 µs).
2. **LLVM is blind to EVM domain invariants:** Generic IR passes cannot exploit EVM-specific guarantees — inline warm storage/log fast paths, 128-bit `SDIV`, Solidity `(a * b) / a` overflow-check elision, width-packed stack carries, 2-lane SIMD Keccak, or scratchpad `MSTORE→MLOAD` SROA. A domain-specific, formally verified zero-LLVM JIT captures larger wins at 100×–300× faster compile times.
3. **Our interpreter and Tier 2 JIT are already close to LLVM's generic ceiling:** `preserve_none` tail-call dispatch, superinstruction fusions, and sub-ms Tier 2 native codegen leave very little straight-line generic work for LLVM to improve (`0.97×–1.23×` on contract microbenchmarks, and neutral to 4% slower on 1,000 mainnet blocks).

### Historical Baseline Limitations (as of `50ea8e23`, now resolved on `main`)
The four limitations below motivated this specification and have all been implemented on `main` (verified in `src/jit/evm_bridge.zig`, `src/jit/host_trampolines.zig`, `src/jit/vstack.zig`, `src/jit/fast_paths.zig`, `src/jit/x86_64_codegen.zig`, and `src/jit/x86_64_lower.zig`):
1. Wired into `Evm` via `EvmConfig.enable_jit` and `EvmConfig.tier_policy` (as well as C ABI v4 and `@tevm/guillotine`).
2. Full stateful EVM coverage via `src/jit/host_trampolines.zig` (`SLOAD`/`SSTORE`, `TLOAD`/`TSTORE`, `CALL*`, `LOG*`, `CREATE*`, `SELFDESTRUCT`, env/block opcodes).
3. Intra-block virtual register stack (`vstack.zig`), 64-bit narrow-word fast paths (`fast_paths.zig`), and inline `MLOAD`/`MSTORE`/`CALLDATALOAD`/`DIV`/`MOD`/`CLZ`.
4. Native x86_64 System V ABI code generator (`x86_64_codegen.zig`, `x86_64_lower.zig`, `x86_64_emitter.zig`) alongside AArch64.

See [Benchmarks and native JIT](../src/pages/guides/benchmarks-and-jit.mdx) for measured M3 Max & Linux x86_64 timings (`#1` on `25 / 25` workloads vs `evm2-jit` and `revmc`).

---

## 2. Core JIT Architecture

### 2.1 `Evm` Integration, Clone Templates, Ski-Rental Admission & Priority Async Compilation (`src/jit/evm_bridge.zig`, `src/jit/jit_cache.zig`, `src/jit/template.zig`, `src/jit/async_compiler.zig`, `src/jit/audit.zig`)
- Comptime `enable_jit: bool = false`, `tier_policy: TierPolicy = .{}` and `enable_jit_audit = false` live on `EvmConfig`. `TierPolicy` (`src/jit/tier_policy.zig`) groups every promotion knob: `admission = .self_gas`, `call_threshold = 2`, `cache_capacity = 2048`, `min_code_bytes = 256`, `max_code_bytes = 0` (backend limit), `ski_mult_x10 = 30`, `enable_templates = false`, `compile = .sync` (or `.{ .background = n }`), `async_ski_mult_x10 = 2`, `gas_min = 500_000`, `gas_per_byte = 512`, `compile_floor_bytes = 512`, and the Tier 3 schedule (`llvm_threshold`, `llvm_workers`, `llvm_standalone`). `.eager` and `.callCount(n)` are synchronous presets and `.background` is the spare-core preset (one worker, clone templates; 8% to 9% slower Cold than the default when pinned to one core on the 1,000-block replay); an invalid policy is a compile error. When `enable_jit == false`, zero bytes and zero instructions are added to `Evm`.
- `jit_bridge: JitBridge(Self)` owns a fork-keyed `JitCache` with a **separated 4-way decaying hotness directory** (capacity-independent `131,072`-lookup TinyLFU half-life so cold/ineligible contracts never evict compiled code), frequency-gated TinyLFU eviction from the LRU tail, a 256-entry direct-mapped `JitBridge` hint cache, a 2 MiB retained scratch compile arena, and a refcounted W^X `ExecPool` (`src/jit/jit_mem.zig`: macOS `MAP_JIT` 256 KiB–2 MiB slabs, Linux dual RW/RX `memfd` aliases with `dc cvau` → `dsb ish` → `ic ivau` and immediate RW `munmap` on `retire()`).
- **Parameterized `PUSH32` + CBOR Clone Templates (`src/jit/template.zig`):** Structural factory clones (Uniswap V3 pools, vaults, proxies) that differ only in `PUSH32` immutables or unreachable Solidity CBOR metadata share one compiled native template (`code_ptr`/`code_len` read dynamically from `JitContext`), pool admission work across the family, widen safely when new `PUSH32` slots diverge (pin-gated), and bind unseen sibling clones on call #1 with zero per-clone compiles (guarded by a 2 KiB L1d Bloom filter and per-entry generation counters).
- **Admission policies (`AdmissionPolicy`):**
  - `.ski_rental_ticks`: accumulates decayed exclusive interpreter hardware ticks (`rdtsc` / `cntvct_el0`) on uncompiled frames (zero timing overhead on compiled steady-state frames), self-calibrates compile ticks per bytecode byte from live sync and async compilations, and promotes once `decayed_interp_ticks >= (mult_x10 / 10) * est_compile_ticks(code.len)` (`async_ski_mult_x10 = 2` when async, `ski_mult_x10 = 30` when sync).
  - `.self_gas` (default): deterministic exclusive self-gas budget (`gas_min + gas_per_byte * max(code.len, compile_floor_bytes)`, a quarter of it when async).
  - `.call_count`: invocation count (`hot_threshold <= 1` forces eager call-1 synchronous compilation with no minimum code size).
- **Priority async background compilation (`src/jit/async_compiler.zig`):** Opt-in (`tier_policy.compile = .{ .background = n }` or the `TierPolicy.background` preset; `JitCache.Config.bg_workers = 1..8` with thread-safe `std.heap.smp_allocator`; the default is `.sync`, which is faster Cold when the worker has no core of its own) to run pure-CPU `NativeBytes` compilation off-thread (prioritizing clone templates and hottest work/byte contracts) while callers stay in Tier 0/1 with zero foreground compile stall and zero atomic loads on cache hits.
- **Hot/cold `REVERT`/`INVALID` block outlining (`src/jit/analysis.zig`, `src/jit/x86_64_codegen.zig`, `src/jit/codegen.zig`):** Two-pass code emission packs all hot blocks contiguously in Pass 1 and outlines cold error/panic blocks to Pass 2, inverting Solidity `require()`-style `JUMPI`-over-cold-`REVERT` branches so the hot path falls straight through with zero taken jumps and zero edge stubs.
- **Mainnet JIT heuristic auditor (`src/jit/audit.zig`, `zig build bench-jit-audit`):** Comptime-gated (`enable_jit_audit`) per-frame exclusive self-time/self-gas recorder measuring JIT false hits, false negatives, compile waste, and clairvoyant oracle regret on mainnet blocks.
- On `ExitCode.fallback`, `Evm` replays the frame on Tier 1 (`Frame`) with identical entry state (guaranteed by `RunGuard` for pure calls, and by completing natively once any host side-effect has executed).

### 2.2 High-Speed AArch64 Codegen Upgrades (`src/jit/lower.zig`, `src/jit/codegen.zig`, `src/jit/analysis.zig`)

1. **Inline Constant-Operand & Branch Fusions (Huge Win on `fibonacci`, `factorial`, `snailtracer`, `burntpix`, `uniswap_v3_pool`):**
   - `PUSH imm + ADD/SUB/MUL/AND/OR/XOR`: emit direct immediate / 1-limb arithmetic without ever pushing the constant to `[R.sp]`!
   - `PUSH (2^160 - 1) + AND`: clear upper limbs (`x2 &= 0xFFFFFFFF`, `x3 = 0`) in 2 instructions.
   - `PUSH0/PUSH1 shift + SHL/SHR`: emit inline 4-limb shift (for 1-limb or general constant shifts) with zero C helper call!
   - `ISZERO + PUSH target + JUMPI` and `EQ/LT/GT/SLT/SGT + PUSH target + JUMPI`: emit native `cmp`/`sbcs` + direct `b.cond target` without materializing a boolean onto the stack and popping it!
   - `PUSH target + JUMP`: direct unconditional `b target`.
   - Constant folding of `PUSH a; PUSH b; ADD/SUB/MUL/SHL` directly at compile time.

2. **Intra-Block Register Stack Window + Static-Jump Carry + 64-Bit Narrow-Word Specialization (`src/jit/vstack.zig`):**
   - Maintain a compile-time **virtual stack** across straight-line fallthrough, static loop entries, and forward unconditional static `PUSH;JUMP` targets (`block.carry` in `analysis.zig`), carrying up to three stack items directly in registers without store/reload roundtrips. Other control transfers materialize stack values as needed:
     - Each virtual slot is one of:
       - `.const_u256(val)` — deferred constant (never written to memory unless spilled or consumed by a non-specialized op!)
       - `.reg_u64(reg)` — **known 64-bit narrow value** (upper 3 limbs are statically guaranteed zero!) held in a single ARM64 general-purpose register (`x0–x13` and callee-saved `x26–x28`)!
       - `.reg_u256(r0..r3)` or `.mem(sp_offset)` — full 256-bit value.
     - Sources of guaranteed `.reg_u64`: `PUSH0..PUSH8`, `CALLDATASIZE`, `CODESIZE`, `MSIZE`, `GAS`, `PC`, `RETURNDATASIZE`, `ISZERO`, `EQ`, `LT`, `GT`, `SLT`, `SGT`, `BYTE`, `CLZ`, `AND` with 64-bit mask, `SHR` by `>= 192`.
     - **64-bit fast-path lowering:**
       - `u64 + u64` → single `adds rd, ra, rb` + carry check (`b.cs` slow path / `cset` into limb 1) — 2 instructions instead of 12!
       - `u64 - u64` → single `subs` (borrow produces full 256-bit two's complement only on borrow!).
       - `u64 * u64` → `mul lo` + `umulh hi` (2 instructions instead of 28-instruction `mul256`!).
       - `u64 / u64`, `u64 % u64` → single hardware `udiv` / `msub` (zero C helper call!!).
       - `u64 < u64`, `u64 > u64`, `u64 == u64` → single `cmp` + `cset` (or fused directly into `b.cond` for `JUMPI`!).
       - `DUP1..DUP16` / `SWAP1..SWAP16` on virtual stack entries → **ZERO emitted instructions** (pure compile-time slot permutation!!).

3. **Inline Fast-Path Memory & Calldata Lowering:**
   - **`MLOAD` / `MSTORE` / `MSTORE8`:** Fused `LDP` ptr+len bounds checks in `fast_paths.zig` (`boundsCheckWithPtr`) test `off + 32 <= ctx.memory_len` and load/store directly with ARM64 `ldp`/`rev` or `rev`/`stp` (zero C helper call, zero gas recalculation; `known_mem_bound` and `seg_remaining_gas` coalesce across consecutive memory/gas ops). Only branch to the slow-path C helper when `off + 32 > memory_len` (memory expansion).
   - **`CALLDATALOAD`:** Fused `LDP` ptr+len bounds check `off + 32 <= ctx.calldata_len` → direct `ldp` + `rev` from `ctx.calldata_ptr + off`; slow path only for truncated tail/OOB.
   - **`DIV` / `MOD` / `SDIV` / `SMOD` / `SHL` / `SHR` / `SAR` / `BYTE` / `CLZ`:** Constant `DIV`/`MOD`/`SDIV`/`SMOD`/`SAR`/`SIGNEXTEND`/`EXP` folding & Hacker's Delight `signedMagic64` / power-of-2 shift lowering for const signed `SDIV`, plus dynamic `hi_limbs == 0` 64-bit hardware `udiv`/`sdiv` fast paths and inline `CLZ`.

### 2.3 Inline Environment Opcodes & Full Stateful Host Trampolines (`src/jit/host_trampolines.zig`, `src/jit/evm_bridge.zig`)
All 10 environment opcodes (`ORIGIN`, `GASPRICE`, `COINBASE`, `TIMESTAMP`, `NUMBER`, `PREVRANDAO`, `GASLIMIT`, `CHAINID`, `BASEFEE`, `BLOBBASEFEE`) inline directly from a lazily populated `JitContext` on both AArch64 and x86_64 (64-bit scalars stay narrow in `.reg64`). Direct C-ABI trampolines bypass generic interpreter re-entry for `EXTCODESIZE`, `EXTCODEHASH` (respecting `EMPTY_CODE_HASH` and EIP-7702 delegation), `BALANCE`, `SELFBALANCE`, `MCOPY`, `TLOAD`/`TSTORE`, and nested calls, while JIT `SLOAD`/`SSTORE` reuse Tier 1's `WarmSlotCache`.

Host trampolines (C calling convention, updating `ctx.gas_remaining` and `ctx.stack_ptr`, returning `0` or `ExitCode`):
- **Environment/Context:** `ADDRESS`, `ORIGIN`, `CALLER`, `CALLVALUE`, `GASPRICE`, `COINBASE`, `TIMESTAMP`, `NUMBER`, `PREVRANDAO`, `GASLIMIT`, `CHAINID`, `BASEFEE`, `BLOBBASEFEE`, `SELFBALANCE`, `BALANCE`, `BLOCKHASH`, `BLOBHASH`, `CODESIZE`, `CODECOPY`, `CALLDATACOPY`, `EXTCODESIZE`, `EXTCODEHASH`, `EXTCODECOPY`, `RETURNDATASIZE`, `RETURNDATACOPY`.
- **Storage & Transient Storage:** `SLOAD`, `SSTORE` (reusing Tier 1's warm-slot cache), `TLOAD`, `TSTORE`.
- **Logging:** `LOG0`–`LOG4` (respecting `is_static` write-protection check).
- **Sub-calls & Creations:** `CALL`, `CALLCODE`, `DELEGATECALL`, `STATICCALL`, `CREATE`, `CREATE2`, `SELFDESTRUCT` (re-entering `Evm.inner_call`, which itself can invoke Tier 2 JIT for nested callees).
- **Static-context enforcement:** `Options.is_static: bool` baked into compiled code (or checked via `ctx.is_static`), so `SSTORE`/`TSTORE`/`LOG*`/`CREATE*`/`SELFDESTRUCT`/value-`CALL` trap with `WriteProtection` identically to `Frame`.

### 2.4 Native x86_64 Backend (`src/jit/x86_64_codegen.zig`, `src/jit/x86_64_lower.zig`, `src/jit/x86_64_fast.zig`)
- Built on top of `src/jit/x86_64_emitter.zig` (with inline emitter fast paths), sharing `analysis.zig`, `Options`, `JitContext`, `RuntimeHelpers`, `JitCache`, and `jit_mem.zig` (Linux dual RW/RX `memfd` `ExecPool` W^X).
- Register map (System V AMD64 ABI): `rbx = ctx`, `r12 = sp`, `r13 = gas`, `r14 = helpers`, `r15 = budget`, `rbp = mem_ptr/frame`, `rax/rcx/rdx/rsi/rdi/r8–r11` scratch + virtual stack registers (2-limb `reg256`, loop-carried GPRs, inline reg shifts, inline dynamic `BYTE`/`SIGNEXTEND`, 4×1 / signed-first `MUL`, `SAR >= 192`, `signedMagic64`, FullMath `MULMOD`, projected narrow `MLOAD`/`CALLDATALOAD + SHR/SAR`, inline SSE `MCOPY`).
- Passes `zig build test-jit` on both Linux x86_64 and macOS ARM64.

---

## 3. Correctness, Verification & Measured Results

1. **Zero-crash invariant:** Every JIT-compiled program validates stack underflow/overflow at basic-block entry, bounds-checks all dynamic jumps against the exact JUMPDEST bitmap/table (with reachability filtering and run coalescing), checks gas before every segment and dynamic op, enforces `memory_limit` (propagating `OutOfMemory`/`MemoryOverflow` via `failMemory` rather than silent fallback), and decrements `instruction_budget`.
2. **Fork-accurate caching:** `JitCache` keys on `(code_hash, Options.bits())` (hardfork, `is_static`, `stateful`, EXP byte gas).
3. **Formal & Differential Verification:**
   - `28` source-pinned `jit_*` SMT-LIB2 theorems in `verify/smt/proofs/` plus Lean 4 models in `verify/lean/GuillotineVerify/{JitVStack,JitLower,JitRuntime}.lean`,
   - `zig build test-jit` (unit + AArch64 simulator + native + 3-way differential vs `Frame` and `MinimalEvm`),
   - `test/fuzz/jit_tier0_fuzz.zig` (including Ski-Rental & audit fuzz targets) + all `45` `bench/compare/` workloads under 0-tolerance gas + output parity,
   - Official EEST state tests (`66,652 / 66,652`) with `enable_jit = true, tier_policy = .eager`.
4. **Measured Performance (`guillotine-jit`, verified at `e2a19f64` / `26535097`):**
   - **Apple M3 Max (`#1` on `25 / 25` vs `evm2-jit` LLVM 23 & `revmc` LLVM 22; `15 / 15` clean sweep at `1.44×` run, `2,649×` compile):** `snailtracer` **`11.54 ms`** (`461 µs` compile), `burntpix` **`6.53 ms`** (`909 µs` compile), `uniswap_v3_pool` **`2.25 µs`** (`896 µs` compile), `curve_stableswap` **`16.96 µs`** (`108 µs` compile), `erc20_transfer` **`3.49 ms`** (`101 µs` compile), 100-block Osaka replay **`793.1 ms` (`3,749 MGas/s`)**.
   - **Linux x86_64 (`AMD EPYC 7443P`):** **51 / 66 warm wins (`1.03×` geomean)** and **66 / 66 cold wins** vs `evm2` LLVM 23.1.7 (`727×` faster compile), 100-block Osaka replay **`914.8 ms` (`3,250 MGas/s`)**; separated hotness directory cuts default `cap=64 thr=2` replay **9.6×** (`55,709 → 274` compiles).
