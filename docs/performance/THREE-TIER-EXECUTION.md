# Three-Tier Adaptive Execution: Breaking the EVM False Tradeoff

> **Status:** Implemented on `main` (verified at `e2a19f64`)
> **Scope:** `src/evm.zig`, `src/evm_config.zig`, `src/bytecode/`, `src/preprocessor/`, `src/frame/`, `src/jit/`

---

## 1. The EVM False Tradeoff

Every modern Ethereum Virtual Machine today forces operators into a painful false tradeoff:

| Architecture | Examples | Cold First-Run | Warm Steady-State | Live Mainnet Reality |
| :--- | :--- | ---: | ---: | :--- |
| **Switch / Bytecode Interpreters** | `revm`, `evm2`, `evmone`, `gevm`, `geth` | Fast (`2–25 µs` linear JUMPDEST bitmap scan) | Capped (~`1.0–1.8 GGas/s`; per-op branch & decode overhead) | Fast cold start on 5,000+ contracts, but leaves 2–6× throughput on the table on hot compute & DeFi loops |
| **LLVM AOT / JIT Compilers** | `evm2-jit` (LLVM 23), `revmc` (LLVM 22) | **Catastrophic (`20 ms – 8.5 s` compile time per contract)** | Blazing (`3–8×` over interpreters) | Unusable for unseen / newly deployed contracts without offline pre-compilation (`seaport` takes `2.4–8.5 s` to compile) |
| **Single-Tier Eager Schedule Engine** | Guillotine `v0.1.0–v0.1.1` | Slow (`300–1,070 µs` on large contracts; `1.61 s` across 4,906 mainnet contracts) | Fastest interpreter (`1.65×` vs `revm`, `2–5×` on compute) | Wins warm compute decisively, but pays eager schedule compilation on 1-shot contracts (`7.6×` schedule expansion) |

**Guillotine rejects this tradeoff.** Real Ethereum mainnet blocks combine:
- Thousands of cold, short-lived contract calls (28% plain 21k ETH transfers, 64% ≤ 50k gas, 91% ≤ 200k gas across `26,498,000`–`26,498,099`),
- Hundreds of medium-frequency DeFi routers/tokens called dozens of times per block, and
- A hot core of high-gas compute/pool/aggregator contracts executed thousands of times per block or running long inner loops.

No single execution tier is optimal for all three regimes. Guillotine therefore uses **Three-Tier Adaptive Execution**:

```text
                        Contract Call (code, code_hash, gas)
                                         │
                 ┌───────────────────────┴───────────────────────┐
                 │ Cache hit?                                    │
                 ▼                                               ▼
       [ Tier 2: Native JIT ]                          [ Cache Miss (Call #1) ]
       (ARM64 & x86_64 direct emitter)                           │
       • ~30–150 µs compile time                                 ▼
       • Stateful host trampolines                     [ Tier 0: Cold Baseline ]
       • Register stack window                         • Zero schedule allocation
       • 64-bit narrow-word fast paths                 • SIMD 1-bit JUMPDEST bitmap
       • Hot contracts (calls ≥ N or OSR)              • ~3–8 µs cold start on Seaport
                 ▲                                     • Backward-jump OSR on long loops
                 │ promote (TierPolicy admission)                │
                 │                                               │ promote block by block
       [ Tier 1: Fused Tailcall Dispatch ]  ◄────────────────────┘ (2nd counted visit)
       • Single-pass schedule compiler (no bitmap copy, no OpcodeData union, no toOwnedSlice copy)
       • 8-byte untagged Dispatch.Item, basic-block gas/stack batching
       • Stock Zig 0.17.1 `preserve_none` tailcalls + 4-limb TOS register cache
       • Direct Account/Address → Schedule fast lookup
```

---

## 2. Exact Tier Specifications

### Tier 0 — `preserve_none` TCO Cold Baseline Interpreter (`src/frame/tco_tier0.zig`, `src/frame/baseline_interpreter.zig`)

**Goal:** Eliminate the `300–1,070 µs` cold cliff on single-shot contracts and slash 100-block cold replay analysis while staying faster than `evm2` (stable & nightly TCO), `revm`, `gevm`, `ethrex`, and `geth` on cold first-run execution.

#### Design & Invariants
1. **Zero schedule allocation:** Executes raw `code: []const u8` directly via a `preserve_none` tailcall opcode table (`tco_tier0.zig`, falling back to `baseline_interpreter.zig` when tailcall ABI is unavailable) on pooled `FrameStackPool` stack and `FrameMemoryPool` memory.
2. **Lazy JUMPDEST bitmap:** Nothing is scanned until the contract executes a `JUMP` or `JUMPI`. The first jump zeroes a 1-bit-per-byte bitmap (`code.len / 8 + 1` bytes, on the interpreter's stack for code up to 24,576 bytes, from the call arena for longer code). Each lookup then decodes only from the last scanned instruction boundary to the jump target (`JumpDests.scanThrough`), so code above the highest target is never read.
3. **Exact consensus parity:** Uses the exact same fork gas tables (`fork_gas.zig`), `Eips`, `Memory`, `Stack`, `Database`, `Journal`, `AccessList`, and `Evm` host callbacks as Tier 1 (`Frame`).
4. **Block-by-block Tier 1 promotion (`src/frame/block_schedule.zig`):** Instead of eagerly compiling the whole contract on Call #2, cold frames run Tier 0 and promote individual basic blocks (`BlockSchedule`) by visit count. A contract's first calls stay in Tier 0 and count no visits, except that a loop that keeps repeating moves to Tier 1 in the middle of the call. After them, a block is published and runs in Tier 1 on its second counted visit, so 1-shot and cold blocks pay zero full-contract compilation cost while hot loops transition straight into fused Tier 1 dispatch on the same frame (stack, memory, and gas unchanged). *(Note: `EvmConfig.cold_tier0_osr_gas` is kept only for C ABI v4 compatibility.)*
5. **Per-`Evm` `SlabPool` (`src/internal/slab_pool.zig`) & inline DB overlay:** Cold per-`Evm` initialization avoids heap churn via per-`Evm` slab allocation (destroyed on `Evm.deinit`) and compact inline frame/call-stack/access-list storage.
6. **Tracer / Debug compatibility:** When `TracerConfig.enabled` is true (lockstep `MinimalEvm` validation or step capture), `Evm` bypasses Tier 0/Tier 2 and executes directly on Tier 1 so existing differential tracer invariants remain 100% unchanged.

---

### Tier 1 — Single-Pass Fused `preserve_none` Tailcall Engine (`src/bytecode/`, `src/preprocessor/`, `src/frame/`)

**Goal:** Keep Tier 1 as the fastest EVM interpreter in existence (`1.65×+` vs `revm`, `1.55×+` vs `evm2`) while cutting schedule build latency by **5–8×** (`27 MB/s → 150–250 MB/s`) and eliminating redundant allocations.

#### Single-Pass Schedule Compiler (`src/preprocessor/dispatch.zig`)
Previously, cold schedule construction did 3.5 passes over bytecode:
1. `Bytecode.init` allocated a 1-byte-per-byte `packed_bitmap` (`44 MiB` across 100 blocks) and scanned all bytes.
2. `Dispatch.init` iterated via `Bytecode.Iterator.next()` returning a large tagged `OpcodeData` union containing `u256` by value on every instruction.
3. On every `JUMPDEST` and `endsBlockWithFallthrough` (`JUMPI`, `SSTORE`, `CALL*`, `GAS`), `calculateBlockInfo()` **re-scanned the entire basic block from scratch**.
4. `schedule_items` over-allocated `2 * opcode_count + 8` items, then `toOwnedSlice()` allocated a fresh buffer and `memcpy`'d all `334 MiB`.

**Single-Pass Redesign:**
1. **One linear pass over `code: []const u8`:** Emit `Dispatch.Item` entries directly into a pre-sized buffer while maintaining the **current basic block's `BlockAccumulator` (`gas`, `min_stack`, `max_stack`)** and the index `current_block_header_idx` of the pending `first_block_gas` / `jump_dest` metadata slot!
2. **Backpatch block headers on block exit:** When the pass reaches the next `JUMPDEST`, terminator (`STOP`/`JUMP`/`RETURN`/`REVERT`/`SELFDESTRUCT`), `halts_as_invalid`, or `endsBlockWithFallthrough`, write the finalized `(gas, min_stack, max_stack)` directly into `schedule_items[current_block_header_idx]` in O(1) — **zero rescanning of basic blocks!**
3. **Inline pattern lookahead without `packed_bitmap`:** Detect all fusion patterns (`ISZERO/EQ/LT/GT + PUSH + JUMPI`, `PUSH + ADD + DUP1`, `PUSH + op`, `AND_MASK160`, `PUSH0/PUSH1 + SHL/SHR`, `PUSH_MEMORY_OUT_OF_BOUNDS`) directly from `code[pc..]` with zero intermediate bitmap allocation!
4. **Zero `toOwnedSlice` full-buffer copy:** Keep the exact backing slice (`items` + `capacity`) inside `DispatchSchedule` (or allocate from `DispatchCache`'s arena/slab) and free with its true capacity on eviction — **zero `334 MiB` memcpy!**
5. **Exact equivalence invariant:** For every valid or invalid bytecode on every fork (Frontier–Osaka), the emitted `DispatchSchedule` and `JumpTable` MUST be semantically bit-for-bit identical to the previous multi-pass builder (verified by differential tests comparing old vs new schedule outputs and all 66,652 EEST state tests).

---

### Tier 2 — Sub-Millisecond Stateful Native JIT (`src/jit/`)

Full specification in [JIT-ARCHITECTURE.md](./JIT-ARCHITECTURE.md). Summary:
- **Zero external compiler dependencies (no LLVM):** Compiles directly from EVM bytecode to AArch64 and x86_64 machine code in **`5.5 µs – 1.1 ms`** (`1,000×–13,000×` faster compilation than LLVM 22/23), backed by a refcounted W^X `ExecPool` (macOS `MAP_JIT`, Linux dual RW/RX `memfd`).
- **Online Ski-Rental admission & async background compilation (`src/jit/jit_cache.zig`, `src/jit/async_compiler.zig`):** Separates a 4-way decaying hotness directory from the compiled cache (`tier_policy.cache_capacity = 2048`, TinyLFU eviction). Default `.self_gas` promotes on a deterministic budget (`500k + 512 gas/B`, a quarter of it in the background). Opt-in `.ski_rental_ticks` measures exclusive interpreter ticks (`rdtsc`/`cntvct_el0`) on uncompiled frames and promotes once decayed interpreted time reaches `3.0×` (`tier_policy.ski_mult_x10 = 30`) self-calibrated compile cost. Both skip tiny forwarding stubs under `tier_policy.min_code_bytes = 256`. Legacy `.call_count` and optional off-thread compilation (`tier_policy.compile = .{ .background = 1..8 }`) are also supported, alongside `zig build bench-jit-audit` (`src/jit/audit.zig`) for measuring false hits, false negatives, and clairvoyant oracle regret.
- **Full stateful EVM coverage:** All 10 environment opcodes inline from `JitContext`; direct C-ABI trampolines cover `EXTCODESIZE`/`EXTCODEHASH`/`BALANCE`/`SELFBALANCE`/`MCOPY`, direct `TLOAD`/`TSTORE`, Tier 1 warm-slot reuse for `SLOAD`/`SSTORE`, plus `CALL*`, `LOG*`, `CREATE*`, and `SELFDESTRUCT`.
- **High-performance codegen:** Intra-block virtual register stack caching, loop/static-jump register-carry, 64-bit narrow-word fast paths, inline `MLOAD`/`MSTORE`/`MSTORE8`/`CALLDATALOAD`/`DIV`/`MOD`/`CLZ`/dynamic `BYTE`/`SIGNEXTEND`, and fused compare-and-branch (`ISZERO/EQ/LT/GT + PUSH + JUMPI`).
- **Wired into `Evm`:** Controlled by `EvmConfig.enable_jit` (comptime zero-cost when `false`).

### Tier 3 (benchmarking & research only — not recommended) — LLVM 23 Backend (`src/jit/tier3/`)

Built only with `-Dllvm-jit=true -Dllvm-prefix=<LLVM 23>`; a default build has no LLVM in it, and **it must not be included in upstream libraries (`zevm`, `@tevm/guillotine`, `guillotine-rs`, or C ABI releases)**. Tier 3 compiles the same analyzed bytecode to one LLVM function with the Tier 2 entry signature, so `JitCache` can upgrade a contract by storing one function pointer.

We keep `src/jit/tier3/` strictly for benchmarking and compiler research, and **do not recommend using it in production** (`tier_policy.llvm_threshold = 0`), for three reasons:
1. **LLVM compile latency hurts real workloads:** Spending 55–135 ms per KiB (~1,000× slower than Tier 2) on heavy general-purpose passes rarely pays back on realistic mainnet/L2 replay where frames average ~1.4 µs.
2. **LLVM is blind to EVM domain invariants:** Generic IR passes cannot exploit EVM-specific structure (inline warm storage/log fast paths, 128-bit `SDIV`, Solidity `(a * b) / a` overflow elision, width-packed stack carries, 2-lane SIMD Keccak, scratchpad SROA) — a domain-specific, formally verified zero-LLVM JIT does better at 100×–300× faster compile times.
3. **Guillotine's interpreter and Tier 2 JIT leave little generic headroom:** With `preserve_none` tail-call dispatch, superinstruction fusions, and sub-ms Tier 2 native codegen already in place, LLVM adds only `0.97×–1.23×` on contract microbenchmarks and is neutral to 4% slower on 1,000-block mainnet replay.

Design, measurements, and the policy decision: [src/jit/tier3/README.md](../../src/jit/tier3/README.md).

---

## 3. Configuration Surface (`src/evm_config.zig`)

```zig
pub const EvmConfig = struct {
    // ... existing fields ...

    /// Start code in Tier 0 (`tco_tier0.zig` / `baseline_interpreter.zig`) and build
    /// Tier 1 one basic block at a time (`block_schedule.zig`): after a code's
    /// first calls, on a block's second counted visit. A hot loop moves sooner. Default: true.
    enable_cold_tier0: bool = true,

    /// Legacy compatibility field retained for C ABI v4 (`ExecutionOptionsFFI.cold_tier0_osr_gas`).
    /// Not read since Tier 1 promotion is driven by per-block visit counts.
    cold_tier0_osr_gas: u64 = 50_000,

    /// Enable Tier 2 direct native JIT (ARM64 / x86_64) for hot contracts (default: false).
    enable_jit: bool = false,

    /// Opt-in bounded thread-local Keccak-256 cache for inputs <= 128 bytes (default: false).
    enable_keccak_cache: bool = false,

    /// When code leaves Tier 0/1 for Tier 2 (and Tier 2 for Tier 3): admission mode
    /// (`.self_gas` default, `.ski_rental_ticks`, `.call_count`), call threshold, bytecode
    /// size bounds, cache capacity, sync or background compilation, LLVM schedule.
    /// Presets: `.eager`, `.callCount(n)`. See `src/jit/tier_policy.zig`.
    tier_policy: TierPolicy = .{},

    /// Comptime-gated per-frame exclusive timing & JIT audit recorder (`zig build bench-jit-audit`).
    enable_jit_audit: bool = false,
};
```

---

## 4. Verification & Performance Gates

Every tier MUST satisfy Guillotine's zero-tolerance mission-critical correctness bar:
1. **EEST State Tests (`tests@v21.0.3`):** `66,652 / 66,652` (`100.00%`) passing in:
   - Tier 0 forced (`tier1_promote_threshold = maxInt`),
   - Tier 1 fused & unfused (`ReleaseSafe` + `ReleaseFast`),
   - Tier 2 JIT enabled (`enable_jit = true`, `tier_policy = .eager`).
2. **100-Block Mainnet Parity:** `29,560 / 29,560` (`100.00%`, `0` gas diff across `2,973,053,521` gas) in cold, warm, JIT, and parallel modes.
3. **Differential Fuzz & Formal Proofs:** `zig build check`, `zig build check-memory-audit` (`724 / 724` scopes), `zig build test`, `test-jit`, `test-fuzz` (`23` modules / `144` test blocks), `fuzz-campaign` (`120` targets), `test-lean-diff` (`116,384 / 116,384`), `verify-zean` (`55` `GuillotineZean` + `164` `GuillotineEthLib` `#audit_proof` theorems), `verify-lean` (`19` `GuillotineVerify` modules / `286` public theorems), `verify-smt` (`176` theorems, `286` pins), and `verify-ir` (`44 / 44` LLVM 20 IR pairs) all green with zero `@panic`/`unreachable`/`catch {}`.

### Measured Benchmarks (Commit `e2a19f64`, `ReleaseFast`, 3 Interleaved Rounds)

| Benchmark | `v0.1.1` (`50ea8e23`) | Measured (`e2a19f64`) | Fastest Competitor |
| :--- | ---: | ---: | ---: |
| Cross-EVM Warm Overall Geomean (25, M3 Max) | `1.37×` vs `revm` / `1.22×` vs `evm2` | **`2.38×` vs `revm` / `2.12×` vs `evm2`** (`#1` on `25 / 25`) | `evm2` (`1.12×` vs `revm`) |
| Cross-EVM Cold Overall Geomean (25, M3 Max) | `~0.27×` vs `revm` | **`2.68×` vs `revm` / `2.19×` vs `evm2`** (`#1` on `25 / 25`) | `evm2` (`1.22×` vs `revm`) |
| Cross-EVM Warm / Cold Geomean (25, Linux x86_64) | — | **`2.33×` / `2.50×` vs `revm`** (`1.68×` / `1.68×` vs `evm2-nightly-tco`, `#1` on `25 / 25`) | `evm2-nightly-tco` |
| Cold `seaport` / `fiat_token` (M3 Max) | `732 µs` / `1,070 µs` | **`1.04 µs` / `875 ns`** | `gevm`: `1.62 µs` / `1.21 µs` |
| 100-Block Mainnet Warm (`1T`, M3 Max) | `2.32 s` (`1,281 MGas/s`) | **`1,061.43 ms` (`2,801.0 MGas/s`)** (`#1`) | `evm2`: `1,331.29 ms` (`2,233.2 MGas/s`) |
| 100-Block Mainnet Cold (`1T`, M3 Max) | `3.93 s` (`756 MGas/s`) | **`1,137.68 ms` (`-16.4%` vs `evm2`)** (`#1`) | `evm2`: `1,360.67 ms` |
| 100-Block Mainnet Cold / Warm (`1T`, Linux x86_64) | — | **`1,190.00 ms` / `1,107.71 ms` (`2,684.0 MGas/s`)** (`#1`) | `evm2-nightly-tco`: `1,298.93 ms` / `1,287.52 ms` |
| 100-Block Mainnet Opt-In (`1T --jit` / `8T` Block-STM, M3 Max) | N/A | **`784.15 ms` (`3,791 MGas/s`) / `557.49 ms` (`5,333 MGas/s`)** | Opt-in tiers |
| Tier 2 JIT `snailtracer` / `burntpix` (M3 Max) | `interp fallback` (`31.5 ms` / `26.8 ms`) | **`11.54 ms` (`461 µs` compile) / `6.53 ms` (`909 µs` compile)** (`#1` on `25 / 25`) | `revmc`: `19.29 ms` (`6.18 s`) / `evm2-jit`: `7.57 ms` (`2.11 s`) |
