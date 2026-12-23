# Nested call ABI

`blood_evm_exec_tx_frame` runs the first frame of a transaction under Osaka rules, together with every CALL, CALLCODE, DELEGATECALL, STATICCALL, CREATE, CREATE2 and SELFDESTRUCT it reaches. It is experimental: do not use it for live transactions.

The caller supplies all state in byte buffers and gets the poststate back in byte buffers. The library keeps nothing between calls. It never reads state that the caller did not supply, so an incomplete prestate gives a wrong result, not an error.

```c
uint8_t blood_evm_exec_tx_frame(
    code, input, uint64_t gas_limit, cfg, accounts, slots,  /* read */
    slots_out, accounts_out, logs_out, out, meta);          /* written */
```

Each buffer is a pointer followed by a `size_t` element count. Use the generated `guillotine_blood.h` for the exact declaration. Buffers must not overlap, so `slots_out` cannot be the `slots` buffer. All integers are big endian, except `meta`, which holds native `uint64_t` values.

## Inputs

`cfg` and `accounts` have the layouts in [CONTEXT.md](CONTEXT.md). List every account that the transaction can touch. An address that is not listed is an empty account.

The `code` argument is what the first frame runs. Nested calls and the EXTCODE opcodes read code from `accounts` only, so also list the code in the frame address's record.

`slots` is the storage of any number of accounts, packed with no padding:

| Offset | Bytes | Field |
| ---: | ---: | --- |
| 0 | 20 | Address |
| 20 | 32 | Key |
| 52 | 32 | Value |

Each address and key pair may appear once. The length must be a multiple of 84. A slot that is not listed starts at zero. An address with a nonzero listed value counts as having storage, so creating a contract there fails (EIP-7610).

## Poststate

`slots_out` and `accounts_out` are written only after success, in the record layouts of `slots` and `accounts`. Each reports:

1. Every listed record, in input order, changed or not. A cleared slot has value zero. A destroyed account has zero balance, zero nonce and no code.
2. Every other slot that is not zero, or account that is not empty, once each. This includes accounts that only received a balance, created contracts and their storage.

Unlisted entries follow the order in which the run first touched them, reads included. The hash seed in `cfg` does not affect the order. An unlisted entry that was only read, or that ends at zero or empty, is left out, because it equals its prestate.

Both buffers can be passed as `slots` and `accounts` to the next call. Cut them to the byte counts in `meta`.

The run decides how many unlisted records there are, so leave room for them. Each new slot costs at least 20,000 gas and 84 bytes.

## logs_out

Logs of every frame that was not rolled back, in emission order, in the [CONTEXT.md](CONTEXT.md) layout.

## meta

Exactly seven words:

| Index | Value |
| ---: | --- |
| 0 | Bytes written to `out` |
| 1 | Gas left |
| 2 | Refund counter, before the EIP-3529 cap |
| 3 | Bytes written to `logs_out` |
| 4 | Number of logs |
| 5 | Bytes written to `accounts_out` |
| 6 | Bytes written to `slots_out` |

## Results

The return value is a status from the [package README](README.md), or 10 for a state write in a static first frame.

| Status | `out` | `slots_out`, `accounts_out`, `logs_out` | `meta` |
| --- | --- | --- | --- |
| 0, success | Return data | Written | Filled |
| 1, revert | Revert data | Unchanged | Output length and gas left; the rest zero |
| Other | Unchanged | Unchanged | Zero |

After any status but 0 the poststate is the prestate. An ordinary failure in a nested frame rolls that frame back and pushes 0 in its caller. Status 8 or 9 in any frame ends the whole run.

Status 8 covers:

- malformed input: a wrong length, a flag above 1, more than 256 block hashes, an address in `cfg` above 160 bits, a repeated account, or a repeated slot;
- a result that does not fit its buffer. The required size is not reported, so retry with larger buffers;
- an invalid prestate whose balances add up to 2^256 wei or more. A transfer that would take the receiver past 2^256 - 1 can then end the whole run. The sum is not checked on entry, so a run without such a transfer succeeds. Real chain state cannot reach this.

If `meta` does not have seven words, it is not written either.

Status 9 means the run cannot be used as an EVM result. It is returned when:

- the frame address or a call target is an Osaka precompile, 0x01 to 0x11 or 0x100;
- the frame address or a call target has EIP-7702 delegated code, or `code` is itself a delegation designator;
- a frame reaches a valid opcode that the package lacks.

As with the other exports, check the runtime trap record after each call before trusting a zero return.

## What the caller must do

- **Gas.** `gas_limit` is the frame's gas. Subtract intrinsic and access-list costs first. Gas is the only bound on run time. Memory also grows with call depth, up to 1,025 active frames including the first, so do not pass an unbounded value.
- **First value transfer.** `accounts` must already include the transfer of the call value in `cfg`, and the sender's nonce increment. Nested transfers are applied.
- **Fees and refunds.** The refund cap and fee payment are not applied.
- **Warm addresses.** The origin, caller, frame address, coinbase and Osaka precompiles start warm. Every other address and every slot starts cold. EIP-2930 access lists cannot be passed.
- **Creation transactions.** A transaction with no recipient is not supported. Passing init code as `code` runs it as an ordinary call: its output is not deployed or charged for, and SELFDESTRUCT does not treat the frame address as created in this transaction (EIP-6780).

## Reuse from Blood

`call_abi_finalize` ends a transaction and returns the accounts and slots to report. It copies the changed keys out of the undo logs before `call_finalize_tx` clears them. A caller that settles fees must do so before this call, or the fee accounts can be missing. `call_abi_accounts_size`, `call_abi_store_accounts` and `call_abi_store_slots` then size and pack the result.

## Tests

[call_abi_tests.blood](src/call_abi_tests.blood) covers the layouts, refusals, rollback, creation, destruction and unlisted poststate through `call_abi_execute`. The [differential harness](fuzz/CALLS.md) calls the exported symbol through the built library.
