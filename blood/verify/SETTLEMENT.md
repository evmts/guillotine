# Compiled gas settlement proof

`verify_settlement.py` checks `tx_settle_gas` in the LLVM IR of the Blood library, using Z3. It covers every combination
of the four `u64` inputs: `gas_limit`, `exec_gas_left`, `refund_raw` and `floor`.

Let `spent = max(gas_limit - exec_gas_left, 0)`. The checks are:

| Result | Exact value |
| --- | --- |
| `refund_applied` | `min(refund_raw, floor(spent / 5))` (EIP-3529) |
| `gas_used` | `min(max(spent - refund_applied, floor), gas_limit)` (EIP-7623) |
| `gas_left` | `gas_limit - gas_used` |

- The function always returns. It never traps, and has no undefined behavior or poison in the normalized IR.
- Eight more properties state the same rules without division or the definitions above, except `spent`. Examples are
  `gas_used + gas_left = gas_limit`, `5 * refund_applied <= spent`, and `gas_used >= floor` when `floor <= gas_limit`.
  Unit tests check that together they allow only one result, and that dropping any one of them allows a wrong result.
  Those tests use integers from 0 to 2^64 - 1, where the problem is linear; the bit-vector form times out. A separate
  test proves that no bit-vector operation in the specification wraps, so both forms mean the same. The checks on the
  compiled code use bit vectors.

Only a report with `"passed": true` establishes this, and only for the IR it hashes. This file records no results.

## Run

From the repository root, with Python 3.10+, Blood, clang, LLVM `opt` and `z3`:

```sh
python3 -m unittest blood/verify/test_settlement.py
python3 blood/verify/prove.py --out /tmp/newdir
python3 blood/verify/verify_settlement.py /tmp/newdir/guillotine.ll --pins /tmp/newdir/ir_pins.json \
  --captured /tmp/newdir/guillotine.ll.build-*/captured --report /tmp/newdir/settlement.json
```

The run fails unless:

- The IR and `verify_ir.py` have the hashes in the pins.
- The IR defines `tx_settle_gas` and `tx_refund_cap` exactly once each.
- `--captured` holds every module that the pins list, and every copy of the two functions that clang may inline matches
  the linked definition. `verify_ir.py` makes this comparison during capture for the names in its `PROOF_TARGETS`, which
  lacks `tx_settle_gas`. This verifier calls the same code for both names.

Without `--captured`, the report still shows the checks under `functions`, but `passed` is false and the exit code is 1.
An existing report is deleted before any input is read. `prove.py` does not run this verifier or pin its result.

## How the proof works

`verify_ir.py` translates the code. It rejects functions that return three fields, so `verify_settlement.py` extends it
in subclasses with one type, `{ i64, i64, i64 }`, in three places: a function header, `insertvalue` and `ret`. Any other
use of that type is unmodelled and fails the proof. No shared verifier file changes.

Each check is a separate query for inputs that break it. A solver timeout fails the run. Two tests guard against an
empty proof:

- The encoding must refute eight false claims, such as `gas_used >= floor` for every input.
- Every instruction the runner can change is changed, one at a time, and each mutant must be refuted. The mutations are
  those of `verify_ir.py`, a larger divisor, swapped `select` arms, swapped branch targets, and a wrong field index.

The unit tests use handwritten IR. They test the verifier and prove nothing about the compiled library.

## Not proved

- That `tx_run` passes the right arguments in the right order, or uses the returned fields correctly. Tests must cover it.
- That the floor and the refund counter passed in are correct. `verify_w4.py` covers only the floor's price formula.
- That the capture directory is complete. The pins list the linked modules, not the others, so a deleted file that held
  only copies goes unnoticed. Adding `tx_settle_gas` to `PROOF_TARGETS` moves the comparison into the build and closes this.
- Balances, fee payments, rollback and the C ABI.

The trust assumptions of [README.md](README.md#trust-boundary) apply here too.
