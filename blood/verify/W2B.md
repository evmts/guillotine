# Compiled context and log proofs

`verify_w2b_ir.py` checks three internal functions in the LLVM IR of the Blood library, using Z3.

| Function | Property | Inputs |
| --- | --- | --- |
| `ctx_log_data_gas(size)` | returns `8 * size` | `0..0xffffff` (`VM_MEMORY_MAX`) |
| `ctx_block_distance(delta)` | returns `delta - 1` for `1..256`, otherwise 256 | every `u64` |
| `state_address(x)` | returns `x mod 2^160` | every 256-bit word |

For each input the proof also shows that the function returns, never traps or overflows, and has no undefined behavior or
poison in the normalized IR. Only a report with `"passed": true` establishes this, and only for the IR it hashes.

## Run

From the repository root, with Python 3.10+, Blood, clang, LLVM `opt` and `z3`:

```sh
python3 -m unittest blood/verify/test_w2b.py
python3 blood/verify/prove.py --out /tmp/newdir
python3 blood/verify/verify_w2b_ir.py /tmp/newdir/guillotine.ll --pins /tmp/newdir/ir_pins.json --report /tmp/newdir/context.json
```

`--pins` is required. The IR must have the `verify_ir` hash in the pins, which ties the result to the source and library
hashes that `prove.py` recorded. `prove.py` does not run this verifier or pin its result.

## How the proofs work

- `verify_w2.py` proves the two `u64` functions. It inlines calls and follows branches.
- `verify_words.py` proves `state_address`, which takes and returns a `U256` through pointers. It accepts only one
  straight-line block. It normally reads IR normalized with `sroa`. Here it reads `guillotine.ll`, normalized with
  `mem2reg`, because the pins bind this tool to that file. If a compiler change adds a branch or a stack slot, the run
  fails and proves nothing about `state_address`.
- After each proof the encoding must refute a wrong specification. Every run then changes the proved code one instruction
  at a time. A mutant that still passes fails the run, as does a solver timeout.

A bound of `delta > 257` in `ctx_block_distance` would behave the same as `delta > 256`, because `257 - 1` is also 256. The
proof accepts both.

## Not proved

- `ctx_log_data_gas` above `0xffffff`. The caller must reject larger sizes first, and that check is not proved.
- The rest of LOG: the 375 base gas, the 375 per topic, memory expansion, the sum of the charges, the static-frame check,
  the order of these checks, the record contents and dropping logs on failure.
- The rest of BLOCKHASH: computing `delta` from the current number and a 256-bit operand, and the lookup in the hash list,
  including a list shorter than 256.
- That every account opcode masks its operand with `state_address`, and all account access gas, code copying and hashing.
- `cfg` and `accounts` decoding, `logs_out` encoding and the rest of the C ABI.

The trust assumptions of [README.md](README.md#trust-boundary) and [WORDS.md](WORDS.md) apply here too.
