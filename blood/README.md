# Guillotine in Blood (FAILED · DEPRECATED)

> [!CAUTION]
> **Experiment failed and deprecated (2026-12-28).** Do not use, extend, or build on this package.
>
> Measured performance was **4×–24× slower than Zig Guillotine (with JIT disabled)** across every benchmarked loop and transaction (12×–20× slower on core opcode loops, ~23× slower on repeated calls, and 0.532 s vs. 0.0218 s on the 117,158-call probe; see [RESULTS.md](RESULTS.md#final-paired-run)), while 34% of Osaka state tests remained unsupported and the Blood `v0.0.19` compiler remained pre-alpha with documented ownership-check gaps. All Blood experiments across the portfolio were discontinued on 2026-12-28. Zig remains the sole engine for Guillotine.

This archived experimental package executes EVM frames and whole transactions under Osaka rules. Callers supply its inputs and any initial state. Keep the existing Guillotine build as the reference for validation. [RESULTS.md](RESULTS.md#final-paired-run) records the latest timings. See the [migration plan](MIGRATION.md) for the closed decision record.

Do not use this package for live transactions. The [compiler release](https://github.com/anomalyco/blood/blob/v0.0.19/README.md) is pre-alpha and documents gaps in its ownership checks.

## Scope

| Export | Runs | Opcode bytes |
| --- | --- | ---: |
| `blood_evm_exec_raw` | One frame without state | 111 |
| `blood_evm_exec_storage` | One frame with storage | 115 |
| [`blood_evm_exec_ctx`](CONTEXT.md) | One frame with accounts, block context and logs | 140 |
| [`blood_evm_exec_tx_frame`](CALLS.md) | The first frame of a transaction and every nested call and creation | 149 |
| [`blood_evm_exec_tx`](TX.md) | A whole type 0, 1 or 2 transaction, with admission, fees and refunds | 149 |

The [raw opcode table](src/vm_opcodes.blood) includes all 26 [word operations](src/word_eval.blood), stack manipulation, calldata and code copies, memory including MCOPY, Keccak-256, jumps, STOP, RETURN and REVERT. The [storage frame](src/host.blood) adds SLOAD, SSTORE, TLOAD and TSTORE. The context frame adds 25 account, block, transaction and log opcodes. The nested entry point adds RETURNDATASIZE, RETURNDATACOPY, CREATE, CALL, CALLCODE, DELEGATECALL, CREATE2, STATICCALL and SELFDESTRUCT.

A jump may land only on a JUMPDEST outside PUSH data. Gas bounds the execution loop. Each frame gets a fresh stack. Transaction frames share immutable account code by index. The first JUMP or JUMPI builds its destination map, which lives until the journal drops the code. Standalone frames and init code build their own maps. The [basic block analyzer](src/core_block.blood) runs in tests only.

| Status | Meaning |
| --- | --- |
| 0 | Success, including falling off the end of code |
| 1 | REVERT with remaining gas and return data |
| 2 | Out of gas |
| 3, 4 | Stack underflow or overflow |
| 5, 6 | Invalid jump or opcode |
| 7 | Memory limit exceeded |
| 8 | Malformed input, bad buffer size or internal error |
| 9 | Unsupported by the selected entry point |
| 10 | Write protection in a static frame |
| 11 | Invalid transaction, from `blood_evm_exec_tx` only. Nothing ran and no state changed. |

Statuses 8 and 9 mean the run cannot be used as an EVM result. Status 11 means the transaction may not enter the block. [TX.md](TX.md#which-status-is-returned) lists its causes and the order of the checks.

## Limitations

- `blood_evm_exec_tx` refuses blob (type 3) and EIP-7702 (type 4) transactions with status 9.
- Both transaction entry points refuse precompile targets and delegated accounts with status 9. There is no automatic switch to Zig.
- The library trusts the prestate it is given. Missing state gives a wrong result, not an error. List [at least one nonzero slot for every account that has storage](TX.md#accounts-and-slots), even if the transaction does not access it.
- The caller verifies signatures, recovers senders, tracks block gas and applies block-level changes. Blood code that calls `tx_run` directly must also [check the chain ID](TX.md#reuse-from-blood).
- The proofs cover 21 internal functions. They do not cover the interpreter, admission, fee settlement as a whole or the C exports.

## Build and test

Use Anomaly [Blood v0.0.19](https://github.com/anomalyco/blood/tree/v0.0.19) on PATH. Run from the repository root on an admitted host. The Makefile invokes the compiler in its package directory and keeps the generated header next to the library.

```sh
make -C blood check
make -C blood test
python3 -m unittest discover -s blood/fuzz
python3 -m unittest discover -s blood/bench
python3 -m unittest discover -s blood/verify
python3 blood/verify/verify_cache.py
python3 blood/verify/verify_driver.py
```

For local development, `make -C blood lib` builds the library without running proofs.

### Prove

The proofs require clang, LLVM 22 and Z3. Run them once per revision. `blood/out/proved` must not exist.

```sh
mkdir -p blood/out
python3 blood/verify/prove.py --out blood/out/proved
python3 blood/verify/verify_w2.py blood/out/proved/guillotine.ll --pins blood/out/proved/ir_pins.json --report blood/out/proved/storage.json
python3 blood/verify/verify_w2b_ir.py blood/out/proved/guillotine.ll --pins blood/out/proved/ir_pins.json --report blood/out/proved/context.json
python3 blood/verify/verify_w3.py blood/out/proved/guillotine.ll --pins blood/out/proved/ir_pins.json --report blood/out/proved/calls.json
python3 blood/verify/verify_w4.py blood/out/proved/guillotine.ll --pins blood/out/proved/ir_pins.json --report blood/out/proved/tx.json
python3 blood/verify/verify_settlement.py blood/out/proved/guillotine.ll --pins blood/out/proved/ir_pins.json --captured blood/out/proved/guillotine.ll.build-*/captured --report blood/out/proved/settlement.json
```

`prove.py` builds the library and writes a manifest of source, tool, IR and library hashes. The other five commands check the IR from that build. Together they check 21 functions.

| Command | Functions | Subject |
| --- | ---: | --- |
| [`prove.py`](verify/WORDS.md) | 11 | Memory gas, word count and nine 256-bit word operations |
| [`verify_w2.py`](verify/W2.md) | 2 | SSTORE price and Keccak word gas |
| [`verify_w2b_ir.py`](verify/W2B.md) | 3 | Log data gas, block distance and address masking |
| [`verify_w3.py`](verify/W3.md) | 2 | Code deposit price and the EIP-150 gas cap |
| [`verify_w4.py`](verify/W4.md) | 2 | EIP-3529 refund cap and EIP-7623 calldata floor |
| [`verify_settlement.py`](verify/SETTLEMENT.md) | 1 | Gas used, gas left and refund applied |

The [coverage inventory](verify/PARITY.md) compares these proofs with Zig. The [code store](verify/CACHE.md) and [driver](verify/DRIVER.md) proofs use the Python `z3-solver` package. They check handwritten models of shared code, jump maps, rollback and opcode dispatch.

A function is proved for a build only if its command exits 0 on that build. Each linked page gives the covered input range and what is not proved. The [trust boundary](verify/README.md#trust-boundary) applies to all of them.

### Compare with Zig

Use the library in `blood/out/proved` for fuzzing and benchmarking. This runs the [transaction campaign](fuzz/TX.md) through [`tx_fuzz.py`](fuzz/tx_fuzz.py). Linux uses `.so` in place of `.dylib`.

```sh
zig build shared -Doptimize=ReleaseFast
python3 blood/fuzz/tx_fuzz.py \
  --blood-lib blood/out/proved/libguillotine_blood.dylib \
  --zig-lib zig-out/lib/libguillotine_ffi.dylib \
  --seed 20261222 --count 10000 --out /tmp/tx-failures.jsonl
```

The other campaigns cover [the raw frame and word operations](fuzz/README.md), [storage](fuzz/STORAGE.md), [context and logs](fuzz/CONTEXT.md) and [nested calls](fuzz/CALLS.md). Each page lists what its comparison cannot see. The [benchmark](bench/README.md) requires the same artifacts and compares every timed result.

## Calling the library

Use the generated `guillotine_blood.h`. Each slice is a pointer followed by its element count. Honor the header's alignment, lifetime and non-aliasing requirements. Check the runtime trap record after each call before interpreting a zero return as success.

* `blood_memory_gas_cost` takes a count of 32-byte words and returns the total expansion cost from empty memory, saturating at the largest unsigned 64-bit integer. `blood_word_count` rounds a byte count up to whole words.
* `blood_u256_op` takes a byte opcode, three 32-byte big-endian inputs and a 32-byte output. The first input is the top of the EVM stack. Supply all three even for unary and binary operations.
* `blood_evm_exec_raw` takes code, calldata, a frame gas budget, an output buffer and a two-element array of unsigned 64-bit integers. It writes the output length followed by gas left. The caller supplies frame gas after transaction costs. A too-small buffer produces status 8.
* [`blood_evm_exec_storage`](src/host_abi.blood) runs a fresh frame at address `0x1234`. Pass a static flag of 0 or 1, a random 16-byte seed and distinct 64-byte records containing a big-endian 32-byte key and a 32-byte value. Missing keys start at zero. On success the caller sees updates to the listed slots only. Reverts and faults restore the initial values. Three metadata words hold return length, frame gas left and the refund before transaction limits.
* [`blood_evm_exec_ctx`](CONTEXT.md) accepts a frame configuration and accounts, and writes logs and storage updates.
* [`blood_evm_exec_tx_frame`](CALLS.md) accepts a frame configuration, accounts and the storage of any number of accounts. It runs nested calls, creations and SELFDESTRUCT, and on success writes the poststate and logs. The caller subtracts intrinsic gas first and settles fees afterwards.
* [`blood_evm_exec_tx`](TX.md) accepts a block, a decoded transaction with its recovered sender, and the prestate. It validates the transaction, charges intrinsic gas, runs it, applies the refund cap and calldata floor, and pays the coinbase. It writes the poststate even when execution reverts or halts.
* The stack holds at most 1,024 words. The highest permitted exclusive end offset of a nonempty memory range is 0xffffff. Empty ranges ignore their offsets. See the [ownership notes](../MEMORY.md).
