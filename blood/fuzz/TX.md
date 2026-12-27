# Transaction campaign

`tx_fuzz.py` runs whole transactions through `blood_evm_exec_tx` and through `guillotine_execute_tx` in the Zig C ABI, and stops with exit code 1 when they disagree. The byte layouts and status rules are in [../TX.md](../TX.md).

## Run

Run from the repository root. Build both libraries as the [fuzzer README](README.md) describes. Linux uses `.so` in place of `.dylib`.

```sh
python3 -m unittest discover -s blood/fuzz -p 'test_tx.py'    # harness checks, no library needed
python3 blood/fuzz/tx_fuzz.py \
  --blood-lib blood/out/proved/libguillotine_blood.dylib \
  --zig-lib zig-out/lib/libguillotine_ffi.dylib \
  --seed 20261222 --count 10000 --out /tmp/tx-failures.jsonl
```

The run ends with a JSON summary: `ok`, the seed, case counts, contract failures and the SHA-256 of both libraries. `verdicts` counts runs by outcome:

| Key | Meaning |
| --- | --- |
| `compared_success`, `compared_failure` | Both engines were asked and Zig admitted the transaction |
| `compared_invalid` | Zig rejected the transaction |
| `blood_only_status_N` | Zig was not asked. Only Blood's status was checked. |
| `refused` | Blood refused a transaction it should run. Always a failure. |

Do not count `blood_only` runs as evidence of agreement with Zig.

## What is checked

| Input | Checked against |
| --- | --- |
| Calls, creations, fees, refunds, floor, access lists, halts | Status, gas, refund, output, balances, nonces, code and slots computed by hand, and Zig |
| Each admission limit, met and broken by one | Status 11, and the exact error name in Zig |
| Every fixed case of the nested call campaign with a writable root, once as a call and once as init code | Zig |
| Seeded transactions: all three types, creations, access lists, base fees up to 2^64 - 1, one in eight with a fault | Zig |
| Malformed bytes, every truncation, buffers one byte short, wrong lengths, check order | Status 8, 9 or 11 from TX.md, with every buffer unchanged and `meta` zero |
| A NULL slice for each input | A trap that `blood_cdylib_last_trap()` reports and the next call clears |

Each comparison covers admission, success, gas left, output, logs, created address, storage, balances, nonces and code. The comparator reads the union of the prestate, Zig’s state dump, its receipt’s accessed addresses and slots, its created address, and Blood’s reported state. This catches a missing contract on the transaction that creates it even if the contract has no storage writes and only Zig’s receipt names it.

Every admitted result must also obey rules that need no second engine:

- gas used and gas left add up to the gas limit, and gas used is at least the calldata floor;
- the refund is at most a fifth of the gas spent, and is a multiple of 100 unless capped;
- a failure keeps no storage change, log, refund or created address, and a halt uses all gas;
- the sender's nonce rises by one;
- the balances fall by exactly the base fee. A greater fall is allowed only when some code contains the byte `0xff`, because a new contract can destroy its own balance.

The hand-computed case `coinbase destroys itself` pins the order at the end of a transaction. The coinbase is the contract being created, and its init code is `SELFDESTRUCT(CALLER)`. The tip is paid first and the account is deleted after it, so the account ends empty and the 58,036 wei tip is burned as well as the base fee. An engine that deletes first leaves the tip behind. The harness tests require exactly that extra burn in this case. In every other hand-computed case the stated balances must account for all wei, except for the value sent when the case does not state the recipient's balance.

Each case runs with two hash seeds, which must give the same result. Before the campaign, 30 wrong versions of a good result are compared for each type. The run fails if any goes unnoticed.

## Replay

- A mismatch is shrunk and appended to `--out` as one JSON line. Pass that file to `--replay`, with a different `--out`.
- `--seed S --start I --count 1` regenerates seeded case `I`, after the fixed cases.
- If a library crashes the process, or Blood traps or returns an impossible result, the run ends and `<out>.inflight` holds the case that was running.

## Limits

- **Halt reason.** Zig reports success or failure only. The hand-computed cases check which halt occurred.
- **Refund.** The Zig transaction result has no refund field. The hand-computed cases check it exactly. Seeded cases check the gas after the refund against Zig, and the reported refund against the rules above.
- **Creation output.** Zig returns the deployed code as output, and Blood returns nothing by contract. The code is compared through the account instead.
- **Chain ID.** The Zig C ABI has no transaction chain ID, so only Blood's status 11 is checked.
- **Unsupported by Blood.** Types 3 and 4, precompile targets and delegated accounts are never compared, although Zig runs them. The harness checks that Blood returns 9.
- **Balance overflow.** Zig reports a host failure and Blood returns 8. Neither is a protocol result, so only Blood's status is checked. Seeded balances stay far below 2^256.
- **Base fee.** Zig takes 64 bits. Larger base fees are not covered.
- **Status 10.** A top-level frame is never static, so no transaction can end with it.
- **Shared origin.** Both engines come from this repository. The hand-computed cases are the check on a rule that both read wrongly.
