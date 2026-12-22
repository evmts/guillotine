# Context frame ABI

`blood_evm_exec_ctx` runs one EVM frame with accounts, storage, block context and logs under Osaka rules. It is experimental: do not use it for live transactions.

The caller supplies all state in byte buffers and gets the results back in byte buffers. The library keeps nothing between calls.

```c
uint8_t blood_evm_exec_ctx(
    code, input, uint64_t gas_limit, cfg, accounts,  /* read */
    slots,                                           /* read and written */
    logs_out, out, meta);                            /* written */
```

Each buffer is a pointer followed by a `size_t` element count. Use the generated `guillotine_blood.h` for the exact declaration. Buffers must not overlap. All integers are big endian, except `meta`, which holds native `uint64_t` values.

## cfg

`cfg` must have exactly the length its two counts imply: `341 + 32 * (block hashes + blob hashes)`.

| Offset | Bytes | Field |
| ---: | ---: | --- |
| 0 | 16 | Hash map seed. Use random bytes for hostile input. It never changes a result. |
| 16 | 1 | Static frame flag, 0 or 1 |
| 17 | 32 | Frame address, the recipient |
| 49 | 32 | Caller |
| 81 | 32 | Origin |
| 113 | 32 | Call value |
| 145 | 32 | Gas price |
| 177 | 8 | Block number |
| 185 | 8 | Timestamp |
| 193 | 8 | Block gas limit |
| 201 | 8 | Chain ID |
| 209 | 32 | Coinbase |
| 241 | 32 | Base fee |
| 273 | 32 | PREVRANDAO |
| 305 | 32 | Blob base fee |
| 337 | 2 | Block hash count `n`, at most 256 |
| 339 | 32n | Block hashes, newest first. The first is the hash of block `number - 1`. |
| 339 + 32n | 2 | Blob hash count `m` |
| 341 + 32n | 32m | Blob versioned hashes, in transaction order |

The frame address, caller, origin and coinbase must fit in 160 bits.

## accounts

Zero or more records with distinct addresses, packed with no padding:

| Bytes | Field |
| ---: | --- |
| 20 | Address |
| 32 | Balance |
| 8 | Nonce |
| 4 | Code length `c` |
| c | Code |

An address that is not listed is an empty account. The `code` argument is what the frame runs and may be init code, so the EXTCODE opcodes do not see it. To make it visible to them, list it in the frame address's record.

## slots

Storage of the frame address: 64-byte records of a key and a value, with distinct keys. The values are replaced with the poststate. A key that is not listed starts at zero, and a write to it is not reported.

## logs_out

Logs of a successful frame in emission order, packed with no padding:

| Bytes | Field |
| ---: | --- |
| 20 | Address |
| 1 | Topic count `k`, 0 to 4 |
| 32k | Topics |
| 4 | Data length `d` |
| d | Data |

## meta

Exactly five words:

| Index | Value |
| ---: | --- |
| 0 | Bytes written to `out` |
| 1 | Gas left |
| 2 | Refund counter, before the EIP-3529 cap |
| 3 | Bytes written to `logs_out` |
| 4 | Number of logs |

## Results

The return value is a status from the [package README](README.md), or 10 for a state write in a static frame.

| Status | `out` | `slots` | `logs_out` | `meta` |
| --- | --- | --- | --- | --- |
| 0, success | Return data | Poststate | Logs | Filled |
| 1, revert | Revert data | Prestate | Unchanged | Output length and gas left; the rest zero |
| 8, refused | Unchanged | Unchanged | Unchanged | Zero |
| Other | Unchanged | Prestate | Unchanged | Zero |

Status 8 covers every malformed input: a wrong length, a flag above 1, more than 256 block hashes, an address above 160 bits, or a repeated account or slot key. It also covers output or logs that do not fit. The required size is not reported, so retry with larger buffers. If `meta` does not have five words, it is not written either.

As with the other exports, check the runtime trap record after each call before trusting a zero return.

## What the caller must do

- **Gas.** `gas_limit` is the frame's gas. Subtract intrinsic and access-list costs first. Gas is the only bound on run time and on the memory that logs use, so do not pass an unbounded value.
- **Value transfer.** The call value is only reported by CALLVALUE. Balances in `accounts` must already include the transfer.
- **Fees and refunds.** The refund cap, fee payment and nonce changes are not applied.
- **Warm addresses.** The origin, caller, frame address, coinbase and Osaka precompiles (0x01 to 0x11 and 0x100) start warm. Every other address and every slot starts cold. EIP-2930 access lists cannot be passed.

Nested calls, contract creation, RETURNDATASIZE, RETURNDATACOPY and SELFDESTRUCT return status 9. Transaction signatures and authorizations are not handled.
