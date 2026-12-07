# `src/jit/tier3`

> **Status: Benchmarking and research only — not recommended for production.**
> `src/jit/tier3/` is kept in-tree to benchmark against LLVM and study compiler trade-offs. It is **off by default** (`-Dllvm-jit=false`, `tier_policy.llvm_threshold = 0`) and **must not be included or enabled in default builds or upstream libraries** (such as `zevm`, `@tevm/guillotine`, `guillotine-rs`, or C ABI releases).

Tier 3: an LLVM 23 optimizing backend for the native JIT. It compiles the same analyzed bytecode as Tier 2 (`analysis.zig`) into one LLVM function per contract and runs it through an ORC LLJIT.

The directory is named `tier3`, not `llvm`: Zig derives symbol names from file paths, and LLVM reserves every symbol that starts with `llvm.` for intrinsics.

## Why we do not recommend LLVM for EVM JIT

Empirical benchmarking on both contract microbenchmarks and 1,000 mainnet blocks (below) — as well as cross-EVM comparisons against custom zero-LLVM optimizing JITs — points to three structural reasons LLVM is the wrong production tier for Guillotine:

1. **Compile latency matters in realistic workloads.** LLVM is heavy and spends 55–135 ms per KiB of bytecode (100 ms – 8.5 s per contract, ~1,000× slower than Tier 2) running general-purpose optimization passes that do not pay back on real mainnet/L2 replay, where average frames last ~1.4 µs.
2. **LLVM is blind to EVM domain invariants.** Generic SSA passes cannot invent EVM-specific optimizations — inline warm storage/log probes, 128-bit Möller-Granlund `SDIV`, Solidity `(a * b) / a` overflow-check elision, width-packed EVM stack carries, 2-lane SIMD Keccak, or scratchpad `MSTORE→MLOAD` SROA. A domain-specific, formally verified zero-LLVM JIT can exploit those invariants directly and outperform LLVM while compiling 100×–300× faster.
3. **Our interpreter and direct Tier 2 JIT are already close enough to LLVM that generic passes have little left to win.** With `preserve_none` tail-call dispatch, superinstruction fusions, and sub-millisecond Tier 2 native codegen already capturing the easy wins, LLVM's generic pipeline adds only `0.97×–1.23×` on contract microbenchmarks and `0%` (or a `4%` slowdown when promoted broadly) on 1,000-block mainnet replay.

Future optimization work focuses on our zero-LLVM native JIT (`src/jit/`) rather than shipping LLVM. We retain `src/jit/tier3/` solely as a benchmarking and research baseline.

## Build

Off by default. A plain `zig build` neither needs nor links LLVM, and `llvm.enabled` is `false`, so nothing here is analyzed.

```console
$ zig build -Dllvm-jit=true -Dllvm-prefix=/path/to/LLVM-23.1.7-Linux-X64
```

`build.zig` asks `<prefix>/bin/llvm-config` which libraries to link. A prefix with static component libraries (the upstream release tarballs) links the archives for `orcjit`, `native` and `passes` plus `libstdc++`, `libz` and `libzstd`. A prefix that only ships `libLLVM` (Homebrew) links that shared library. The backend calls the LLVM C API only (`c.zig` declares it by hand), so there is no C++ shim to compile.

## Modules

- **`root.zig`**: `enabled`, the public names, `programOf` (wraps LLVM code as a `Program`).
- **`c.zig`**: the LLVM C API subset in use.
- **`ir.zig`**: builder wrapper: types, TBAA tags per memory region, branch weights.
- **`prepass.zig`**: per-block plan: static or dynamic terminator, the entry items a block reads (`carry`), reachability, and whether static predecessors already imply the block's stack bounds.
- **`guess.zig`**: optional (`engine.Config.guess_jumps`): follows pushed return addresses along static edges and gives each dynamic JUMP up to four guessed destinations.
- **`vstack.zig`**: the per-block virtual stack of SSA values.
- **`emit.zig`**: function skeleton, block gates, static edges with phi operands, the dynamic dispatch block, exits.
- **`emit_ops.zig`**: one instruction onto the virtual stack.
- **`emit_mem.zig`**: context helper calls and the inline MLOAD, MSTORE, MSTORE8 and CALLDATALOAD fast paths.
- **`emit_outline.zig`**: the memory slow paths as shared out-of-line functions, and the shift, BYTE and SIGNEXTEND IR.
- **`engine.zig`**: one LLJIT with its TargetMachine: IR, verifier, pass pipeline, link, free.
- **`tier.zig`**: `Service`: synchronous compilation and background worker threads.
- **`llvm_test.zig`**: tests that need LLVM.

## One ABI for both native tiers

Tier 3 code has the Tier 2 entry signature, `fn (ctx: *JitContext) callconv(.c) u32`, returns the same `ExitCode`, and reaches every helper through `ctx.helpers` (`RuntimeHelpers`, `host_trampolines.zig`). The JIT linker resolves no symbol for it. `JitCache` therefore upgrades a contract by storing one pointer into `Program.entry`; `evm_bridge.zig` does not know which tier it enters.

The contract is the Tier 2 contract:

- Static gas is charged per segment. A segment ends at EXP, KECCAK256, MCOPY, RETURN, REVERT and every host opcode, so those see the exact gas left. GAS adds back the static gas charged ahead.
- Stack bounds are checked once per block, after the block's gas.
- Every exceptional exit stores gas 0.
- A helper that returns nonzero ends the run with that code.

Both tiers end every run in the same class (success, revert, exceptional halt) with the same gas, output and state. When one block entry breaks two rules at once, the two tiers may name different exceptional codes: Tier 3 tests the gas of a fallthrough block later than Tier 2 does, and checks a dynamic entry's carried items before the block's gas.

## IR shape

```
entry ──► B0.dyn
                     ┌──────────── dispatch ◄── dynamic JUMP / JUMPI (target, sp)
                     │  table[pc] -> block number, switch -> jump table
                     ▼
B.dyn   load the carried items from the in-memory stack ────────────┐
                                                                     ▼
B.main  phis(sp, carried items); charge gas; check bounds; block body
          static JUMP / JUMPI / fallthrough ──► T.main  (carried items as phi operands)
          dynamic JUMP / JUMPI             ──► dispatch (whole stack written to memory)
```

- **Words are `i256`.** ADD, SUB, MUL, comparisons, bitwise opcodes, shifts, BYTE, SIGNEXTEND and CLZ are plain IR, so LLVM folds constants, narrows known-zero limbs and combines sequences.
- **Virtual stack.** PUSH, POP, DUP and SWAP emit nothing. An item reaches the in-memory stack only when something reads it there: a helper's operands, the dynamic dispatch, or a successor that does not carry it. Nothing is written at a frame exit (`preserve_stack = false`), because nobody reads the stack of a finished frame. Tests set `preserve_stack = true` to compare stacks.
- **Values cross blocks in registers.** A static edge passes the entry items its target reads as phi operands, and a block that leaves an item untouched for a successor that reads it carries it too. Loop variables kept on the EVM stack are SSA phis to LLVM. An item the target only POPs is not written at all.
- **Gas checks are deferred on straight-line code.** A block that only its predecessor falls into subtracts its gas without a branch. The next checked point (a jump target's entry, a helper call, GAS, a normal exit) tests the sign; nothing observable runs in between.
- **Returns from internal calls are switches.** `jump_scan.zig` (`Config.call_scan`, on by default) proves the destinations of a JUMP whose operand is a pushed return address. Such a JUMP ends in a `switch` over its own return sites, each a static edge that carries stack items as SSA values (`prepass.Plans.proven`, at most 64 per JUMP and 2,048 per contract).
- **Other dynamic jumps** share one dispatch block: a constant `u16` table maps the destination pc to a dense block number and a `switch` on it becomes a jump table. Only blocks such a jump can reach get a dispatch entry; a contract whose jumps are all proven has no dispatch block.
- **Memory.** A fast path is one unaligned `i256` access plus `llvm.bswap.i256` when the access is inside `memory_len`; everything else calls the Tier 2 helper. Memory never shrinks inside a frame and block 0 always runs first, so the bound block 0 establishes (`MSTORE(0x40, 0x80)` in every Solidity contract) holds everywhere: accesses at constant offsets below it have no check and no slow path, and LLVM forwards such stores to later loads.
- **DIV, MOD, SDIV, SMOD** divide inline when both operands fit 64 bits (unsigned for DIV and MOD, signed for SDIV and SMOD) and call the wide-arithmetic helper otherwise. ADDMOD and MULMOD always call it.
- **Memory slow paths** are one shared `noinline cold` function per kind; a site is one call that returns the gas left or the complement of the exit code.
- **Gas** lives in an alloca that `sroa` promotes to a register.

## Opcode coverage (Osaka)

Every opcode compiles under `Options.stateful`; no opcode makes code ineligible there.

| Lowering | Opcodes |
| --- | --- |
| Inline IR | ADD MUL SUB LT GT SLT SGT EQ ISZERO AND OR XOR NOT BYTE SHL SHR SAR SIGNEXTEND CLZ POP PUSH0-PUSH32 DUP1-16 SWAP1-16 PC MSIZE GAS CODESIZE CALLDATASIZE JUMP JUMPI JUMPDEST STOP INVALID |
| Inline load from `JitContext` | ADDRESS ORIGIN CALLER CALLVALUE GASPRICE COINBASE TIMESTAMP NUMBER PREVRANDAO GASLIMIT CHAINID BASEFEE BLOBBASEFEE |
| Inline fast path, helper slow path | MLOAD MSTORE MSTORE8 CALLDATALOAD DIV SDIV MOD SMOD |
| Runtime helper | ADDMOD MULMOD EXP KECCAK256 MCOPY RETURN REVERT |
| Host trampoline | BALANCE CALLDATACOPY CODECOPY EXTCODESIZE EXTCODECOPY RETURNDATASIZE RETURNDATACOPY EXTCODEHASH BLOCKHASH SELFBALANCE BLOBHASH SLOAD SSTORE TLOAD TSTORE LOG0-4 CREATE CALL CALLCODE DELEGATECALL CREATE2 STATICCALL SELFDESTRUCT |
| Exceptional halt | every unassigned or fork-disabled opcode |

KECCAK256 is not expanded in IR: it calls `RuntimeHelpers.keccak256`, whose bridge implementation already has the 32- and 64-byte fast paths.

## Tiering

`jit_cache.Config.tier3` (`tier.Config`):

| Field | Meaning |
| --- | --- |
| `mode = .sync` | LLVM compiles on the executing thread at the lookup that reaches `threshold` hits. |
| `mode = .background` | The bytecode goes to `workers` threads. The contract keeps running Tier 2 code; the cache installs the result at a later lookup. |
| `standalone` | LLVM is the only native tier: code compiles with it on admission. |
| `bytes_per_hit` | Raises the threshold by `code.len / bytes_per_hit`. |
| `engine.opt` | `none`, `fast` (custom pipeline), `o1`, `o2`, `o3`; `engine.pipeline` overrides it. |

Only the thread that owns the cache touches a cache entry. A worker posts its result to a queue; the owner polls one atomic counter per lookup and performs the swap. Tier 2 code stays mapped beside the LLVM code until the entry is evicted, so a frame that entered it before the swap finishes there. A result whose entry was evicted meanwhile is freed. Each worker owns one `Engine`; a code handle remembers its engine and `release` only queues it there, so no LLVM object is used by two threads at once.

`EvmConfig.tier_policy` (`TierPolicy`): `llvm_threshold` (0 is off), `llvm_workers` (0 is synchronous), `llvm_standalone`.

## Tests

`zig build test-jit -Dllvm-jit=true -Dllvm-prefix=...` runs the three JIT suites with Tier 3 in them:

1. `llvm_test.zig`: Tier 3 against Tier 2 on native frames.
2. `test/jit/tier3_check.zig`: both simulators' `Loaded.run` also run every program as LLVM code on a shadow frame and require the same exit code, gas, stack, memory and output.
3. `test/jit/stateful_test.zig`: each transaction also runs on an `Evm` with LLVM as the only native tier and on one that upgrades Tier 2 code, and must match the interpreter.

## Measured result and adoption decision

Measured on an AMD EPYC 7443P (one pinned core; LLVM 23.1.7; `ReleaseFast`), 2026-12-06. Tier 3 is correct and it is not adopted as a default tier.

Contract microbenchmarks (`zig build bench-tier3`), median call:

| Workload | Tier 2 | Tier 3 | Tier 3 vs Tier 2 | Tier 3 compile |
| --- | ---: | ---: | ---: | ---: |
| SnailTracer | 16.6 ms | 13.4 ms | 1.23x | 2,440 ms |
| BubbleSort | 1.4 µs | 1.4 µs | 1.05x | 70 ms |
| ERC20 mint | 1.960 ms | 1.877 ms | 1.04x | 119 ms |
| ERC20 transfer | 4.411 ms | 4.383 ms | 1.01x | 136 ms |
| Uniswap-like swap, Fibonacci, Factorial, Keccak loop | | | 0.97x to 1.02x | 3 to 75 ms |
| ten-thousand-hashes | 0.322 ms | 0.353 ms | 0.91x | 8 ms |

`default<O2>` instead of the custom pipeline leaves SnailTracer at 1.23x for 2.4 times the compile time.

The SnailTracer and ERC20 rows include `call_scan` (per-site jump resolution, `jump_scan.zig`). Against the same build with `--no-call-scan`, 14 interleaved runs each: SnailTracer runs about 5% faster (14.1 to 13.45 ms) from a 12.4% smaller object (603,024 to 528,512 bytes) with no dispatch block; ERC20 mint and transfer run within 1% and compile 16% and 21% faster from objects 21% and 24% smaller. Resolving every return did not close the gap to alloy-rs/evm2 on SnailTracer (1.52x over its own baseline): the dispatch was not the main cost.

1,000 mainnet blocks (26,498,000 to 26,498,999; 298,346 transactions; every configuration matches 298,346 of 298,346 receipts on status and gas). Tier 2 admits at 256 calls; the Tier 3 threshold counts recent runs:

| Configuration | Contracts on LLVM | Cold | Blocks 500 to 999 | Fully cached, median (best) |
| --- | ---: | ---: | ---: | ---: |
| Tier 2 | 0 | 10.5 to 10.8 s | 5.2 to 5.6 s | 9.82 to 9.88 s (9.77 to 9.81) |
| + Tier 3 sync at 16,384 runs | 4 | 15.5 s | 5.4 s | 9.85 s (9.80) |
| + Tier 3 sync at 2,048 runs | 23 | 34.4 s | 7.6 s | 9.94 s (9.85) |
| + Tier 3 background, 2 workers, 2,048 runs | 23 | 11.3 s | 5.4 s | 9.84 s (9.80) |
| + Tier 3 background, 4 workers, 16,384 runs | 4 | 10.7 s | 5.2 s | 9.86 s (9.77) |
| + Tier 3 background, 4 workers, 256 runs | 203 | 10.9 s | 5.4 s | 9.90 s (9.86) |

The table predates `call_scan`. In 4 interleaved pairs of the sync 2,048-run configuration (with `--keccak-cache`), `call_scan` cut the cold run 3.9% (26.6 to 25.6 s) and blocks 500 to 999 by 1.0%; the 23 contracts' object code shrank 14.8% (4.17 to 3.55 MB) and their LLVM time 6.3% (16.3 to 15.3 s).

Why: the replay runs 7.0 million native frames in 10 s, so a frame lasts 1.4 µs including its storage and call work. There is little straight-line 256-bit arithmetic for LLVM to improve. LLVM takes about 1 s per contract (88 ms per KiB of bytecode) against well under a millisecond for Tier 2, and emits 22 bytes of object code per byte of bytecode. An earlier build that put every hot contract (769) on LLVM replayed 4% slower than Tier 2.

Decision: **keep `src/jit/tier3/` strictly for benchmarking and research; do not recommend it for production, do not enable it by default (`tier_policy.llvm_threshold = 0`, `-Dllvm-jit=false`), and do not include it in upstream libraries (`zevm`, `@tevm/guillotine`, `guillotine-rs`, or C ABI releases).** All production optimization investment belongs in our zero-LLVM, formally verified native JIT (`src/jit/`).

## Limits

- One LLVM function per contract, and LLVM is slow on it: about 55 ms per KiB of bytecode for a 3 KiB contract and 135 ms per KiB for a 17 KiB one (EPYC 7443P), against under a millisecond per contract for Tier 2. `bytes_per_hit` and `mode = .background` exist for that. `GUILLOTINE_LLVM_ARGS` appends LLVM options and `GUILLOTINE_LLVM_DUMP` writes the optimized IR, for tuning.
- A jump whose operand is computed, loaded from memory or storage, or deeper than the scan tracks is not resolved: the scan gives up on the whole contract, every JUMPDEST becomes a dispatch target, and `guess_jumps` (off by default) is the only help. On 15,136 mainnet contracts the scan resolves 89%.
- Each cache has its own service. Block-STM worker `Evm`s do not share compiled code.
- There is no on-stack replacement: a frame finishes in the tier it started in.
