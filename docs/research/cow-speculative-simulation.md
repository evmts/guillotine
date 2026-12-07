# RFC: Speculative Parallel Simulation, Shared JIT Code, and Copy-on-Write State Forking

> **Status: RESEARCH ONLY. Blocked by @fucory.**
> Tracks [issue #881](https://github.com/evmts/guillotine/issues/881). This document changes no runtime code. Nothing in `src/evm.zig`, `src/jit/`, `src/storage/`, `src/block/` or `src/evm_c_api.zig` may change for this workstream until @fucory lifts the block. Section 8 lists the unblock criteria.

| Field | Value |
| --- | --- |
| Date | 2026-12-06 |
| Source revision | `53dcb8f5` (`main`) |
| Scope | Design, benchmark specification, proof plan |
| Not in scope | Any production implementation, any ABI change |

Every `file:line` citation refers to the source revision above.

## 1. Summary

**Position.** Copy-on-write state forking is the feature worth building. A shared JIT cache is a memory optimization that comes second. A shared dispatch cache comes last and may never pay for itself.

**Why.** Raw EVM speed already fits the budget: 10,000 mainnet-mean simulations cost 0.34 CPU-seconds on one EPYC 7443P core (section 6). What blocks a host today is state: one handle serializes every call behind a mutex, and N handles need N full copies of the state. Compile cost is not the blocker. The repository's own post-mortem measured the cold-compile slice of Tier 2 at about 0.2% of replay time ([failed-experiments.md](./failed-experiments.md), entry 1).

**Falsifiable claims.** Each claim names the benchmark in section 7 that can refute it.

| # | Claim | Refuted when |
| --- | --- | --- |
| C1 | A fork of a frozen snapshot costs at most 1 µs, independent of state size. | B2 measures more than 1 µs at 2M slots. |
| C2 | A read through one overlay layer costs at most 5% more than a flat `Database` read on the 1,000-block replay. | B2 measures more than 5%. |
| C3 | 16 workers over one snapshot reach parallel efficiency of at least 0.8. | B3 measures less than 0.8. |
| C4 | Sharing compiled code changes steady-state latency by less than 2%. Its value is memory and cold start. | B4 measures a steady-state gain above 2%. |
| C5 | `owned` (unshared) builds keep byte-identical hot functions and no replay regression. | B5 reports any diff or a `DISCARD` verdict. |

**Missing evidence.** The issue names no integrator, no hardware, no deadline and no measurement of the current workaround. Section 6.5 names what is missing and section 8 makes it the first unblock criterion.

## 2. Vocabulary

| Term | Meaning |
| --- | --- |
| Simulation | One ordered list of transactions run against a state it cannot change. |
| Batch | N independent simulations against the same state. |
| `FrozenState` | An immutable, reference-counted state that any thread may read. |
| Overlay | The writes of one branch, kept outside its parent. |
| Fork | An overlay plus a pointer to its frozen parent. |
| Delta layer | A frozen overlay: the writes of one fork, now immutable, with a frozen parent. |
| Epoch | A global counter that tells a reclaimer when no reader can hold an old pointer. |
| Install lock | The single mutex that serializes every write to shared compiled code. |
| Owned mode | Today's behaviour: each `Evm` owns its caches. The default. |
| Shared mode | Opt-in: an `Evm` reads compiled code from a cache other threads also read. |

## 3. Current architecture and its bottlenecks

### 3.1 Each `Evm` owns its compiled code

```
Evm (one thread)
 └─ jit_bridge: JitBridge                      src/evm.zig:597
     └─ cache: ?JitCache                       src/jit/evm_bridge.zig:142
         ├─ tags, slots, entries, links        src/jit/jit_cache.zig:255-263
         ├─ hot_sets (admission counters)      src/jit/jit_cache.zig:265
         ├─ templates: ?TemplateStore          src/jit/jit_cache.zig:267
         ├─ recent[64] (direct-mapped front)   src/jit/jit_cache.zig:280
         ├─ exec_pool: ExecPool                src/jit/jit_cache.zig:285
         ├─ async_pool: ?*AsyncCompiler        src/jit/jit_cache.zig:287
         └─ tier3: ?*llvm.Service              src/jit/jit_cache.zig:315
```

The bridge creates the cache lazily, by value, inside the `Evm` (`ensureCache`, `src/jit/evm_bridge.zig:1973-1986`). The cache creates its own `ExecPool` (`src/jit/jit_cache.zig:417`) and destroys it in `deinit` (`src/jit/jit_cache.zig:467`). The C ABI does the same per handle (`setJitThreshold`, `src/evm_c_api.zig:879-889`). The Tier 3 README states the consequence: "Each cache has its own service. Block-STM worker `Evm`s do not share compiled code." (`src/jit/tier3/README.md:150`).

Passing one `*JitCache` to two threads is unsound. Seven mechanisms assume a single thread:

| # | Single-thread assumption | Where |
| --- | --- | --- |
| 1 | Every lookup writes shared state, including hits: the decay counter, the LRU list, the `recent` slot and `entry.hits`. | `src/jit/jit_cache.zig:769-775`, `:578-591`, `:1035-1039` |
| 2 | `pin` and `unpin` are plain `u32` increments. Eviction trusts `pins == 0`. | `src/jit/jit_cache.zig:914-925`, `:822-825` |
| 3 | Deleting from the index moves later slots backward. A concurrent probe can miss a live entry or read a half-moved pair. | `src/jit/jit_cache.zig:546-562` |
| 4 | `ExecSlab.used` and `ExecSlab.live` are plain `usize`. `release` destroys the slab when `live` reaches zero. | `src/jit/jit_mem.zig:82-83`, `:121-124` |
| 5 | Template widening replaces `entry.program` in place when `pins == 0`. | `src/jit/jit_cache.zig:1559-1565`, `:1598-1599` |
| 6 | Tier 3 installation is an unsynchronized store to `entry.program.entry`. | `src/jit/jit_cache.zig:1952-1957` |
| 7 | Background compile results return to "the owning execution thread", which installs them. | `src/jit/async_compiler.zig:5-7`, `src/jit/jit_cache.zig:1136-1148` |

The Tier 3 README confirms the rule: "Only the thread that owns the cache touches a cache entry." (`src/jit/tier3/README.md:98`).

Two properties already favour sharing and the design in section 4 depends on them:

- **Compiled code holds no `Evm` pointer.** Both native tiers enter through `fn (ctx: *JitContext) callconv(.c) u32` and reach every helper through `ctx.helpers` (`src/jit/tier3/README.md:35`). A program compiled on one thread runs on any thread.
- **Slab slots are never reused.** `ExecPool.create` only bumps `slab.used` (`src/jit/jit_mem.zig:235-240`). An address inside a slab holds at most one program for the life of the mapping.

### 3.2 Block-STM workers through the C ABI run no JIT and keep no caches

The stronger finding is that the C ABI parallel path does not reach Tier 2 at all:

- `WorkerEvm` is `evm.Evm(.{ .DatabaseType = SpeculativeDb, .track_state_dump = false })` (`src/evm_c_api_block.zig:31-33`). `enable_jit` defaults to `false` (`src/evm_config.zig:268`).
- The export documents it: "Workers run the default interpreter tiers whatever the handle's options are" (`src/evm_c_api.zig:2027-2028`).
- Each worker builds a fresh `WorkerEvm` per block (`initWorker`, `src/evm_c_api_block.zig:226-234`) and the scheduler destroys it when the block ends (`src/block/scheduler.zig:239-240`). Its `DispatchCache` dies with it, so every block starts cold on every worker.

The benchmark runner already keeps workers alive across blocks (`bench/blocks/main.zig:1447-1456`). The C ABI does not. This is prerequisite P0 in section 8: keep worker `Evm`s alive before measuring anything that shares caches.

### 3.3 Each `Evm` owns its dispatch cache

`dispatch_cache: DispatchCache` is a by-value field (`src/evm.zig:549-550`), initialized in place (`src/evm.zig:711`) and destroyed with the `Evm` (`src/evm.zig:1095`). Limits: 256 entries and 32 MiB by default (`src/evm_config.zig:150`, `:154`).

Sharing it is harder than sharing JIT code because a cached entry changes while frames run it:

- `Entry.blocks` is the Tier 1 schedule "built block by block ... It grows while frames run it" (`src/evm.zig:4422-4424`).
- `JumpDests.contains` takes `*JumpDests` and scans lazily (`src/frame/baseline_interpreter.zig:163`).
- `Entry.pins`, `referenced`, `tier0_calls` and `spared_by` are plain fields written on every acquire, hit and release (`src/evm.zig:4425-4441`, `:4706-4712`, `:4809-4826`).

One precedent exists. `borrow_dispatch_cache` (`src/evm_config.zig:152`) turns `borrowed_dispatch` into `?*DispatchCache`, or `void` when off (`src/evm.zig:551`, `:4307-4310`). EVMC uses it to lend one cache across messages, guarded by `tryLock`; a contending execution falls back to its own cache (`src/evmc_c_api.zig:255-259`). That is mutual exclusion, not sharing: two workers never use the lent cache at the same time.

### 3.4 Each C ABI handle owns an isolated `Database`

The file header states the model: "Every `guillotine_evm_create*` call allocates a fresh `Database` and EVM inside a tagged `HandleBox`. Nothing is pooled, so no state crosses handles." (`src/evm_c_api.zig:5-6`). `createBox` allocates the `Database` (`src/evm_c_api.zig:529-532`).

Two consequences:

1. **One handle is one core.** `acquireHandle` takes `box.use` (`src/evm_c_api.zig:457-478`): "Calls on one handle run one at a time (an EVM is single-threaded)" (`src/evm_c_api.zig:22-23`). `guillotine_simulate` (`src/evm_c_api.zig:1733-1735`) runs on an ephemeral view (`src/evm_c_api.zig:1649-1652`), and that view is a set of fields inside the one `Database` (`overlay_active`, `overlay_accounts`, `overlay_storage`, `overlay_code`: `src/storage/database.zig:163-182`). One `Database` holds one overlay, so one thread.
2. **N cores need N state copies.** No export clones or shares state. A host that wants 16 parallel simulators creates 16 handles and replays every `guillotine_set_balance`, `_set_code` and `_set_storage` call 16 times, then applies each new block's state diff 16 times. `SlotStore.clone` exists but is a deep copy: "The copy shares nothing with `self`." (`src/storage/slot_store.zig:315-355`).

### 3.5 What the code already proves about a read-only parent

The design in section 5 is a generalization of two things that exist:

- **A two-layer read path.** `find_account` reads the overlay, then the base (`src/storage/database.zig:1016-1024`). `read_storage_entry_hashed` does the same and marks a base cell `writable = false` under an overlay (`src/storage/database.zig:1182-1196`). Tombstones exist: a null overlay account is a deletion (`src/storage/database.zig:172-173`), a zero overlay slot hides a non-zero base slot (`src/storage/database.zig:179-180`), and `clear_account_storage` writes zeros over each base slot of the account (`src/storage/database.zig:1303-1318`).
- **Concurrent readers of one base.** `SpeculativeDb` holds `base: *const Database` (`src/block/speculative_db.zig:33`) and N worker threads read it at once through a const-only surface: `base.find_account` (`:171-173`), `base.storage.getHashed` (`:298-308`), `base.code_storage` and `base.overlay_code` (`:326-332`), and `base.delegation_targets` (`:241-242`).

What is missing is ownership. The base and its single overlay live in one struct, the base has no reference count, and nothing stops the handle's owner from writing the base while workers read it except the blocking call that runs them.

Not every `Database` read is safe to share. `rememberCode` writes `hot_code` on a read path (`src/storage/database.zig:376-380`), and `transient_cache`, `storage_epoch` and `snapshot_epoch` are written by readers and view switches (`src/storage/database.zig:141-155`). A `FrozenState` must expose only the const surface `SpeculativeDb` uses.

### 3.6 Footprint of N concurrent simulation workers today

Per worker, with the JIT enabled and persistent `Evm`s:

| Item | Size per worker | Source |
| --- | ---: | --- |
| Full state copy | all of `S` | section 3.4 |
| Worker thread stack (reserved) | 32 MiB | `src/block/worker_pool.zig:16` |
| `DispatchCache` ceiling | 32 MiB | `src/evm_config.zig:154` |
| JIT index, 4,096 slots × 12 B | 48 KiB | `src/jit/jit_cache.zig:355-360`, capacity 2,048 at `src/jit/tier_policy.zig:109` |
| JIT hotness directory, 8,192 sets × 64 B | 512 KiB | `src/jit/jit_cache.zig:230-246`, `:439-444` |
| Native code | 2 MiB slabs; admission estimates 16 B per bytecode byte, 4 KiB floor | `src/jit/jit_mem.zig:56`, `src/jit/jit_cache.zig:1108-1110` |
| Background compile threads | up to 8 × 4 MiB stack | `src/jit/async_compiler.zig:55`, `:59` |
| Tier 3 service (LLVM builds only) | one LLJIT engine per worker thread | `src/jit/tier3/README.md:98`, `:150` |
| Keccak cache (thread-local) | 16 MiB demand-paged | `src/instructions/keccak_cache.zig:37` |

State size for an assumed DeFi working set of 2,000,000 slots, 200,000 accounts and 10,000 contracts of 8 KiB:

```
slots     2,000,000 x 96 B entry            = 183 MiB   slot_store.zig:5-6 (32,768 entries = 3.0 MiB)
index     4,194,304 buckets x 4 B           =  16 MiB   slot_store.zig:9-10
accounts  200,000 x (20 + 144) B / 0.8 load =  39 MiB   database_interface_account.zig:35 (upper bound)
code      10,000 x 8 KiB                    =  78 MiB
                                              -------
S                                           = 316 MiB
```

Native code for the 769 hot contracts of the 1,000-block replay (`src/jit/tier3/README.md:142`), at the admission estimator's 16 B per byte and the assumed 8 KiB mean, is at most 96 MiB per cache. The estimator is an upper bound; the measured number is `total_code_bytes` (`src/jit/jit_cache.zig:295`) and benchmark B4 records it.

```
Resident memory, W workers, today vs proposed (working set above)

  W    today: W x (S + native)      proposed: S + native + W x overlay(1 MiB)
  1      0.40 GiB                     0.40 GiB
  4      1.61 GiB                     0.41 GiB
  8      3.22 GiB                     0.41 GiB
 16      6.44 GiB                     0.42 GiB      15x less
 24      9.66 GiB                     0.43 GiB      22x less
```

The working set, the mean code size and the 1 MiB overlay are assumptions. B1 replaces them with measurements.

## 4. Proposed shared code cache

### 4.1 Shape

```
                    SharedJitCache (reference-counted, opt-in)
                    ┌───────────────────────────────────────────────┐
  Evm A ──┐         │ table: Atomic(*Table)   insert-only, immutable │
  recent[64] ──────►│   slot: Atomic(?*SharedEntry)                  │
  hot dir (local)   │ SharedEntry (immutable after publish)          │
  Participant A     │   hash, options_bits, code_len, is_template    │
          │         │   program.mem (ExecMemory)                     │
  Evm B ──┤         │   entry_fn: Atomic(EntryFn)   Tier 3 swap      │
  recent[64] ──────►│ install lock ── guards ──► ExecPool, retire    │
  hot dir (local)   │                            lists, admission    │
  Participant B     │ EpochDomain: global epoch + Participant list   │
          │         │ AsyncCompiler (one pool), llvm.Service (one)   │
          └────────►└───────────────────────────────────────────────┘
```

Three rules define the design:

1. **Readers write nothing shared.** A hit loads the table pointer, probes, compares the 32-byte hash and returns the program. Hit counters, recency and decay move to a per-`Evm` view.
2. **One writer at a time.** Every install, eviction, retire and free happens under the install lock.
3. **Memory is freed by epoch, not by reference count.**

### 4.2 Read-mostly lookup table

The current index cannot be read without a lock because deletion moves slots (`src/jit/jit_cache.zig:546-562`). The shared table is different:

- A `Table` is an array of `Atomic(?*SharedEntry)`. A slot goes from empty to an entry once. It never moves.
- Eviction marks the entry `retired` and removes nothing from the table. A reader that finds a retired entry treats it as a miss.
- When retired slots exceed a quarter of the table, the writer builds a new `Table` with the live entries, publishes it with one release store, and retires the old table through the epoch domain.
- A reader does `table.load(.acquire)`, linear probing, a hash compare, a `retired` check. No store, no compare-and-swap.

The per-`Evm` `recent[64]` array (`src/jit/jit_cache.zig:278-280`) stays in front, unchanged in shape. It becomes the thread-local first level: a repeated call resolves without touching the shared table at all. Its slots hold `*SharedEntry`, which the epoch keeps valid.

### 4.3 Reclamation: epochs over reference counts

| Option | Cost on each native frame | Verdict |
| --- | --- | --- |
| Atomic reference count per entry | Two read-modify-write operations on a line every worker shares. | Rejected. |
| Hazard pointers | One store and one full fence per acquisition. | Workable. Kept as the fallback. |
| Epoch-based reclamation | Nothing per frame. Two stores per top-level transaction. | Chosen. |

The arithmetic behind the rejection: the 1,000-block replay runs 7.0 million native frames in 10 s, 1.4 µs per frame (`src/jit/tier3/README.md:142`). Hot DEX routers concentrate those frames on a few entries. Sixteen workers bouncing one cache line pay roughly 50 to 100 ns per transfer, twice per frame: 7% to 14% of every frame, spent on bookkeeping. That number is an estimate from typical cross-core line-transfer latency; B4 measures it before the decision is final.

The protocol:

```
Participant (one per Evm, one cache line)       Writer (holds install lock)
----------------------------------------       ---------------------------
enter:  local = global.load()                   evict(e):
        store local as active                     e.retired.store(true)
        re-read global, retry if changed          retire_list[global].push(e)
  ... lookups, native frames ...                try_advance:
exit:   store inactive                            if every active participant
                                                     has local == global:
                                                       global += 1
                                                       free retire_list[global - 2]
```

- An `Evm` enters at the start of a top-level call and exits when it returns. Per-frame `pin` and `unpin` (`src/jit/evm_bridge.zig:2098`, `:2103-2105`) become no-ops in shared mode.
- Freeing an entry calls `ExecMemory.deinit` (`src/jit/jit_mem.zig:302-316`), which releases its slab slot. All of this runs under the install lock, so `ExecSlab.used` and `ExecSlab.live` stay plain integers and `jit_mem.zig` needs no atomic.

**Stalled reader.** A transaction that never returns pins its epoch. Reclamation stops and retired code accumulates. The byte budget (`max_code_bytes`, `src/jit/jit_cache.zig:90-95`) counts retired bytes, so admission starts refusing new compiles and contracts run in the interpreter. The failure mode is slower execution, never a freed program that still runs.

### 4.4 W^X is preserved without new mappings

| Platform | Today | Under sharing |
| --- | --- | --- |
| macOS AArch64 | One `MAP_JIT` RWX mapping per slab (`src/jit/jit_mem.zig:160-173`). The writer calls `pthread_jit_write_protect_np(0)`, copies, calls `(1)` and invalidates the instruction cache (`:243-246`). | Unchanged. The toggle is per thread, so the installing thread's write window never makes the pages writable for a thread that is executing them. |
| Linux | Two mappings of one `memfd`: RX for execution, RW for the writer (`src/jit/jit_mem.zig:174-213`). `retire` unmaps the RW alias (`:126-133`). No page is writable and executable through one mapping. | Unchanged. Executing threads only ever hold RX addresses. |

Three ordering rules make publication safe:

1. **Seal, then publish.** The writer copies the code, completes the instruction-cache invalidation (`sys_icache_invalidate` at `src/jit/jit_mem.zig:246`, or `clearCache` at `:250`, which ends with a broadcast barrier), and only then stores the entry pointer with release ordering. A reader that loads the pointer with acquire ordering sees finished code.
2. **No address is rewritten.** Slots are bump-allocated and never reused (`src/jit/jit_mem.zig:235-240`). A core can never hold a stale decoded instruction for an address that now holds different code inside a live mapping.
3. **The installer is not running JIT code while its write window is open.** Installation happens inside `lookup`, in host code, exactly as today. Returning to native frames happens after `pthread_jit_write_protect_np(1)`.

The Linux `memfd` descriptor cap (`max_open_slab_fds`, `src/jit/jit_mem.zig:64-67`) is already a process-wide atomic. One shared pool uses fewer descriptors than W private pools.

### 4.5 In-place mutations become publish-and-retire

| Today | Shared mode |
| --- | --- |
| Tier 3 install stores `entry.program.entry` (`src/jit/jit_cache.zig:1952-1957`). | `entry_fn` is `Atomic(EntryFn)`; the install is one release store. The Tier 2 mapping stays alive beside it, as today (`src/jit/jit_cache.zig:345-348`). |
| Template widening destroys and replaces `entry.program` when `pins == 0` (`src/jit/jit_cache.zig:1559-1565`, `:1598-1599`). | The widened program is a new `SharedEntry`. The family record swaps its `Atomic(*SharedEntry)` and the old entry retires through the epoch. The `pins == 0` test disappears. |
| A template alias validates `(entry_idx, entry_gen)` (`src/jit/jit_cache.zig:950-956`). | An alias points at the family record. No generation counter is needed because an entry's address is never reused while a reader can hold it. |

### 4.6 `PUSH32` clone templates

Templates are the easiest part to share. A template program reads each parameterized `PUSH32` immediate from `ctx.code_ptr + pc + 1` at run time (`src/jit/template.zig:22-23`). The clone-specific bytes live in the caller's frame context, not in the machine code. One template program serves every clone on every thread with no per-clone state.

The `TemplateStore` tables (skeleton cache, families, aliases: `src/jit/template.zig:251-260`) hold mutable admission state. In shared mode:

- Skeleton observation and family work counters stay per `Evm` and flush with the hotness deltas (section 4.7).
- Family creation, template compile, alias binding and widening run under the install lock.
- Alias lookup uses the same insert-only table discipline as section 4.2.

### 4.7 Ski-Rental admission

Admission today accumulates work in `HotSlot.hits` per cache (`src/jit/jit_cache.zig:232-242`, `:609-677`) and compiles at a threshold: for the default `.self_gas` policy, `gas_min + gas_per_byte × max(len, compile_floor_bytes)` (`src/jit/jit_cache.zig:80-89`, default policy at `src/jit/tier_policy.zig:64`).

With W private caches, each worker pays the rent up to the threshold and then buys. The system pays W thresholds of interpreted work and W compiles for one contract. For an 8 KiB contract the threshold is `500,000 + 512 × 8,192 = 4.7M gas`; sixteen workers interpret 75M gas that one shared purchase would have run natively.

Shared mode keeps the rule and changes the accounting:

- Each `Evm` keeps its own hotness directory. `recordWork` and `touchHot` stay thread-local and contention-free.
- Each `Evm` flushes deltas to the shared directory at transaction end, with relaxed atomic adds.
- The admission decision reads the shared total. The Ski-Rental bound holds for the system as a whole: total rent paid before buying is one threshold, plus at most W unflushed transactions of work.
- The compile-cost calibration `ticks_per_byte_q8` (`src/jit/jit_cache.zig:306-309`, `:679-698`) updates under the install lock, where compiles already are.
- Aging (`decayAll`, `src/jit/jit_cache.zig:777-792`) runs under the install lock on a shared lookup estimate.
- One `AsyncCompiler` serves all workers. Whichever `Evm` wins `tryLock` on the install lock drains and installs finished results. This keeps the existing rule that an execution thread never waits for a compile worker (`src/jit/async_compiler.zig:9-12`).

One documented property is lost. `.self_gas` promises "The same block promotes the same contracts on every host" (`src/jit/tier_policy.zig:27-31`). With interleaved workers, promotion timing depends on scheduling. Results do not change, because tiers never change results (`src/evm_c_api.zig:26-28`), but timing reproducibility does. Benchmarks that need it use owned mode.

### 4.8 Zero overhead for single-threaded instances

Sharing is a comptime choice, following the `borrow_dispatch_cache` pattern (`src/evm.zig:551`, `:4307-4310`):

```zig
// EvmConfig (proposal)
jit_sharing: enum { owned, shared } = .owned,

// JitBridge (proposal)
shared: if (sharing == .shared) ?*SharedJitCache else void,
```

In `owned` builds the field is `void`, every shared branch is comptime-pruned, and `Cache(NativeBackend)` is today's code. Claim C5 is enforced, not asserted:

- `python3 scripts/arch-profile.py static` reports identical instruction-cache bytes and branch counts for the hot lookup path.
- `zig build verify-ir` passes with unchanged pairs.
- `bash scripts/bench-pinned.sh ab` plus `python3 scripts/ab-perf-gate.py decide` returns `KEEP` on the 1,000-block replay.

### 4.9 `SharedDispatchCache`

Only immutable artifacts are shared:

```
lookup order:  local hints ─► local DispatchCache ─► shared sealed table ─► cold path
publish:       a worker's entry becomes sealed ─► copy ─► insert under dispatch install lock
```

- A **sealed schedule** is a complete, immutable analysis: the full `Analysis` in builds that analyze up front (`src/evm.zig:4420-4421`), or a `BlockSchedule` whose reachable blocks are all published plus a fully scanned `JumpDests` bitmap.
- Unsealed entries stay private, with today's mutation rules.
- The shared table uses the same insert-only table and the same epoch domain as section 4.2.
- A schedule depends on comptime configuration (hardfork, fusion), so the shared cache is a per-`Evm`-type instance, as EVMC's check `cached.fork == fork and cached.fusion == fusion` already requires (`src/evmc_c_api.zig:58-59`).

Priority is low for a measured reason: the JIT lookup runs first and the dispatch cache is consulted only when it misses (`src/evm.zig:5580`, `:5590`). Hot contracts bypass the dispatch cache. Sharing it helps only the cold and warm tail, and section 3.2's P0 fix captures most of that by keeping worker caches alive.

## 5. Proposed copy-on-write state forking

### 5.1 Shape

```
            FrozenState S0  (refs: atomic)            immutable base tables
            accounts | SlotStore | code | delegation_targets
                 ▲                ▲
                 │ parent         │ parent
        ┌────────┴──────┐   ┌─────┴─────────┐
        │ CoWDatabase A │   │ CoWDatabase B │         one thread each
        │ overlay       │   │ overlay       │         SlotStore + account map + code map
        │ UndoLog       │   │ UndoLog       │         nested calls and reverts, as today
        └────────┬──────┘   └───────────────┘
                 │ freeze(A): O(1) move
                 ▼
            FrozenState SA = { parent: S0, delta: A's overlay }   depth 1
                 ▲                ▲
        ┌────────┴──────┐   ┌─────┴─────────┐
        │ CoWDatabase A1│   │ CoWDatabase A2│         depth 2
        └───────────────┘   └───────────────┘
```

- **`FrozenState`** holds either base tables or a delta layer, a parent pointer and an atomic reference count. It exposes exactly the const read surface `SpeculativeDb` already uses on `*const Database` (section 3.5). It has no `hot_code`, no epochs, no caches a reader can write.
- **`CoWDatabase`** implements the `Database` interface (`validate_database_implementation`, `src/storage/database.zig:1922`) so `Evm(.{ .DatabaseType = CoWDatabase })` compiles the same way `SpeculativeDb` does. It owns one overlay built from the existing parts: a `SlotStore`, the account map with tombstones, the code map, the transient store, and an `UndoLog` (`src/storage/undo_log.zig:96-101`) for nested call snapshots.

Nothing new is invented for the overlay. The read rule, the tombstone rule and the account-wide storage wipe are the ones in `src/storage/database.zig:1016-1024`, `:1182-1196` and `:1303-1318`. The change is where the two layers live: the base moves behind a reference count, and each branch gets its own overlay instead of sharing the one inside `Database`.

### 5.2 Operation costs

| Operation | Cost | Mechanism |
| --- | --- | --- |
| `freeze(handle)` | O(1) | Move the handle's base tables into a new `FrozenState`. The handle becomes a `CoWDatabase` over it with an empty overlay. No table is copied. |
| `fork(snapshot)` | O(1) | Set the parent pointer, take one reference, start with an empty overlay. |
| Read | O(depth) probes | Own overlay, then each delta layer, then base. Clean layers are skipped by per-table dirty bits, as `overlay_dirty` does today (`src/storage/database.zig:185-186`). |
| Write | O(1) amortized | Into the own overlay. The hot `SSTORE` overwrite path "never allocates and cannot fail" (`src/storage/slot_store.zig:15-17`). |
| Nested call revert | O(writes undone) | The `UndoLog`, unchanged (`src/storage/database.zig:16-22`). |
| Discard a fork | O(slots written) | `clearRetainingCapacity`, O(1) for a clean store (`src/storage/slot_store.zig:358-360`). |
| Reuse a fork for the next simulation | O(slots written) | Clear and keep capacity. A worker allocates nothing in steady state. |
| Freeze a fork | O(1) | Move the overlay into a delta layer. |

Storage cell pointers stay valid. The warm-slot cache holds `*u256` into the store and trusts `storage_epoch` (`src/storage/database.zig:141-144`). A frozen store never grows, so its entries never move, which is stronger than the mutable guarantee in `src/storage/slot_store.zig:5-7`. A base cell is returned with `writable = false`, as today.

### 5.3 Multi-level branching

```
MEV bundle search                 Solver routing                Security agent
-----------------                 --------------                --------------
S0 (block n state)                S0                            S0 (live fork)
 └ A: run tx1, freeze              ├ route 1 (hop a, hop b)       └ H: apply hypothesis setup, freeze
    ├ A1: tx2 candidate 1          ├ route 2                         ├ H1: exploit attempt 1
    ├ A2: tx2 candidate 2          ├ ...                             ├ H2: exploit attempt 2
    └ A3: freeze                   └ route 10,000                    └ H3: freeze ─ H31, H32 ...
       ├ A31: tx3 candidate 1
       └ A32: tx3 candidate 2
```

A shared prefix runs once. `tx1` executes on fork A, A freezes, and every candidate for `tx2` forks from the result. For a bundle of length L with fan-out k per position, the tree runs `k + k² + ... + k^L` transactions where independent replays run `L × k^L`.

**Depth is bounded at 8.** A freeze that would create depth 9 first flattens the chain of deltas into one layer, at O(total slots written in the chain). Bundles longer than 8 remain possible; they pay one flatten.

### 5.4 Advancing the head across blocks

A simulator follows the chain. Each block, the host applies the state diff to the head and freezes again.

```
block n      block n+1                 block n+2
S0 ◄──────── delta(n+1) ◄───────────── delta(n+2)        chain depth grows by one per block
```

Depth must be bounded, so deltas are merged into the base. Two designs:

| | A. Quiescent in-place merge | B. Left-right double buffer |
| --- | --- | --- |
| Memory | 1 × `S` | 2 × `S` |
| Merge cost per block | O(diff) | O(diff), applied twice |
| Requirement | A moment with no reader of the base | None; readers never wait |
| Reader cost | None | One atomic load to pick a side |

**Recommendation: A.** `guillotine_simulate_batch_parallel` is a blocking call that holds its snapshot reference for its own duration. The gap between batches is a quiescent point: when the base's reference count shows only the head, the merge writes the base in place. A host that overlaps batches across block boundaries keeps a reader alive, so the merge waits and depth grows until the flatten at depth 8 pays O(written slots). B is the documented upgrade if a named integrator needs overlapping batches.

### 5.5 Proposed C ABI extension

These signatures are a proposal for a later ABI revision. They follow the existing conventions: opaque monotonic tokens that are never dereferenced (`src/evm_c_api.zig:7-13`), `struct_size`-versioned option structs (`src/evm_c_api.zig:858-866`), results freed by a matching `guillotine_free_*`, errors through `guillotine_get_last_error`.

```c
typedef struct GuillotineSnapshot GuillotineSnapshot;   /* opaque token */

/* Freeze the handle's current state. O(1). The handle stays usable: later
 * writes land in its own overlay and are invisible to the snapshot.
 * Fails if the handle has an open snapshot or ephemeral view. */
GuillotineSnapshot *guillotine_snapshot_freeze(EvmHandle *handle);

/* Drop one reference. The state is freed when the token, every fork and
 * every running batch have released it. NULL is a no-op. */
void guillotine_snapshot_release(GuillotineSnapshot *snapshot);

/* Create a handle whose state is a private overlay over the snapshot. O(1).
 * Every existing entry point works on it. Freezing it yields a child
 * snapshot (multi-level branching). */
EvmHandle *guillotine_evm_fork_snapshot(const GuillotineSnapshot *snapshot,
                                        const BlockInfoFFI *block_info,
                                        const ExecutionOptionsFFI *options);

typedef struct {
    size_t struct_size;
    const BlockTxFFI *txs;      /* one simulation: transactions in order */
    size_t tx_count;
    uint32_t flags;             /* STOP_ON_REVERT | WANT_LOGS | WANT_STATE_DIFF */
} GuillotineSimRequest;

typedef struct {
    size_t struct_size;
    uint32_t threads;           /* 1 to 256 */
    uint8_t share_jit;          /* 0 = each worker owns its JIT cache */
} GuillotineBatchOptions;

/* Run request_count independent simulations against the snapshot on
 * `threads` workers. Blocks until all finish. Result i belongs to request i.
 * Results are identical for every thread count. The snapshot is not changed. */
GuillotineBatchResult *guillotine_simulate_batch_parallel(
    const GuillotineSnapshot *snapshot,
    const BlockInfoFFI *block_info,
    const GuillotineSimRequest *requests,
    size_t request_count,
    const GuillotineBatchOptions *options);

void guillotine_free_batch_result(GuillotineBatchResult *result);
```

Each result row carries, per transaction, the status, gas used and output, and per simulation the coinbase balance delta. The coinbase delta is the number a searcher ranks bundles by; returning it avoids a second call per candidate.

Semantics that must hold:

- **Determinism.** The same promise `guillotine_execute_block_parallel` makes: results do not depend on `threads` (`src/evm_c_api.zig:2021-2022`).
- **Isolation.** No simulation observes another. A snapshot never changes after `freeze`.
- **Token safety.** Snapshot tokens use the `HandleBox` borrow and retire protocol (`src/evm_c_api.zig:374-381`, `:457-495`), so `release` racing a batch cannot free state in use.
- **Failure.** An allocation failure in one simulation fails that row with an error. It does not abort the batch and never crashes.

## 6. Latency and memory model

### 6.1 Inputs

| Input | Value | Source |
| --- | ---: | --- |
| 1,000 mainnet blocks, transactions | 298,346 | `src/jit/tier3/README.md:129` |
| Replay time, one EPYC 7443P core, cold | 10.07 s | `docs/research/failed-experiments.md:3` |
| Throughput | 3,007 MGas/s (0.333 ns per gas) | `docs/research/failed-experiments.md:3` |
| Mean time per transaction | 10.07 s / 298,346 = 33.8 µs | derived |
| Mean gas per transaction | 3,007 MGas/s × 10.07 s / 298,346 = 101,500 | derived |
| Tier 2 compile | under 1 ms per contract | `src/jit/tier3/README.md:142` |
| Cold-compile share of replay | about 0.2% | `docs/research/failed-experiments.md`, entry 1 |

Assumptions, each replaced by a measurement in section 7:

- Gas per simulation: 150,000 for a one-hop swap and 350,000 for a three-hop route. Time scales with gas at the replay's 0.333 ns per gas.
- Half of each block interval is usable for simulation. The rest is state ingest, selection and submission.
- Parallel efficiency η = 0.8.
- Block intervals are the ones the issue states: Robinhood 100 ms, Base 200 ms, Arc and Tempo 500 ms.

### 6.2 CPU cost of 10,000 simulations

| Workload | Gas | Per simulation | 10,000 simulations |
| --- | ---: | ---: | ---: |
| Mainnet mean | 101,500 | 34 µs | 0.34 CPU-s |
| One-hop swap | 150,000 | 50 µs | 0.50 CPU-s |
| Three-hop route | 350,000 | 116 µs | 1.16 CPU-s |

### 6.3 Today: one handle

One handle runs one simulation at a time (section 3.4).

```
Wall time for 10,000 simulations on one handle vs budget

                     0      100     200     300     400     500 ms
Robinhood budget     |==|                                              50 ms
Base budget          |=====|                                           100 ms
Arc/Tempo budget     |============|                                    250 ms
mainnet mean         |=================|                               340 ms   misses all three
one-hop swap         |=========================|                       500 ms   misses all three
three-hop route      |==========================================>      1,160 ms misses all three
```

The only escape today is W handles with W state copies (section 3.6): 6.4 GiB at W = 16 for the assumed working set, plus W applications of every block's state diff.

### 6.4 Proposed: W workers over one snapshot

Wall time is `CPU / (W × η) + fork overhead`. Fork overhead at the C1 target of 1 µs is 10 ms of CPU for 10,000 forks, 3% of the mainnet-mean batch, and is included.

Workers needed to meet each budget, `W = ceil(CPU / (budget × η))`:

| Workload | Robinhood, 50 ms | Base, 100 ms | Arc/Tempo, 250 ms |
| --- | ---: | ---: | ---: |
| Mainnet mean (0.35 CPU-s) | 9 | 5 | 2 |
| One-hop swap (0.51 CPU-s) | 13 | 7 | 3 |
| Three-hop route (1.17 CPU-s) | 30 | 15 | 6 |

Wall time on one 24-core EPYC 7443P:

| Workload | W = 8 | W = 16 | W = 24 |
| --- | ---: | ---: | ---: |
| Mainnet mean | 55 ms | 27 ms | 18 ms |
| One-hop swap | 80 ms | 40 ms | 27 ms |
| Three-hop route | 183 ms | 91 ms | 61 ms |

Reading the table: one 24-core host meets the Base and Arc/Tempo budgets for every workload and the Robinhood budget for swaps. Three-hop routes on Robinhood need 30 workers, more than one such host. Prefix sharing (section 5.3) is the lever there, not more cores: routes that share a first hop run it once.

Sensitivity to η, mainnet-mean batch at W = 16: η = 1.0 gives 22 ms, η = 0.8 gives 27 ms, η = 0.5 gives 44 ms. The Base budget survives η = 0.5. The Robinhood budget for one-hop swaps does not at W = 16 (64 ms); it needs W = 21. η is the number that matters and nobody has measured it.

### 6.5 What the shared JIT cache is worth

| Effect | Size | Recurs? |
| --- | --- | --- |
| Native code memory | W × native bytes becomes 1 ×. At most 96 MiB × W by the estimator (section 3.6). | Permanent saving. |
| Cold start | W thresholds of interpreted work per contract becomes 1 (section 4.7). | Once per process. |
| Compile CPU | W compiles per contract becomes 1, at under 1 ms each. | Once per process. |
| Tier 3 compile CPU | About 1 s per contract per worker (`src/jit/tier3/README.md:142`). | Once per process, and Tier 3 is off by default. |
| Steady-state latency | None expected (claim C4). | |

Simulation workers are long-lived. A private cache warms once and stays warm for the life of the process, because entries are keyed by code hash and survive across blocks. That is why the shared JIT cache ranks second: it saves memory and startup, not per-block latency. The exception is a host that restarts workers often, and no such host is named.

### 6.6 Commercial reading

**The workaround to beat.** A searcher builds this today in the host: one read-only base database shared across threads and one overlay cache per thread, on top of revm. That is the architecture of section 5, written by the customer. The proposal must beat it on three things a customer can check:

1. **Per-simulation CPU.** The repository reports 2.74× revm on its 45-workload suite (`docs/research/failed-experiments.md:3`). A suite geomean is not a swap-simulation measurement. B6 measures the swap case.
2. **Integration cost.** One call (`guillotine_simulate_batch_parallel`) replaces a thread pool, an overlay database and a result collector in the host.
3. **Multi-level prefix sharing.** Section 5.3. A hand-rolled overlay stack usually stops at one level.

**Evidence that does not exist yet.** No integrator has asked for this with a deadline. No hardware profile is known. No measurement of the workaround exists. Block-time figures come from the issue text, not from a customer's latency budget. The issue lists five buyer types and names none. Interest in the capability is not demand for it.

**Smallest offer.** Phase 1 alone: `freeze`, `fork` and the batch call, interpreter tiers plus a private JIT cache per persistent worker, no shared code cache. It delivers the whole table in section 6.4. If nobody adopts Phase 1, Phases 2 and 3 are unjustified.

## 7. Benchmark specification

All benchmarks live under `bench/` and `test/`. None modifies production code. Timings run pinned on Linux bare metal with `scripts/bench-pinned.sh`; every A/B verdict comes from `python3 scripts/ab-perf-gate.py decide`. Host admission goes through `scripts/factory-host-guard.sh`.

**Workload.** Take the state after block `n` of the 1,000-block bundle as the snapshot. Each simulation is one transaction of blocks `n+1 .. n+k`, run through the `guillotine_simulate` path, which prices every call at zero (`src/evm_c_api.zig:542-545`), until 10,000 simulations are collected. Add a procedural swap-route family from `scripts/bench-gen.py` so the result does not overfit to one block range.

| ID | Measures | Method | Gate |
| --- | --- | --- | --- |
| B1 | Today's baseline | W handles, each loaded with the snapshot through the C ABI. Record load time, RSS, per-block diff time, and 10,000-simulation wall time for W = 1, 4, 8, 16. | None. Establishes the numbers in sections 3.6 and 6.3. |
| B2 | Fork cost and read-through penalty | Prototype overlay built from `SlotStore` in a bench-only module. Fork cost at 2M slots. Replay 1,000 blocks reading through depth 0, 1, 2, 4, 8. | Fork ≤ 1 µs (C1). Depth 1 ≤ 5% (C2). Depth 4 ≤ 15%. |
| B3 | Parallel efficiency | 10,000 simulations, W = 1, 2, 4, 8, 16, 24 over one read-only base, using `SpeculativeDb`-style const reads. Record η, LLC misses and memory bandwidth (`bench/pmu.zig`). | η ≥ 0.8 at W = 16 (C3). |
| B4 | JIT sharing value | Persistent private caches per worker. Record per-worker `total_code_bytes`, share of gas interpreted before promotion, and time to steady state. Then a microbenchmark of a 16-thread atomic reference count on one line versus an epoch read. | Phase 2 proceeds only if native RSS × W ≥ 256 MiB, or cold start exceeds one block interval. Epoch chosen only if the reference-count cost exceeds 2% of frame time. |
| B5 | Owned-mode neutrality | `arch-profile.py static` diff, `verify-ir`, pinned A/B on the 1,000-block replay. | Byte-identical hot functions, `KEEP` (C5). |
| B6 | Versus the workaround | The same 10,000 swap simulations on revm with a shared read-only base and per-thread overlay, same host, same W. | Report only. A ratio below 1.5× removes the per-simulation CPU argument from section 6.6. |

B1, B3 and B6 need no new production code and can run while the workstream is blocked.

## 8. Safety, verification and unblock criteria

### 8.1 Invariants

| ID | Invariant |
| --- | --- |
| I1 | A `FrozenState` is never written after `freeze` returns. |
| I2 | A `FrozenState` is freed only when its reference count is zero. The count covers the token, every fork, every child snapshot and every running batch. |
| I3 | A fork's writes are visible only to that fork and to snapshots frozen from it. |
| I4 | A read through a chain of layers equals a read of the flattened state. |
| I5 | An in-place merge runs only when the base's sole reference is the head. |
| I6 | A reader of shared compiled code performs no store to shared memory on a hit. |
| I7 | Every mutation of the shared table, `ExecPool`, `ExecSlab` and the retire lists holds the install lock. |
| I8 | An entry pointer is published only after its code is copied and the instruction cache is invalidated. |
| I9 | A retired entry is freed only after every participant active at retirement has left its critical section. |
| I10 | An address inside a live executable mapping holds at most one program. |
| I11 | No page is writable and executable through the same mapping for a thread that executes it. |
| I12 | Retired bytes count against `max_code_bytes`. A stalled reader reduces compilation, never safety. |
| I13 | Results are identical for every thread count and for owned and shared mode. |
| I14 | An allocation failure yields an error for one simulation. It never crashes and never corrupts a snapshot. |

### 8.2 Hazards and their prevention

| Hazard | Prevented by |
| --- | --- |
| Use after free of native code that a frame is executing | I9. The frame's `Evm` is inside its epoch for the whole top-level call. |
| ABA on a table slot | Slots never change from one entry to another (section 4.2). Entry addresses are not reused before I9 allows the free. |
| ABA on executable addresses | I10, from bump-only slots (`src/jit/jit_mem.zig:235-240`). |
| Reader sees a half-built entry | I8, and entries are immutable after publication. |
| Torn Tier 3 entry pointer | One atomic store of one machine word (section 4.5). |
| Snapshot freed under a running batch | I2, with the `HandleBox` borrow protocol on the token. |
| Head writes visible to a batch | I1. `freeze` moves the base out of the head. |
| Reader mutates frozen state through a cache | `FrozenState` exposes only the const surface (section 3.5). The type has no `hot_code` and no epoch fields. |
| Stale `*u256` in a warm-slot cache | A frozen store never grows, so cells never move (section 5.2). |

### 8.3 Formal verification plan

New Lean modules must follow `.agents/skills/writing-lean-proofs/SKILL.md`, register in `verify/lean/GuillotineLint/AxiomCheck.lean`, and pass `zig build verify-lean-lint`.

| Target | Theorems | Extends |
| --- | --- | --- |
| `MemoryAudit.lean` | `frozenState_retain_release_safe` (I2). `snapshotToken_temporal_and_aba_safe` (I2). `epoch_reclaim_no_use_after_free` (I9): a pointer loaded inside a critical section is not freed before that section ends. `epoch_stalled_reader_bounds_retired_bytes` (I12). | `stackPool_retain_release_safe` (`MemoryAudit.lean:505`), `handleBox_temporal_and_aba_safe` (`MemoryAudit.lean:336`), `dispatchCache_pinned_never_evicted` (`MemoryAudit.lean:254`) |
| `JitRuntime.lean` | `sharedTable_insert_only_lookup_complete`: a published, unretired entry is found by every probe that starts after publication. `sharedCache_never_frees_reachable` (I9). `tier3_swap_preserves_running_frames`. `template_widen_publish_retire_safe`. | `open_addressed_has_empty_slot` (`JitRuntime.lean:211`), `selectVictim_never_pinned` (`JitRuntime.lean:266`) |
| New `CowState.lean` | `cow_read_eq_flattened` (I4). `fork_isolation` (I3). `freeze_preserves_reads` (I1). `merge_in_place_refines_flatten` (I5). `prefix_sharing_eq_independent_replay`: a tree of forks yields the results of replaying each path from the root. | `ephemeral_view_inherits_parent_transient`, `ephemeral_view_write_preserves_other_keys`, `ephemeral_view_discard_restores_outer` (`BlockSTM.lean:262-277`) |
| SMT | Extend `jit_exec_slab_bump_and_refcount_safety.smt2` with bump monotonicity (I10) and the retired-bytes budget (I12). Pin the new source functions in `model_pins.json`. | `verify/smt/proofs/` |

**What the proofs do not cover.** Lean and SMT verify models of the algorithms. They do not verify the memory orderings of the Zig atomics or the compiled code. Section 8.4 covers that gap with tools, and the gap stays named in `MEMORY.md`.

### 8.4 Dynamic checking plan

| Tool | Purpose | Pass condition |
| --- | --- | --- |
| Loom model (`verify/loom/`, Rust) | Explore every interleaving and weak-memory reordering of the table, the epoch protocol and the snapshot reference count for 2 and 3 threads. | Zero violations of I2, I8, I9. The model mirrors the Zig one function to one function; a review checklist ties each atomic ordering to its model line. |
| ThreadSanitizer | The real Zig code, Linux, under the stress suite. | Zero reports. |
| Eviction-storm stress | 16 threads, `max_code_bytes` near one program, capacity 4, continuous lookup, compile, evict and reclaim. Debug builds remap retired code `PROT_NONE` before freeing, so a use after free faults in the test rather than running stale code. | 10⁹ lookups, zero faults, zero invariant failures. |
| Differential | Every batch result equals the same simulations run one at a time on a plain `Database`, for threads in 1, 2, 4, 8, 16 and for owned and shared mode. This is the pattern at `src/evm_c_api_block.zig:877`. | Exact equality of status, gas, output, logs and coinbase delta (I13). |
| Fork-tree fuzzing | New `fuzz-campaign` targets: random trees of fork, write, freeze, merge and release against a flat reference model. | No divergence, no leak under `std.testing.allocator`. |
| OOM sweeps | `FailingAllocator` over fork, write, freeze, flatten, install and reclaim, in `test/fuzz/memory_oom_audit_fuzz.zig`. | Every failure surfaces as an error (I14). |
| Soak | 24 hours of batches over an advancing head with block diffs. | Flat RSS, zero leaked snapshots, depth never above 8. |

### 8.5 `MEMORY.md` plan

A new ownership-domain row for each of: `FrozenState` and `CoWDatabase`; `SharedJitCache` and `EpochDomain`; `SharedDispatchCache`. New registry scopes, each with `[FV]`, `[FUZZ]`, `[TEST]` and `[ARG]` tags. `MEMORY.md` requires only `[ARG]` for every scope; this RFC requires all four for these scopes because they are concurrent:

```
FrozenState.freeze / retain / release / flatten / mergeInPlace
CoWDatabase.fork / reset / deinit
SharedJitCache.init / deinit / install / retire / reclaim / rebuildTable
EpochDomain.register / unregister / tryAdvance
SharedDispatchCache.publishSealed / retire
guillotine_snapshot_freeze / _release, guillotine_evm_fork_snapshot,
guillotine_simulate_batch_parallel, guillotine_free_batch_result
```

`zig build check-memory-audit` must pass with these scopes before any merge.

### 8.6 Unblock criteria for @fucory

The workstream stays blocked until every criterion in a phase holds. Each is a yes or no.

**P0. Prerequisite, independent of this RFC.** C ABI Block-STM workers keep their `Evm` across blocks (section 3.2). Measure the gain first; it changes every baseline here.

**Phase 1: CoW forking and the batch call.**

- [ ] U1. One named integrator states in writing: simulations per block, chain, hardware, and the measured latency of the workaround they run today.
- [ ] U2. B1 and B6 are run and published.
- [ ] U3. B2 passes C1 and C2.
- [ ] U4. B3 passes C3, or the plan is revised with the measured η.
- [ ] U5. `CowState.lean` proves I1, I3, I4 and I5 with no `sorry`.
- [ ] U6. A decision on the ABI revision number and on the `GuillotineSimRequest` layout.

**Phase 2: `SharedJitCache`.** Requires Phase 1 shipped and used.

- [ ] U7. B4 meets its gate.
- [ ] U8. The Loom model passes for I2, I8 and I9.
- [ ] U9. B5 passes C5.
- [ ] U10. ThreadSanitizer and the eviction-storm stress pass.

**Phase 3: `SharedDispatchCache`.** Requires P0 measured.

- [ ] U11. After P0, cold dispatch analysis still exceeds 2% of batch CPU.

**Kill criteria.** Stop and record the result in `docs/research/failed-experiments.md` if any holds:

- U1 has no answer 30 days after B1 and B6 are published.
- B3 measures η below 0.5 at W = 16 and profiling shows memory bandwidth, not the design, as the cause.
- B6 shows the revm workaround within 1.5× per simulation and no integrator values the single-call API.
- B5 cannot reach byte-identical owned-mode hot functions.

## 9. Open questions

1. Is the shared JIT cache scoped to the process or to an explicit group handle? A process-global cache is simpler; a group handle lets a host isolate tenants.
2. Should `FrozenState` support host-backed reads (`CallbackHostDb`) for lazily loaded state? Lazy loading makes a read a write to a cache, which conflicts with I1 unless the fill path is itself insert-only.
3. Does a fork need a state root? Simulations do not. A block builder that commits the winning fork does, and committing a fork into the head is a merge this RFC does not specify.
4. L2 hosts keep state outside `Database` (Base native precompiles, ArbOS). Each needs its own fork rule before forking is offered on those chains.
5. Should the batch call accept a request tree, so that prefix sharing happens inside one call rather than through explicit `freeze` calls from the host?

## 10. Next action

Run B1 and B6. They need no production change, they are allowed while the workstream is blocked, and their two numbers decide whether anything else in this document is worth building.
