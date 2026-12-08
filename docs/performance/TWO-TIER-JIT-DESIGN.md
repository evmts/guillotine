# Two-tier zero-LLVM JIT: synthesized design

Status: design accepted for phased implementation. Each phase lands on `main` only after its gate in section 6 passes.

This document merges two panel designs written against `main` at `95f06f51`: Codex Astra and Claude Fable. The owner asked for a third design from Gemini Neon. No Gemini Neon design file was produced, so this synthesis has two inputs, not three.

## 1. Decision

Keep the existing direct emitters as **Tier 2-Fast**. Add **Tier 2-Opt** as a bounded, linear-time planner that drives the same emitters. Promote at frame boundaries through the existing `fn (*JitContext) callconv(.c) u32` entry. LLVM Tier 3 stays behind `-Dllvm-jit=true` for research only.

```
Tier 0 cold ─► Tier 1 fused ─► Tier 2-Fast ───────────► Tier 2-Opt
                               admission unchanged      upgrade on exclusive native gas
                               49–80 µs/KiB             cap: 2.5× Fast compile time
```

## 2. Where the panel agreed

| Topic | Agreed position |
|---|---|
| Code generators | One emitter per ISA. Opt is a plan handed to the Fast emitter, never a second backend. |
| Deoptimization | None. A frame finishes on the image it entered. Failed speculation branches to the generic native block. |
| First change | ARM64 inline warm `SLOAD`/`SSTORE`/`TLOAD`/`TSTORE`, ported from `x86_64_fast.zig`. Both designs named it the cause of the 3.88× `loop_storage` gap. Measured and discarded (section 5.1, F1). |
| Fast tier contents | Single-compare stack check, inline memory growth up to `memory_limit`, 128-bit `DIV`/`SDIV`/`MOD`/`SMOD`, `(a*b)/a` elision, Keccak stubs, host per-transaction fixes. |
| Opt tier contents | Width lattice with packed carries, memory forwarding, `CALLDATALOAD` CSE, leaf inlining, loop rotation and 2× unroll, Keccak pairing, return-set dispatch. |
| `call_scan` | Opt only. It measured +60% compile time for no Tier 2 run-time gain (`options.zig`). |
| Shared code cache | Share immutable machine code between Block-STM workers. Hot hits take no lock and write no shared line. Storage state, warm tables and counters stay per worker. |
| Work stealing | Rejected. Jobs last 5 µs to 5 ms on a 256-entry queue. |
| Mainnet expectation | Arithmetic passes will not move the 1,000-block replay. A replay frame lasts 1.4 µs and is dominated by storage and calls. |
| Compile metric | The two engines time different things. Guillotine reports the median target-only compile. cleverEVM reports the sum over every program in the transaction. Phase 0 reports both for both engines. |

## 3. Where the panel disagreed, and the ruling

| Topic | Astra | Fable | Ruling |
|---|---|---|---|
| `warm_slots` size | Sweep 256 to 8,192 entries | Keep 256. `loop_storage` touches one slot, and replay misses are version misses | Keep 256. Run the sweep only if the Phase 0 miss counter shows collisions above 5% of lookups. |
| Shared-cache reader lifetime | Immutable directory snapshot per block. New images appear at the next dispatch | Per-thread epoch slot, reclaim after a grace period | Start with the block-barrier snapshot. Its lifetime proof is a join, not a memory-ordering argument. Move to epochs only if the measured publication delay costs more than 1% Cold. |
| Opt compile budget | 20 µs + 200 µs/KiB | 2.5× Fast | Use 2.5× Fast. It is the tighter bound on every measured workload. |
| Opt work limit | `12 × ops + 8 × edges + 256` transfer visits | `48 × code.len + 8192` decoded instructions | Use Astra's limit. It counts the unit the passes spend. Exhaustion discards the Opt result and keeps Fast. |
| Opt promotion signal | Predicted benefit against EWMA compile cost | Exclusive native gas above a per-byte threshold | Exclusive native gas. It is deterministic. The EWMA model stays out of consensus-adjacent replay. |
| `.sync` Opt | Off by default; trial after 32 Fast calls and a 500 µs pause ceiling | Token bucket at 2,000 ppm of native gas | Token bucket. It bounds Cold overhead at 0.2% by construction. |
| Keccak kernels | One kernel per ISA feature set, installed per process | Process-global custom-ABI stubs | Same design. Use the stub ABI from the Fable design. |
| Memory register pinning | Pin `memory_ptr` in former x23 for memory-using code | Reject in Fast; pin per loop region in Opt | Opt only. A global pin adds a stale-pointer hazard at every helper return for one `ldp` per memory op. |
| Paradigm-9 target | Lower 95% bound ≥ 1.03× ahead | ≥ 0.95× | Commit to ≥ 0.95×. Four of the nine fixtures are single-loop kernels that cleverEVM's speculative scalar loop targets. Report the result either way. |

## 4. Corrections to the original brief

Both designs checked the brief against the code. These claims were wrong and no phase depends on them:

- `loop_storage` does not lose to a small warm table. ARM64 has no inline storage path at all (`codegen.zig` sends every host opcode to `emitHost`).
- cleverEVM runs two fixpoints capped at 16 rounds each, not 32 fixed rounds. Its cost is linear with large constants: 134 KiB zeroed per emitted block and a value-table snapshot per side exit.
- JIT mode runs 38 workloads. 37 have a verified cleverEVM pair. cleverEVM reverts on `aggregation_router_v6`.
- The replay calls `vm.inner_call` directly, so per-transaction host fixes change `bench/compare` and leave the replay at 0%.
- cleverEVM has no x86-64 JIT. x86-64 gates compare against `evm2-jit`, `revmc` and the previous Guillotine build.
- `loop_storage` is not 512 accesses to one slot, as the Fable design read it. Each transaction makes 128 cold `SLOAD`s and then 512 warm `SLOAD`/`SSTORE` pairs. A debugger count on the F1 build shows 128 `sloadMiss` calls and 1 `sstoreDirect` call per transaction. The cold accesses cost about 39 ns each in the host (`sloadMiss`, access-list insert, `populateWarmSlot`), about 5 µs of the remaining 10.1 µs.

Two defects the brief missed:

- `analysis.propagateBlockConstants` ran on every ARM64 compile and only x86-64 read its result. Phase F0 measured both fixes and turned the pass off for ARM64 (section 5.1).
- `Analysis.jump_sets` is read only by Tier 3.

## 5. Architecture

### 5.1 Fast tier

| # | Change | Files | Compile cost |
|---|---|---|---|
| F0 | ARM64 skips the block-entry constant pass | `analysis.zig`, `compiler.zig` | −29% (measured) |
| F1 | ARM64 inline warm storage. Discarded after measurement | not landed | +5.2% (measured) |
| F2 | Single-compare stack check; x23 joins the allocator | `codegen.zig`, `x86_64_codegen.zig` | negative |
| F3 | Inline memory growth to `memory_limit`; bounded nested retention | `fast_paths.zig`, `evm_bridge.zig`, `frame_memory_pool.zig` | 0 |
| F4 | 128-bit division routines, signed 256 ÷ u64 constant, `lastmul` | `arm64_div.zig`, `fast_paths.zig` | 6 words per site |
| F5 | Keccak custom-ABI stubs with runtime CPU detection | `keccak_stubs.zig`, `cpu_features.zig` | 0 |
| H | Host path: Darwin stack-bound cache, caller-owned output, lazy storage context, lazy LRU | `native_stack.zig`, `evm.zig`, `evm_bridge.zig`, `jit_cache.zig` | n/a |

F0 result, Apple M3 Max, 38 JIT workloads, 4 ABBA rounds:

| Variant | Run time (geomean ratio) | Compile time (geomean ratio) |
|---|---:|---:|
| ARM64 consumes the constants for entry slots that arrive in memory | 1.0004 | 1.0019 |
| ARM64 skips the pass | 0.999 | 0.714 |

Both panel designs proposed the first variant. It moved no workload, and the pass costs 28% of an ARM64 compile. All 38 workloads stayed fully native with identical gas and output in every run. The second variant landed: `analyzeWithParams` takes `entry_consts`, and the ARM64 build passes `false`. x86-64 still runs and reads the pass. In Opt compiles `opt/width` replaces it on both ISAs. The discarded variant is entry 7 of `docs/research/failed-experiments.md`.

F1 result, same host and protocol, plus the 100-block mainnet replay (blocks 26,498,000 to 26,498,099, 8 ABBA process rounds, `29,560/29,560` parity in every run):

| Metric | Without | With ARM64 inline storage | Ratio |
|---|---:|---:|---:|
| `loop_storage` run | 15.33 µs | 10.13 µs | 0.660 |
| `loop_transient_storage` run | 24.98 µs | 11.92 µs | 0.477 |
| `erc20_transfer` run | 3.131 ms | 3.016 ms | 0.963 |
| Suite run time (38, geomean) | | | 0.974 |
| Suite compile time (38, geomean) | | | 1.052 |
| Replay Cold | 1,092 ms | 1,109 ms | 1.015 |
| Replay Realistic Warm | 523.5 ms | 529.0 ms | 1.010 |
| Replay warm median | 959.3 ms | 967.6 ms | 1.009 |

F1 missed its gate (`loop_storage` ≤ 6.5 µs, discard above 9 µs) and the replay no-harm condition, so it did not land. The port was functionally correct: every stateful differential test passed. Mainnet storage accesses are mostly first touches and version misses. Each one pays the 45-instruction probe and then the trampoline, which already has the same warm fast path. Entry 8 of `docs/research/failed-experiments.md` has the detail.

Two consequences:

- The `loop_storage` gap to cleverEVM now sits in the host cold-`SLOAD` path at about 39 ns per access. That is storage-layer work, measured with a Phase 0 counter before any change.
- The x86-64 inline storage path shipped without a recorded replay A/B. It needs one on an x86-64 host. If it also loses, remove it.

The pass is expensive because its abstract stack is 17 optional 256-bit words (816 bytes) that every `PUSH`, `POP` and block edge copies. A cheaper x86-64 pass is an open item: measure its x86-64 run-time gain first, on an x86-64 host.

### 5.2 Where Fast compile time goes

`zig build bench-jit -- --code-hex <file> --seconds 5 --arena` compiles one contract in a loop on the scratch-arena path `JitCache` uses. Attach `sample`, or read retired instructions from `/usr/bin/time -l` when the host is loaded.

Seaport (24,367 bytes, 1.08 ms per compile), AArch64, after F0:

```
analysis.analyzeWithParams  █████████████████████████  25%
codegen.emitInstr           ███████████████            15%
codegen.generate            █████████                   9%
codegen.fixup               ████████                    8%
vstack.alloc                ████                        4%
vstack.emitEdge             ████                        4%
everything else             ███████████████████████████████████  35%
```

Buffer hints (`codegen.Reserve`): the code generator reserved 47% to 95% of the instruction words and 37% to 79% of the fixups a compile needed, so large compiles reallocated and copied both buffers. Hints fitted to five mainnet contracts cut retired instructions per compile to 0.974 (Seaport), 0.987 (SnailTracer), 0.997 (Uniswap V3 pool, BurntPix) and 1.000 (WETH) on the arena path.

Next compile-time targets, by self time per source line in the same profile:

| Share | Where | What it is |
|---:|---|---|
| 10% | `analysis.zig` `resolveJumps` (`scanJumpTargets`, `buildValidJumpdests`) | Static jump-target scan before block splitting |
| 7% | `codegen.zig` `fixup` | One 12-byte append per emitted branch, 20,625 per Seaport compile |
| 5% | `codegen.zig` slow-stub loop (`fast_paths.emitSlow`) | 1,033 out-of-line stubs |
| 1.4% | `codegen.zig` patch loop | Resolving the fixups |

### 5.3 Opt tier

```
bytecode
  │  analysis.analyzeWithParams, call_scan = true
  ▼
blocks, resolved_jumps, jump_sets
  │  opt/cfg     edges, predecessor counts, back-edges              O(B + E)
  │  opt/width   constants + width + nonzero, forward worklist      ≤ 8 visits per block
  │  opt/live    entry depth each block needs, backward             ≤ 4 visits per block
  │  opt/layout  width-packed entry registers: 12 ARM64, 6 x86-64
  │  opt/trace   merge, rotate, inline, loop versions, emit order
  ▼
Plan (scratch arena) ─► existing Codegen with plan != null
```

Rules that hold for every Opt pass:

- With `plan == null` the emitted bytes equal today's. A golden-hash test gates every Opt change.
- The emitter trusts the width lattice, so an unsound rule would truncate silently. `Options.check_widths` makes every edge assert its class. All Opt tests and fuzzers run with it on.
- `MSTORE` forwarding never elides a store. A dynamic-offset write, a host call other than storage and `LOG`, or a multi-predecessor entry kills every fact.
- Duplicated code draws from a ledger capped at 25% of live ops.
- Gas segments merge across an unconditional edge only, never across `JUMPI`.

### 5.4 Tiering

- `TierPolicy` gains `opt_gas_min` (0 turns Opt off), `opt_gas_per_byte`, `opt_sync_budget_ppm`, `fast_reserved_workers` and `shared_cache`.
- `.background` uses one pool with two priority classes. One worker never takes an Opt job, so a 5 ms Opt compile cannot delay a Fast compile.
- An entry upgrade is one release-store of an image pointer. The Fast mapping stays alive until eviction.
- Block-STM promotion folds per-row counters during the serial install phase in transaction order. Promotion is then independent of thread count and of aborted incarnations.

## 6. Phases and gates

Every phase passes `zig build check && zig build && zig build test-opcodes`, `test-jit`, `test-fuzz`, `check-memory-audit`, its SMT and Lean additions, suite verification with 0 mismatches, and replay parity.

| Phase | Scope | Pass gate | Discard if |
|---|---|---|---|
| 0 | Matched compile metric; counters for dynamic jumps, warm hits and misses by cause, Keccak calls by size | A/A drift < 0.5% | n/a |
| F0 | ARM64 block-entry constants: consume or skip | Done. Consume: no gain. Skip: compile −29%, run time unchanged | n/a |
| F1 | ARM64 inline storage | `loop_storage` ≤ 6.5 µs from 15.2 µs. Result: 10.1 µs, replay +1% slower. Discarded | `loop_storage` > 9 µs |
| F2 | Single-compare stack check | `factorial`, `fibonacci` −5% | Any row regresses > 2% |
| F3 | Memory cap and retention | `snailtracer` −7%, `burntpix` −5%, replay RSS + ≤ 16 MiB | Either gain < 2% |
| F4 | Division, `lastmul` | `snailtracer` −12%, `curve_stableswap` −10% | Both gains < 4% |
| F5 | Keccak stubs | `erc20_transfer` −8%; `hash_10k` no regression | Gain < 3% |
| H | Host per-transaction path | 11 short transactions each −80 ns | < 40 ns |
| M1 | Milestone | Suite geomean ≤ 1.03× behind cleverEVM | |
| O1 | `opt/` skeleton, eager-Opt mode, cross-tier fuzz | Correctness only; Opt compile ≤ 2.0× Fast | n/a |
| O2 | Width lattice, packed layouts, sanitizer | `onchain_lm_v2` −35% | Gain < 15% |
| O3 | Trace continuation, gas merge | `factorial` ≤ 1.4 µs, `fibonacci` ≤ 1.2 µs | Code size + > 25% |
| O4 | Loop versioning, permutation unroll | `factorial` ≤ 1.0 µs, `fibonacci` ≤ 0.95 µs | Both miss by > 15% |
| O5 | Memory facts, Keccak pairing, folding | `erc20_transfer` ≤ 1.9 ms | Gain < 15% |
| O6 | Return-set dispatch | `snailtracer` ≤ 5.7 ms, `burntpix` ≤ 3.8 ms | Both gains < 3% |
| M2 | Milestone | Suite ≥ 1.10× ahead; Paradigm-9 ≥ 0.95×; Opt compile ≤ 2.5× Fast and ≥ 3× faster than cleverEVM above 2 KiB | |
| T1 | Opt thresholds, sync token bucket | Cold regress ≤ 0.5% and Realistic Warm ≥ +2%, else opt-in | n/a |
| S1 | Shared code cache in Block-STM | Compiles per hot contract drop from N to 1; N-thread Cold ≥ +3% or no harm | 1-thread regress > 0.5% |

Protocol:

- Compute a ceiling before building an item: saving per operation × operations per pass ÷ pass time. Drop the item if the ceiling is under the A/A noise floor.
- Every A/B number comes from `scripts/jit-ab.py` (`suite`, `blocks`, `compile`). It runs only binaries that carry a build receipt (source revision, tree digest, binary SHA-256), writes into an empty directory, fails the report when any process fails, and compares gas and the full output in every paired round. The first session's `ab.py` and `blocks_ab.py` did none of this, so the F0 and F1 tables above are unverified until section 8 re-measures them.
- Compile cost has two measures. Latency is the wall time of one compile (`median_ns`, `min_ns`). Work is retired instructions per compile, read around a fixed-count loop (`bench-jit --compiles N`). Latency moves with host load and frequency; retired instructions do not. `nyc-01` and `nyc-02` deny `perf_event_open` (`perf_event_paranoid = 4`, no `perf` binary), so x86-64 reports latency only.
- `bench/compare` runs on an idle Apple Silicon host for cleverEVM ratios. Report the geomean of per-workload ratios.
- `bench/blocks` uses `scripts/bench-pinned.sh ab --measure-slice` and `scripts/ab-perf-gate.py decide` on Linux bare metal. The replay hosts are EPYC 7443P without AVX-512 or FEAT_SHA3, so a replay gate for ARM64-only work runs on ARM64.
- A discarded item appends to `docs/research/failed-experiments.md`.

## 7. Verification plan

| Change | SMT | Lean |
|---|---|---|
| ARM64 storage probe | `ccmp` chain exits to slow iff a version, key limb or address word differs; index equals `warmSlotIndex` on both ISAs | Warm load and dirty store refine the host path |
| Single-compare stack check | Unsigned compare fails iff `s < need` or `s + growth > 1024` | Classification of underflow against overflow |
| Division | Each reciprocal step keeps `0 ≤ r < d` and `n = q·d + r`; sign wrapper equals `bvsdiv`/`bvsrem` | Limb steps compose to the 128-bit quotient |
| `lastmul` | Guard implies `a·b < 2^256` | Selected result equals the truncated quotient |
| Width lattice | 14 transfer rules, 3 refinements, join laws | A post-fixpoint assignment holds at every block entry of every execution |
| Memory facts | `overlap(a, b)` iff `|a − b| < 32` | A live fact equals the load under the kill rules |
| Shared cache | Admission and token arithmetic never overflow | No freed program is reachable from an active reader |

Keccak permutation correctness rests on known-answer tests and differential fuzzing, not SMT.

Cross-tier fuzzing compares Fast, Opt and MinimalEvm on bytecode biased toward counters, internal calls, aliased constant-offset stores and Keccak pairs. A green run with zero Opt entries does not count: every Opt test asserts its Opt entry counter.
