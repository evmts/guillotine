# Guillotine in Blood

This experimental package executes EVM frames under Osaka rules. Callers supply its inputs and any initial state. Keep the existing Guillotine build as the reference for validation.

## Scope

The [raw opcode table](src/vm_opcodes.blood) covers 111 opcode bytes under Osaka rules. It includes all 26 [word operations](src/word_eval.blood), stack manipulation, calldata and code copies, memory including MCOPY, Keccak-256, jumps, STOP, RETURN and REVERT. A jump may land only on a JUMPDEST outside PUSH data. Gas bounds the execution loop. The interpreter rebuilds its destination map and stack for each call. The [basic block analyzer](src/core_block.blood) runs in tests only.

| Status | Meaning |
| --- | --- |
| 0 | Success, including falling off the end of code |
| 1 | REVERT with remaining gas and return data |
| 2 | Out of gas |
| 3, 4 | Stack underflow or overflow |
| 5, 6 | Invalid jump or opcode |
| 7 | Memory limit exceeded |
| 8 | Bad buffer size or internal error |
| 9 | Valid opcode outside the selected entry point |
| 10 | Write protection in a static frame |

Status 9 means the run cannot be used as an EVM result. The [storage frame](src/host.blood) adds SLOAD, SSTORE, TLOAD and TSTORE. The [context frame](CONTEXT.md) adds 25 account, block, transaction and log opcodes, bringing its total to 140. The [nested entry point](CALLS.md) adds the remaining nine opcode bytes, RETURNDATASIZE, RETURNDATACOPY, CREATE, CALL, CALLCODE, DELEGATECALL, CREATE2, STATICCALL and SELFDESTRUCT. It refuses precompiles and delegated execution with status 9. There is no automatic switch to Zig. The raw frame cannot test transaction rollback or fee settlement.

## Build and test

Use Anomaly [Blood v0.0.19](https://github.com/anomalyco/blood/tree/v0.0.19) on PATH. Run from the repository root on an admitted host. The Makefile invokes the compiler in its package directory and keeps the generated header next to the library.

```sh
make -C blood check
make -C blood test
mkdir -p blood/out
python3 blood/verify/prove.py --out blood/out/proved
python3 blood/verify/verify_w2.py blood/out/proved/guillotine.ll --pins blood/out/proved/ir_pins.json --report blood/out/proved/storage.json
python3 blood/verify/verify_w2b_ir.py blood/out/proved/guillotine.ll --pins blood/out/proved/ir_pins.json --report blood/out/proved/context.json
python3 -m unittest discover -s blood/fuzz
python3 -m unittest discover -s blood/bench
python3 -m unittest discover -s blood/verify
```

Use the library in `blood/out/proved` for fuzzing and benchmarking. The [combined verifier](verify/WORDS.md) requires clang, LLVM 22 and Z3. It writes a manifest of source, tool, IR and library hashes. Run it once per revision with a fresh output directory. For local development, `make -C blood lib` builds the library without running proofs.

The [differential campaign](fuzz/README.md) compares both engines and uses Python integers to check word operations independently. The [benchmark](bench/README.md) requires the same artifacts and compares every timed result. The [proof checks](verify/README.md) have a narrower scope than the tests.

## Calling the library

Use the generated `guillotine_blood.h`. Each slice is a pointer followed by its element count. Honor the header's alignment, lifetime and non-aliasing requirements. Check the runtime trap record after each call before interpreting a zero return as success.

* `blood_memory_gas_cost` takes a count of 32-byte words and returns the total expansion cost from empty memory, saturating at the largest unsigned 64-bit integer. `blood_word_count` rounds a byte count up to whole words.
* `blood_u256_op` takes a byte opcode, three 32-byte big-endian inputs and a 32-byte output. The first input is the top of the EVM stack. Supply all three even for unary and binary operations.
* `blood_evm_exec_raw` takes code, calldata, a frame gas budget, an output buffer and a two-element array of unsigned 64-bit integers. It writes the output length followed by gas left. The caller supplies frame gas after transaction costs. A too-small buffer produces status 8.
* [`blood_evm_exec_storage`](src/host_abi.blood) runs a fresh frame at address `0x1234`. Pass a static flag of 0 or 1, a random 16-byte seed and distinct 64-byte records containing a big-endian 32-byte key and a 32-byte value. Missing keys start at zero. On success the caller sees updates to the listed slots only. Reverts and faults restore the initial values. Three metadata words hold return length, frame gas left and the refund before transaction limits. The [storage campaign](fuzz/STORAGE.md) checks gas settlement against Zig.
* [`blood_evm_exec_ctx`](CONTEXT.md) accepts a frame configuration and accounts, and writes logs and storage updates. The [context campaign](fuzz/CONTEXT.md) compares frame gas and transaction settlement separately, including failures that must discard logs.
* The stack holds at most 1,024 words. The highest permitted exclusive end offset of a nonempty memory range is 0xffffff. Empty ranges ignore their offsets. See the [ownership notes](../MEMORY.md).

Do not use this package for live transactions. The [compiler release](https://github.com/anomalyco/blood/blob/v0.0.19/README.md) is pre-alpha and documents gaps in its ownership checks.
