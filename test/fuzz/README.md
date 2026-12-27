# Guillotine Comprehensive Fuzz Testing Suite

Guillotine's fuzzing architecture is designed to guarantee **correctness** (not just crash-freedom) across every layer of the stack — Zig EVM core, bytecode fusion optimizer, precompiles, state/journal/MPT, EIPs/hardforks, C FFI boundary, Rust BN254/BLS12-381 FFI crate, and the TypeScript SDK.

## Architecture Overview

| Layer | Engine | Runs On | Command |
| :--- | :--- | :--- | :--- |
| **Zig Core Corpus & Leak Suite** | `std.testing.fuzz` + `std.testing.allocator` | macOS & Linux | `zig build test-fuzz` |
| **Zig LLVM Coverage-Guided Fuzzer** | `zig build test-fuzz --fuzz` (`-ffuzz`) | Ubuntu / Linux (`nyc-01` / `nyc-02` Latitude) | `./scripts/fuzz-remote-linux.sh --mode=zig-fuzz` |
| **Zig Multi-Threaded Campaign** | Structure-aware + havoc mutator (`fuzz_campaign.zig`) | macOS & Linux | `zig build fuzz-campaign -- --seconds=60 --threads=8` |
| **Crash Replay** | Deterministic one-command artifact replay (`--replay` / `--replay-dir`) | macOS & Linux | `zig build fuzz-campaign -- --replay-dir=.fuzz-crashes` |
| **Rust Arkworks FFI (`lib/ark`)** | Property & adversarial FFI fuzzer | macOS & Linux | `cargo test -p bn254_wrapper` |
| **TypeScript SDK (`@tevm/guillotine`)** | Effect-Fuzz-style tape + feedback + shrinker (`engine.ts`) | macOS & Linux (Bun) | `cd sdks/typescript && bun run test:fuzz` |
| **Bare-Metal Latitude Server** | Turnkey sync + 48-core Linux fuzzing (`--host=auto` balances `nyc-01`/`nyc-02`) | `nyc-01` / `nyc-02` (Ubuntu 24.04) | `./scripts/fuzz-remote-linux.sh --seconds=300 --threads=32` |

## Zig Fuzz Targets (`test/fuzz/`)

1. **`bytecode_fuzz.zig`** — Independent Yellow Paper JUMPDEST reference oracle, PUSH1–PUSH32 / truncated-EOF handling, fusion bounds & no-interior-JUMPDEST invariants, iterator traversal, and OOM resilience (`std.testing.FailingAllocator`).
2. **`stack_fuzz.zig`** — Stateful models for 1,024-slot and 32-slot stacks cover `push`, `pop`, `peek`, `set_top`, `dup_n`, `swap_n`, and `binary_op_unsafe`. The `stack_borrowed_dup_swap` target compares checked and prevalidated paths with a bottom-up reference after every operation, including errors. It checks inactive slots and the sentinel as well as the live words.
3. **`memory_fuzz.zig`** — Stateful byte-exact model checker for `Memory` (`set_data_evm`, `set_u256_evm`, `set_byte_evm`, `get_u256_evm`, `get_slice`, overlapping `copy_within`/MCOPY, nested `init_child` checkpoints, `memory_limit` overflow) + exact Yellow Paper quadratic gas expansion oracle ($3a + \lfloor a^2/512 \rfloor$).
4. **`storage_journal_fuzz.zig`** — Stateful model checker for `Database` nested snapshots/reverts/commits, `begin_ephemeral_view`/`discard_ephemeral_view` (`simulate` isolation), `Journal` O(1) `original_storage` index vs brute-force log, transient storage, and EIP-2929 `AccessList` warm/cold gas accounting. `fuzzStorageSequenceModel` drives `Database`, `Journal` and `AccessList` together the way SSTORE and call frames do (account, slot, transient and code writes; frames reverted to any depth or committed; views discarded under open frames; transaction ends) against a naive array model, and checks that the EIP-2200 original value is the slot's value at the transaction start.
5. **`arithmetic_u256_fuzz.zig`** — Runs all 22 arithmetic/signed/bitwise/shift/comparison/modular opcodes (`ADD`, `MUL`, `SUB`, `DIV`, `SDIV` including `MIN_INT256 / -1`, `MOD`, `SMOD`, 512-bit `ADDMOD`/`MULMOD`, `EXP`, `SIGNEXTEND`, `BYTE`, `SHL`, `SHR`, `SAR`, `LT`/`GT`/`SLT`/`SGT`/`EQ`/`ISZERO`, `AND`/`OR`/`XOR`/`NOT`) inside Guillotine (fusion ON & OFF) and checks exact results against an independent `std.math.big.int.Managed` oracle.
6. **`differential_evm_fuzz.zig`** — Multi-oracle structure-aware EVM fuzzer covering 8 bytecode generation modes (raw, arithmetic, control-flow/loops, fusion stress, memory/MCOPY, storage/transient/logs, multi-contract `CALL`/`CALLCODE`/`DELEGATECALL`/`STATICCALL`/`CREATE`/`CREATE2`/`SELFDESTRUCT`, fork-gated opcodes) comparing `enable_fusion = true` vs `enable_fusion = false` vs `simulate()` across `FRONTIER`, `BERLIN`, `SHANGHAI`, `CANCUN`, and `PRAGUE`.
7. **`precompiles_fuzz.zig`** — Ethereum precompiles (`0x01`–`0x11` & `P256VERIFY` `0x100`): exact oracles for `SHA256`, `IDENTITY`, `RIPEMD160`, `MODEXP` (vs BigInt across Byzantium..Osaka), `BN254` group homomorphism & commutativity axioms (`k1*G + k2*G == (k1+k2)*G`), `ECRECOVER`, `BLAKE2F` rounds/flags/gas, and EIP-2537 `BLS12-381` precompiles.
8. **`trie_fuzz.zig`** — Stateful `MerkleTrie` model checker + cryptographic permutation/order-independence of 32-byte Merkle root + canonical empty trie root.
9. **`eip_hardfork_fuzz.zig`** — EIP-4844 blob gas monotonicity & excess update, EIP-1559 effective gas price, EIP-3529 refund caps, EIP-2200/2929 SSTORE gas across all 14 hardforks, EIP-2028/3860/7623 calldata/initcode gas, and EIP-7702 `AuthorizationProcessor`.
10. **`c_api_fuzz.zig`** — Direct `extern "C"` ABI fuzzing of `libguillotine_ffi` (`guillotine_evm_create`, state roundtrips, invalid `call_type`s `6..255`, `guillotine_simulate` isolation & parity, `evm_bytecode_*`).
11. **`superinstruction_fuzz.zig`** — Three-way differential fuzzer (`fusion ON` vs `fusion OFF` vs `MinimalEvm` tracer) targeting `AND_MASK160`, `PUSH_SHL/SHR_INLINE`, `EQ/LT/GT_JUMPI`, `PUSH0` fusions, `PUSH_*_LIMBS2..4`, and `PUSH_MEMORY_OUT_OF_BOUNDS`.
12. **`limb_fast_paths_fuzz.zig`** — Three-way differential + BigInt/byte-loop oracle fuzzer around 64-bit/256-bit limb boundaries for `CALLDATALOAD`, `ADDMOD`, and `EXP`.
13. **`block_stm_fuzz.zig`** — Stateful `MVMemory`/`WriteSet` model checker plus multi-worker (1/2/4 threads) Block-STM vs serial EVM parity fuzzer across conflicting storage writes, transfers, reverts, and coinbase reads.
14. **`jump_table_undo_fuzz.zig`** — Model checkers for `JumpTable` (Fibonacci open-addressed hash table), `UndoLog` (tagged multi-stream journal log), and inline-to-spilled `AccessList` checkpoint/revert boundaries.
15. **`jit_tier0_fuzz.zig`** — 5-way tier differential (Tier 0 vs Tier 1 fusion ON/OFF vs Tier 2 JIT vs `MinimalEvm`), stateful `JitBridge` trampolines, `JitCache` pin/evict/decay/collisions, `ExecPool` slab retirement, `JumpDests`/`ColdJumpState`/`BlockSchedule`, `TcoTier0` fast paths, `loadProjected`/constant-div/`GAS` OOG boundaries, `keccak256Direct`/`copyPaddedDirect`, and `RunGuard` fallback.
16. **`core_caches_fuzz.zig`** — `Dispatch.initFromCode` vs `Dispatch.init`, `JumpTable` across `u8`/`u12`/`u16`/`u32`, `Native.StackView` register-cached ABI model, `wide_arith` & limb-biased `handlers_arithmetic`, `address_utils`/`EXTCODEHASH`, `keccak_cache` + `LOG0..4`, `WarmSlotEntry` + `TLOAD`/`TSTORE`, `SlabPool`/`GrowingArenaAllocator`/`SafetyCounter`, and EIP-8141 `handlers_frame` + `verified_evm.evmRun` vs `MinimalEvm`.
17. **`layer2_fuzz.zig`** — OP Stack FastLZ/Fjord DA, `L1BlockInfo` & fee conservation (`BEDROCK..JOVIAN`), Holocene/Jovian EIP-1559 & DA footprint, Deposit state machine & OP precompiles, Base `executor` ETH conservation, Arbitrum ABI & `ArbAddressTable` RLP, Arbitrum 2D gas & backlog pricing, `ArbOsState` undo journal & precompiles (`0x64..0x6f`), and Arbitrum `Host` + L1→L2 alias bijection.
18. **`tx_eips_pq_fuzz.zig`** — EIP-4788/2935 differential bytecode oracle, EIP-6110 deposit parser, `tx_runner` full lifecycle across types `0x00..0x04` & `0x06` (EIP-8141) and hardforks up to `OSAKA`/`AMSTERDAM`/`BOGOTA`, and PQ precompiles (`0x0200..0x0204`) + KZG `0x0A` + Falcon/ML-DSA NTT roundtrip.
19. **`evmc_c_api_ext_fuzz.zig`** — EVMC v12 `execute` across all 15 revisions & call kinds, `EvmcHostDb` stateful snapshot/flush/rollback model, `guillotine_execute_block_parallel`, `CallbackHostDb` read-through/OOM model, and extended C ABI tier matrix & `dump_state`.
20. **`storage_trie_ext_fuzz.zig`** — `state_root` canonical/order-independence & EIP-7702 equivalence, `LruCache`, `SelfDestruct`/`CreatedContracts`, `MemoryDatabase`/`DatabaseProxy`, `Database` ephemeral spill & `transient_cache` collisions, `ProofNodes`/RLP/`TrieIterator`/`CompactBranchNode`.
21. **`base_native_fuzz.zig`** — Base Native Stateful Precompiles (`Beryl`, `Cobalt`, `Denim`): custom `abi.zig` codec, `ActivationRegistry` & `DELEGATECALL`/static routing, `B20Factory`/`B20Token` stateful ERC-20 supply/allowance/role/pause conservation + adversarial calldata, `PolicyRegistry` V1–V3 (composite & inverted IDs), and `TxContext`/`NonceManager`.
22. **`memory_oom_audit_fuzz.zig`** — Exhaustive `std.testing.FailingAllocator` OOM injection sweeps across `SlabPool`, `GrowingArenaAllocator`, `keccak_cache`, `HashBuilder`, `ProofNodes`, `CompactBranchNode`, `state_root.trieRoot`, `Database.simulate()`, `Journal`, `ConnectionPool`, `ProviderConfig`, `BoundedAllocatingWriter`, `JsonRpc*`, Base native `Context`, `BytecodeStats`, `dispatch_pretty_print`, `CallTracer`, `jit.analysis`, `MVMemory`, and `FrameTxState`.
23. **`chains/polygon_fuzz.zig`** — Multi-chain Polygon PoS (`137`/`80002`) fuzz targets (`4` targets, registered via `chains/root.zig`): Bor hardfork schedules, PIP-58/75/79 EIP-1559 fee math, `BurntContract` wei conservation, and differential comptime `EvmProfile` parity.
24. **`calls_eip161_eip3860_fuzz.zig`** — Multi-contract `CALL`/`DELEGATECALL`/`STATICCALL` cold-warm OOG + EIP-161 empty-account pruning + RIPEMD-160 (`0x03`) revert exemption + EIP-3860 `49150..49154` boundary 4-way differential fuzzer (`Tier0`, `Tier1Fused`, `Tier1Unfused`, `MinimalEvm`) with full MPT `get_state_root()` equivalence.

## Running Locally (macOS or Linux)

```bash
# 1. Run all 24 Zig std.testing.fuzz modules over seed corpora with strict leak checking
zig build test-fuzz

# 1b. Run all 24 modules in ReleaseFast to exercise `!N.traced` untraced fast paths
zig build test-fuzz-fast

# 2. Run multi-threaded structure-aware + havoc mutational fuzz campaign (128 targets, macOS & Linux)
zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=60 --threads=8

# 2b. Build and run a single shard (`core`, `evm`, `ffi`, `l2`, or `chains`) for faster compiles and bounded RAM
zig build fuzz-campaign -Doptimize=ReleaseSafe -Dfuzz-suite=core -- --seconds=30 --threads=8
zig build fuzz-campaign -Doptimize=ReleaseSafe -Dfuzz-suite=evm -- --seconds=30 --threads=8
zig build fuzz-campaign -Doptimize=ReleaseSafe -Dfuzz-suite=ffi -- --seconds=30 --threads=8
zig build fuzz-campaign -Doptimize=ReleaseSafe -Dfuzz-suite=l2 -- --seconds=30 --threads=8
zig build fuzz-campaign-chains -Doptimize=ReleaseSafe -- --seconds=30 --threads=8

# 3. Filter to a specific subsystem
zig build fuzz-campaign -- --seconds=30 --threads=4 --target=differential

# Replay the borrowed stack campaign and check the pinned buffer and register models.
zig build fuzz-campaign -Dfuzz-suite=core -- --target=stack_borrowed_dup_swap --threads=1 --seed=12272257 --iters=10000
python3 verify/smt/run_smt_suite.py --only '^stack_(dup_swap_buffer|view_dup_swap_refinement)$'

# 4. Deterministically replay a saved crash artifact (target inferred from filename prefix, or override with --target=<name>)
zig build fuzz-campaign -Doptimize=ReleaseSafe -- --replay=.fuzz-crashes/<target>_seed<S>_iter<I>.bin
zig build fuzz-campaign -Doptimize=ReleaseSafe -- --replay-dir=.fuzz-crashes

# 5. Run Rust BN254/BLS12-381 FFI fuzz tests (including randomized adversarial FFI across all 16 exports)
cargo test -p bn254_wrapper

# 6. Run TypeScript SDK feedback-guided mutational + shrinking fuzz tests
zig build shared -Doptimize=ReleaseFast
(cd sdks/typescript && bun run test:fuzz)
(cd sdks/typescript && bun run fuzz -- --executions=5000)
```

## Running Native LLVM Coverage-Guided `--fuzz` on Ubuntu / Latitude (`nyc-01` / `nyc-02`)

Zig's `--fuzz` flag requires Linux ELF debug info. Use the remote runner script to execute native coverage-guided fuzzing on our 48-core bare-metal Ubuntu Latitude servers (`--host=auto` picks the least-loaded host via `best-host`):

```bash
# Run full suite (Zig corpus + multi-threaded campaign + LLVM --fuzz + Rust + TypeScript)
./scripts/fuzz-remote-linux.sh --seconds=120 --threads=32 --mode=all

# Run LLVM coverage-guided --fuzz on a specific target
./scripts/fuzz-remote-linux.sh --mode=zig-fuzz --filter="fuzz differential EVM execution" --seconds=300
```

## Crash Artifacts & Reproducibility

- **Zig `fuzz-campaign`**: Saves reproducing raw bytes to `.fuzz-crashes/<target>_seed<S>_iter<I>.bin` and prints the hex payload, seed, and exact `--replay=...` command. Replay a single artifact with `--replay=<path>` or a whole corpus directory with `--replay-dir=.fuzz-crashes`.
- **TypeScript SDK fuzzer**: Automatically delta-shrinks failing inputs to minimal counterexamples and prints a deterministic `gfuzz1:...` replay token.
