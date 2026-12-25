# Verification status

This branch is a work in progress. The results below came from successive development builds on the same
Apple M4 Pro Mac mini. They establish component behavior. No single revision has passed the full suite.

## Checks observed on December 24–25, 2026

| Check | Observation |
| --- | --- |
| Mixed batch example | The GPU and the serial reference agreed on 4,096 receipts and 4,099 accounts. The GPU returned 3,968 successes, 64 reverts and 64 invalid transactions. A second batch with an unsupported transaction left the state unchanged. |
| Device tests | 4 passed, covering dispatch order, compiler diagnostics, data layout and hashing. |
| Arithmetic | 9 device tests passed on the initial implementation, including random and boundary cases for multiword operations. |
| Engine differential tests | 5 passed on a development build, covering restricted resources, retries, suspension, Cancun and Prague. |
| Transaction ordering | All 24 original acceptance tests passed after the retry fix. This includes changes to a slot or account that another transaction observes before the value returns to its initial state. |
| Expanded acceptance suite | 27 of 28 passed on the first expanded run: concurrent withdrawals from a sufficiently funded contract used two rounds where the test expects one, because no kernel emitted the PAY records of rule 13. |

## Payer records (rule 13), on the revision that adds them

Debug host code on the M4 Pro, except where the table says otherwise.

| Check | Result |
| --- | --- |
| `acceptance` | 34 of 34, with the unchanged case above and 6 new ones |
| `txstate` | 1 of 1. The model computes shares in wei and checks each record. The test requires rounded shares. |
| `opcodes` | 50 of 50 |
| `engine_settle`, `engine_state`, `engine_batch`, `engine_regroup`, `engine_schedule` | 3, 5, 2, 2 and 3, all passed |
| `engine_differential` | 5 of 5 |
| `differential` | 5 of 5. The suite did not compile before this revision. |
| Mutants of `acct_covers` | Three of three found: a need that wraps, a share rounded down, no limit at 2^96 |
| Rounding proof | `GpuEvm.Shares` builds with the allowed axioms |
| Fuzzer, ReleaseSafe, interpreter | Osaka 3,052 cases, Prague 500, Cancun 500, Osaka with tight lanes 532. Two failures, both `error.BalanceOverflow` below, both also on `788d4023a`. |
| Compiled tier | Not checked. WETH9 still compiles as a unit. `--engine compiled` ran 60 cases and reported 0 compiled transactions. |

## Outstanding checks

- The Lean modules `Carry`, `Cells`, `Counterexample` and `Rounds` do not build with the pinned toolchain, so the
  axiom audit does not run. They failed before this revision too.
- `error.BalanceOverflow`: a coinbase within one batch of fees of 2^256 wei makes `execute` fail after the
  commit instead of refusing the batch. Replay: `--seed 2350 --count 1 --fork osaka`. No real balance is that large.
- `GE_MUTANT` in `state_records.h` names `tests/differential_mutant.metal`, which does not exist.

- Repeat the expanded acceptance suite, opcode comparisons and generator tests on the same revision.
  Earlier runs included an unexpected precompile result and an overflow in the opcode test generator.
- Exercise the jump destination bitmap guard at contract lengths 29, 30 and 31 modulo 32, with a canary
  immediately after the bitmap. Check the wider group count calculation on 65,536-transaction batches.
  Earlier large batches failed, including an integer overflow during encoding.
- Verify the compiled tier separately from the interpreter. Complete differential fuzzing, official state
  fixtures, and the proof and model checks. Refusals must be counted separately from passes.
- Run the public build commands on a clean checkout. Repeat performance measurements with an idle host.
  See [measurement notes](RESULTS.md).

The example and benchmark accept decoded transactions with a supplied sender. They do not validate an
entire block or calculate a state root.
