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
| Expanded acceptance suite | 27 of 28 passed on the first expanded run. Concurrent withdrawals from a sufficiently funded contract used two rounds where the test expects one. The test checks balances before the round count. |

## Outstanding checks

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
