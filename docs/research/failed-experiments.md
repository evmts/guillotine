# Failed Experiments: Moonshots and Discarded Optimizations

Post-mortems from the Secret Moonshot Judge (Claude Fable) on ground-up Zig EVM redesigns that reached a dead end trying to beat Guillotine (`10.07s` Cold / `3,007 MGas/s` 1-core on 1,000 mainnet blocks, `2.74×` vs `revm` on 45-suite).

Entries 1 to 3 are the moonshot post-mortems. Later entries record every optimization that a measured A/B discarded. Read this file before proposing a performance change: search it for the mechanism you plan to try.

**Adding an entry.** `python3 scripts/ab-perf-gate.py decide` appends one when its verdict is `DISCARD`. Every entry has the heading `## N. Title (Who — Status, YYYY-MM-DD)` and the bullets **Location**, **Hypothesis**, **Measured Result**, **Root Cause** and **Lesson Learned**. `python3 scripts/ab-perf-gate.py check-log` enforces that shape.

---

## 1. Cross-Contract Shape-Compiled Basic Blocks (Team Astra — Killed Round 1, 2026-12-05)

- **Location:** `/tmp/moonshot-evms/astra/` (AArch64 prototype, 1,931 lines)
- **Hypothesis:** AOT-compiling the 1,024 most common basic-block opcode sequences ("shapes") into the binary at build time and sharing them across contracts — paired with call-threaded AArch64 loop traces — would beat per-contract JIT by removing compile cost and code footprint.
- **Measured Result:** 13/13 exact gas & output parity, but:
  - Shapes tier ran within **~3%** of Astra's own decoded interpreter.
  - Full tiered mode (shapes + call-threaded AArch64 loop traces) reached **0.598× of Guillotine's *interpreter*** by geomean (4/13 wins; `loop_arithmetic` **17× slower**, `snailtracer` **3.4× slower**).
  - Static frozen-shape coverage was **41.4%** (393/950 sites), and hot compute loops (`fibonacci`, `factorial`, `loop_*`) matched **0 shapes**.
- **Root Cause:**
  1. A shared cross-contract shape cannot specialize on anything contract-specific, so it keeps the stack, `sp`, `gas`, and `pc` in memory and pays a stack check and gas charge per opcode. Block-level sharing removes dispatch only, and dispatch was never the bottleneck.
  2. The trace tier emitted C-ABI `blr helper` call-threading per opcode/shape instead of register-allocated native code with operand elision — strictly weaker than Guillotine's existing Tier 2 JIT.
  3. Ignored Amdahl's Law on mainnet (omitted `CALL`, `CREATE`, precompiles, world state, and x86-64 backend, where >50% of 1,000-block replay time sits).
- **Lesson Learned:** EVM speed comes from eliminating stack traffic and per-opcode checks *inside* a contract (operand elision, block-level gas/stack checks, register allocation) plus state, Keccak, and precompile cost. Cross-contract code sharing is a compile-latency optimization worth at most the cold-compile slice (`~0.2%` on Guillotine Tier 2), so it should only ever be evaluated as a cache for a real JIT's output, never as an execution tier.

---

## 2. SERA: Stack-Erased Register EVM (Team Fable — Killed Round 3, 2026-12-06)

- **Location:** `/tmp/moonshot-evms/fable/` (~7,000 lines of Zig) and `nyc-02:/tmp/moonshot-evms/fable/`; judge evidence in `nyc-02:/tmp/judge-r3/`.
- **Hypothesis:** 62% of executed mainnet opcodes are `PUSH`/`DUP`/`SWAP`/`POP`/`JUMPDEST`, so translating each basic block to a register IR with a symbolic stack, block-level gas/stack checks, and `preserve_none` tail-call handlers would beat Guillotine's tiers with no machine code.
- **Measured Result:** Correct (`298,346/298,346` across 31 replays + two out-of-sample 500-block ranges; `45/45` suite rows exact on gas + output hash) and **1.21–1.25× faster on 1,000-block Cold** (`9,526 ms` vs `11,883 ms` on core 18; `8,371 ms` vs `10,142 ms` on core 9, interleaved A/B), **killed on the 45-suite compute trigger**. No single build cleared both halves of Trigger 3:
  - 08:20 build: `snailtracer` `1.88–1.98×` T0 (below `2×` line), suite geomean `2.25–2.30×` revm (vs Guillotine JIT `2.93×`).
  - 08:46 "final" build: `snailtracer` `2.20–2.27×` T0, but suite geomean dropped to `1.63×` revm (below `2.19×` line) due to a journal-allocation regression adding `3.0–3.5 µs` per fresh state.
- **Root Cause & Portable Attribution:** Stack erasure removed ~30% of dispatches, not 62%, leaving SERA an interpreter-class executor (`0.70×` of Guillotine JIT on `snailtracer`, `0.46–0.78×` of Guillotine's *interpreter* on hot loops). The 1.21–1.25× mainnet replay lead came from **three mechanisms outside the headline thesis** (~1.4–1.75 s of the ~2.1 s cached gap), all cleanly portable into Guillotine without a rewrite:
  1. **Unified epoch-stamped 128-byte slot entry (`~0.75 s`):** `warm_epoch`, `orig_epoch`, and `original` inline in one slot entry; `AccessList.clear` becomes an O(1) epoch increment.
  2. **No JIT-to-host boundary (`~0.65 s`):** Inline in-bounds `MSTORE`/warm `SLOAD` + memoized compiled entry on the code object.
  3. **Return-address shadow for dynamic `JUMP` (`~0.35 s`):** 98% prediction rate across 28.1M dynamic jumps by carrying the resolved target alongside the stack slot at `PUSH`.
- **Lesson Learned:** A new engine that wins on mainnet blocks while losing on compute is winning on state layout and call overhead, and those port surgically into the incumbent. Always require a same-session profile diff against the incumbent and attribute a lead to mechanisms before crediting the headline thesis, and rerun the entire gate on every build.

---

## 3. Mechanism 1 port: epoch-stamped `SlotStore` entry (Fable — Discarded, 2026-12-06)

- **Location:** `fable-slotstore-epoch-discarded.patch` (15 files, +1,699 / -695, against `main` `77d14db9`), `fable-slotstore-epoch-report.md`, `fable-slotstore-epoch-raw.tgz`.
- **Hypothesis:** Putting `warm`, `orig` and `original` in one 128-byte `SlotStore` entry and turning `AccessList.clear` into an epoch increment recovers about 0.75 s of SERA's Cold lead (Round 3, mechanism 1).
- **Measured Result:** Exact (`298,346/298,346` in 37 of 37 replays, 45/45 suite rows gas-exact) and faster, but under the gate. Cold on nyc-02 core 9, interleaved: `10,926 → 10,697 ms` (`-229 ms`, `-2.1%`) with `--jit --jit-threshold 256 --keccak-cache`; `11,763 → 11,555 ms` (`-208 ms`; `-365 ms` in an earlier session) without the JIT. Gate: `≥ 350 ms` and zero suite regression. `usdc_proxy`, `airdrop` and `fiat_token` got 30 to 50 ns slower per fresh-state transaction.
- **Root Cause:** Guillotine already answered a warm SLOAD in one probe (`warm_slots`), and a cold SLOAD costs one memory round trip in both layouts. The port saves only the instructions around that round trip. The 1.19 s Round 3 attributed to state also covers account lookups, snapshots and the undo log, which a slot-entry change does not touch.
- **Sub-results:** SERA's layout as written (entries probed directly, a ghost entry per read of an empty slot) gained `33 ms`: a 3× larger table and table rebuilds. A tag byte per entry plus a side table for ghosts gained the `229 ms`. SERA's slot prefetch at KECCAK256 was null with the JIT and `140 ms` worse without it.
- **Lesson Learned:** An attribution taken from two profiles in different sessions overstated a mechanism by 3×. Split a state-cost bucket into slots, accounts and snapshots in one profile before porting any part of it.

---

## 4. Wave 1 scout shortlist: nine micro-optimizations (Judges A–D — Discarded, 2026-12-05)

- **Location:** `wave1-judge-a.md`, `wave1-judge-b.md`, `wave1-judge-c.md`, `wave1-judge-d.md` and their `.patch` / raw files in the campaign scratch folder. Base `main` `1126ad95`.
- **Hypothesis:** Nine scout-ranked changes each speed up the 1,000-block replay: resident-schedule recovery on a nested address-hint miss (A), a faster selector load and covered `CALLDATACOPY`/`RETURNDATACOPY` (B), a JIT spill-slot index, env field mask and precomputed segment gas (C), and `addBalance`, zero-`SSTORE` and last-slot fast paths (D).
- **Measured Result:** Seven of nine won their microbenchmark (`-10%` to `-51%`), and zero of nine moved the replay above noise in Cold or Realistic Warm, with or without JIT, at `298,346/298,346` parity:
  - A: nested-call micro `-38%` to `-51%`; replay within noise.
  - B: selector load `-17%` (1.6 ns), covered copies `-10%` to `-27%`; replay `+0.05%` to `+0.96%` inside a 7% to 75% run-to-run spread. Computed ceiling: 2.48 M selector loads and 1.42 M copies per pass are about 10 ms of 11,100 ms (`0.09%`).
  - C: ceilings of `0.2%` to `1%` of one phase against a `±3%` noise floor; `bench-jit` runs only the AArch64 backend, so it could not see the x86-64 change at all.
  - D: `addBalance` `-22%`, zero-`SSTORE` `-30%`; computed replay ceiling `0.13%` of a 13.3 s pass. The last-slot cache was `-32% / +22% / +18%` across three access patterns.
- **Root Cause:** The scouts ranked by per-operation speedup and never multiplied by how often the operation runs in a replay pass. Every ceiling was under `1%`, below what the hosts could resolve that day: nyc-02 undid `taskset` within a minute, so runs over 55 s floated across five shared cores.
- **Lesson Learned:** Before building, compute `saving per operation × executions per pass ÷ pass time` from a counter, and drop any candidate whose ceiling is under the measured A/A noise floor. A microbenchmark win is a necessary gate, never a sufficient one.

---

## 5. Tier 1 store-to-load forwarding, stack alignment and 2-way warm slots (Fable — Discarded, 2026-12-06)

- **Location:** `fable-t1-stlf-report.md`, `fable-t1-stlf-A-limb-loads.patch`, `fable-t1-stlf-B1-stack-align.patch`, `fable-t1-stlf-C-warm-slots-2way.patch`. Base `main` `c23a2689`, host nyc-01.
- **Hypothesis:** Panel #4 priced three Tier 1 microarchitecture defects: a store-to-load forwarding stall on spilled stack slots worth `10.9%` of No-JIT, a stack-depth load removable with a 64 KiB-aligned stack, and conflict misses in the direct-mapped warm-slot table.
- **Measured Result:** None wins; nothing was committed. All 32 replay runs kept `298,346/298,346`.
  - Limb loads: the stall does not exist in the handlers named (`POP`, binary ops, `MSTORE`, fused compare-jumps already use four scalar loads). Where a vector load exists (`SHR`, `SAR`, `SHL`, `BYTE`) the upper bound is `0.5%` of a pass, and the fix made warm `SSTORE` `5%` to `7%` slower.
  - 64 KiB stack alignment: the load is removed and the instruction count is unchanged; timing is indistinguishable from base. Pooled stack chunks grow from 525 KiB to 1 MiB.
  - 2-way warm slots: misses fall from 7.41 M to 7.21 M per pass (`1.06%` of lookups); the miss rate stays at `38%` while 1.56 M hits and 7.2 M misses pay a second probe.
  - A packed `u64` epoch tag was rejected unbuilt: a database swap at the same address can cancel the journal's advance and produce a false hit into freed memory.
- **Root Cause:** The panel inferred the stall from source code, and the compiler had already emitted scalar loads. The warm-slot misses are version misses (`journal.clear` bumps the version at every transaction boundary), which associativity cannot fix.
- **Lesson Learned:** Disassemble the handler and count the event with a deterministic counter before pricing a microarchitecture defect. A claimed percentage with no counter behind it is a hypothesis about the compiler, and the compiler usually got there first.

---

## 6. Tier 0 Cold 2-way back-edge table (Fable — Discarded, 2026-12-06)

- **Location:** `fable-specdb-pad33-report.md` (change C), `fable-specdb-pad33-expC-discarded.patch`. Baseline `03687745`, host nyc-01. Source claim: `panel-t0cold-fable.md` rank 5.
- **Hypothesis:** Two loop back-edges that share one of the eight direct-mapped promotion slots reset each other's count, and that thrash "decides 45-suite Cold". Eight sets of two ways fix it.
- **Measured Result:** Exact DynamoRIO instruction counts at `298,346/298,346`: serial replay pass `-0.16%` to `-0.17%`, 45-suite Cold geomean `+0.18%`. No loop fixture changed by more than `0.02%`, and 28 workloads got slower. The three sibling changes from the same panel (SpeculativeDb parity `-1.9%` to `-2.1%` per Block-STM pass, `seen_cold` 8,192 `-0.03%`, 33-byte code pad `-0.57%` on 45-suite Cold) landed as `52052df5987e`.
- **Root Cause:** The collision mechanism is real, and no fixture in the suite exercises it: every loop already promotes. Each back-jump miss now checks two ways, which costs more than the thrash it removes.
- **Lesson Learned:** Confirm that the target suite shows the defect (a counter of the bad event per fixture) before fixing it. When wall-clock noise is 30% between identical runs, exact instruction counts decide; a change that gains `0.17%` on one target and loses `0.18%` on the other is a discard.

---

## 7. AArch64 Tier 2 consumes block-entry constants (Fable — Discarded, 2026-12-07)

- **Location:** `src/jit/vstack.zig` (`applyEntryConsts`) and `src/jit/codegen.zig` (`enterBlock`), not landed. Design: `docs/performance/TWO-TIER-JIT-DESIGN.md` section 5.1.
- **Hypothesis:** `analysis.propagateBlockConstants` already ran on every AArch64 compile and only x86-64 read its table. Turning proven-constant entry slots into `.const_u256` virtual-stack entries on AArch64 would cut a few percent from loops with hoisted masks and shift amounts at zero compile cost. Both panel designs for the two-tier JIT proposed it.
- **Measured Result:** Apple M3 Max, 38 `bench/compare` JIT workloads, 4 ABBA rounds of `guillotine-compare --mode jit`. Run-time geomean ratio **1.0004**, compile-time ratio **1.0019**. No workload moved by more than one 41 ns clock tick. Turning the pass off for AArch64 instead gave compile-time ratio **0.714** (−29%) with run time at 0.999, and that variant landed.
- **Root Cause:** The top three entry slots of a loop header already arrive in registers, and a constant there would be rebuilt with four `mov`s on every back-edge, so only deeper slots qualify. Solidity rarely keeps a path-invariant constant four deep across a block boundary and then reads it in a hot block. The pass itself is expensive: its abstract stack is 17 optional 256-bit words (816 bytes) copied on every `PUSH`, `POP` and block edge.
- **Lesson Learned:** A pass that "already runs" is not free. Ablate it before building on it. Tier 2-Fast admits no whole-function pass without a measured run-time gain; block-entry constants belong to the Opt tier's width pass. The x86-64 gain of this pass has no recorded measurement and needs one on an x86-64 host. Superseded on 2026-12-18: the 38 workloads hold no loop that keeps constants on the stack across its header. On `loop_stack_consts` the AArch64 backend runs 2.07 times faster with the table, and it reads the table again (`docs/performance/TWO-TIER-JIT-DESIGN.md` section 8.7).

---

## 8. AArch64 Tier 2 inline warm storage probes (Fable — Discarded, 2026-12-07)

- **Location:** `src/jit/arm64_storage.zig` (396 lines: `sload`, `sstore`, `tload`, `tstore`) plus two `fast_paths.SlowKind` entries and the `emitHost` dispatch, not landed. Design: `docs/performance/TWO-TIER-JIT-DESIGN.md` section 5.1.
- **Hypothesis:** AArch64 sends every storage opcode to a host trampoline while x86-64 probes `Evm.warm_slots` and `Database.transient_cache` inline. Porting the x86-64 probes would take `loop_storage` from 15.2 µs to at most 6.5 µs and gain about 1% on mainnet replay. Both panel designs ranked it first.
- **Measured Result:** Apple M3 Max. All stateful JIT differential tests passed. 38-workload suite, 4 ABBA rounds: `loop_storage` **15.33 → 10.13 µs**, `loop_transient_storage` **24.98 → 11.92 µs**, `erc20_transfer` −3.7%, suite run-time geomean **0.974**, compile-time geomean **1.052**. 100-block mainnet replay, 8 ABBA process rounds, parity `29,560/29,560` every run: Cold **1.015**, Realistic Warm **1.010**, warm median **1.009** (slower). Gate was `loop_storage` ≤ 6.5 µs, discard above 9 µs, replay no harm.
- **Root Cause:** `loop_storage` makes 128 cold `SLOAD`s per transaction before its 512 warm iterations. A debugger breakpoint count on the candidate shows 128 `sloadMiss` calls and 1 `sstoreDirect` call per transaction, so the warm path did go inline. The cold accesses cost about 39 ns each in `sloadMiss` (access-list hash insert, `populateWarmSlot`) and no code generator change reaches them. On mainnet most storage accesses are first touches or version misses: each pays a 45-instruction probe, then a slow stub that parks 14 registers, then the same trampoline as before, whose own warm path was already fast.
- **Lesson Learned:** Read the workload's access pattern (count host calls per transaction) before sizing a gate from its name. An inline probe in front of a trampoline that already has the fast path pays only when hits dominate, and mainnet storage is miss-dominated. Measure every storage change on the block replay, not on a storage loop. The x86-64 inline storage path has no recorded replay A/B and needs one.

---

## 9. Frame-free appends for the Tier 2 fixup, label and stack-model lists (Fable — Discarded, 2026-12-07)

- **Location:** `src/jit/fast_list.zig` (new, 54 lines) and ten call sites in `src/jit/codegen.zig`, `vstack.zig`, `x86_64_codegen.zig` and `x86_64_lower.zig`, not landed. Design: `docs/performance/TWO-TIER-JIT-DESIGN.md` section 8.5.
- **Hypothesis:** `std.ArrayList(T).append` is one out-of-line function per `T` with the growth path inside it, so every call saves and restores six register pairs before it stores one item. `Codegen.fixup` showed 7% of the samples of an AArch64 Seaport compile (20,625 appends). Keeping the room check and the store inline, with growth in a cold out-of-line call, would cut AArch64 compile latency by about 8% and x86-64 by about 5%.
- **Measured Result:** Apple M3 Max, both backends, 38 contracts, 4 rounds of 500 compiles, `scripts/jit-ab.py compile --same-code`: identical machine code on all 38. Retired instructions per compile **0.950** (AArch64 backend) and **0.972** (x86-64 backend). Compile latency **0.986** and **0.998**. Two contracts got slower in every round: `factorial` on the x86-64 backend **1.036** (range 1.029 to 1.043) and `snailtracer` minimum latency on the AArch64 backend **1.029** (range 1.021 to 1.036). Gate was no contract slower outside the noise floor.
- **Root Cause:** The removed instructions were register save and restore pairs. A wide out-of-order core runs those stores and loads beside the real work, so removing 5% of the instructions removed 1.4% of the time. `fixup` held 7% of the samples, yet removing its frame recovered a fifth of that, so most of those samples were not time the frame added. The two regressions were not isolated; inlining the room check moved the code of ten callers.
- **Lesson Learned:** Retired instructions measure compile work only when the instructions removed sit on the critical path. Size a compile-time change from latency, and treat instruction counts as a cross-check that tells load noise from a real change. A sampling profile attributes a function's prologue to that function even when the prologue is nearly free.

## 10. x86-64 Tier 2 without the block-entry constant pass (Fable — Discarded, 2026-12-07)

- **Location:** `src/jit/compiler.zig` `buildX86_64` (`analyzeWithParams(..., entry_consts = false)`), not landed. Design: `docs/performance/TWO-TIER-JIT-DESIGN.md` section 8.6.
- **Hypothesis:** AArch64 has compiled without `analysis.propagateBlockConstants` since F0 with no run-time loss on the 38 `bench/compare` JIT workloads. The pass cost a quarter of an x86-64 compile, so turning it off for x86-64 too would cut compile time and cost no run time.
- **Measured Result:** `nyc-01` (EPYC 7443P), `scripts/jit-ab.py`, base `8f835ad3` (`7edee291` on `main` after a rebase). Suite, 38 workloads, 6 rounds: run time **1.001**, compile time **0.734**; the pass changed the code of 4 contracts (worst `balancer_vault` 1.012). 100-block replay, 12 same-core rounds, one post-state digest in 24 runs: Cold **0.987**, Realistic Warm **0.982** (one-binary A/A: 0.989 to 0.997). Every declared gate passed. A workload written afterwards, `loop_stack_consts` (65,535 rounds of a shift and mask whose constants are pushed before the loop), ran **2.262** times slower without the pass over 8 rounds (129.1 µs against 291.2 µs, identical gas and output).
- **Root Cause:** The x86-64 backend turns block-entry constants into immediates: the two-round form of the loop compiles to 706 bytes with the pass and 1,063 without. Inside a loop the constants arrive on the stack from the block before the header, and only the block-entry pass proves them constant. None of the 38 suite workloads spends its time in such a loop, and the 100-block replay did not show the loss either.
- **Lesson Learned:** A suite geomean and a block replay cannot clear the removal of an optimization. Before removing one, write the workload it was built for and measure that. The existing tests named the shape ("hoisted loop mask below the register carry"); comparing emitted code size on that test input (706 against 1,063 bytes) took one command and predicted the result. The F0 claim "AArch64 consumes the table: no gain" rests on the same suite and is open for this shape.

## 11. AArch64 Tier 2 prefetch of the jump table entry of a pushed return address (Fable — Discarded, 2026-12-18)

- **Location:** `src/jit/codegen.zig` (`prefetchPushedDest`, `patchDestPrefetches`), `src/jit/arm64_emitter.zig` (`prfmPlaceholder`, `patchPrefetch`) and the `PRFM`/`NOP` decoders in `test/jit/a64_sim.zig`, not landed. The x86-64 form is commit `bb202175`.
- **Hypothesis:** A `PUSH` of a jump destination that the next instruction does not jump to is the return address of an internal call. The `JUMP` that returns there reads that PC's jump table entry much later, with the table out of the cache. One `PRFM PLDL1KEEP` literal at the push would hide the miss on AArch64 as `PREFETCHT0` does on x86-64.
- **Measured Result:** Apple M3 Max, `scripts/jit-ab.py`, base `db49fa78`, receipts and one post-state digest on every run. 100-block replay, 8 process rounds, `29,560/29,560`: Cold **0.997**, Realistic Warm **1.000**, warm median **0.995** (4 of 8 rounds faster), warm minimum **0.988** (7 of 8). One binary against a copy of itself gave 0.991, 0.989, 0.993 and 1.003, a floor of about 1.1%. With the other two changes of that session, 39 workloads over 4 rounds: `snailtracer` **0.999**, `erc20_transfer` **0.989**, `bswap64` **1.000**, run-time geomean 1.000 without the one workload entry constants changed.
- **Root Cause:** No ratio left the A/A floor. The M3 Max has a 128 KiB L1d and a 16 MiB L2 per cluster, and a contract's jump table is a few KiB that a hot contract keeps resident, so there was no miss to hide. The x86-64 gain was measured on an EPYC 7443P with a 32 KiB L1d under a replay that evicts the table between calls.
- **Lesson Learned:** A prefetch is a statement about one cache hierarchy. Port it only with a cache-miss count or a replay gain from the target core. `internal_call_returns_cold` in `bench-micro` runs Tier 1 and cannot time a Tier 2 change.

## 12. AArch64 Tier 2 call-surviving constants and the `x * (2^64 + 1)` shift-add (Fable — Discarded, 2026-12-18)

- **Location:** `src/jit/vstack.zig` (`flushKeepConsts`, `afterCall`), `src/jit/codegen.zig` (`ctxCall`, `emitHost`) and `src/jit/ops.zig` (`pureHelper`, `emitBinary`), not landed. The x86-64 form is commit `62fcca4f` (`saveConstsBelow`, `restoreConsts`, `emitMulAddShl64`).
- **Hypothesis:** A flush before a helper call turns every constant into a memory slot, so a constant that the call does not touch is reloaded afterwards. Keeping it a synced constant would let it fold after the call. Multiplying by `2^64 + 1` as `x + (x << 64)` is three instructions in place of a 4 by 2 limb product. Both would speed up `bswap64` and call-heavy loops.
- **Measured Result:** Apple M3 Max, `scripts/jit-ab.py`, base `db49fa78`. With block-entry constants on in the same binary, 39 workloads over 4 rounds: `bswap64` **1.000**, `bswap64_opt` **1.001**, `loop_staticcall` 1.002, `loop_storage` 1.004, `loop_keccak_unique` 1.000. 100-block replay, 8 rounds: Cold **1.003**, Realistic Warm **1.001**, warm median **1.001**. `loop_stack_consts` ran 81,417 ns with these two changes and 81,438 ns without them.
- **Root Cause:** Neither path changed the run time of any timed workload. The bytecode of `bswap64` and `bswap64_opt` holds no `PUSH9` of `2^64 + 1`, and no timed loop reads a constant from below a helper call; the x86-64 commit measured its gain on `blake2b_huff`, which the suite does not hold, and did not separate these two paths from block-entry constants. How often either path fires on mainnet code was not counted. The shift-add also changes `ops.zig::emitBinary`, which carries an SMT model pin, so it needs a new proof before it can land.
- **Lesson Learned:** Split a multi-part commit before porting it: measure each part on the target ISA and port the parts that move a number. Keeping constants across calls widens the set of stack states (a constant below a memory slot), which exposed that `VStack.push` assumed a memory value is only pushed at its own home slot; that fix landed with block-entry constants.

---

## 13. 24B `BlockSchedule.Bucket` inline metadata, `containsSlow` bitmap early-stop, and Tier 0 `PUSH1/2` `inline_jd` scan (Discarded, 2026-12-18)

- **Location:** `src/frame/block_schedule.zig` (`Bucket.meta`), `src/frame/baseline_interpreter.zig` (`JumpDests.containsSlow` `if (self.isMarked(boundary)) break;`), and `src/frame/tco_tier0.zig` (`isCachedJumpdest` scanning `cold_jumps.inline_jd` inside `opPush1`/`opPush2`/`fastBitmapJump`), not landed.
- **Hypothesis:** Inlining `JumpDestMetadata` into `BlockSchedule.Bucket` (16 B → 24 B) would eliminate a dependent `head[1].jump_dest` cache-line load on every dynamic `JUMP`/`JUMPI`. Checking `isMarked(boundary)` inside `JumpDests.containsSlow`'s backstep loop would synchronize early against previously validated JUMPDESTs. Scanning `cold_jumps.inline_jd[0..len]` inside `TcoTier0.canTakeCachedJump`/`fastBitmapJump` would fuse `PUSH1/2+JUMP/JUMPI` on cold contracts before the bitmap exists.
- **Measured Result:** Apple M3 Max, interleaved 3-round PMU A/B against `601e8c3c` on 100-block mainnet replay (`26498000..26498099`, `29,560/29,560` exact parity) and micro suites:
  - With all three present: 100-block `--jit` regressed **+0.65% med / +0.51% min cycles (0/3 wins)**, no-JIT retired **+0.06% more instructions**, `--validating-tx` retired **+0.02% more instructions**, and `fiat_token` warm median regressed **+8.93%**.
  - After reverting these three while keeping the remaining Wave 3 changes (NEON `umaxv` `coverBackstep`, `mload_grow`/`opMloadGrow`, `opMcopy <= 64B`, `set_absent_storage_hashed_ptr`, `opExtcodesize`/`opExtcodehash`, and the AArch64 `inline_storage_supported` gate): 100-block `--jit` flipped to **-0.29% med cycles / -0.22% instrs (3/3 wins)**, no-JIT flipped to **-0.12% instrs (3/3) / -0.37% cold CPU**, `--validating-tx` flipped to **-0.45% med cycles (3/3) / -0.48% cold CPU**, and `fiat_token` flipped to **-8.20% med_ns / -5.51% cycles (3/3)**.
- **Root Cause:** Growing `Bucket` from 16 B to 24 B broke power-of-two shift indexing (`lsl #4` → `add+lsl`), increased hash table footprint by 50%, and caused 1-in-3 buckets to straddle 64 B cache lines. Checking `isMarked(boundary)` in `containsSlow` added 7 instructions and a bitmap data load on every backstep iteration against mostly-zero cold bitmaps. Scanning `inline_jd` inside `opPush1`/`opPush2` added loop code and branches to the two hottest handlers in Tier 0.
- **Lesson Learned:** Keep open-addressed hot hash buckets power-of-two sized (`16 B`), keep `JumpDests.containsSlow`'s backstep loop pure register/code-byte SIMD without extra memory loads, and keep `TcoTier0`'s `opPush1`/`opPush2` free of cold fallback loops.

---

## 14. Wave 6 Crypto Sub-Ablations (Keccak 128b NEON Store-Forwarding, ModExp `mulAddChunk` asm, P-256 `verifyFast` Default, BN254 `ciosCore` Duplicate Mul, Shared `word32/64` Tail) (Discarded, 2026-12-18)

- **Location:** `lib/voltaire/src/crypto/keccak_fast.zig` (`buildArm64DirectWordAsm` 128b `stp q` and `blr` shared tail on `word32`/`word64`), `lib/voltaire/src/crypto/modexp.zig` (`mulAddChunk` inline AArch64 asm), `lib/voltaire/src/precompiles/p256verify.zig` (switching ARM64 default from AWS-LC `verifyAsm` to `verifyFast`), and `lib/voltaire/src/crypto/bn254/FpMont.zig` (duplicate `a0 * b[k+1]` lookahead in `ciosCorePinnedArm64` and `2*v0 - s01` in `fp2_mont_mul_arm64_asm`), not landed.
- **Hypothesis:** (a) 128-bit NEON `zip1 + rev64 + stp q30, q31` in `buildArm64DirectWordAsm` would beat 64-bit `fmov`/`rev`/`stp x`; (b) rewriting `modexp.zig:mulAddChunk` in inline AArch64 `asm volatile` would beat LLVM's unrolled multiply-accumulate loop; (c) switching ARM64 `p256verify.zig` default from AWS-LC (`verifyAsm`) to `p256_fast.verifyFast` would win; (d) preloading `a0 * b[k+1]` in `ciosCorePinnedArm64` and factoring `2*v0 - s01` in `fp2_mont_mul_arm64_asm` would improve BN254 pairing throughput; (e) sharing a `blr` rounds-1..22 tail for `keccak256Arm64Word32`/`64` would beat inline unrolled `word32`/`word64`.
- **Measured Result:** Apple M3 Max, interleaved PMU A/B benchmarks (`/usr/bin/time -l`, `ab_bench.py`) against the Wave 5 `3adee5e5` baseline (exact `29,560/29,560` parity on every run):
  - (a) 128-bit `stp q` regressed `loop_keccak_unique` relative to 64-bit `fmov`/`rev`/`stp x`, which recovered the full `-2.03%` cycle / `-1.95%` instruction win (`3/3`).
  - (b) `modexp.zig:mulAddChunk` `asm volatile` regressed `precompile_modexp` by `+1.92%` cycles / `+2.65%` instructions.
  - (c) `p256verify` ARM64 `verifyFast` was `+13.81%` slower per call (`med_ns`) than AWS-LC's hand-tuned `ecp_nistz256-armv8` (under `--target-ms`, total process cycles fell `-4.07%` only because fewer iterations ran).
  - (d) BN254 `ciosCore` duplicate `a0 * b[k+1]` and `2*v0 - s01` regressed `precompile_bn254_pairing` by `+1.8%` instructions and `med_ns`; keeping only lookahead `next_m` in `redcStepPinnedArm64` delivered `-2.93%` cycles / `-9.93%` instructions / `-2.76%` `med_ns` (`3/3`).
  - (e) Inline unrolled `keccak256Arm64Word32`/`64` beat sharing the `blr` tail on all three 100-block mainnet replay modes (`-0.45%` vs `-0.19%` no-JIT `5/5`, `-0.24%` vs `-0.03%` `--jit` `5/5`, `-0.15%` vs `-0.03%` `--validating-tx`).
- **Root Cause:** (a) 128-bit SIMD `stp q` immediately followed by 64-bit GPR `ldp` hits Apple Silicon's ~12-cycle store-forwarding stall; (b) `asm volatile` inside a short loop acts as an opaque barrier preventing LLVM cross-chunk scheduling; (c) AWS-LC's `ecp_nistz256-armv8` uses precomputed fixed-base tables and hand-scheduled assembly faster than pure Zig wNAF; (d) duplicating `a0 * b[k+1]` adds redundant multiplies on an ALU-saturated kernel; (e) `word32`/`word64` are the hottest Keccak entry points in mainnet execution and pay `blr`/LR-save overhead on every call when out-of-line.
- **Lesson Learned:** On Apple Silicon M3 Max: always match store and reload widths across SIMD/GPR boundaries; inspect `med_ns` alongside total cycles in `--target-ms` harnesses; avoid `asm volatile` inside short loops LLVM already schedules well; never add redundant arithmetic to hide latency on an ALU-saturated kernel; and keep the hottest Keccak 32B/64B kernels inline while sharing the `blr` tail only for cold/multi-block paths.
