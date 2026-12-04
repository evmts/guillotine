# Guillotine ↔ `ethereum/EthLib` Formal Verification Audit Guide

This document is the reviewer guide for `GuillotineEthLib`: a machine-checked Lean 4 (`v4.35.0`) refinement proof connecting Guillotine's actual **Zean-lifted Zig 0.17.1** non-JIT EVM interpreter (`src/core/verified_evm*.zig`) directly to the canonical Ethereum Foundation Lean 4 EVM specification (**`ethereum/EthLib`**, `EthLib.Execution.Evm.step .fusaka`).

An external Lean reviewer does **not** need to read the ~34,000 lines of proof tactics to audit what is proved. Everything that affects soundness sits in:

1. **Pinned dependencies** ([`lakefile.toml`](../lakefile.toml))
2. **Zean AIR capture & correspondence check** ([`zean.json`](../../../zean.json), `zean . --check`, and `GuillotineZean.EvmStep.Generated.functions_correspondence`)
3. **The 251-line connecting specification** ([`RefinementSpec.lean`](RefinementSpec.lean))
4. **The top-level theorem statements** ([`StepRefinement.lean`](StepRefinement.lean))
5. **The kernel axiom audit** ([`GuillotineEthLib.lean`](../GuillotineEthLib.lean))

---

## 1. Pinned Toolchain & Specification Commits

| Component | Repository / Version | Pinned Commit / Version |
|---|---|---|
| Canonical EVM Spec | `ethereum/EthLib` (`EthLib.Execution.Evm`, `Fork.fusaka`) | `a0d55cbc4c108f94db1f32ed014637f362af87bc` |
| Zig AIR → Lean Lifter | `okcontract/zean` (`v0.2.1`) | `68f76f88e57704c54c64f8885fbe44f27fe4019f` |
| Proof Assistant | Lean 4 | `leanprover/lean4:v4.35.0` |
| Compiler (AIR source) | Zig | `0.17.1` (`ReleaseFast` capture, `after-sema-before-legalize`) |

---

## 2. What Is Proved (End-to-End Statements)

All 28 functions in `GuillotineZean.EvmStep.Generated.functions` (captured directly from `src/core/verified_evm.zig`, `src/core/verified_evm_ops.zig`, `src/core/verified_evm_mem.zig`, and `verify/zean/evm_step.zig`) are proved with **zero `sorry`** and **zero custom axioms** (only Lean's standard logical axioms: `propext`, `Classical.choice`, `Quot.sound`).

### 2.1 Single-Step Refinement (`fn_evm_step`, id 25)

In [`StepRefinement.lean`](StepRefinement.lean):

```lean
theorem zig_evm_step_refines_ethlib (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_step (stepArgs b) st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 4096
```

A fuel-indexed `MemoryCallMachine.run` corollary (`zig_evm_step_run_refines_ethlib`) is also proved.

### 2.2 Multi-Step Execution Loop Refinement & Guaranteed Termination (`fn_evm_run`, id 27)

In [`StepRefinement.lean`](StepRefinement.lean):

```lean
inductive EthLibRunRel : Evm .fusaka Nat → Evm .fusaka Nat → Prop where
  | refl (e : Evm .fusaka Nat) : EthLibRunRel e e
  | step {e e1 e2 : Evm .fusaka Nat} :
      EthLib.Execution.Evm.step .fusaka e = .ok (.next e1) →
      EthLibRunRel e1 e2 →
      EthLibRunRel e e2

theorem zig_evm_run_refines_ethlib (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    ∃ status after eLast sLast,
      status < 256 ∧
      status ≠ statusRunning ∧
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      EthLibRunRel e eLast ∧
      FrameRel sLast b eLast 4096 ∧
      StepOutcomeRel sLast after b status eLast 4096
```

Termination is proved by strong induction on `EthLib.Execution.Evm.measure` (`2 * e.gas + e.running.toNat`) using EthLib's `EthLib.Execution.Evm.step_decreases .fusaka`. A fuel-indexed corollary (`zig_evm_run_fuel_refines_ethlib`) is also proved.

### 2.3 Complete Fusaka/Osaka 256-Opcode Partition

`GuillotineEthLib.StepBase.fusaka_opcode_partition` (`decide +kernel` over all `Fin 256`) certifies that `verified_evm.evmStep` classifies every byte `0x00..0xff` identically to `EthLib.Execution.Evm.Op.ofByte .fusaka`:

- **Verified in-kernel (117 opcodes + implicit OOB `STOP`)**:
  - Halting: `STOP` (`0x00`), implicit OOB `STOP` (`pc ≥ code.size`), `RETURN` (`0xf3`), `REVERT` (`0xfd`), and every invalid opcode byte (`Op.ofByte .fusaka byte = none`).
  - Arithmetic (`0x01..0x0b`): `ADD`, `MUL`, `SUB`, `DIV`, `SDIV`, `MOD`, `SMOD`, `ADDMOD`, `MULMOD`, `EXP` (including Fusaka byte-length gas), `SIGNEXTEND`.
  - Comparison & Bitwise (`0x10..0x1e`): `LT`, `GT`, `SLT`, `SGT`, `EQ`, `ISZERO`, `AND`, `OR`, `XOR`, `NOT`, `BYTE`, `SHL`, `SHR`, `SAR`, `CLZ` (EIP-7939 / Osaka-Fusaka).
  - Stack (`0x50`, `0x5f..0x9f`): `POP`, `PUSH0..PUSH32`, `DUP1..DUP16`, `SWAP1..SWAP16`.
  - Control Flow (`0x56..0x5b`): `JUMP`, `JUMPI`, `PC`, `MSIZE`, `GAS`, `JUMPDEST`.
  - Memory (`0x51..0x53`, `0x5e`): `MLOAD`, `MSTORE`, `MSTORE8`, `MCOPY` (EIP-5656, overlapping forward/backward moves).
  - Call/Code/Return Data (`0x35..0x39`, `0x3d..0x3e`): `CALLDATALOAD`, `CALLDATASIZE`, `CALLDATACOPY`, `CODESIZE`, `CODECOPY`, `RETURNDATASIZE`, `RETURNDATACOPY` (including EIP-211 out-of-bounds halt).
- **Delegated to host boundary (`statusHostOp = 10`, caller heap bit-for-bit unchanged)**:
  - `KECCAK256` (`0x20`), environment/account/block queries (`0x30..0x34`, `0x3a..0x3c`, `0x3f`, `0x40..0x4a`), storage & transient storage (`0x54`, `0x55`, `0x5c`, `0x5d`), logs (`0xa0..0xa4`), calls/creates/selfdestruct (`0xf0..0xf2`, `0xf4`, `0xf5`, `0xfa`, `0xff`).

### 2.4 Standalone Kernel Equivalences & JUMPDEST Analysis

In addition to the 28-function `EvmStep` call-machine refinement, `GuillotineEthLib` proves direct Zean-lifted Zig AIR → EthLib equivalences for standalone kernels (`CoreOps`, `WordOps`, `WordOpsExt`, `WordOpsClz`, `LoopOps`, `JumpDestLoop`), including `mark_jump_dests_eq_ethlib` which proves Guillotine's `markJumpDests` loop computes the exact `EthLib.Execution.Evm.validJumpDestinations` bitmap required by `FrameRel.jdConsistent` / `FrameRel.jdEq`.

---

## 3. Reviewer Walkthrough of `RefinementSpec.lean` (251 LOC)

Reviewers should inspect [`RefinementSpec.lean`](RefinementSpec.lean) line by line to check for vacuity or overly weak postconditions:

1. **Concrete memory layout (`FrameBuffers`, `regPtr`, `stackPtr`, `*BytePtr`, lines 54–105)**:
   Maps the 7 raw Zig pointers (`regs: [*]u64`, `stack: [*]u256`, `mem: [*]u8`, `code: [*]const u8`, `validJd: [*]const u8`, `calldata: [*]const u8`, `returndata: [*]const u8`) to Zean's typed memory addresses (`u64` stride 8B, `u256` stride 32B, `u8` stride 1B).
2. **Abstraction invariant (`FrameRel`, lines 143–208)**:
   - Explicit bounds: `e.pc < 2^32`, `e.gas < 2^64`, `e.memory.size % 32 = 0`, `e.memory.size ≤ b.memCap ≤ 0xFFFFFF`, `b.memCap % 32 = 0`, `e.code.size ≤ 0xFFFFFF`, `e.message.data.size < 2^32`, `e.returnData.size < 2^32`.
   - Live typed Zean memory regions for all 7 buffers, with pairwise disjointness between mutable allocations (`regs`, `stack`, `mem`) and all read-only buffers.
   - Exact LIFO stack correspondence: Zig `stack[sp - 1 - i]` = EthLib `e.stack.val[i]` for all `i < e.stack.val.length`.
   - Exact byte-for-byte correspondence for `memory`, `code`, `validJumpDestinations`, `calldata`, and `returndata`.
   - Stack allocation headroom: `s.nextAddress + 4096 < Memory.addressLimit` (Zean's `.reuse` resource policy reclaims callee stack allocations on return).
3. **Step outcome relation (`StepOutcomeRel`, lines 217–250)**:
   - `statusRunning (0)`: `EthLib.Execution.Evm.step .fusaka e = .ok (.next e')` AND full `FrameRel s' b e' headroom` is re-established.
   - `statusStop (1)`: `step = .ok (.next e')`, `e'.running = false`, `e'.error = none`, `e'.output = .empty`, and Zig `regs[regGas] = e'.gas`.
   - `statusRet (2)` / `statusRevert (3)`: `step = .ok (.next e')`, `e'.running = false`, `e'.error = none` (resp. `some .revert`), `regs[regGas] = e'.gas`, `regs[regOutOffset] = off`, `regs[regOutSize] = sz`, and `MemSliceEq s' b off sz e'.output` (byte-for-byte output match).
   - `statusHostOp (10)`: `e.pc < e.code.size`, `isHostByte (byteAt e.code e.pc) = true`, `FrameRel s' b e headroom`, AND `CallerHeapUnchanged s s'` (zero caller-heap side effects before handing off to host).
   - `statusMemCapExceeded (11)`: `FrameRel s' b e headroom` AND `CallerHeapUnchanged s s'` (zero caller-heap side effects, allowing the caller to grow `mem` past `b.memCap` and retry the step).
   - Any other status (`4..9`: OOG, stack underflow/overflow, invalid jump, invalid opcode, `RETURNDATACOPY` OOB): `∃ err, step .fusaka e = .error err ∧ ¬ err.aborts` AND `regs[regGas] = 0`.
   - **Notable subtlety for reviewers**: In the exceptional-halt branch (`4..9`), `StepOutcomeRel` asserts that `step` returned a non-aborting `.error err` and that Zig zeroed remaining gas (`regs[regGas] = 0`), matching EVM consensus semantics where all exceptional halts are observationally indistinguishable at the frame boundary (consume all gas, revert state changes, empty return data). It does **not** assert bijection between Zig's internal diagnostic codes `4..9` and EthLib's `EvmError` constructors (though each dispatcher proof actually derives the matching EthLib `EvmError` constructor).

---

## 4. Complete `#audit_proof` Inventory (104 Kernel-Audited Theorems)

[`verify/lean/GuillotineEthLib.lean`](../GuillotineEthLib.lean) runs Zean's `#audit_proof` command over:

- **30 AIR decoding correspondence certificates** (`EvmStep.Generated.functions_correspondence` covering all 28 functions + 27 `EvmWordOps` + 3 `EvmLoopOps`).
- **43 standalone kernel equivalence theorems** (`CoreOps` 14, `WordOps` 19, `WordOpsExt` 5, `WordOpsClz` 2, `LoopOps` 2, `JumpDestLoop` 1).
- **31 full EVM step & run refinement theorems** covering every single function id `0..27` in `EvmStep.Generated.functions`:
  - `StepBase`: `fusaka_opcode_partition`, `call_haltError` (0), `call_chargeGas` (1)
  - `StepPureOpsA`: `call_opSdiv` (2), `call_opSmod` (3), `call_opAddmod` (5), `call_opSignextend` (9), `call_opSar` (12)
  - `StepPureOpsB`: `call_opMulmod` (6), `call_opExpByteLen` (7), `call_opExp` (8), `call_opClz` (11)
  - `StepArithCmp`: `call_stepArithBasic` (4), `call_stepArithExt` (10)
  - `StepCmpBitwise`: `call_stepCmpBitwise` (13)
  - `StepStackCtrl`: `call_loadBeWord` (14)
  - `StepStack`: `call_stepStack` (15)
  - `StepCtrl`: `call_stepControlFlow` (16)
  - `StepMemHelpers`: `call_chargeGasAndGrowMem` (17), `call_storeBeWord` (18), `call_memmoveBytes` (19), `call_copyFromBufZeroPadded` (22)
  - `StepMemData`: `call_stepMcopy` (20), `call_stepMemory` (21)
  - `StepDataOps`: `call_stepDataOps` (23)
  - `StepRefinement`: `call_evmStep` (24), `zig_evm_step_refines_ethlib` (25), `zig_evm_step_run_refines_ethlib` (25), `call_evmRun` (26), `zig_evm_run_refines_ethlib` (27), `zig_evm_run_fuel_refines_ethlib` (27)

---

## 5. Trusted Computing Base (Explicit Assumptions)

A proof is only as strong as its trusted base. We trust:

1. **Lean 4.35.0 kernel** (`lean` type checker + `decide +kernel`).
2. **`ethereum/EthLib` (`a0d55cbc...`)** as a faithful formalization of the Ethereum Fusaka/Osaka EVM specification.
3. **`okcontract/zean` (`v0.2.1`, `68f76f88...`)**:
   - Its Zig 0.17.1 AIR capture hook (`after-sema-before-legalize`) and JSON schema decoder.
   - Its Lean `MemoryCallMachine` / `MemoryAir` / `Scalar` operational semantics (including `ResourcePolicy.reuse` stack reclamation).
4. **Zig 0.17.1 backend / LLVM codegen**: Zean captures AIR before LLVM legalization and native code generation; backend miscompilations in Zig/LLVM are outside scope.
5. **Caller buffer contract**: The host invoking `verified_evm.evmStep` / `evmRun` must supply valid, disjoint, aligned buffers satisfying `FrameRel`, handle `statusMemCapExceeded` by growing `mem` and retrying, and execute host opcodes (`statusHostOp`) faithfully against EthLib's state/call/create/log/keccak semantics.

---

## 6. Explicit Non-Claims (What This Proof Does NOT Cover)

To avoid overstating our guarantees, this verification explicitly does **NOT** prove:

- **Tier 1 TCO dispatch schedule (`src/frame/frame.zig`, `src/preprocessor/dispatch.zig`, fused synthetic handlers)**: Guillotine's high-throughput production interpreter uses a preprocessed dispatch schedule with fused superinstructions. Only `src/core/verified_evm*.zig` is directly lifted and proved against EthLib; equivalence between `verified_evm` and `DefaultEvm`/`MinimalEvm` is currently checked by differential tests and fuzzing, not Lean proof.
- **Tier 2 native JIT (`src/jit/`)**: The AArch64 / x86_64 register-allocated JIT emits native machine code at runtime. Verifying it would require formal AArch64 + x86_64 ISA semantics and OS/W^X memory models in Lean 4, which are out of scope.
- **Host-boundary opcodes & multi-frame call tree**: `KECCAK256`, state/storage/transient-storage access, warm/cold EIP-2929 accounting, logs, `CALL`/`STATICCALL`/`DELEGATECALL`/`CALLCODE`/`CREATE`/`CREATE2`/`SELFDESTRUCT`, and transaction/block envelope rules live outside `verified_evm` (handled by the enclosing host `Evm`).
- **Precompiles (`lib/voltaire`)**: Rust/C FFI cryptographic precompiles (ecrecover, sha256, ripemd160, modexp, bn254, blake2f, kzg, bls12-381) are outside Zean's Zig AIR model.

---

## 7. How to Reproduce Independently

```bash
# 1. Verify fresh Zig 0.17.1 AIR matches committed Generated.lean across all 9 Zean clients (zero drift)
zean . --check --toolchain <path-to-zig-0.17.1-toolchain-report.json>

# 2. Build and kernel-audit all 104 theorems in GuillotineEthLib (Lean v4.35.0)
lake -d verify/lean build GuillotineEthLib

# 3. Run Zig build, opcode differential tests, and verified_evm vs MinimalEvm differential tests
zig build && zig build test-opcodes && zig build test-unit -Dtest-filter='verified_evm'
```
