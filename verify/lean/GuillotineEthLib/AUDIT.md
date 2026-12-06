# Guillotine ↔ `ethereum/EthLib` Formal Verification Audit Guide

This document is the technical audit guide for `GuillotineEthLib`: a machine-checked Lean 4 (`v4.35.0`) refinement proof connecting Guillotine's actual **Zean-lifted Zig 0.17.1** non-JIT EVM interpreter (`src/core/verified_evm*.zig` and `markJumpDests`) directly to the canonical Ethereum Foundation Lean 4 EVM specification (**`ethereum/EthLib`**, `EthLib.Execution.Evm`, `Fork.fusaka`).

An external Lean reviewer does **not** need to read the ~42,000 lines of proof tactics to audit what is proved. Everything that affects soundness sits in five compact, self-contained files:

1. **Flagship theorem statements (2-minute entrypoint)**: [`MainTheorem.lean`](MainTheorem.lean) (389 LOC)
2. **Connecting specification**: [`RefinementSpec.lean`](RefinementSpec.lean) (289 LOC)
3. **Pure concrete operational semantics & assume-guarantee host contracts**:
   - Single-frame: [`HostComposition.lean`](HostComposition.lean) (`GuillotineFrameExec`, `HostRefinesEthLib`, `HostRefinesEthLibFixedCap`, `MemGrowRefinesEthLib`)
   - Multi-frame call/create tree: [`MessageRefinement.lean`](MessageRefinement.lean) (`ConcreteExec`, `GuillotineMessageExec`, `GuillotineCreateExec`, `MessageSystemRefinesEthLib`, 6-category host decomposition)
4. **Constructive non-vacuity & concrete end-to-end witness**: [`NonVacuity.lean`](NonVacuity.lean) (`frameRel_init_via_markJumpDests`, `hostRefinesEthLibFixedCap_inhabited`, `memGrowRefinesEthLib_mainnet_inhabited`, `e2e_mixed_host_and_zig_program`)
5. **Pinned dependencies, AIR freshness, and kernel axiom audit**: [`lakefile.toml`](../lakefile.toml), [`zean.json`](../../../zean.json) (`zean . --check`), [`GuillotineEthLib.lean`](../GuillotineEthLib.lean) (164 `#audit_proof` theorems), and repository-wide [`GuillotineLint/AxiomCheck.lean`](../GuillotineLint/AxiomCheck.lean) + [`EnvLint.lean`](../GuillotineLint/EnvLint.lean) (`Lean.collectAxioms` over every declaration in all 4 libraries, Batteries `simpNF`/`simpComm`/`synTaut`, 0 warnings across 23 linters, and 12 prove-it-can-fail gate tests in [`scripts/test_lean_gates.py`](../../../scripts/test_lean_gates.py)).

---

## 1. Pinned Toolchain & Specification Commits

| Component | Repository / Version | Pinned Commit / Version |
|---|---|---|
| Canonical EVM Spec | `ethereum/EthLib` (`EthLib.Execution.Evm`, `Fork.fusaka`) | `a0d55cbc4c108f94db1f32ed014637f362af87bc` |
| Zig AIR → Lean Lifter | `okcontract/zean` (`v0.2.1`) | `68f76f88e57704c54c64f8885fbe44f27fe4019f` |
| Proof Assistant | Lean 4 | `leanprover/lean4:v4.35.0` |
| Compiler (AIR source) | Zig | `0.17.1` (`ReleaseFast` capture, `after-sema-before-legalize`) |

---

## 2. Architecture of the Guarantee (Addressing the Host-Boundary Critique)

An earlier revision stopped at the first `statusHostOp` / `statusMemCapExceeded` yield, leaving the host boundary open ("once you reach a host op, the theorem stops"). The current proof closes that gap end-to-end via an **assume-guarantee composition** directly against vanilla `EthLib.Execution.Evm.runFrame`, `EthLib.Execution.Evm.processMessage`, and `EthLib.Execution.Evm.processCreateMessage`:

### 2.1 Zero-`EthLib` Concrete Operational Semantics

Both [`HostComposition.lean`](HostComposition.lean) (`GuillotineFrameExec`) and [`MessageRefinement.lean`](MessageRefinement.lean) (`ConcreteExec`, `GuillotineMessageExec`, `GuillotineCreateExec`) define the operational semantics of the composed machine using **only concrete Zean AIR execution (`Steps Generated.functions ... fn_evm_run ...`), concrete buffer loads, and abstract host/memory-grower callbacks (`H`, `M`, `W`)**. No `EthLib` types appear anywhere in the concrete operational semantics.

Every concrete operational semantics relation is proved **deterministic** (`frame_exec_deterministic`, `message_exec_deterministic`, `create_exec_deterministic`), and Zean-lifted Zig `fn_evm_run` is proved **fault-free / memory-safe** (`evm_run_safe` via `MemoryCallMachine.Safe`).

### 2.2 Single-Frame Refinement Against Vanilla `EthLib.Execution.Evm.runFrame`

Assuming the concrete host callback refines a single EthLib step at host opcodes (`HostRefinesEthLib`, equivalently decomposed by `host_contract_iff_six_categories` into 6 orthogonal opcode categories):

- **General dynamic-buffer version (`frame_refines_ethlib_runFrame`)**: Composing Zean-lifted Zig `fn_evm_run` with any `HostRefinesEthLib` handler and any `MemGrowRefinesEthLib` grower terminates and produces the exact `EthLib.Execution.Evm.runFrame` outcome (remaining gas, output bytes, normal/revert/exceptional/abort status, and host world state).
- **Mainnet fixed-16 MiB version (`frame_mainnet_refines_ethlib_runFrame`, `frame_mainnet_sound`)**: With a fixed 16 MiB buffer (`b.memCap = maxAlignedMemCap = 0xFFFFE0`) and frame gas budget `e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas = 538_443_775` (~15× mainnet's 36M block gas limit), **no dynamic memory-grower assumption is needed**: `fixedCapOogMemGrower` (which simply returns `.outOfGas` on `statusMemCapExceeded`) suffices because `mainnet_mem_cap_exceeded_is_outOfGas` proves any memory growth past `0xFFFFE0` requires strictly more than `538_443_775` gas under Ethereum's quadratic memory cost formula.

### 2.3 Recursive Multi-Frame `processMessage` / `processCreateMessage` Refinement

In [`MessageRefinement.lean`](MessageRefinement.lean), `processMessage_refines_ethlib`, `processCreateMessage_refines_ethlib`, and their zero-reallocation mainnet counterparts `processMessage_mainnet_refines_ethlib` / `processCreateMessage_mainnet_refines_ethlib` prove by strong mutual induction on `2 * m.gas` / `2 * m.gas + 1` that composing Zean-lifted Zig `fn_evm_run` with a local single-step multi-frame host system (`MessageSystemRefinesEthLib`) refines canonical:

- `EthLib.Execution.Evm.processMessage .fusaka` (arbitrary nested `CALL`/`CALLCODE`/`DELEGATECALL`/`STATICCALL`/`CREATE`/`CREATE2`, precompiles, and state rollback on revert or exceptional halt), and
- `EthLib.Execution.Evm.processCreateMessage .fusaka` (`prepareCreation`, nested initcode execution, and `depositCode` EIP-2/170/3541).

### 2.4 Exact Kernel-Certified 256-Byte Fusaka Partition & 6 Host Categories

`fusaka_256_opcode_accounting` and `host_category_partition` (`decide +kernel` over all `Fin 256`) certify an exact partition of all 256 opcode bytes in exact agreement with `EthLib.Execution.Evm.Op.ofByte .fusaka` and EthLib's own instruction dispatch tables:

| Partition Class | Byte Count | Details |
|---|---:|---|
| **In-kernel (Zean-lifted Zig `verified_evm`)** | **112** | `STOP` (plus implicit OOB `STOP`), `ADD..SIGNEXTEND`, `LT..CLZ` (EIP-7939), `CALLDATALOAD..CODECOPY`, `RETURNDATASIZE/COPY` (EIP-211), `POP`, `MLOAD/MSTORE/MSTORE8`, `JUMP/JUMPI/PC/MSIZE/GAS/JUMPDEST`, `MCOPY` (EIP-5656), `PUSH0..PUSH32`, `DUP1..DUP16`, `SWAP1..SWAP16`, `RETURN`, `REVERT` |
| **Host boundary (`statusHostOp = 10`)** | **37** | Decomposed via `host_contract_iff_six_categories` into 6 orthogonal categories: `envRead` (15), `keccak` (1), `accountRead` (5), `storage` (4: `SLOAD`/`SSTORE`/`TLOAD`/`TSTORE`), `log` (5: `LOG0..LOG4`), `callOrSelfdestruct` (7: `CREATE`, `CALL`, `CALLCODE`, `DELEGATECALL`, `CREATE2`, `STATICCALL`, `SELFDESTRUCT`) |
| **Invalid opcodes (in-kernel halt)** | **107** | Every byte where `Op.ofByte .fusaka b = none` halts in-kernel with `statusInvalidOpcode = 8` and `regs[regGas] = 0` |
| **Total** | **256** | `112 + 37 + 107 = 256` and `15 + 1 + 5 + 4 + 5 + 7 = 37` |

### 2.5 Constructive Non-Vacuity & Concrete End-to-End Witness

Assume-guarantee theorems can hide vacuously false hypotheses. [`NonVacuity.lean`](NonVacuity.lean) constructively rules out vacuity across every single assumption in the stack (using zero choice in the concrete constructions):

1. **`frameRel_mkFrameState`**: Constructs a concrete 7-allocation, aligned, pairwise-disjoint Zean `Memory.State` satisfying `FrameRel` for any valid `EthLib` frame.
2. **`init_frame_via_zig_markJumpDests`**: Starts from an **uninitialized** `validJd` buffer (`cells := []`), executes Guillotine's actual Zean-lifted Zig `fn_mark_jump_dests`, and proves the resulting heap satisfies `FrameRel` for `EthLib.Execution.Evm.startFrame`.
3. **`host_contract_inhabited_37_opcodes`**: Constructs an explicit choice-free `refHostStep` (via `reconstructEvm` + `mkFrameState`) and proves it satisfies `WorldRelLocal RefWorldRel` and `HostRefinesEthLibFixedCap maxAlignedMemCap mainnetMaxGas` across **all 37 Fusaka host opcodes**.
4. **`memGrow_contract_inhabited_mainnet`**: Proves both `fixedCapOogMemGrower` (at 16 MiB) and a concrete dynamic resizer (from any cap `< 16 MiB` to `16 MiB`) inhabit the memory-growth contract for all mainnet frames.
5. **`concrete_mixed_host_and_zig_witness`**: Executes the concrete mixed Host + Zig program `CALLVALUE; PUSH1 42; ADD; PUSH0; MSTORE; PUSH1 32; PUSH0; RETURN` (`callvalue = 100`, `gas = 1000`) starting from raw uninitialized `validJd` through actual Zean-lifted Zig `fn_mark_jump_dests` and `GuillotineFrameExec`, proving it terminates with exact output `142` (`0x00..008e`, 32 bytes) and exact remaining gas `979`.

---

## 3. Spec Bugs & Weaknesses Surfaced and Fixed During Verification

A key question for any formal-verification effort is what issues the verification process actually uncovered. While Guillotine's extensive differential fuzzing and EEST suites meant no runtime EVM bugs were found in `src/core/verified_evm*.zig`, tightening the proof against `EthLib` surfaced **four real specification/documentation weaknesses** that we fixed and closed in Lean:

1. **Vacuous `statusMemCapExceeded` postcondition (closed in `RefinementSpec.lean` & `MemCapAnalysis.lean`)**:
   The initial `StepOutcomeRel` only required `FrameRel s' b e` and `CallerHeapUnchanged s s'` when Zig returned `statusMemCapExceeded (11)`. That meant a broken interpreter that always returned `11` without changing state would trivially satisfy `StepOutcomeRel`! We closed this hole by adding `MemNeedsGrowth e b.memCap` to `StepOutcomeRel`: Zig may only return `11` when the current instruction is an in-kernel memory opcode whose requested range actually exceeds `b.memCap` (`inKernelMemRanges e = some rs ∧ b.memCap < ceil32 (off + sz)`). Combined with `MemCapAnalysis.mainnet_memNeedsGrowth_is_outOfGas`, this also proves `11` is mathematically equivalent to `OutOfGas` at 16 MiB on mainnet.
2. **Coarse exceptional-halt postcondition (closed in `RefinementSpec.lean` & all step dispatchers)**:
   The initial `StepOutcomeRel` only required `∃ err, step = .error err ∧ ¬ err.aborts` for statuses `4..9`, without checking that Zig's status code matched EthLib's error constructor. We added `ExceptionalStatusMatches status err` enforcing exact 1-to-1 classification (`4 ↔ .outOfGas`, `5 ↔ .stackUnderflow`, `6 ↔ .stackOverflow`, `7 ↔ .invalidJumpDestination`, `8 ↔ .invalidOpcode _`, `9 ↔ .outOfBoundsRead`) across every dispatcher proof.
3. **Unrealizable `HostRefinesEthLibFixedCap` hypothesis caught during non-vacuity proof (fixed in `HostComposition.lean` & `MessageRefinement.lean`)**:
   While constructively proving `hostRefinesEthLibFixedCap_inhabited` in `NonVacuity.lean`, we discovered that the first draft of `HostRefinesEthLibFixedCap` omitted the frame budget precondition `e.gas + memoryGasCost e.memory.size ≤ maxBudget`. Without that precondition, a hostile state with `e.gas = 2^64 - 1` can legally expand memory past 16 MiB in a single host opcode (`KECCAK256`, `EXTCODECOPY`, `LOG*`, `CALL*`, `CREATE*`), making fixed-16 MiB `FrameRel` preservation mathematically impossible (`memLen ≤ maxAlignedMemCap` fails)! Adding the budget precondition (already conserved universally by `MemCapAnalysis.ethlib_step_preserves_gas_plus_memCost`) made the contract both sound and constructively inhabited.
4. **Inaccurate hand-counted opcode count in prior `AUDIT.md` (fixed via kernel certificate)**:
   The earlier `AUDIT.md` informally stated "117 non-host opcodes" by hand-counting. Certifying the exact Fusaka 256-byte table with `decide +kernel` (`fusaka_opcode_counts`) established the exact counts: **112** in-kernel opcodes + **37** host opcodes + **107** invalid opcode bytes = **256** (plus implicit OOB `STOP` when `pc ≥ code.size`).
5. **Transitive `bv_decide` trust-base leak & Lake root-glob audit gap (closed via `GuillotineLint` & pure-kernel proofs)**:
   An audit under the Trail of Bits [`writing-lean-proofs`](../../../.agents/skills/writing-lean-proofs/SKILL.md) skill uncovered two mechanical soundness gaps: (a) `lakefile.toml` previously specified `globs = ["GuillotineZean.+"]` and `["GuillotineEthLib.+"]` (matching submodules only), silently skipping compilation of the root `#audit_proof` modules `GuillotineZean.lean` and `GuillotineEthLib.lean` during `lake build`; and (b) 71 `bv_decide` invocations in `GuillotineVerify` injected external SAT/native axioms (`_native.bv_decide.ax_*` / `Lean.ofReduceBool` / `Lean.trustCompiler`) that transitively tainted `GuillotineEthLib.MainTheorem.*` via `GuillotineVerify.Memory.clearLowFive` and `GuillotineVerify.Arithmetic.applyNegativeMask`. All 71 `bv_decide` calls were replaced with pure-kernel `BitVec`/`omega` proofs, `lakefile.toml` was fixed to build root audit modules, and [`GuillotineLint/AxiomCheck.lean`](../GuillotineLint/AxiomCheck.lean) + [`scripts/verify-lean.sh`](../../../scripts/verify-lean.sh) + [`scripts/test_lean_gates.py`](../../../scripts/test_lean_gates.py) now enforce strictly `[propext, Classical.choice, Quot.sound]` across every declaration in CI.

---

## 4. Reviewer Walkthrough of `RefinementSpec.lean` (289 LOC)

Reviewers should inspect [`RefinementSpec.lean`](RefinementSpec.lean) line by line:

1. **Concrete memory layout (`FrameBuffers`, `regPtr`, `stackPtr`, `*BytePtr`, lines 54–105)**:
   Maps the 7 raw Zig pointers (`regs: [*]u64`, `stack: [*]u256`, `mem: [*]u8`, `code: [*]const u8`, `validJd: [*]const u8`, `calldata: [*]const u8`, `returndata: [*]const u8`) to Zean's typed memory addresses (`u64` stride 8B, `u256` stride 32B, `u8` stride 1B).
2. **Abstraction invariant (`FrameRel`, lines 143–208)**:
   - Bounds: `e.pc < 2^32`, `e.gas < 2^64`, `e.memory.size % 32 = 0`, `e.memory.size ≤ b.memCap ≤ 0xFFFFFF`, `b.memCap % 32 = 0`, `e.code.size ≤ 0xFFFFFF`, `e.message.data.size < 2^32`, `e.returnData.size < 2^32`.
   - Live typed Zean memory regions for all 7 buffers, with pairwise disjointness between mutable allocations (`regs`, `stack`, `mem`) and all read-only buffers.
   - Exact LIFO stack correspondence: Zig `stack[sp - 1 - i]` = EthLib `e.stack.val[i]` for all `i < e.stack.val.length`.
   - Exact byte-for-byte correspondence for `memory`, `code`, `validJumpDestinations`, `calldata`, and `returndata`.
   - Stack allocation headroom: `s.nextAddress + 4096 < Memory.addressLimit` (Zean's `.reuse` resource policy reclaims callee stack frames on return).
3. **Tightened outcome relation (`ExceptionalStatusMatches`, `MemNeedsGrowth`, `StepOutcomeRel`, lines 212–288)**:
   - `statusRunning (0)`: `EthLib.Execution.Evm.step .fusaka e = .ok (.next e')` and `FrameRel s' b e' headroom`.
   - `statusStop (1)`: `step = .ok (.next e')`, `e'.running = false`, `e'.error = none`, `e'.output = .empty`, and `regs[regGas] = e'.gas`.
   - `statusRet (2)` / `statusRevert (3)`: `step = .ok (.next e')`, `e'.running = false`, `e'.error = none` (resp. `some .revert`), `regs[regGas] = e'.gas`, `regs[regOutOffset] = off`, `regs[regOutSize] = sz`, and `MemSliceEq s' b off sz e'.output`.
   - `statusHostOp (10)`: `e.pc < e.code.size`, `isHostByte (byteAt e.code e.pc) = true`, `FrameRel s' b e headroom`, and `CallerHeapUnchanged s s'`.
   - `statusMemCapExceeded (11)`: **`MemNeedsGrowth e b.memCap`**, `FrameRel s' b e headroom`, and `CallerHeapUnchanged s s'`.
   - Exceptional halt (`4..9`): `∃ err, step .fusaka e = .error err ∧ ¬ err.aborts ∧ ExceptionalStatusMatches status err` and `regs[regGas] = 0`.

---

## 5. Complete `#audit_proof` Inventory (164 Kernel-Audited Theorems)

[`verify/lean/GuillotineEthLib.lean`](../GuillotineEthLib.lean) runs Zean's `#audit_proof` command (verifying existence + dependence solely on Lean's standard axioms `propext`, `Classical.choice`, `Quot.sound`) over **164 theorems**:

| Section | Count | Modules & Coverage |
|---|---:|---|
| 1. Zean AIR decoding correspondence | 30 | `EvmStep.Generated.functions_correspondence` (all 28 functions, 1) + 26 `EvmWordOps` + 3 `EvmLoopOps` |
| 2. Standalone kernel equivalences | 43 | `CoreOps` (14), `WordOps` (19), `WordOpsExt` (5), `WordOpsClz` (2), `LoopOps` (2), `JumpDestLoop` (`mark_jump_dests_eq_ethlib`, 1) |
| 3. Full 28-function `verified_evm` → `step .fusaka` refinement | 31 | `StepBase` (3), `StepPureOpsA` (5), `StepPureOpsB` (4), `StepArithCmp` (2), `StepCmpBitwise` (1), `StepStackCtrl` (1), `StepStack` (1), `StepCtrl` (1), `StepMemHelpers` (4), `StepMemData` (2), `StepDataOps` (1), `StepRefinement` (6: `call_evmStep`, `zig_evm_step_refines_ethlib`, `zig_evm_step_run_refines_ethlib`, `call_evmRun`, `zig_evm_run_refines_ethlib`, `zig_evm_run_fuel_refines_ethlib`) |
| 4. Quadratic memory-gas bounds & locality | 8 | `MemCapAnalysis` (`memoryGasCost_past_maxAlignedMemCap`, `extendMemory_cost_and_aligned`, `extendMemory_covers`, `memNeedsGrowth_gas_lower_bound`, `memNeedsGrowth_implies_ethlib_outOfGas`, `mainnet_memNeedsGrowth_is_outOfGas`, `inKernel_step_preserves_hostFields`, `ethlib_step_preserves_gas_plus_memCost`) |
| 5. Host-composed single-frame refinement | 8 | `HostComposition` (`memSliceEq_unique`, `steps_finished_unique`, `guillotineFrameExec_deterministic`, `evm_run_fault_free`, `guillotine_runFrame_refines_ethlib`, `guillotine_runFrame_sound`, `guillotine_runFrame_mainnet_refines_ethlib`, `guillotine_runFrame_mainnet_sound`) |
| 6. 6-category host decomposition & multi-frame trees | 15 | `MessageRefinement` (`host_opcode_partition`, `fusaka_opcode_counts`, `hostRefinesEthLib_iff_categories`, `hostRefinesEthLibFixedCap_iff_categories`, 3 determinism theorems, 8 `processMessage`/`processCreateMessage` general + mainnet refinement & soundness theorems) |
| 7. Constructive non-vacuity & concrete E2E witness | 7 | `NonVacuity` (`frameRel_mkFrameState`, `frameRel_init_via_markJumpDests`, `refWorldRel_local`, `reconstructEvm_eq`, `hostRefinesEthLibFixedCap_inhabited`, `memGrowRefinesEthLib_mainnet_inhabited`, `e2e_mixed_host_and_zig_program`) |
| 8. Reviewer entrypoint re-exports | 22 | `MainTheorem` (all 22 flagship theorems re-exported in one clean file) |
| **Total** | **164** | **0 `sorry`, 0 custom axioms** |

---

## 6. Trusted Computing Base (Explicit Assumptions)

A proof is only as strong as its trusted base. We trust:

1. **Lean 4.35.0 kernel** (`lean` type checker + `decide +kernel`).
2. **`ethereum/EthLib` (`a0d55cbc...`)** as a faithful formalization of the Ethereum Fusaka/Osaka EVM specification.
3. **`okcontract/zean` (`v0.2.1`, `68f76f88...`)**:
   - Its Zig 0.17.1 AIR capture hook (`after-sema-before-legalize`) and JSON schema decoder.
   - Its Lean `MemoryCallMachine` / `MemoryAir` / `Scalar` operational semantics (including `ResourcePolicy.reuse` stack reclamation).
4. **Zig 0.17.1 backend / LLVM codegen**: Zean captures AIR before LLVM legalization and native code generation; backend miscompilations in Zig/LLVM are outside scope.
5. **Assume-guarantee host interface**: For the host-composed single-frame and multi-frame theorems, the concrete host implementation handling the 37 host opcodes (`envRead`, `keccak`, `accountRead`, `storage`, `log`, `callOrSelfdestruct`) and message setup/rollback/code-deposit is assumed to satisfy `HostRefinesEthLib` / `MessageSystemRefinesEthLib` (constructively proved satisfiable by `NonVacuity.lean`, and empirically checked by 3-way differential tests in `test/differential/verified_evm_differential_test.zig`).

---

## 7. Explicit Non-Claims (What This Proof Does NOT Cover)

To avoid overstating our guarantees, this verification explicitly does **NOT** prove:

- **Concrete Zig host implementation of the 37 host opcodes**: `HostComposition.lean` and `MessageRefinement.lean` prove exact refinement against `EthLib.runFrame` / `processMessage` / `processCreateMessage` *assuming* the host satisfies the local single-step contract (and `NonVacuity.lean` proves that contract is constructively inhabited), but Guillotine's actual Zig `Database`/`Journal`/`AccessList`/EIP-2929 host code in `src/storage/` and `src/evm.zig` is not yet Zean-lifted into Lean.
- **Tier 1 TCO dispatch schedule (`src/frame/frame.zig`, `src/preprocessor/dispatch.zig`, fused synthetic handlers)**: Guillotine's high-throughput production interpreter uses a preprocessed dispatch schedule with fused superinstructions. Only `src/core/verified_evm*.zig` and `markJumpDests` are directly Zean-lifted and proved against EthLib; equivalence between `verified_evm`, `DefaultEvm`, and `MinimalEvm` is tested via 3-way differential tests and fuzzing.
- **Tier 2 native JIT (`src/jit/`)**: The AArch64 / x86_64 register-allocated JIT emits native machine code at runtime; verifying it would require formal AArch64 + x86_64 ISA semantics and OS/W^X memory models in Lean 4.
- **Precompiles (`lib/voltaire`)**: Rust/C FFI cryptographic precompiles (ecrecover, sha256, ripemd160, modexp, bn254, blake2f, kzg, bls12-381) are outside Zean's Zig AIR model.

---

## 8. How to Reproduce Independently

```bash
# 1. Verify fresh Zig 0.17.1 AIR matches committed Generated.lean across all Zean clients (zero drift)
zean . --check --toolchain <path-to-zig-0.17.1-toolchain-report.json>

# 2. Build and kernel-audit all 5 Lean libraries (incl. GuillotineEthLib 164 #audit_proof + GuillotineLint) + 23-linter sweep
bash scripts/verify-lean.sh --all --style-lint

# 2b. Verify all 12 prove-it-can-fail Lean soundness & linter gate tests
python3 -m unittest -v scripts/test_lean_gates.py

# 3. Run Zig build, opcode differential tests, and 3-way verified_evm differential tests
zig build && zig build test-opcodes && zig build test-integration -Dtest-filter='verified_evm'
```
