# Three-Tier Adaptive Execution: Breaking the EVM False Tradeoff

> **Status:** Active Architecture Specification (Documentation-Driven Development)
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
                 │ promote (hits ≥ jit_hot_threshold)            │
                 │                                               │ promote on Call #2
       [ Tier 1: Fused Tailcall Dispatch ]  ◄────────────────────┘ (or OSR at >50k gas)
       • Single-pass schedule compiler (no bitmap copy, no OpcodeData union, no toOwnedSlice copy)
       • 8-byte untagged Dispatch.Item, basic-block gas/stack batching
       • Stock Zig 0.17.1 `preserve_none` tailcalls + 4-limb TOS register cache
       • Direct Account/Address → Schedule fast lookup
```

---

## 2. Exact Tier Specifications

### Tier 0 — Cold Baseline Interpreter (`src/frame/baseline_interpreter.zig`)

**Goal:** Eliminate the `300–1,070 µs` cold cliff on single-shot contracts and slash 100-block cold replay analysis from `1,612 ms` to `<50 ms`.

#### Design & Invariants
1. **Zero schedule allocation:** Executes raw `code: []const u8` directly on the pooled `FrameStackPool` stack and `FrameMemoryPool` memory.
2. **Lazy JUMPDEST bitmap:** Nothing is scanned until the contract executes a `JUMP` or `JUMPI`. The first jump zeroes a 1-bit-per-byte bitmap (`code.len / 8 + 1` bytes, on the interpreter's stack for code up to 24,576 bytes, from the call arena for longer code). Each lookup then decodes only from the last scanned instruction boundary to the jump target (`JumpDests.scanThrough`), so code above the highest target is never read. The scan is scalar and branch-free per instruction.
3. **Exact consensus parity:** Uses the exact same fork gas tables (`fork_gas.zig`), `Eips`, `Memory`, `Stack`, `Database`, `Journal`, `AccessList`, and `Evm` host callbacks as Tier 1 (`Frame`).
4. **Backward-jump promotion / OSR guard:** Tier 0 sums the static gas of the instructions it interprets in the frame. A backward `JUMP` or taken `JUMPI` after that sum reaches `cold_tier0_osr_gas` (default `50,000`) ends Tier 0 with `Outcome.promote`: `Evm.execute_frame` builds the Tier 1 schedule and `Baseline.resumeAt` continues at the target `JUMPDEST` on the same frame (stack, memory and gas unchanged). The `JUMPDEST` is not charged in Tier 0, so its Tier 1 handler charges its block once. Dynamic gas (`SSTORE`, cold access, memory) and callee gas do not count: a call that spends 80k gas on storage is not hot code, and every Solidity function return is a backward jump.
5. **Seen-once table on `Evm`:** `tier0_seen` is a direct-mapped `[1024]u32` table keyed by code hash (no allocation). Call #1 of a hash runs Tier 0 and records it. Call #2 finds it recorded and builds the Tier 1 schedule in `DispatchCache`. A collision moves a promotion one call earlier or later and never changes a result. Init code and EIP-7702 delegated code have no stored hash: they always start in Tier 0 and reach Tier 1 only through OSR.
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
- **Zero external compiler dependencies (no LLVM):** Compiles directly from EVM bytecode to AArch64 and x86_64 machine code in **`30–150 µs`** (`1,000×–50,000×` faster than LLVM's `20 ms – 8.5 s`).
- **Full stateful EVM coverage:** Host C-ABI trampolines for storage (`SLOAD`/`SSTORE`/`TLOAD`/`TSTORE`), environment/context, calls (`CALL`/`STATICCALL`/`DELEGATECALL`/`CALLCODE`), logs (`LOG0..LOG4`), creates (`CREATE`/`CREATE2`), and `SELFDESTRUCT`.
- **High-performance codegen:** Intra-block virtual register stack caching, 64-bit narrow-word fast paths (`u64` `ADD`/`SUB`/`MUL`/`DIV`/`MOD`/`CMP`/`SHL`/`SHR`), inline memory (`MLOAD`/`MSTORE`/`MSTORE8`) and `CALLDATALOAD` bounds fast paths, and fused compare-and-branch (`ISZERO/EQ/LT/GT + PUSH + JUMPI`).
- **Wired into `Evm`:** Controlled by `EvmConfig.enable_jit` (comptime zero-cost when `false`) and `jit_hot_threshold` (default `2`, or `1` when pre-compiling hot contracts / OSR).

---

## 3. Configuration Surface (`src/evm_config.zig`)

```zig
pub const EvmConfig = struct {
    // ... existing fields ...

    /// Enable Tier 0 cold baseline execution for uncached contracts (default: true).
    /// Call #1 runs zero-alloc baseline; Call #2 (or OSR on hot loops) compiles Tier 1.
    enable_cold_tier0: bool = true,

    /// Static gas a Tier 0 frame executes before a backward jump promotes it to Tier 1.
    cold_tier0_osr_gas: u64 = 50_000,

    /// Enable Tier 2 direct native JIT (ARM64 / x86_64) for hot contracts (default: false;
    /// opt-in until full ReleaseSafe EEST + fuzz parity is proven, then default true on supported arches).
    enable_jit: bool = false,

    /// Number of calls before compiling a contract into Tier 2 native machine code.
    jit_hot_threshold: u16 = 2,
};
```

---

## 4. Verification & Performance Gates

Every tier MUST satisfy Guillotine's zero-tolerance mission-critical correctness bar:
1. **EEST State Tests (`tests@v21.0.3`):** `66,652 / 66,652` (`100.00%`) passing in:
   - Tier 0 forced (`tier1_promote_threshold = maxInt`),
   - Tier 1 fused & unfused (`ReleaseSafe` + `ReleaseFast`),
   - Tier 2 JIT enabled (`enable_jit = true`, `jit_hot_threshold = 1`).
2. **100-Block Mainnet Parity:** `29,560 / 29,560` (`100.00%`, `0` gas diff across `2,973,053,521` gas) in cold, warm, JIT, and parallel modes.
3. **Differential Fuzz & Formal Proofs:** `zig build test`, `test-jit`, `test-fuzz`, `test-lean-diff` (`116,384 / 116,384`), and `verify-smt` (`78+ / 78+`) all green with zero `@panic`/`unreachable`/`catch {}`.

### Target Benchmarks (Apple M3 Max, `ReleaseFast`)

| Benchmark | `v0.1.1` (`50ea8e23`) | Target (After 3-Tier + Precompiles) | Current Best Competitor |
| :--- | ---: | ---: | ---: |
| Cross-EVM Warm Overall Geomean (25) | `1.37×` vs `revm` / `1.22×` vs `evm2` | **`≥ 1.65×` vs `revm` / `≥ 1.50×` vs `evm2`** (#1) | `evm2` (`1.12×` vs `revm`) |
| Cross-EVM Cold Overall Geomean (25) | `~0.27×` vs `revm` | **`≥ 1.15×` vs `revm` / `≥ 1.00×` vs `evm2`** (#1) | `gevm` (`1.33×` vs `revm`) |
| Cold `seaport` / `fiat_token` | `732 µs` / `1,070 µs` | **`< 8 µs` / `< 8 µs`** | `evm2`: `7.1 µs` / `11.7 µs` |
| 100-Block Mainnet Warm (1-thread) | `2.32 s` (`1,281 MGas/s`) | **`< 1.35 s` (`> 2,200 MGas/s`)** (#1) | `revm`: `1.66 s` (`1,794 MGas/s`) |
| 100-Block Mainnet Cold (1-thread) | `3.93 s` (`756 MGas/s`) | **`< 1.45 s` (`> 2,050 MGas/s`)** (#1) | `revm`: `1.66 s` (`1,794 MGas/s`) |
| 100-Block Mainnet Parallel (Block-STM) | N/A | **`< 400 ms` (`> 7,400 MGas/s`)** | Multi-core tier |
| Tier 2 JIT `snailtracer` / `burntpix` | `interp fallback` (`31.5 ms` / `26.8 ms`) | **`< 18 ms` / `< 10 ms`** at **`< 200 µs`** compile | `revmc`: `19.3 ms` (`6.57 s` compile) |
