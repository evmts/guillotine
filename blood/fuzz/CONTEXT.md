# Context, account and log fuzzer

Runs one frame on `blood_evm_exec_ctx` and on the Zig C ABI, and exits with code 1 when they disagree about success, gas, refund, output, logs or storage.

Run from the repository root:

```sh
python3 -m unittest discover -s blood/fuzz    # harness checks, no library needed
python3 blood/fuzz/ctx_fuzz.py --blood-lib blood/out/proved/libguillotine_blood.dylib \
  --zig-lib zig-out/lib/libguillotine_ffi.dylib --seed 20261222 --count 10000 \
  --out /tmp/context-failures.jsonl
```

`README.md` gives the build commands. `--count` counts seeded cases; the fixed cases always run first, unless `--replay FILE` replaces both. Mismatches go to `--out`, one JSON case per line. If the process crashes, `<out>.inflight` holds the case that was running.

It covers 25 opcodes: `0x30`-`0x34`, `0x3a`-`0x3c`, `0x3f`, `0x40`-`0x4a` and `0xa0`-`0xa4`, mixed with the storage, Keccak and core opcodes.

## Packed inputs and outputs

Integers are big-endian. Addresses in `cfg` are 32-byte words whose top 12 bytes must be zero.

| `cfg` offset | Bytes | Field |
|---|---|---|
| 0 | 16 | Hash map seed |
| 16 | 1 | `read_only`, 0 or 1 |
| 17, 49, 81 | 32 each | Address, caller, origin |
| 113, 145 | 32 each | Call value, gas price |
| 177, 185, 193, 201 | 8 each | Block number, timestamp, gas limit, chain ID |
| 209 | 32 | Coinbase |
| 241, 273, 305 | 32 each | Base fee, prevrandao, blob base fee |
| 337 | 2 + 32n | Block hash count, at most 256, then the hashes, newest first |
| next | 2 + 32m | Blob hash count, then the hashes |

| Buffer | Record |
|---|---|
| `accounts` | Address 20, balance 32, nonce 8, code length 4, code |
| `slots` | Key 32, value 32 |
| `logs_out` | Address 20, topic count 1, topics 32 each, data length 4, data |
| `meta` | Five `u64`: output length, gas left, refund before the cap, log bytes, log count |

## How Zig's frame is recovered

`guillotine_call` runs a transaction, and Blood runs a frame. The harness gives Zig the state from before the transaction: the sender still has the value and the fee (`gas * gas price`), and its nonce is one lower. When the frame starts, both engines see the same accounts.

Each case is run in two ways, with a separate Blood run for each because the context differs:

| Call | CALLER | Shows |
|---|---|---|
| Direct transaction | Equals ORIGIN | Settled gas, output, logs, storage. A second run adds an access list of unrelated addresses, which exposes the exact refund |
| Through a wrapper contract | Differs from ORIGIN | The frame's own gas, read with `GAS` before and after the call, plus output, logs and storage |

`STORAGE.md` explains the refund cap and the calldata floor. A direct run below the floor is not a valid transaction and is skipped. A nested frame with under 2,300 gas gets no value, because a CALL with value always adds that stipend.

## Checks before fuzzing

- The wrapper must measure programs of known gas correctly: with value, in static frames, and with a warm target.
- 23 wrong results are injected, 13 of them in logs: dropped, repeated, reordered, wrong address, wrong topics, wrong data. Each must be noticed.
- Blood is given 17 frames with one wrong input each, such as the timestamp, caller or another account's nonce. Zig keeps the right one. Each must be noticed.
- Blood must refuse malformed `cfg`, `accounts`, `slots` and `meta`, and buffers that are too small, without changing any buffer except `meta`.

## Inputs

| Input | Checked against |
|---|---|
| Every environment opcode with patterned, all-zero and all-one values; exact gas, one gas less, full stack | Values and prices in Python, Zig |
| BALANCE and EXTCODE* on contracts, funded, nonce-only, empty and absent accounts, precompiles, and addresses that differ in one limb; cold, warm and repeated access; dirty high bits | Same |
| EXTCODECOPY past the code, at huge offsets, over existing memory, with length zero | Same |
| BLOCKHASH at the edges of the 256-block window; BLOBHASH past the end; operands above 64 bits | Same |
| LOG0 to LOG4 at several sizes and offsets; exact gas and one less, also in static frames | Same |
| Logs and writes kept on success, dropped on revert and on five kinds of halt | Same |
| Seeded programs with random worlds, accounts, values and opcodes | Zig |

Every Blood run is repeated with a second hash map seed, and the results must match. Cases store a salt and a count in place of 256 block hashes, so a case stays a few kilobytes long.

## Limits

- Osaka only.
- Zig reports success or failure, not the reason. Only fixed cases check which halt occurred. Ranges beyond the memory limit are compared without an exact Blood status.
- `BlockInfoFFI.base_fee` is a `u64`, so BASEFEE above 64 bits is not compared.
- The gas price is limited to 200 bits, because the sender must be able to pay the fee.
- The frame always runs at one address, and its origin and wrapper are fixed. Coinbase varies.
- The Blood ABI takes no access list. Warm accounts are the frame's address, caller, origin, coinbase and the Osaka precompiles. Warm storage slots are not covered.
- Balances and nonces after the run are not compared. Blood does not report them, and these opcodes do not change them.
- Account code never starts with `0xef`, so EIP-7702 designators are not covered.
- A storage write that only Blood makes to an unlisted key is invisible, as in `STORAGE.md`.
- RETURNDATASIZE, RETURNDATACOPY, CALL and CREATE opcodes are only checked to return status 9.
- Zig uses its default execution tiers. No run forces a tier.
