# Nested call fuzzer

Runs one frame, with every call and creation it makes, on `blood_evm_exec_tx_frame` and on the Zig C ABI. It exits with code 1 when they disagree about success, gas, refund, output, logs, storage, balances, nonces or code.

Run from the repository root:

```sh
python3 -m unittest discover -s blood/fuzz -p 'test_call*.py'    # harness checks, no library needed
python3 blood/fuzz/call_fuzz.py --blood-lib /tmp/libguillotine_blood.dylib \
  --zig-lib zig-out/lib/libguillotine_ffi.dylib --seed 20261222 --count 10000 \
  --out /tmp/call-failures.jsonl --max-failures 3
```

`README.md` gives the build commands. `--count` counts seeded cases; the fixed cases always run first, unless `--replay FILE` replaces both. Mismatches go to `--out`, one JSON case per line. If the process crashes, `<out>.inflight` holds the case that was running.

[../CALLS.md](../CALLS.md) defines the buffers. The harness needs the ABI with seven `meta` words and a separate `slots_out`.

## How the results are compared

Blood runs a frame and Zig runs a transaction. Each case runs in both ways that `CONTEXT.md` describes, with separate Blood runs for each:

| Call | Shows |
|---|---|
| Direct transaction, twice | Settled gas. The second run adds an access list of unrelated addresses, which exposes the exact refund |
| Through a wrapper contract | The frame's own gas |

Both also compare output, logs and state. The gas price and base fee are zero, so balances after the transaction are those after the frame. When the frame fails, Blood reports no state. The harness then expects the state from before the transaction, with the sender's nonce raised.

An empty account and an absent one compare as equal (EIP-161), and so do a zero slot and an absent one.

### State that nobody listed

Each engine's complete state is compared. Nothing is listed on a second try, so an unlisted recipient or slot that only one engine reports fails the case.

| Engine | State comes from |
|---|---|
| Blood | `accounts_out` and `slots_out` |
| Zig | The getters, read for every listed, dumped or accessed account and slot |

The Zig state dump leaves out empty accounts together with their storage, so the harness also reads every address and slot in the result's access lists. It stops if the dump and the getters disagree.

## Checks on every Blood run

- Listed records come first, in input order, once each. An unlisted record must not be repeated, empty or zero.
- The inputs are unchanged. The 64 bytes after each reported result, the 64 bytes after each buffer, and the word after `meta` are unwritten.
- A failed frame reports no state, logs or refund.
- A second hash map seed gives the same result, with unlisted records in the same order.
- Leaving zero slots and empty accounts out of the input gives the same final state.

## Checks before fuzzing

- 29 wrong versions of one result are injected. They cover status, gas, refund, output, logs, a nested write, the balance, nonce and code of the caller, callee and created account, and unlisted recipients and slots that are missing, wrong or invented. The comparison with Zig must notice each. Two more add an empty account and a zero slot, which must also be noticed.
- Blood must refuse malformed input, and each of the four result buffers when it is one byte short, with and without unlisted records. A refusal must not change any buffer except `meta`.
- All four call opcodes must return status 9 for each Osaka precompile and for delegated code, from the root and from a nested frame that has already written, and also when the gas cannot pay for the access. Addresses 0, 0x12, 0xff and 0x101 must not.
- 1,025 frames may be active and no more. One chain counts its frames and has its gas worked out by hand. The others start a CALL, CALLCODE, DELEGATECALL, STATICCALL, CREATE or CREATE2 from frame 1,024, which must succeed, and from frame 1,025, which must fail without an effect.

The depth cases use 2^40 gas, because the 63/64 rule leaves too little of an Osaka transaction's 2^24. Zig runs them on Cancun, which has no such cap and prices every opcode they use the same.

Status 8 or 9 in any fuzz case is a failure. No case is skipped for being unsupported.

## Inputs

| Input | Checked against |
|---|---|
| Value call, nested clear with a log, child revert, CREATE, create and destroy in one transaction | Gas, refund and state worked out by hand, and Zig |
| Unlisted recipients of CALL and SELFDESTRUCT, a slot written by init code, a computed mapping slot, a slot set and cleared, reads alone | Gas, refund and state worked out by hand, and Zig |
| Unlisted effects undone by a revert | State worked out by hand, and Zig |
| Mapping slots that depend on the caller | Zig |
| Each call opcode on 14 callees, with affordable and unaffordable value; each callee under a parent that reverts or halts, in static frames, and under a failing root | Zig |
| Calls to funded, absent and codeless accounts; gas requests around the stipend and the 63/64 cap; return data copies up to and past the end | Zig |
| Reentrancy guarded by a transient slot; mutual recursion until gas runs out | Zig |
| CREATE and CREATE2 of 14 init codes, including 24,576 and 24,577 bytes of code and an `0xef` prefix; collisions by nonce, code and storage; init code of 49,152 and 49,153 bytes; creator nonces up to the maximum | Zig |
| Contracts created, destroyed, paid and called in one transaction, also when the destruction is undone | Zig |
| Seeded sets of four contracts that call, create and destroy each other, and write fixed and computed slots | Zig |

## Limits

- Osaka only, apart from call depth, with fixed block values. `ctx_fuzz.py` varies those.
- Zig reports success or failure, not the reason, so the kind of halt in a seeded case is not compared.
- Precompile and delegated targets have no Zig comparison, because Blood refuses them.
- Creation transactions and EIP-2930 access lists are not covered, because the Blood ABI does not accept them.
- State that Zig changes without dumping it or naming it in an access list is invisible, unless Blood reports it or the case lists it.
- A stray write more than 64 bytes past a reported result, but inside the buffer, is invisible.
- Balance sums stay far below 2^256, so transfer overflow is not covered.
- Shrinking shortens the root code only.
