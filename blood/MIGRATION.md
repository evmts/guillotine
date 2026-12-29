# Blood migration plan (FAILED · DEPRECATED)

> [!CAUTION]
> **Decision closed (2026-12-28): Failed & Deprecated.** All Blood experiments have been killed. Blood will **not** replace Zig, and this package is frozen as a historical record of the failed experiment. See [RESULTS.md](RESULTS.md#final-paired-run) for the measured 4×–24× slowdown against Zig Guillotine (with JIT disabled).

Blood could replace the Zig engine only when it covered the same transactions, gave the same results, and was fast enough on real blocks. It met none of these in full, and the experiment has been discontinued.

Zig stays the default and the reference throughout. Numeric targets marked *proposed* are starting points; change them only before the measurement they judge.

## Where it stands

As of 2026-12-23, for library SHA-256 `56fbeb9e…3478c`. [RESULTS.md](RESULTS.md) holds the evidence.

| Area | Measured | Missing |
| --- | --- | --- |
| Scope | Osaka transaction types 0, 1 and 2 with a recovered sender | Precompiles, delegated accounts, types 3 and 4, other forks, blocks |
| Official state tests | Of 14,664 Osaka entries: 9,636 passed, 0 failed, 5,003 unsupported, 25 inapplicable | 34% of Osaka entries were unsupported. See the [refusal breakdown](RESULTS.md#diagnostic-replay). |
| Comparison with Zig | 0 mismatches in two transaction campaigns of 10,000 generated and 1,251 fixed cases | Code coverage, long campaigns, any input that Blood refuses |
| Proofs | [21 compiled functions](verify/PARITY.md) and two handwritten Z3 models | Interpreter, admission, balances, rollback, allocation, C ABI |
| Speed | The [revised interpreter](RESULTS.md#final-paired-run) took 0.532 s for the large-call probe. Zig took 0.0218 s. | Real block timings, per-call allocation counts and throughput parity. |

## Order

```
1 close W4 --> 2 explain refusals ----------> 5 full Osaka scope --> 6 blocks --> 8 decide
          \--> 3 opcode speed --> 4 call speed --/                       ^
          \--> 7 fuzzing and proofs, extended with every milestone ------/
```

Speed comes before new scope because precompiles do not change the interpreter's cost, and changing the interpreter later would invalidate more evidence.

## Evidence rules

- Proofs, fuzzing, conformance and timings support one claim only if they name the same library SHA-256.
- A refused case (status 9) is never a pass. Report it next to every pass count.
- A solver timeout is an unproved function.
- Each report gives the source revision, command, exit code, seed, counts and what it cannot see.
- When Blood and Zig disagree, the EIP text and the official fixtures decide. Do not change one engine only to match the other.
- Reduce a suspected compiler defect to a small package with expected and actual output, and fix it in the compiler with a test.

## 1. Close the opt-in transaction entry point (W4)

- [x] `zig build test-opcodes` passes on the revision to land.
- [x] The `call-24k` probe in [TX_BENCH.md](bench/TX_BENCH.md) has a recorded time. It spends the 2^24 gas cap on 117,158 calls to a 24,576-byte contract. Blood took 19.651 seconds, so milestone 4 comes first.
- [x] Every workload in `tx_bench.py` has a report for the library above.
- [x] All 400 Blood tests passed with AddressSanitizer.
- [x] A build with the refund counter and the floor swapped in the call to `tx_settle_gas` fails a test. The settlement proof does not cover its caller.
- [x] [Usage](README.md) and [recorded results](RESULTS.md) include the settlement proof and fixture results.

## 2. Explain every refusal

A separate [diagnostic replay](RESULTS.md#diagnostic-replay) attributed 3,424 of the 3,443 execution-time refusals to nested calls to precompiles and 19 to delegated code. All directory counts matched. The next check is to confirm these targets with an independent trace or the fixture state. A refusal by an opcode or account that Blood claims to support is a defect.

## 3. Reduce the cost of each opcode

Start from a profile of the current library. The arithmetic loop measured about 35 ns per opcode, far more than a 256-bit addition needs, so look at the code around the operation first.

Candidates from reading the source, each unproven until measured:

1. Look up support, stack bounds and static gas in one table instead of separate comparison chains.
2. Dispatch once on an opcode class.
3. Load PUSH immediates as words instead of bytes.
4. Write arithmetic results directly into the stack slot.
5. Check gas and stack bounds once per basic block, with a fallback that keeps the exact status and gas. Try this only if the first four are not enough.

The [flag sweep](RESULTS.md#compiler-flags) found little change across the five loops.

For each candidate, change one thing and time old and new Blood in the same rounds with [`scaling.py`](bench/SCALING.md) or `tx_bench.py`. Keep it if the 95% interval shows a gain on at least one loop and no loop gets more than 3% slower (*proposed*). Record discarded attempts with their numbers.

**Done when**, on one library:

- arithmetic, branches and fixed memory run at least twice as fast as the recorded baseline, and no loop takes more than 8 times as long as default Zig (*proposed*);
- every campaign, official case and proof passes again.

If this misses, publish the new profile before trying anything else. Compare the hottest loop with an equivalent C program to separate our design from the compiler.

## 4. Reduce the cost of each call

The [revised driver](RESULTS.md#transaction-driver) shares immutable code across frames, builds a jump map on first use and drops it on rollback. The measured size ratio was 1.00 and the probe completed in 0.532 seconds. Both meet the proposed timing targets. Allocation counts remain unmeasured.

Each nested call still allocates and clears a 32 KiB stack. Measure allocations before attempting stack reuse. A frame must never read a word left by another frame.

Tests must cover create, then call, then revert; code replaced after a revert; and recursion to the depth limit.

**Done when** the `callee_size_ratio` in `tx_bench.py` is at most 1.5 (*proposed*), allocations per warm call do not grow with code size, and the `call-24k` probe finishes in under 1 second (*proposed*).

## 5. Complete Osaka transactions

Add one group at a time, most frequent refusals first:

| Group | Contents |
| --- | --- |
| Hashes and copies | Identity, SHA-256, RIPEMD-160, BLAKE2F |
| Signatures and modular arithmetic | ECRECOVER, MODEXP, P256VERIFY |
| Curves | BN254, BLS12-381, KZG point evaluation |
| Delegation | EIP-7702: type 4 transactions, delegated senders, recipients and call targets |
| Blobs | ABI fields for blob hashes and the blob fee cap, then type 3 |

The production code for each group must be Blood. Linking the existing Rust or Zig cryptography would be a different scope and needs an explicit decision.

A group is done when:

- its published vectors pass, including malformed input and gas one below the price;
- it matches Zig on generated inputs;
- its worst-case input at the gas cap has a recorded time;
- its refusals in the official tests become passes, with 0 failures.

**Done when** the official Osaka state tests report 0 failed and 0 unsupported. The 25 inapplicable entries stay listed.

## 6. Execute real blocks

- Keep state in memory between transactions instead of copying it through buffers for each one.
- Track block gas, and apply system calls, withdrawals and receipts.
- Replay the same pinned mainnet blocks that the Zig benchmark uses.

**Done when** every replayed transaction has the expected status, gas and logs, every block has the expected post-state root, and a paired timing against default Zig with JIT off reports total time with a 95% interval. This is the first measurement that supports a statement about real speed. Compare with Zig's JIT separately.

Osaka comes first. Each other fork needs its own official tests with 0 failed and 0 unsupported before it counts as covered.

## 7. Extend fuzzing and proofs

This runs alongside milestones 3 to 6. No milestone closes with less coverage than it started with.

### Fuzzing

1. **Measure coverage.** Record which Blood branches each campaign reaches, and explain or cover the rest. Case counts alone say little.
2. **Test sequences.** Run several transactions on the same state and compare every intermediate state. The transaction campaign compares single transactions.
3. **Add an independent engine.** Blood and Zig share this repository and may share a misreading. Use an engine from another project, or the repository's executable Lean specification if it covers the case.
4. **Search with feedback.** Keep inputs that reach new branches, and turn every failure into a fixed regression case.
5. **Run under sanitizers and on Linux.** The recorded campaigns ran on macOS.

**Done when** every reachable branch of the interpreter, journal and transaction code is covered or explained, injected faults in each area are caught, and a campaign of at least 24 hours (*proposed*) on the release library ends with no unexplained mismatch.

### Proofs

Each step needs mutants that the proof refutes, a list of assumptions, and the library hash.

1. **Inventory.** List each property proved for the Zig engine and its Blood counterpart: proved, tested only, or missing. This list defines parity; a function count does not.
2. **Gas and arithmetic.** Prove the remaining word operations, intrinsic gas, and every new helper from milestones 3 to 5. Each fast path must equal the simple version it replaces.
3. **One opcode step.** Prove that stack, gas and status after one step match a written specification, one opcode class at a time. The current verifier accepts neither loops nor general memory, so prototype it on ADD, PUSH and JUMPI first. If those three do not work, record why and choose another tool before going further.
4. **Whole runs.** Extend one step to a complete frame by induction, with gas as the bound.
5. **State.** Prove that a failed frame restores accounts, slots, logs, refunds and warm sets, and that a transaction conserves balances except for the burned base fee and destroyed accounts.

**Done when** the inventory has no missing entry. Until steps 3 to 5 close, describe the engine as having proved helper functions, not as formally verified. Compiler, linker and solver correctness remain assumptions.

## 8. Decide whether Blood replaces Zig — **CLOSED: NO (2026-12-28)**

**Decision (2026-12-28):** Blood will **not** replace Zig, and will **not** be maintained as a second implementation. The experiment is marked **failed and deprecated**, and all Blood projects across the portfolio have been discontinued. Zig remains the default and sole production engine.

Original acceptance criteria (none satisfied at closeout):

- [ ] Official tests: 0 failed and 0 unsupported for every fork that Zig supports in production.
- [ ] Mainnet replay: no difference in status, gas, logs or state root.
- [ ] Speed: at least equal to the Zig configuration it replaces, on whole blocks, with the interval excluding a slowdown.
- [ ] Worst case: no transaction at the gas cap exceeds an agreed time limit.
- [ ] Fuzzing and proof inventory: both parts of milestone 7 are done.
- [ ] Failures are explicit: a runtime trap can no longer look like success. Today a trap returns 0, so callers must read the trap record.
- [ ] The compiler release no longer documents gaps in its ownership checks, or each gap is shown not to affect this package.

If speed or a proof step cannot be reached, keep Blood as an opt-in second implementation for differential testing. That use needs correctness, not speed.
