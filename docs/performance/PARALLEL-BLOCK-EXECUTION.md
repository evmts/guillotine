# Optimistic Parallel Block Execution Spec (Block-STM)

> **Status:** Implemented on `main` (`src/block/`, C ABI v4 `guillotine_execute_block_parallel`, `@tevm/guillotine` `executeBlockParallel`, `bench/blocks/main.zig`)
> **Scope:** `src/block/{parallel_executor,worker_pool,scheduler,mv_memory,speculative_db,read_set,publication,settle}.zig`, `src/evm_c_api_block.zig`, `bench/blocks/main.zig`

For consumer API examples in Zig, C, and TypeScript — plus the `c_allocator` vs `smp_allocator` TLB-shootdown rule and measured 100-block mainnet numbers (`557 ms` / `5,333 MGas/s` at 8T on Apple M3 Max, `708 ms` / `4,200 MGas/s` at 8T on Linux x86_64) — see [Parallel block execution (Block-STM)](../src/pages/guides/parallel-execution.mdx).

---

## 1. Motivation & Fair Benchmarking Contract

Single-threaded block execution is fundamentally capped by single-core IPC and serial memory/crypto latency. Real Ethereum blocks average ~300 transactions (`29,560` txs across our pinned 100-block Osaka benchmark), most of which touch **disjoint state** (independent EOA transfers, different ERC-20 holders, different DeFi pools).

**Fairness rule:** Single-threaded and multi-threaded block replay results MUST ALWAYS be reported in **separate tiers** in all benchmarks and documentation. Single-threaded Guillotine competes head-to-head against single-threaded `revm`/`evm2`/`evmone`/`gevm`/`geth`; multi-threaded Block-STM Guillotine demonstrates the multi-core ceiling of the engine.

---

## 2. Algorithm: Deterministic Block-STM (`src/block/parallel_executor.zig`)

We implement a clean, zero-deadlock, **100% consensus-equivalent** Block-STM executor over Guillotine's `Evm(config)` and `Database`:

### 2.1 Pre-Pass: Parallel Signature & Authorization Recovery
Before executing block `B`'s transactions (if `txs.len >= parallel_threshold`, e.g. `16`):
- Partition all EIP-7702 authorizations across worker threads and pre-recover `(authority_address, valid)` in parallel (read-only pure crypto — zero shared state, linear speedup!).

### 2.2 Multi-Version Memory (`MVMemory`)
For a block with `N` transactions indexed `0 .. N-1`:
- **Versioned Accounts & Storage:** Maps `Address` and `(Address, u256)` to a sorted list of `(tx_idx, incarnation, Value)` written by speculative executions, falling back to the committed pre-block `base_db` when no lower `tx_idx` has written the key.
- **ESTIMATE markers:** When a speculative execution of `tx_i` is aborted/invalidated, its previous write locations are marked `ESTIMATE` so later transactions `tx_j (j > i)` reading that key immediately suspend/defer until `tx_i` finishes re-executing — eliminating cascading useless work.
- **Per-Tx `ReadSet` & `WriteSet`:** A lightweight `SpeculativeDb` adapter implementing Guillotine's compile-time `EvmConfig.DatabaseType` interface!
  - Zero virtual dispatch overhead — `Evm(.{ .DatabaseType = SpeculativeDb, ... })` specializes natively!
  - Every `get_account` / `get_storage` / `get_code` records `(key, read_version)` into `tx_i`'s `ReadSet`.
  - Every mutation buffers into `tx_i`'s local write overlay and is published to `MVMemory` under `(tx_i, incarnation)` on execution completion.
  - Ephemeral simulation views (`begin_ephemeral_view`) inherit transient storage and shadow cleared transient slots without leaking writes to the underlying speculative state.

### 2.3 Cooperative Work-Stealing Scheduler
- A fixed pool of `T` worker threads (each owning **one persistent pooled `Evm` instance** with warm `DispatchCache`, `FrameStackPool`, and `FrameMemoryPool`!).
- Shared atomic indices `execution_idx` and `validation_idx`:
  1. Workers prefer executing the lowest-index pending transaction or validating the lowest-index executed transaction.
  2. **Validation (`tx_i`):** Re-reads every key in `tx_i`'s `ReadSet` from `MVMemory` at `< tx_i`. If every read sees the exact same `(writer_tx_idx, writer_incarnation)` (or base DB) as during execution, `tx_i` validates.
  3. **Conflict / Abort:** If any read version changed, mark `tx_i`'s writes as `ESTIMATE`, increment `tx_i`'s incarnation, schedule `tx_i` for re-execution, and reset `validation_idx = min(validation_idx, tx_i + 1)`.
  4. **Coinbase / Fee-Recipient Handling:** Do **not** let every transaction's tip credit to `block.coinbase` cause false conflicts on `coinbase.balance`! Defer coinbase priority-fee accumulation to the deterministic serial commit phase unless a transaction actually **reads** `coinbase`'s balance (`BALANCE(coinbase)` / `SELFBALANCE` when `address == coinbase` / `tx.from == coinbase`), in which case it falls back to exact versioned read! This single optimization avoids 99% of artificial conflicts on Ethereum mainnet blocks!

  5. **Threads and parking:** `--threads T` means `T` executing threads. The thread that dispatches a block runs it as worker 0 and `WorkerPool` owns the other `T - 1`, so the pool never runs `T + 1` threads on `T` cores. An idle worker polls for `WorkerPool.spin_ns` (100 µs, about the cost of one park and wake) before it parks on a futex, and it checks whether the block is complete before it parks, so the last worker to park ends the block. `Stats.work` reports worker time by activity (execute, aborted, publish, validate, idle, wake, join).

### 2.4 Deterministic Serial Commit
Once all `tx_0 .. tx_{N-1}` are validated:
- Apply finalized write sets in strict `0 .. N-1` order to `base_db` (plus accumulated coinbase priority fees, EIP-7002/7251 post-block system calls, and EIP-4895 withdrawals).
- Guarantee **bit-for-bit identical** per-transaction `(status, gas_used, logs)` and final post-state database vs single-threaded sequential replay!

---

## 3. CLI & Verification Contract

- `bench/blocks/main.zig` accepts `--threads <N>` (default `1` = single-threaded; `--threads 0` or `--threads 8` enables Block-STM parallel replay).
- **Mandatory Parity Gate:** Running `zig build bench-blocks -- --threads 8` MUST verify:
  - `29,560 / 29,560` (`100.00%`) exact status + gas match against mainnet receipts, AND
  - Unit/integration tests in `src/block/parallel_executor.zig` comparing final post-state account balances, nonces, code, and storage slots bit-for-bit against single-threaded sequential execution on conflict-heavy synthetic blocks (same-account nonce chains, DEX pool contention, self-destructs, reverts, EIP-7702 delegations, coinbase-balance readers)!
- **Formal Verification & Fuzzing:** `verify/lean/GuillotineVerify/BlockSTM.lean` proves conflict-serializability and deadlock-freedom, `verify/lean/GuillotineVerify/MemoryAudit.lean` and `verify/smt/proofs/mv_memory_reset_checked_stride_and_index.smt2` prove `MVMemory` bounds safety, and `test/fuzz/block_stm_fuzz.zig` fuzzes 1/2/4-thread parity against serial execution.
- **Measured Performance (`e2a19f64`, 100-block mainnet replay, `2.973B` gas, `29,560 / 29,560` bit-exact receipts & post-state):**
  - **Apple M3 Max (`--threads 8`):** **`557.49 ms`** warm (**`5,332.9 MGas/s`**, **`53,023 tx/s`**, cold `597.48 ms`).
  - **Linux x86_64 (`AMD EPYC 7443P`, `--threads 8`):** **`707.91 ms`** warm (**`4,199.8 MGas/s`**, **`41,757 tx/s`**, cold `803.63 ms`).
