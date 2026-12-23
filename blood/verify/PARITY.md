# Proof coverage in Zig and Blood

Blood does not have proof parity with Zig. Its proofs cover 21 helper functions in one pinned library. Zig has machine-checked refinement of a complete interpreter step and run loop, but only for its verified kernel, and only under assumptions about the host.

The Zig column is a source inventory from 2026-12-23. It identifies theorem statements and documented checks. The Zig Lean and solver suites were not rerun for this inventory.

The Blood column uses the [release manifest](../results/shared-code/ir_pins.json) for `c7168115`, library SHA-256 `9edf46639fafbaa9bec2308bd38ad1e99260669808fe01589587a3905cfc4278`. All seven IR reports passed. The [revised driver](../RESULTS.md#transaction-driver) passed the same compiled proofs and adds a [control flow model](DRIVER.md). The [code store model](CACHE.md) has its own proof and assumptions.

## What each kind of evidence establishes

| Evidence | Bound to | Main limit |
| --- | --- | --- |
| Zig AIR and Lean ([audit guide](../../verify/lean/GuillotineEthLib/AUDIT.md)) | Compiler-captured AIR, with a decoding certificate and AIR hash per function | AIR precedes LLVM. Code generation is trusted. |
| Zig IR pairs ([verifier](../../verify/llvm/llvm_ir_verify.py), [exports](../../verify/zig/verify_exports.zig)) | ReleaseFast LLVM IR of a proof harness | Loop-free functions only. Shows `_ref` equals `_fast`, not that the engine calls either. |
| Zig SMT ([suite](../../verify/smt/run_smt_suite.py)) | Handwritten models. Where a source function is named, a hash of its text must match. | A pin detects source drift. It does not prove that the model matches the source. |
| Zig Lean models ([GuillotineVerify](../../verify/lean/GuillotineVerify/)) | Handwritten Lean definitions | No extraction from Zig code |
| Blood IR and Z3 ([README](README.md)) | LLVM IR captured from the library build, normalized by `opt` | No loops and no general memory. `opt`, clang and the linker are trusted. |
| Blood campaigns ([results](../RESULTS.md#shared-account-code)) | The pinned library | Tests, not proofs. The Zig comparison shares this repository's reading of the rules. |

Blood proves compiled IR directly, which is closer to the shipped code than AIR or a handwritten model. Its scope is far smaller.

## Coverage by property

The Blood column uses **P** for a compiled proof, **T** for testing only and **–** for missing or refused behavior.

### Words and gas

| Property | Zig evidence | Blood | Blood gap |
| --- | --- | --- | --- |
| ADD, SUB, AND, OR, XOR, NOT, LT, ISZERO | AIR to EthLib: [`WordOps`](../../verify/lean/GuillotineEthLib/WordOps.lean) | **P** all 256-bit inputs ([report](../results/shared-code/verify_words.json)) | [`eval_op`](../src/word_eval.blood#L25) dispatch, operand order, byte conversion |
| EQ, GT, SLT, SGT | AIR to EthLib: `WordOps` | **T** | `word_slt` uses calls and stack slots, which the word verifier rejects |
| MUL, DIV, MOD | AIR to EthLib: `WordOps` | **T** | Limb products; loops in [Algorithm D](../src/word_divide.blood#L112) |
| SDIV, SMOD, ADDMOD, SIGNEXTEND, SAR | AIR to EthLib: [`WordOpsExt`](../../verify/lean/GuillotineEthLib/WordOpsExt.lean) | **T** | All. The sign test `word_is_negative` alone is proved. |
| MULMOD, EXP | AIR to EthLib: [`LoopOps`](../../verify/lean/GuillotineEthLib/LoopOps.lean) | **T** | Loops, 512-bit product |
| BYTE, SHL, SHR, CLZ, EXP byte length | AIR to EthLib: `WordOps`, [`WordOpsClz`](../../verify/lean/GuillotineEthLib/WordOpsClz.lean) | **T** | All |
| Memory words and quadratic gas | AIR: [`ScalarOps`](../../verify/lean/GuillotineZean/ScalarOps/Proofs.lean); to EthLib: [`CoreOps`](../../verify/lean/GuillotineEthLib/CoreOps.lean) | **P** `word_count` for every `u64`; `memory_gas_cost` for `0..2^37-1` ([report](../results/shared-code/verify_ir.json)) | [`vm_touch`](../src/vm_state.blood#L81): difference, charge, resize |
| SSTORE price | IR pairs over three 256-bit words and the cold flag, calling [`fork_gas.sstoreCost`](../../verify/zig/verify_exports.zig#L563) | **P** all 128 flag sets of `state_sstore_price` ([report](../results/shared-code/storage.json)) | [`state_sstore_cost`](../src/state_gas.blood#L40), which compares the words and builds the flags. Zig is stronger here. |
| 63/64 call gas | Integer [SMT](../../verify/smt/proofs/eip150_all_but_one_64th_bounds.smt2) with no named source; Lean [`Gas`](../../verify/lean/GuillotineVerify/Gas.lean) model | **P** `call_gas_cap` for every `u64` ([report](../results/shared-code/calls.json)) | [`call_gas_forwarded`](../src/call_frame.blood#L111), stipend, surcharges |
| Refund cap and settlement | SMT with no named source; an [IR pair](../../verify/zig/verify_exports.zig#L551) of two formulas written in the harness | **P** `tx_settle_gas` for all four `u64` inputs ([report](../results/shared-code/settlement.json)) | That [`tx_run`](../src/tx_run.blood#L261) passes and uses the values correctly. Blood is stronger here. |
| Calldata floor | [SMT](../../verify/smt/proofs/eip7623_calldata_floor_gas_bounds.smt2) with no named source, up to 2^28 bytes of each kind | **P** price for every `u64` token count ([report](../results/shared-code/tx.json)) | Token-counting loop, intrinsic gas |
| Initcode word gas | [SMT](../../verify/smt/proofs/eip3860_initcode_word_gas_equiv.smt2), pinned source | **T** | `call_initcode_gas` takes a `bool`, which the verifier does not accept |
| Effective gas price | [SMT](../../verify/smt/proofs/eip1559_effective_gas_price_equiv.smt2), pinned source | **T** | [`tx_effective_gas_price`](../src/tx_rules.blood#L110) and upfront costs |
| Code deposit, KECCAK256 word gas, LOG data gas | Not matched to a specific Zig theorem in this audit | **P** `call_deploy_gas`, `vm_keccak_gas` for every `u64`; `ctx_log_data_gas` for `0..0xffffff` | Callers, range checks, sums of charges |
| BLOCKHASH distance, address mask | Address masking: SMT and IR pairs. Distance not matched. | **P** `ctx_block_distance`, `state_address` ([report](../results/shared-code/context.json)) | Hash list lookup; use at every account opcode |

### Execution

| Property | Zig evidence | Blood | Blood gap |
| --- | --- | --- | --- |
| Valid jump destinations | [`mark_jump_dests_eq_ethlib`](../../verify/lean/GuillotineEthLib/JumpDestLoop.lean#L1284): the AIR loop writes exactly EthLib's valid set and leaves other allocations alone | **T** | [`vm_jumpdests`](../src/vm_opcodes.blood#L82), and the lazy map around it |
| One opcode step | [`evm_step_refines_ethlib`](../../verify/lean/GuillotineEthLib/MainTheorem.lean#L51): stack, memory, gas, pc and error class | **T** | All of [`vm_step`](../src/vm.blood#L27), including the opcode tables |
| Run to a halt or host boundary | [`evm_run_refines_ethlib`](../../verify/lean/GuillotineEthLib/MainTheorem.lean#L65), with termination | **T** | Driver loop, gas as a termination measure |
| No memory fault | `evm_run_safe` for the AIR kernel | **T** (AddressSanitizer test run) | Bounds, allocation, ownership |
| Whole frame | [`frame_refines_ethlib_runFrame`](../../verify/lean/GuillotineEthLib/MainTheorem.lean#L116), assuming the host contract | **T** | All |
| Nested calls and creation | [`processMessage_refines_ethlib`](../../verify/lean/GuillotineEthLib/MainTheorem.lean#L250) and `processCreateMessage_refines_ethlib`, assuming the message-system contract | **T** | All |

### State and boundary

| Property | Zig evidence | Blood | Blood gap |
| --- | --- | --- | --- |
| Rollback of accounts, slots, transient storage, code | Handwritten model: [`undoLog_revert_exact`](../../verify/lean/GuillotineVerify/StatefulHost.lean#L198), `nested_frame_revert_exact` | **T** | [`state_revert`](../src/state_journal.blood#L181), [`call_revert`](../src/call_journal.blood#L83) |
| Rollback of warm sets | Handwritten model: [`accessList_revert_exact`](../../verify/lean/GuillotineVerify/StatefulHost.lean#L464) | **T** | Blood keeps warmth inside the slot and account entries, so this model does not fit |
| Rollback of created and destroyed sets | Handwritten model for destroyed accounts; [SMT](../../verify/smt/proofs/created_contracts_revert_monotonic.smt2) on the length of the created list | **T** | Agreement between each map and its key log |
| Storage, account, log and call opcodes | Assumed. The audit guide [excludes](../../verify/lean/GuillotineEthLib/AUDIT.md#7-explicit-non-claims-what-this-proof-does-not-cover) the real host implementation. | **T** | Also unproved in Zig |
| Admission, fees, balance conservation | Price and SELFDESTRUCT arithmetic models | **T** | `tx_run` end to end. No Zig theorem for the whole transaction was found. |
| Keccak-256 | EthLib refinement leaves KECCAK256 to the host; SMT covers a round-level optimization | **T** | Unproved in both |
| Precompiles, delegated code, types 3 and 4 | Selected SMT, IR and Lean arithmetic | **–** | Refused with status 9 |
| C ABI | Selected Zig handle, slice and EVMC models | **T** | Decoding, encoding, trap reporting |

## Zig inventory

### AIR extraction

The capture roots are in [`verify/zean`](../../verify/zean/).

| Module | Captured functions | Theorem family |
| --- | --- | --- |
| [`ScalarOps`](../../verify/zean/scalar_ops.zig) (5) | Alignment, word count, memory gas, fast and reference stack guards | Correctness, monotone gas, fast equals reference |
| [`Word256Ops`](../../verify/zean/word256_ops.zig) (10) | Memory and jump bounds, absolute value, SDIV and SMOD signs, BYTE | Correctness, fast equals reference |
| [`StackOps`](../../verify/zean/stack_ops.zig) (6) | Fused push with ADD, SUB, MUL, AND, XOR; SWAP1 | Correct write to the top of the stack |
| [`JumpBsearch`](../../verify/zean/jump_bsearch.zig), [`BytecodeJumpdest`](../../verify/zean/bytecode_jumpdest.zig), [`MemoryCopy`](../../verify/zean/memory_copy.zig) (1 each) | Search, single-target jump check, byte copy | Loop contract and memory safety |
| [`EvmWordOps`](../../verify/zean/evm_word_ops.zig) (26) | Arithmetic, comparison, bitwise, EXP byte length, memory expansion | Equality with EthLib |
| [`EvmLoopOps`](../../verify/zean/evm_loop_ops.zig) (3) | MULMOD, EXP, jump destination scan | Equality with EthLib |
| [`EvmStep`](../../verify/zean/evm_step.zig) (28, two exported roots) | Dispatch, gas, stack, memory, control flow, copies, run loop | Step, run, frame and message refinement; host contract satisfiability |

This covers `src/core/verified_evm*.zig`. It does **not** cover the fused dispatch engine or the JIT, which are linked to the kernel by differential tests. "Zig is verified" would therefore also be wrong.

### IR and SMT groups

| Group | Relevance to Blood |
| --- | --- |
| Word arithmetic, shifts, sign handling, EXP length | Direct. The specifications can be reused; the proofs cannot. |
| Memory bounds, alignment, word count, memory gas | Direct |
| SSTORE, refund, calldata, fee and initcode gas | Direct |
| Undo log, slot store, transient cache, snapshots | The properties apply. The data structures differ. |
| Stack guards for basic blocks | None today. Blood has [similar helpers](../src/core_block.blood#L106), but only tests call them. |
| Fusions, jump tables, dispatch caches | Only if Blood adds them |
| JIT, Block-STM, layer 2, EVMC, pools | No Blood counterpart |
| Precompile and field arithmetic | Applies when Blood implements precompiles |

### Lean models

| Modules | Subject |
| --- | --- |
| `Arithmetic`, `Bitwise`, `Gas`, `Memory` | Word and gas algebra. The nearest reusable lemmas. |
| `StatefulHost`, `Storage`, `WarmSlotAndBlockSchedule` | Undo, warm sets, SSTORE, storage caches, lazy block schedules |
| `BasicBlock`, `JumpTable`, `Fusions`, `FusionsComplete`, `Superinstructions`, `PerfOptimizations` | Dispatch and optimizations that Blood lacks |
| `JitLower`, `JitRuntime`, `JitVStack`, `BlockSTM`, `PrecompilesL2FFI` | Subsystems that Blood lacks, except parts of the ABI |
| `MemorySafety`, `MemoryAudit` | Zig allocators and pools. Blood ownership needs its own argument. |

[`GuillotineSpec`](../../verify/lean/GuillotineSpec/Evm.lean) is an executable interpreter, not a proof about either engine. It could be a second oracle for Blood. It reports CREATE, CREATE2, BLOCKHASH and precompile calls as unsupported.

## Lazy maps

Two structures still need proofs tied to compiled code.

**Jump maps.** [`CodeStore`](../src/ctx_types.blood#L46) holds each code with an empty map until the first JUMP or JUMPI. Correctness needs four facts:

1. Each map is empty or equals `vm_jumpdests` of the code at the same position.
2. Stored code never changes in place, and [`call_revert_codes`](../src/call_journal.blood#L109) truncates codes and maps together, so new code cannot meet an old map.
3. No revert that leaves a frame active removes the code it runs.
4. Only JUMP and JUMPI read the map. Every other opcode may receive an empty one.

`ctx_map_code` decides whether a map exists by comparing lengths. That is sound only under fact 1. An error here accepts or rejects a jump wrongly, so it changes consensus results and not only speed.

[Tests](../src/call_code_tests.blood) check facts 1 to 3 with fixed cases and random deploys, maps and reverts. They also compare stored with owned code. The [Z3 report](../results/shared-code/cache9.json) establishes the first three facts in a handwritten model. The connection to production code, the fourth fact and the jump scan itself remain open.

The Zig theorem for the jump scan states the right specification for `vm_jumpdests`. The Zig lazy-schedule and code-digest-cache proofs concern other structures and do not transfer.

**State maps.** A slot or account missing from [`State`](../src/state_journal.blood#L60) means all zero and cold, and writing that value removes the entry. A rollback theorem should therefore compare lookups with that default, not map contents. The Zig `StatefulHost` model cannot be reused as is: it logs every write, while Blood skips equal writes, groups current, original, transient and warm values in one entry, and restores code through positions. `SecureMap` itself would be an assumption.

## Closing the gaps

In order. Each step needs refuted mutants, listed assumptions and one library hash shared with the campaigns.

| Priority | Change | Closes |
| --- | --- | --- |
| 1 | Make a single command run and pin every verifier. Preserve the [separate settlement extraction](verify_settlement.py#L263) until the main capture includes its target. | Stale or incomplete evidence |
| 2 | Accept `u8` and `bool` arguments. Prove `vm_support`, `vm_pops`, `vm_pushes` and `vm_static_gas` for all 256 opcodes against a table written from the specification. | Opcode tables, `call_initcode_gas` |
| 3 | Add `U256` stack slots and inlined calls to the word verifier. Prove `state_sstore_cost`, `word_slt`, `call_gas_forwarded`, BYTE, shifts and SIGNEXTEND, then the fee functions. | Most loop-free helpers, and the SSTORE difference with Zig |
| 4 | Model the VM struct, stack and code buffers. Prove one step for ADD, PUSH and JUMPI, with the jump map as an input assumed correct. | Shows whether this tool can reach the interpreter. If not, choose another before continuing. |
| 5 | Prove `vm_jumpdests` with a loop invariant, then the lazy-map facts over store, map and revert. | The assumption in step 4 |
| 6 | Prove `state_revert` and `call_revert` against a lookup model, assuming a `SecureMap` contract. | Rollback |
| 7 | Extend steps to runs by induction on gas. Prove multiplication and division with limb lemmas, probably in Lean from translated IR. | Frames, remaining arithmetic |
| 8 | Prove `tx_run` calls, balances and the C ABI. | Whole transactions |

Steps 2 and 3 extend the present tool. Steps 5 to 7 need loop invariants, which it rejects. A Lean route needs a translator from this IR subset and LLVM semantics for it. Existing Zig proofs supply specifications and lemmas, not results about Blood.

Zig's rollback proofs are about handwritten models, not its real host code. Closing step 6 on compiled Blood would go beyond Zig parity.
