# EEST conformance

`eest.py` runs the official Osaka state tests through [`blood_evm_exec_tx`](../TX.md). The expected results come from the fixtures, so this check depends on neither Zig nor the [fuzzers](../fuzz/README.md).

See the [measured coverage and limitations](../RESULTS.md#official-state-tests) for the pinned transaction library.

## Run

Run from the repository root on an admitted host. Install the oracles outside the repository:

```sh
python3 -m venv "$HOME/.cache/guillotine-eest"
. "$HOME/.cache/guillotine-eest/bin/activate"
pip install -r blood/conformance/requirements.txt
python -m unittest discover -s blood/conformance   # needs no library and no fixtures
scripts/fetch-eest-fixtures.sh
```

Then start with one directory. Paths are relative to the fixture root, and come last:

```sh
python blood/conformance/eest.py --blood-lib blood/out/proved/libguillotine_blood.dylib \
  --revision "$REVISION" --report /tmp/eest.json --limit 100 osaka
```

Use the library's real name: it ends in `.so` on Linux. Leave out the paths and `--limit` for the whole release.

| Option | Effect |
| --- | --- |
| paths | Directories or files to run. Each must be below the fixture root and hold a fixture. |
| `--limit N` | Stops after N Osaka cases. The report says `"complete": false` if any were left. |
| `--match TEXT` | Runs only cases whose name contains TEXT, such as one copied from a failure. The rest are counted in `deselected`. |
| `--allow-unpinned` | Accepts fixtures other than the release pinned in `scripts/fetch-eest-fixtures.sh`. |

The exit code is 0 when nothing failed and at least one case passed, 1 otherwise, and 2 for a usage error. If the library crashes the process, `<report>.inflight` names the case that was running.

## Counts

Every `post` entry that is read gets exactly one count, reported by fixture directory:

| Count | Meaning |
| --- | --- |
| `passed` | The state root and the logs hash match, and so do the success flag and gas when the fixture has a receipt. For an invalid transaction: status 11, and the prestate has the expected root. |
| `failed` | Anything else, including a trap, a malformed result, an unreadable fixture, and status 9 for an invalid transaction of type 0 to 2. |
| `unsupported` | Blood returned 9. `reasons` separates types 3 and 4, precompile recipients, delegated senders and recipients, and refusals during execution. |
| `not_applicable` | The entry is for another fork, or it expects an exception about something the ABI does not carry: an invalid signature, an undecodable transaction or a field that is too wide. |

`unsupported` and `not_applicable` never count as passed.

**Gate:** `ok`, `complete`, `whole_tree` and `pinned` are all true. Read the `unsupported` and `not_applicable` reasons before accepting it.

## How a case is judged

1. Decode the signed `txbytes` and recover the sender. Both must agree with the fixture's JSON fields.
2. Build the block. Block hashes follow the state test convention: block `n` hashes to keccak256 of `n` in decimal.
3. Run Blood. The binding in [tx_engines.py](../fuzz/tx_engines.py) checks buffers, gas totals and the trap record.
4. Compute the state root and logs hash in Python and compare them.

Before the first case, a self-check runs a hand-computed transaction on the real library. It confirms that wrong expectations are reported as failures, and stops the run otherwise.

Keccak-256, RLP, the trie and signature recovery come from the Ethereum Foundation's `eth-hash`, `rlp`, `trie` and `eth-keys`. The tests check them against published vectors, a second Keccak and roots assembled by hand.

## Limits

- Only Osaka entries run. Block-level system calls and withdrawals are not part of state tests.
- Status 11 has no reason code, so a transaction rejected for the wrong reason still passes. `rejections` counts the exceptions the fixtures expected.
- A wrong status 9 during execution looks like missing support, not like a failure.
- Blood does not report which accounts a transaction touched. If an account was empty before and still is, the fixture's own `state` decides whether it stays in the trie (EIP-161). Such cases are counted under the `passed` reasons.
- `requirements.txt` pins the direct packages, not their dependencies. The report records the installed versions of the pinned ones.
- Signature recovery in pure Python is slow. Installing `coincurve` makes `eth-keys` use a native library instead.
