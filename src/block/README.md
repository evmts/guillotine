# Block Context

Execution-time block and transaction context for the EVM.

## Overview

This module does not implement blockchain consensus or block validation. It provides the data structures the EVM reads via environment opcodes (e.g., NUMBER, TIMESTAMP, COINBASE, GASLIMIT, CHAINID, PREVRANDAO) and EIPs such as 1559, 4844, and 4788.

## Files

- `block_info.zig` — Compile-time configurable BlockInfo type exposed to the EVM.
- `transaction_context.zig` — Per-transaction context (gas limit, coinbase, chain id, blob fields).
- `../frame/block_info_config.zig` — Configuration types for BlockInfo field types and validation.
- `parallel_executor.zig` — Block-STM entry points: `run`, `runWithPool`, `recover`, `recoverWithPool`.
- `worker_pool.zig` — Persistent workers (the dispatching thread is worker 0) that poll, then park on a futex between jobs, and keep the Block-STM tables.
- `scheduler.zig` — Lock-free scheduler: execution cursor, validation bit set, dependency lists, early abort.
- `mv_memory.zig` — Multi-version memory, the per-transaction `WriteSet`, and the reader index.
- `speculative_db.zig` — Database adapter of one incarnation: read set, write overlay, deferred beneficiary tips.
- `read_set.zig` — Read-set validation by value, quiet-write detection.
- `publication.zig` — Publication of an incarnation and withdrawal of the previous one.
- `settle.zig` — Serial installation of validated incarnations into the base `Database`.

## Parallel execution (Block-STM)

`ParallelExecutor.runWithPool` executes the transactions of one block speculatively on a `WorkerPool` and
installs the result only when every transaction read exactly what serial execution reads. Receipts and
post-state equal serial execution bit for bit; the scheduler changes how fast a block runs, never its result.

```
WorkerPool.init(allocator, io, threads)        once per replay
  for each block:
    recoverWithPool(pool, chain, tuples, out)  EIP-7702 signers, no allocation
    runWithPool(pool, base, coinbase, receipts, ctx)
        seed        park rows whose ctx.hint(i) names a lower row
        dispatch    workers: execute -> publish -> validate, until done
        install     last write per key, in log order, under one snapshot
pool.deinit()
```

- **Pool.** A pool of `N` workers owns `N - 1` threads; the thread that dispatches a block runs it as
  worker 0, so `N` workers never run more than `N` threads and the dispatcher never sleeps through a block.
  It needs a stack as deep as a pool thread's (`WorkerPool.stack_size`). Threads start once. An idle worker
  polls for `WorkerPool.spin_ns` (100 µs by default, about the cost of one park and wake), then parks on a
  futex. A longer window saves wake-ups on dedicated cores; on shared cores a polling worker spends its
  time slice and is preempted when work arrives (a 2 ms window was slower on a loaded host). Before it
  parks, a worker checks whether the block is complete, so the last worker to park ends the block. Rows,
  scratch databases and the multi-version memory keep their capacity across blocks.
- **Accounting.** `Stats.work` reports where the workers spent the block: complete executions, aborted
  executions, publication, validation, idle time (polling and parked), the delay between dispatch and each
  worker's first poll, and the delay between completion and the dispatcher's return. `bench/blocks`
  prints it as the `Workers (...)` line of a `--threads` run.
- **Scheduler.** An atomic cursor hands out executions in index order. A publication sets a validation bit
  for itself and for every higher row that read one of its keys; the reader index in `MVMemory` finds those
  rows without scanning. The block is done when the cursor passed the end, no bit is set and no task is in flight.
- **Validation by value.** A read stays valid when the value now visible equals the value read, even after
  the writer published again. Slot reads below a storage wipe and the beneficiary account compare by version.
- **Quiet writes.** A write that stores the value its transaction read (a reentrancy lock, for example) is
  installed but not published, so it invalidates no reader.
- **Estimates.** An aborted incarnation leaves estimates. An execution that reads one parks on the writer;
  a validation that reads one waits for the writer's next publication.
- **Early abort.** A publication raises an alarm bit for in-flight readers of its keys. A flagged execution
  rechecks its read set on its next read and restarts or parks at once.
- **Hints.** A context may declare `hint(index) ?u32`, a lower transaction the indexed one probably reads
  from (the previous transaction of the same sender, for example). Such a row first executes after that one
  published. A wrong hint costs time only.
- **Host errors.** An incarnation that ends in a host error publishes no writes and keeps its reads. If it
  validates, serial execution fails the same way and `runWithPool` returns that error with the base untouched.

Use an allocator that does not map and unmap pages for large blocks (`std.heap.c_allocator`, not
`std.heap.smp_allocator`) for the pool and the worker VMs: every `munmap` interrupts all threads of the
process, which made 8 threads slower than one on the 100-block mainnet replay (`bench/blocks/main.zig`).

## BlockInfo

`BlockInfo` is a generic factory that produces a struct with the correct field types for the current hardfork. The factory takes a `BlockInfoConfig` parameter to customize field types. Two presets are exposed:
- `DefaultBlockInfo` — Spec-compliant (u256 for difficulty/prevrandao and base_fee).
- `CompactBlockInfo` — Practical u64 types for performance-sensitive usage.

### Key Fields

All BlockInfo instances contain these fields:
- `chain_id: u64` — Chain ID for EIP-155 replay protection (default: 1 for mainnet)
- `number: u64` — Block number
- `parent_hash: [32]u8` — Parent block hash (for EIP-2935 historical block hashes)
- `timestamp: u64` — Block timestamp
- `difficulty: {u64|u128|u256}` — Block difficulty (pre-merge) or prevrandao (post-merge, configurable)
- `gas_limit: u64` — Block gas limit
- `coinbase: Address` — Coinbase (miner/validator) address
- `base_fee: {u64|u96|u256}` — Base fee per gas (EIP-1559, configurable)
- `prev_randao: [32]u8` — Block hash of previous block (post-merge: prevrandao value)
- `blob_base_fee: {u64|u96|u256}` — Blob base fee for EIP-4844 (configurable, default: 0)
- `blob_versioned_hashes: []const [32]u8` — Blob versioned hashes for EIP-4844 blob transactions (default: empty)
- `beacon_root: ?[32]u8` — Beacon block root for EIP-4788 (Dencun, default: null)

### Methods

- `init()` — Initialize with zero/neutral defaults and mainnet chain_id=1
- `hasBaseFee()` — Convenience check for EIP-1559 base fee support (true if base_fee > 0 or number > 0)
- `validate()` — Basic sanity checks (timestamp ≥ Ethereum genesis, gas limit bounds 1-100M)

### Examples

Basic usage:
```zig
const std = @import("std");
const primitives = @import("primitives");
const Block = @import("block_info.zig").DefaultBlockInfo;

test "basic block info" {
    const block = Block{
        .chain_id = 1,
        .number = 18_000_000,
        .timestamp = 1700000000,
        .difficulty = 0, // Post-merge
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 20_000_000_000, // 20 gwei
        .prev_randao = [_]u8{0xAB} ** 32,
    };
    try std.testing.expect(block.validate());
    try std.testing.expect(block.hasBaseFee());
}
```

Custom configuration:
```zig
const BlockInfoConfig = @import("../frame/block_info_config.zig").BlockInfoConfig;
const BlockInfo = @import("block_info.zig").BlockInfo;

// Mixed precision types
const MixedConfig = BlockInfoConfig{
    .DifficultyType = u128,
    .BaseFeeType = u96,
};
const MixedBlockInfo = BlockInfo(MixedConfig);

// Compact types for performance
const CompactBlock = @import("block_info.zig").CompactBlockInfo; // Uses u64 for fees
```

EIP-4844 blob transaction support:
```zig
test "blob transaction block" {
    const blob_hashes = [_][32]u8{
        [_]u8{0x01} ** 32,
        [_]u8{0x02} ** 32,
    };
    
    const block = DefaultBlockInfo{
        .chain_id = 1,
        .number = 18_000_000,
        .timestamp = 1700000000,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 20_000_000_000,
        .blob_base_fee = 1_000_000_000, // 1 gwei
        .blob_versioned_hashes = &blob_hashes,
        .beacon_root = [_]u8{0xCD} ** 32, // EIP-4788
        // ... other fields
    };
    try std.testing.expectEqual(@as(usize, 2), block.blob_versioned_hashes.len);
}
```

## BlockInfoConfig

`BlockInfoConfig` provides compile-time configuration for `BlockInfo` field types:

### Fields
- `DifficultyType: type` — Type for difficulty field (default: u256)
- `BaseFeeType: type` — Type for base_fee and blob_base_fee fields (default: u256)  
- `use_compact_types: bool` — When true, overrides types to u64 for efficiency (default: false)

### Methods
- `getDifficultyType()` — Returns configured difficulty type (u64 if compact, otherwise DifficultyType)
- `getBaseFeeType()` — Returns configured base fee type (u64 if compact, otherwise BaseFeeType)
- `validate()` — Compile-time validation of configuration (ensures integer types ≥ u64)

### Examples
```zig
// Default: spec-compliant u256 types
const DefaultConfig = BlockInfoConfig{};

// Compact: u64 types for performance  
const CompactConfig = BlockInfoConfig{ .use_compact_types = true };

// Custom: mixed precision
const CustomConfig = BlockInfoConfig{
    .DifficultyType = u128,
    .BaseFeeType = u96,
};
```

## TransactionContext

`TransactionContext` holds immutable, per-transaction parameters used during execution:

### Fields
- `gas_limit: u64` — Transaction gas limit
- `coinbase: Address` — Coinbase address (miner/validator) 
- `chain_id: u16` — Chain ID (supports chain IDs up to 65535, used by CHAINID opcode)
- `blob_versioned_hashes: []const [32]u8` — Blob versioned hashes for EIP-4844 (default: empty)
- `blob_base_fee: u256` — Blob base fee for EIP-4844 (default: 0)

### Examples

Basic transaction:
```zig
const TransactionContext = @import("transaction_context.zig").TransactionContext;
const coinbase_addr = Address{ .bytes = [_]u8{0x01} ++ [_]u8{0x00} ** 19 };

const tx_ctx = TransactionContext{
    .gas_limit = 21_000,
    .coinbase = coinbase_addr,
    .chain_id = 1,
};
```

Blob transaction (EIP-4844):
```zig
test "blob transaction context" {
    const blob_hashes = [_][32]u8{
        [_]u8{0x01} ** 32,
        [_]u8{0x02} ** 32,
    };
    
    const blob_ctx = TransactionContext{
        .gas_limit = 30_000_000,
        .coinbase = coinbase_addr,
        .chain_id = 1,
        .blob_versioned_hashes = &blob_hashes,
        .blob_base_fee = 1_000_000_000, // 1 gwei
    };
    
    try std.testing.expectEqual(@as(usize, 2), blob_ctx.blob_versioned_hashes.len);
}
```

## EIP Support

This module provides comprehensive support for:

- **EIP-155**: Replay protection via `chain_id` field
- **EIP-1559**: Base fee mechanism via `base_fee` field and `hasBaseFee()` helper
- **EIP-2935**: Historical block hashes via `parent_hash` field
- **EIP-4844**: Blob transactions via `blob_base_fee` and `blob_versioned_hashes` fields
- **EIP-4788**: Beacon block root access via `beacon_root` field (Dencun hardfork)

## Validation

Both `BlockInfo` and `TransactionContext` include comprehensive validation:

### BlockInfo Validation
- Gas limit: 1 ≤ gas_limit ≤ 100,000,000
- Timestamp: ≥ Ethereum genesis timestamp (1438269973) or 0 for genesis
- Type safety: Compile-time validation of numeric field types

### Test Coverage
- Boundary value testing for all numeric fields
- Edge case handling (zero values, maximum values)  
- EIP-specific functionality validation
- Type system verification for custom configurations
- Memory layout and field ordering verification

## Notes

- This module is intentionally decoupled from block validation/consensus. It focuses solely on the EVM's view of the block and transaction.
- Extensive tests live next to the implementations to validate type choices, boundary conditions, and EIP-specific fields.
- The configuration system allows optimization for different use cases: spec compliance vs. performance vs. custom precision requirements.
- All EIP-related fields have sensible defaults for pre-fork compatibility.
