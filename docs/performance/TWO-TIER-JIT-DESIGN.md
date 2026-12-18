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

Next compile-time targets, by self time per source line in the same profile (section 8.5 has the measured follow-ups: the `resolveJumps` row gave C3, the `fixup` row gave the discarded C4):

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
| F0 | ARM64 block-entry constants: consume or skip | Done. Consume: no gain. Skip: compile −29%, run time unchanged. Reverted in section 8.7 | n/a |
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

## 8. Measurement audit and re-measured results (2026-12-07)

### 8.1 What the audit found

The first session's wrappers (`ab.py`, `blocks_ab.py`, never committed) had four defects. `scripts/jit-ab.py` closes each one.

| Defect | Consequence | `jit-ab.py` rule |
|---|---|---|
| Kept the gas and output of the last run only | A run that diverged in the middle of a series went unseen | Every paired round compares gas and output; a binary that differs from itself across rounds is also a mismatch |
| Cut `output_hex` to 32 bytes before comparing | A difference after byte 32 went unseen | Compares the SHA-256 of the full output (`suite`), the post-state digest (`blocks`) or the emitted machine code (`compile --same-code`) |
| Ignored the exit code | A crashed run still produced a number | A failed process fails the whole report and yields no ratio |
| Read the result file without checking who wrote it | A failed replay could report the previous replay's JSON | The output directory must be empty; exit 0 without a result file is a failure |

No binary runs without a build receipt: source revision, tree digest, binary SHA-256, optimize mode, target, compiler version and build command. A receipt needs proof of the revision, which is a clean `jj` checkout or a tree digest computed where the revision is checked out. The tree digest skips native archives, because `zig build` rewrites the vendored `libblst.a` inside the source tree.

### 8.2 Hosts

| Host | Use | Retired instructions |
|---|---|---|
| Apple M3 Max (macOS) | Compile cost of both backends, from benchmarks cross-compiled on `nyc-01` (`zig build bench-jit-build -Dtarget=aarch64-macos`). The x86-64 backend emits the same bytes on any host. | `/usr/bin/time -l` |
| `nyc-01`, EPYC 7443P (Linux) | x86-64 run time, x86-64 compile latency, pinned replay | None: no `perf` binary and `perf_event_paranoid = 4` |

x86-64 compile work is therefore reported as retired instructions of the x86-64 backend running on the M3 Max, and x86-64 compile latency as wall time on the EPYC. ARM64 run time and ARM64 replay were not measured in this session: the builds need the Rust crypto archive, the MacBook had 6 GiB of free disk, and the Mac mini was unreachable.

Revisions: the measured trees predate a rebase onto `46f55bf5`, which added a TinyGo benchmark runner and touched no Zig source. The base `8f835ad3` of sections 8.3 to 8.6 is `7edee291` on `main`; C1, C2 and C3 are `750be48b`, `7659932e` and `5dd2cb5d`. The receipts carry the measured ids and tree digests.

### 8.3 Noise floor

x86-64, `nyc-01`, `measure.slice`, 38 JIT workloads, 6 alternating rounds, one binary against itself (`d65aaa9c`): 0 failed processes, 0 mismatches.

| Metric | Geomean of ratios | Worst workload median |
|---|---:|---:|
| Run time | 1.0011 | +2.9% (`fibonacci`) |
| Compile time (one compile per process) | 0.9969 | −6.8% (`loop_keccak_unique`, a 6 µs compile) |

The Phase 0 gate (A/A drift under 0.5% at the geomean) holds. A claim about one workload needs more than 3% run time, or the fixed-count compile loop, whose medians repeat within 1%.

Replay, `nyc-01`, 100 blocks (26,498,000 to 26,498,099), one thread, `--jit`, pinned, one binary against itself (`8f835ad3`), 6 rounds, `29,560/29,560` and an identical post-state digest in all 12 runs:

| Pairing | Cold | Realistic Warm | Warm median |
|---|---:|---:|---:|
| bench-pinned picks a core per process | 0.910 | 0.898 | 0.928 |
| Both runs of a pair on one core of cores 0 to 5 | 0.997 | 0.989 | 1.001 |

The first row is a defect the A/A exposed. The quiet set on `nyc-01` is cores 0 to 7, but cores 6 and 7 share their L3 with lane cores 8 to 11: the same binary took 1,330 ms there and 1,205 ms on cores 3 and 5. `jit-ab.py blocks --pinned` now takes `--pin-cores 0-5`, pins both runs of a pair to one core and fails a pair that ran on two. A replay claim needs more than 1.5% at 6 rounds.

`cold_large_contract` (20,425 bytes, 11 live instructions) is excluded from latency claims. Its 25 µs compile takes 24.7 µs or 30.6 µs depending on the binary, at equal retired instructions.

### 8.4 Earlier claims, re-measured

| Claim | Earlier number | Re-measured | Protocol |
|---|---:|---:|---|
| F0: ARM64 skips the entry-constant pass, compile time | 0.714 | 0.717 latency, 0.825 instructions | M3 Max, 38 contracts × 4 rounds × 500 compiles, identical machine code on all 38 |
| `codegen.Reserve`, instructions per compile: Seaport, SnailTracer, Uniswap V3, BurntPix, WETH | 0.974, 0.987, 0.997, 0.997, 1.000 | 0.974, 0.988, 0.997, 0.997, 1.000 | Same; geomean over 38: 0.997 instructions, 0.994 latency |
| F0 and `Reserve` leave x86-64 alone | not measured | run 0.998, compile 0.997 | `nyc-01` suite, `d65aaa9c` against `68bbe1dd`, 6 rounds, 0 mismatches |
| F0 run time 0.999 (ARM64) | 0.999 | not re-measured | Needs an ARM64 host with disk for the full build |
| F1 table (ARM64 inline storage) | discarded | not re-measured | The F1 code never landed |

The F0 benchmarks are `bench-jit` backported onto `d65aaa9c` and `b2c524e7`; the two-file patch changes no compiler source.

### 8.5 Compile-time experiments

Gate for each: `jit-ab.py compile --same-code` passes on all 38 contracts for both backends (the emitted machine code is byte-identical), and no contract's compile gets slower outside the noise floor. Each row is measured against the row above it, M3 Max, 4 rounds × 500 compiles.

| # | Change | x86-64 backend latency | x86-64 backend instructions | ARM64 backend latency | ARM64 backend instructions | Verdict |
|---|---|---:|---:|---:|---:|---|
| C1 | `ConstAbsStack` is a ring: PUSH and POP write one slot instead of shifting 816 bytes | 0.848 | 0.946 | 0.992 | 1.001 | Keep |
| C2 | `x86_64_codegen.Reserve`: the x86-64 buffers were reserved at 35% to 59% of need | 0.987 (Seaport 0.935) | 0.987 (Seaport 0.958) | 0.999 | 1.000 | Keep |
| C3 | `resolveJumps` builds the JUMPDEST bitmap once, not twice | 0.982 | 0.994 | 0.978 | 0.989 | Keep |
| C4 | Frame-free appends for the fixup, label and stack-model lists | 0.998 | 0.972 | 0.986 | 0.950 | Discard: `factorial` 1.036 on x86-64, `snailtracer` minimum 1.029 on ARM64, every round. Entry 9 of `docs/research/failed-experiments.md` |

C4 removed 5% of the retired instructions of an ARM64 compile and 1.4% of its latency: the instructions were register saves that a wide core runs beside the real work. Latency decides; instruction counts cross-check it.

Native x86-64 confirmation (`nyc-01`, `measure.slice`, 38 contracts, 6 rounds, identical machine code on all 38):

| Measure | A/A (`8f835ad3` twice) | C1 against `8f835ad3` | C1 to C3 against `8f835ad3` |
|---|---:|---:|---:|
| Fixed-count compile loop, 300 compiles, median latency | 0.999 | 0.877 | 0.847 |
| One compile per process (`guillotine-compare`, `compile_ns`) | 0.997 | 0.897 | 0.866 |
| Suite run time | 1.001 | 1.000 | 0.999 |

Where an x86-64 Seaport compile goes after C1 and C2 (inner passes kept out of line for the profile):

```
x86-64 code generation        ████████████████████████████████████  61%
analysis main pass            ██████                                11%
JUMPDEST bitmap (twice)       ████                                   7%   C3 halves this
entry-constant pass           ████                                   7%   E1 tried turning it off (8.6)
PUSH immediates               ██                                     3%
other analysis                ██████                                11%
```

Open compile-time items, by measured share: the JUMPDEST bitmap walk is a serial dependency chain over every instruction (3.5% after C3); the entry-constant pass still copies a 32-byte value per PUSH.

### 8.6 x86-64 run-time experiments

Both open x86-64 questions of section 5.1 now have a measurement. Host `nyc-01`, base `8f835ad3`. Suite: 38 workloads, 6 alternating rounds, `measure.slice`. Replay: 100 blocks, 12 rounds, both runs of a pair pinned to one core of cores 0 to 5, `29,560/29,560` and one post-state digest across all 24 runs.

**E1: x86-64 without the block-entry constant pass** (`compiler.zig` passes `entry_consts = false`, as ARM64 has since F0). Discarded.

| Measure | Ratio (without / with) |
|---|---:|
| Suite run time, geomean of 38 workloads | 1.001 |
| Suite compile time, geomean | 0.734 |
| Compile latency on top of C1 to C3 (M3 Max, x86-64 backend) | 0.874 |
| Replay Cold | 0.987 (10 of 12 rounds faster) |
| Replay Realistic Warm | 0.982 (10 of 12 rounds faster) |
| Replay warm median | 0.991 |
| `loop_stack_consts` run time (not in the suite) | **2.262** |

The pass changes the emitted code of 4 of the 38 contracts and 0.10% of the emitted bytes. Run time of those four without it: `balancer_vault` 1.012, `bswap64` 1.010, `bswap64_opt` 0.985, `counter` 1.000. The gate was suite geomean at most 1.005, no workload with different code more than 3% slower, replay no slower. The suite and the replay pass it; the replay ratios sit at the edge of the A/A floor (0.989 to 0.997 for one binary), so they show no harm, not a gain.

The suite has no loop that keeps constants on the stack across its header. `loop_stack_consts` is one: 65,535 rounds of `acc = ((acc >> shift) & mask) + 3` with `mask = 2^64 - 1` and `shift = 16` pushed before the loop. With the pass the x86-64 backend emits 706 bytes for the two-round form of this loop (the `edge_and_opt_test.zig` case) and 1,063 bytes without it. Run time over 8 rounds, identical gas (3,297,967) and output in all 16 runs: 129.1 µs with the pass, 291.2 µs without. E1 fails its gate on that workload and did not land. C1 therefore keeps its value on x86-64.

Two consequences. F0 measured "ARM64 consumes the table: no gain" on the same 38 workloads, so that result does not cover this loop shape; it is unmeasured on ARM64. And the pass now costs 12.6% of an x86-64 backend compile (M3 Max, after C1 to C3) to protect a code shape the suite never times. The next candidates are a suite workload for the shape and a cheaper pass, not removal.

**E2: x86-64 without inline warm storage** (`evm_bridge.zig` reports `inline_storage_supported = false`).

| Measure | Ratio (without / with) |
|---|---:|
| Suite run time, geomean | 1.045 |
| `loop_storage` | 2.18 |
| `loop_transient_storage` | 3.74 |
| `uniswap_v3_pool` | 0.936 |
| Replay Cold | 0.993 (10 of 12 rounds faster) |
| Replay Realistic Warm | 0.992 (10 of 12 rounds faster) |
| Replay warm median | 0.990 |

Section 5.1 said to remove the x86-64 inline storage path if it loses the replay. It does not lose by a measurable margin: the replay runs 0.7% to 1.0% faster without it, inside the A/A floor, and the suite runs 4.5% slower without it. The path stays. The direction agrees with the ARM64 F1 result: on mainnet blocks an inline probe in front of the host trampoline buys nothing, and the suite gain comes from two storage loops.

### 8.7 ARM64 reads block-entry constants (2026-12-18)

Section 8.6 left `loop_stack_consts` unmeasured on ARM64. Host Apple M3 Max, base `db49fa78`, candidate `cdf9d934` (`compiler.zig` passes `entry_consts = true` for ARM64; `VStack.applyEntryConsts` turns proven entry slots into constants). `scripts/jit-ab.py`, receipts on every binary, identical gas, output and post-state digest in every paired run.

| Measure | Ratio (with / without) |
|---|---:|
| `loop_stack_consts` run time, 8 rounds | **0.483** (168.7 µs to 81.4 µs) |
| Suite run time, geomean of the other 38 workloads | 1.000 (largest moves: `succinct_staking` 0.986, three workloads at 1.007) |
| Suite compile time, geomean of 39 | 1.218 |
| Replay Cold, 100 blocks, 8 rounds | 1.006 (3 of 8 rounds faster) |
| Replay Realistic Warm | 1.010 (3 of 8) |
| Replay warm median | 0.992 (5 of 8) |
| One binary against itself (A/A), 8 rounds | 0.991, 0.989, 0.993 |

The two-round form of the loop compiles to 640 bytes of AArch64 code with the table and 840 without it (`edge_and_opt_test.zig` asserts at most 740). The gate was the one E1 used: no workload with different code more than 3% slower, replay inside the A/A floor. ARM64 without the pass fails it on `loop_stack_consts` by a factor of 2.07, so the pass is on for both ISAs and F0's "skip" is reverted. The cost is the F0 compile gain: 21.8% of an ARM64 compile, which the replay does not resolve from noise.

Two items stay open. The suite still has no workload for the shape, so nothing guards this result. And the pass copies a 32-byte value per `PUSH`; a cheaper form would return the compile time on both ISAs.

The same session measured two more ARM64 ports of x86-64 changes and discarded both: a `PRFM` of the jump table entry of a pushed return address, and call-surviving constants with a `2^64 + 1` multiply (entries 11 and 12 of `docs/research/failed-experiments.md`). It did not rebuild ARM64 inline storage: entry 8 measured it slower on the replay, and the storage trampolines have not changed since.

