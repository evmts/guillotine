# `src/jit`

Compiler from EVM bytecode to AArch64 and x86-64 machine code, with no dependency outside Zig `std`. It is a library with its own tests, and `Evm` runs hot contracts through it when `EvmConfig.enable_jit` is set (`evm_bridge.zig`).

## Modules

- **`root.zig`**: public API (`compile`, `assemble`, `Program`, `Assembly`, `RunGuard`, `Options`, `Fork`, `JitCache`, `ExitCode`, `JitContext`, `RuntimeHelpers`, `HostHelpers`, `Frame`) and limits (`stack_capacity = 1024`, `instruction_limit = 300_000_000`).
- **`options.zig`**: `Options` (fork-gated opcodes, EXP byte gas, `stateful`, `instruction_budget`) and `Options.forFork`.
- **`analysis.zig`**: opcode shapes, on-demand instruction decoding (`Instr`, 4 bytes), basic blocks (`Block`, 20 bytes), loop-header register-carry analysis, static `AbsStack` jump resolution, and hot/cold `REVERT`/`INVALID` block classification.
- **`jump_scan.zig`**: per-site jump resolution through internal calls (`Options.call_scan`, off for Tier 2; Tier 3 always uses it). Explores `(pc, abstract stack)` states and cuts the stack at every `PUSH fn; JUMP` call, so a function body is explored once for all callers and a return JUMP gets its exact set of return addresses (`Analysis.jump_sets`). Static jumps beside a polymorphic return stay resolved, and only proven destinations stay jump-table targets (`Analysis.dynamic_dests`).
- **`template.zig`**: structural `PUSH32`-immutable and Solidity CBOR metadata clone detector (`TemplateStore`, `ParamMask`, `safeExecutableLen`, `computeSkeleton`, `diffAgainstTemplate`), 2 KiB L1d Bloom filter, pooled family work accounting, and stale-alias generation guards.
- **`vstack.zig`**: the per-block virtual stack and register allocator (`VVal`: constant, 64-bit register, four-limb registers, memory slot).
- **`lower.zig`**: AArch64 arithmetic on register limbs (including Hacker's Delight const signed `SDIV` magic). A limb known to be zero costs no register and no instruction.
- **`ops.zig`**: per-opcode emission on the virtual stack: constant folding, comparisons fused with `JUMPI`, constant shifts, `CLZ`, and all 10 inlined environment opcodes.
- **`fast_paths.zig`**, **`arm64_fast.zig`**, **`x86_64_fast.zig`**: inline `MLOAD`, `MSTORE`, `MSTORE8` (with fused `LDP` ptr+len bounds checks), short constant-size `MCOPY`, `CALLDATALOAD`, `DIV`, `MOD`, `SDIV`, `SMOD`, dynamic `BYTE`/`SIGNEXTEND`, and FullMath `MULMOD` with shared out-of-line slow paths.
- **`codegen.zig`**: AArch64 blocks, gas segments, control flow, hot/cold `REVERT`/`INVALID` block outlining with zero-edge-stub cold-skip branch inversion, helper and host calls, the optional jump table, branch patching.
- **`x86_64_codegen.zig`** / **`x86_64_lower.zig`**: x86-64 System V ABI GPR register-allocated code generator, loop-carried GPRs, 2-limb `reg256`, hot/cold `REVERT`/`INVALID` block outlining with cold-skip branch inversion, inline SSE `MCOPY`, and all 10 inlined env opcodes. A pushed constant that is a jump destination (an internal call's return address) emits `PREFETCHT0` of its jump table entry, which the returning dynamic `JUMP` reads later (x86-64 only; not yet measured on AArch64).
- **`compiler.zig`**: `assemble` and `assembleX86_64` (emit machine code on any host), `compile` and `compileTemplateInPoolWithKinds` (maps code for AArch64 and x86-64 native hosts), `assembleNativeBytes` / `assembleTemplateNativeBytes` (pure-CPU off-thread assembly), `RunGuard` (context checks and the fallback contract).
- **`async_compiler.zig`**: priority, template-aware off-thread background compilation worker pool (`JitCache.Config.bg_workers = 1..8`, `EvmConfig.tier_policy.compile = .{ .background = n }`, the `TierPolicy.background` preset) running pure-CPU `NativeBytes` assembly and calibrating compile ticks while callers stay in Tier 0/1. The execution thread takes the queue lock with one attempt for submission and for the drain on the lookup path, so a preempted compile thread never stalls it; a refused call is repeated by a later lookup. Compile threads run at Linux nice 10.
- **`runtime_helpers.zig`**: default helpers the native code calls (division, EXP, memory, KECCAK256, RETURN).
- **`host_trampolines.zig`**: the table of stateful opcodes and their nullable C-ABI trampolines (`HostHelpers`).
- **`evm_bridge.zig`**: `JitBridge(Evm)`: the compiled-program cache, 256-entry hint cache, lazy `JitContext` env setup, Tier 1 warm-slot reuse for `SLOAD`/`SSTORE`, direct C-ABI trampolines (`EXTCODESIZE`/`EXTCODEHASH`/`BALANCE`/`SELFBALANCE`/`MCOPY`/`TLOAD`/`TSTORE`), and fallback to interpreter handlers. The only file here that imports the EVM.
- **`arm64_emitter.zig`** / **`x86_64_emitter.zig`**: instruction encoders. Each backend has its own code generator.
- **`jit_mem.zig`**: executable pages with strict W^X (`MAP_JIT` + refcounted 4 KiB-aligned 256 KiB–2 MiB `ExecPool` on macOS, dual RW/RX `memfd` aliases with `dc cvau` → `dsb ish` → `ic ivau` and immediate RW `munmap` on `retire()` on Linux, `RW → RX` on Windows).
- **`jit_cache.zig`**: bounded cache of compiled programs with a separate 4-way decaying hotness directory, frequency-gated TinyLFU eviction, 2 MiB reusable compile scratch arena, optional background workers, and Ski-Rental work-budget admission (`ski_rental_ticks`, `self_gas`, `call_count`).
- **`audit.zig`**: comptime-gated (`EvmConfig.enable_jit_audit`) per-frame exclusive self-time/self-gas recorder and static opcode profiler used by `zig build bench-jit-audit` to measure JIT false hits, false negatives, compile waste, and clairvoyant oracle regret.

## AArch64 code generation

```
block entry: stack in memory, carried from fallthrough, or up to three loop items in registers
   |  charge the segment's static gas, check stack bounds once
   v
virtual stack: PUSH/DUP/SWAP/POP emit nothing, constants fold,
               values live in x0-x13 and x26-x28 (zero limbs take no register)
   |  ADD/SUB/MUL/AND/OR/XOR/LT/GT/EQ/... on limbs
   |  MLOAD/MSTORE/CALLDATALOAD inline when in bounds  --cold-->  slow path: helper call
   |  compare + PUSH + JUMPI  ->  cmp ; b.cond
   v
exit: carry values across fallthrough and static loop edges where possible
      otherwise write changed items to their slots and move x20 once
calls: materialize the window before context helpers and host trampolines
```

- A conditional branch snapshots at most eight virtual slots. A larger window is written back once, before branching.
- A value known to fit 64 bits is one register. `ADD` of two is `adds` plus a carry limb, `SUB` is `subs` plus a borrow limb shared by limbs 1 to 3, `MUL` is `mul` and `umulh`, `DIV` and `MOD` are `udiv` (`msub`). Nothing wraps at 2^64: the carry, borrow or high product becomes a real limb.
- `DIV`, `MOD`, `SDIV` and `SMOD` on full words test at run time whether both operands fit 64 bits and divide inline when they do.
- Shifts by a constant are `lsl`, `lsr` and `extr`; whole-limb shifts emit nothing.
- A slow path parks x0-x13 in the native frame through one of three shared routines, so both paths leave the same virtual stack.

## Invariants

- Everything except `evm_bridge.zig` depends only on Zig `std`, `builtin` and the `build_options` module (for the `llvm_jit` flag).
- `tier3/` (the LLVM backend, see [tier3/README.md](tier3/README.md)) is kept **strictly for benchmarking and research** and is **not recommended for production**. It is analyzed only in builds configured with `-Dllvm-jit=true`, stays off by default, and must not be included in upstream libraries (`zevm`, `@tevm/guillotine`, `guillotine-rs`, or C ABI releases); every default build has no LLVM symbol.
- Scope without `Options.stateful`: arithmetic, comparison, bitwise, stack, memory, calldata reads, control flow, `KECCAK256`, `RETURN`, `REVERT`. Code that uses storage, logs, calls or creates is ineligible: `compile` and `assemble` return `null`, and a run changes only its `JitContext`.
- Scope with `Options.stateful`: every opcode. Stateful opcodes call `RuntimeHelpers.host`; unassigned opcodes halt. Native code flushes the virtual stack and stores the stack pointer and gas before a trampoline, and reloads them and checks the returned code after it. A null trampoline ends the run with `fallback`.
- Fork: compiled code embeds its `Options`. `Options.forFork` sets the opcode set and the EXP byte gas (10 before Spurious Dragon, 50 from it, EIP-160). `JitCache` keys on the code hash and the options.
- Jump table: the `4 * (last JUMPDEST pc + 1)` byte table follows the native code only when the program has a `JUMP`/`JUMPI` whose destination is not a constant on the virtual stack.
- Analysis memory: decoded instructions are never stored; the only analysis allocation is the block list.

## `Evm` integration

`EvmConfig.enable_jit` (default `false`) adds `Evm.jit_bridge`. `EvmConfig.tier_policy` (`TierPolicy`, `tier_policy.zig`) fixes at comptime when code leaves Tier 0/1 for Tier 2, so each chain tunes its own:

| Field | Default | Meaning |
| :--- | :--- | :--- |
| `admission` | `.self_gas` | `.call_count` (invocations), `.self_gas` (deterministic exclusive Tier 0/1 gas), or `.ski_rental_ticks` (measured interpreter time against a self-calibrated compile-cost estimate) |
| `call_threshold` | `2` | Calls before a contract may compile; `0` or `1` compiles on first use whatever `admission` says |
| `gas_min`, `gas_per_byte` | `500_000`, `512` | `.self_gas` budget: `gas_min + gas_per_byte * max(code.len, compile_floor_bytes)` |
| `ski_mult_x10`, `async_ski_mult_x10` | `30`, `2` | `.ski_rental_ticks` break-even in tenths: 3.0 times the estimated compile time under `.sync`, 0.2 times under background compilation |
| `bytes_per_hit`, `gas_weight_shift` | `0`, `0` | `.call_count` refinements: size-scaled threshold, gas-weighted hit credits |
| `compile_floor_bytes` | `512` | Bytecode length floor of the compile-cost estimate |
| `min_code_bytes`, `max_code_bytes` | `256`, `0` | Bytecode size bounds for compilation (`0` = backend limit) |
| `cache_capacity`, `max_native_bytes` | `2048`, `0` | Compiled programs and native bytes kept per `Evm` |
| `compile` | `.sync` | `.sync` compiles on the calling thread, before it runs a call of a contract that has reached its threshold; `.{ .background = n }` compiles on `n` threads (1 to 8) while the interpreter keeps running. Eager policies and single-threaded targets compile synchronously |
| `enable_templates` | `false` | One parameterized native template per family of `PUSH32`-immutable or CBOR-only clones |
| `llvm_threshold`, `llvm_workers`, `llvm_standalone` | `0`, `0`, `false` | Benchmarking/research-only Tier 3 (LLVM) schedule (`tier3/README.md`); **not recommended for production**, off by default, excluded from upstream libraries, read only by `-Dllvm-jit=true` builds |

```zig
const L2Evm = Evm(.{ .enable_jit = true, .tier_policy = .{ .admission = .self_gas, .gas_min = 200_000 } });
const SpareCoreEvm = Evm(.{ .enable_jit = true, .tier_policy = .background });
const EagerEvm = Evm(.{ .enable_jit = true, .tier_policy = .eager });
const LegacyEvm = Evm(.{ .enable_jit = true, .tier_policy = .callCount(256) });
```

An invalid policy (zero capacity, more than 8 background workers, `min_code_bytes` above `max_code_bytes`) is a compile error. `jit_cache.Config.fromPolicy` is the single place a policy becomes a cache configuration; `bench/blocks` passes the same struct at runtime to sweep policies on one binary. The bridge runs on AArch64 and x86-64 hosts with 256-bit words, the 1024-item stack, gas checks on, and no tracer or inspector; every other configuration interprets.

Under the default policy the bridge skips stubs and proxies under 256 bytes, tracks the gas each contract spends in the interpreter, and compiles a contract on the next call after that gas reaches `gas_min + gas_per_byte * max(code.len, compile_floor_bytes)`, or a quarter of it under background compilation. `.ski_rental_ticks` instead tracks exclusive interpreter ticks on uncompiled frames (no `rdtsc`/`cntvct_el0` on compiled steady-state call trees), calibrates compile cost per bytecode byte from its own compilations, and compiles when interpreted time reaches 3.0 times the estimated compile time, or 0.2 times (`async_ski_mult_x10 = 2`) under background compilation.

`TierPolicy.background` is the preset for a host with a spare core per `Evm`: one priority background compile thread (`compile = .{ .background = 1 }`) and clone templates (`enable_templates`, `template.zig`: one native template per family of `PUSH32`-immutable or CBOR-only clones, bound on call 1). Measured on mainnet blocks 26,498,000 to 26,498,999 pinned to one core (EPYC 7443P, 2026-12-06, paired runs against `callCount(256)`): the default ties it on Cold and Realistic Warm (within 0.6%); `background` is 8% to 9% slower Cold, within 2% on Realistic Warm and 1% to 4% faster on steady passes; templates with `.sync` are 6% to 8% slower on all three. With a core of its own for the worker, `background` measured faster on a 200-block range (commit `77d14db9`). Invocation counting (`admission = .call_count`) is also available; `call_threshold <= 1` forces eager synchronous compilation on call 1. The bridge runs on AArch64 and x86-64 hosts with 256-bit words, the 1024-item stack, gas checks on, and no tracer or inspector; every other configuration interprets.

`Evm.execute_frame` builds its `Frame` and offers it to `JitBridge.tryExecute`. Native code runs on that frame's stack buffer and memory. Each trampoline runs the interpreter's handler for its opcode on the frame, after charging the opcode's static gas, so storage, logs, calls, creates and memory expansion have one implementation and one gas schedule in both tiers. A frame that starts natively finishes natively: no trampoline returns `fallback`, so no side effect runs twice.

## Fallback contract

`ExitCode.fallback` means the JIT could not finish the call: the instruction budget ran out, the host refused to grow memory, the KECCAK256 helper is missing, or `Options.replay_exceptional_halts` is set and the code halted exceptionally.

When `run` returns `.fallback`, `gas_remaining`, `stack_ptr`, `memory_len` and `memory_cost` hold their entry values, the output range is empty and `exit_code` is `.fallback`. A call entered with an empty stack and `memory_len == 0` is therefore re-executable by an interpreter from the same context with identical results. A run entered with stack items or active memory may have overwritten those items and the first `memory_len` bytes; such a host must snapshot them itself. `memory_ptr` and `memory_cap` may have grown.

## Cache behavior

- Capacity `N` entries; the index has at least `2N` slots, linear probing, no tombstones.
- A lookup counts a hit and marks the entry most recently used. Code compiles on the hit that reaches `hot_threshold`.
- A compiled entry is returned only when the presented bytes equal the bytes it was compiled from. Other bytes under the same key get `null`. With `content_addressed` (the EVM stores code under its keccak256) the check is the length only.
- Inserting a new key at capacity evicts the least recently used entry, in any state, and frees its program.

## Tests

`zig build test-jit` runs three suites on every host:

1. Inline unit tests in this directory (encoder goldens, analysis, options, helpers, cache, page mapping).
2. `test/jit/root.zig`: the emitted AArch64 code is executed by an instruction-level simulator (`test/jit/a64_sim.zig`) and compared with a reference interpreter. On AArch64 hosts the same code also runs natively and both results must match.
3. `test/jit/differential_root.zig`: fixed and seeded random programs run in the JIT, Guillotine's `Frame` (`Evm.inner_call`) and `MinimalEvm` for five forks; status, gas left and output must agree. `stateful_test.zig` runs transactions on `Evm` with and without `enable_jit` and compares success, gas, output, logs and storage.

The differential suite also runs arbitrary byte strings mapped onto the opcode subset, so jumps land in PUSH data, on truncated PUSHes and past the end of the code.

`verify/smt/run_smt_suite.py` proves 28 `jit_*` theorems over the pinned sources (narrow-word `ADD`/`SUB`/`CMP` and small-constant equivalences, power-of-two `MUL`, EXP gas, capped block stack bounds, `ExecSlab` bump/refcount safety, `MCOPY` slow bounds/gas, Ski-Rental & audit invariants, `mappedLen` page rounding, and cache slot bounds). Lean 4 models live in `verify/lean/GuillotineVerify/{JitVStack,JitLower,JitRuntime}.lean`.

`zig build bench-jit -Doptimize=ReleaseFast` prints emitted size, compile time, peak temporary allocation and cache lookup cost.

AArch64 execution on other hosts is simulated, not native: the simulator decodes exactly the instruction subset the compiler emits and rejects everything else. Native execution is covered only where the test host is AArch64.
