# `src/jit`

Standalone, zero-dependency compiler from pure EVM bytecode to AArch64 machine code. It is a library with its own tests: `Evm` does not call it and no `EvmConfig` field enables it.

## Modules

- **`root.zig`**: public API (`compile`, `assemble`, `Program`, `Assembly`, `RunGuard`, `Options`, `Fork`, `JitCache`, `ExitCode`, `JitContext`, `RuntimeHelpers`, `Frame`) and limits (`stack_capacity = 1024`, `instruction_limit = 300_000_000`).
- **`options.zig`**: `Options` (fork-gated opcodes, EXP byte gas) and `Options.forFork`.
- **`analysis.zig`**: opcode shapes, on-demand instruction decoding (`Instr`, 4 bytes), basic blocks (`Block`, 12 bytes).
- **`codegen.zig`**: AArch64 code generation, gas segments, the optional jump table, branch patching.
- **`compiler.zig`**: `assemble` (machine code on any host), `compile` (mapped code, AArch64 only), `RunGuard` (context checks and the fallback contract).
- **`runtime_helpers.zig`**: default helpers the native code calls (division, EXP, memory, KECCAK256, RETURN).
- **`arm64_emitter.zig`** / **`x86_64_emitter.zig`**: instruction encoders. Only the AArch64 one has a compiler on top.
- **`jit_mem.zig`**: executable pages with W^X (`MAP_JIT` on macOS, `mprotect` elsewhere).
- **`jit_cache.zig`**: bounded LRU cache of compiled programs with a dense hash index.

## Invariants

- Depends only on Zig `std` and `builtin`.
- Scope: arithmetic, comparison, bitwise, stack, memory, calldata reads, control flow, `KECCAK256`, `RETURN`, `REVERT`. Code that uses storage, logs, calls or creates is ineligible: `compile` and `assemble` return `null`.
- A run changes only its `JitContext` (stack, memory, gas, output).
- Fork: compiled code embeds its `Options`. `Options.forFork` sets the opcode set and the EXP byte gas (10 before Spurious Dragon, 50 from it, EIP-160). `JitCache` keys on the code hash and the options.
- Jump table: the `4 * (last JUMPDEST pc + 1)` byte table follows the native code only when the program has a `JUMP`/`JUMPI` whose target is not a directly preceding `PUSH`. Straight-line and static-jump programs carry none.
- Analysis memory: decoded instructions are never stored; the only analysis allocation is the block list.

## Fallback contract

`ExitCode.fallback` means the JIT could not finish the call: the instruction budget ran out, the host refused to grow memory, the KECCAK256 helper is missing, or `Options.replay_exceptional_halts` is set and the code halted exceptionally.

When `run` returns `.fallback`, `gas_remaining`, `stack_ptr`, `memory_len` and `memory_cost` hold their entry values, the output range is empty and `exit_code` is `.fallback`. A call entered with an empty stack and `memory_len == 0` is therefore re-executable by an interpreter from the same context with identical results. A run entered with stack items or active memory may have overwritten those items and the first `memory_len` bytes; such a host must snapshot them itself. `memory_ptr` and `memory_cap` may have grown.

## Cache behavior

- Capacity `N` entries; the index has at least `2N` slots, linear probing, no tombstones.
- A lookup counts a hit and marks the entry most recently used. Code compiles on the hit that reaches `hot_threshold`.
- A compiled entry is returned only when the presented bytes equal the bytes it was compiled from. Other bytes under the same key get `null`.
- Inserting a new key at capacity evicts the least recently used entry, in any state, and frees its program.

## Tests

`zig build test-jit` runs three suites on every host:

1. Inline unit tests in this directory (encoder goldens, analysis, options, helpers, cache, page mapping).
2. `test/jit/root.zig`: the emitted AArch64 code is executed by an instruction-level simulator (`test/jit/a64_sim.zig`) and compared with a reference interpreter. On AArch64 hosts the same code also runs natively and both results must match.
3. `test/jit/differential_root.zig`: fixed and seeded random programs run in the JIT, Guillotine's `Frame` (`Evm.inner_call`) and `MinimalEvm` for five forks; status, gas left and output must agree.

The differential suite also runs arbitrary byte strings mapped onto the opcode subset, so jumps land in PUSH data, on truncated PUSHes and past the end of the code.

`verify/smt/run_smt_suite.py` proves four `jit_*` theorems over the pinned sources: the EXP byte count equals the interpreter's and its gas cannot overflow, the capped block stack bounds decide exactly like the uncapped ones, `mappedLen` rounds without overflow, and the first cache probe slot is in range.

`zig build bench-jit -Doptimize=ReleaseFast` prints emitted size, compile time, peak temporary allocation and cache lookup cost.

AArch64 execution on other hosts is simulated, not native: the simulator decodes exactly the instruction subset the compiler emits and rejects everything else. Native execution is covered only where the test host is AArch64.
