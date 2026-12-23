# Transaction ABI

`blood_evm_exec_tx` validates, runs and settles one transaction under Osaka rules: calls and creations of type 0 (legacy), 1 (EIP-2930) and 2 (EIP-1559). It is experimental: do not use it for live transactions.

The caller supplies all state in byte buffers and gets the poststate back in byte buffers. The library keeps nothing between calls. It never reads state that the caller did not supply, so an incomplete prestate gives a wrong result, not an error.

```c
uint8_t blood_evm_exec_tx(
    block, tx, accounts, slots,                                 /* read */
    slots_out, accounts_out, logs_out, out, created_out, meta); /* written */
```

Each buffer is a pointer followed by a `size_t` element count. Use the generated `guillotine_blood.h` for the exact declaration. Buffers must not overlap, so `slots_out` cannot be the `slots` buffer. All integers are big endian, except `meta`, which holds native `uint64_t` values.

## block

Exactly `166 + 32 * n` bytes:

| Offset | Bytes | Field |
| ---: | ---: | --- |
| 0 | 16 | Hash map seed. Use random bytes for hostile input. It never changes a result. |
| 16 | 8 | Block number |
| 24 | 8 | Timestamp |
| 32 | 8 | Block gas limit |
| 40 | 8 | Chain ID |
| 48 | 20 | Coinbase |
| 68 | 32 | Base fee |
| 100 | 32 | PREVRANDAO |
| 132 | 32 | Blob base fee |
| 164 | 2 | Block hash count `n`, at most 256 |
| 166 | 32n | Block hashes, newest first. The first is the hash of block `number - 1`. |

The transaction's gas limit is checked against the whole block gas limit. The caller tracks gas used by earlier transactions.

## tx

Exactly `170 + d` bytes plus the access list entries:

| Offset | Bytes | Field |
| ---: | ---: | --- |
| 0 | 1 | Type |
| 1 | 1 | Flags: bit 0 is creation, bit 1 is chain ID present. The other bits are zero. |
| 2 | 20 | Sender, already recovered from the signature |
| 22 | 20 | Recipient, zero for a creation |
| 42 | 8 | Nonce |
| 50 | 8 | Gas limit |
| 58 | 8 | Chain ID, zero when bit 1 is clear |
| 66 | 32 | Value |
| 98 | 32 | Fee cap: the gas price for types 0 and 1, `max_fee_per_gas` for type 2 |
| 130 | 32 | Tip cap: equal to the fee cap for types 0 and 1, `max_priority_fee_per_gas` for type 2 |
| 162 | 4 | Data length `d` |
| 166 | d | Calldata, or init code for a creation |
| 166 + d | 4 | Access list entry count `e`, zero for type 0 |
| 170 + d | | `e` entries |

Each access list entry is a 20-byte address, a 4-byte slot count `s` and `s` 32-byte keys. Repeated entries and keys are valid, and each one is charged.

Types 1 and 2 must have a chain ID. Only a legacy transaction from before EIP-155 lacks one.

## accounts and slots

The record layouts of [CALLS.md](CALLS.md#inputs):

- account: 20-byte address, 32-byte balance, 8-byte nonce, 4-byte code length, code;
- slot: 20-byte address, 32-byte key, 32-byte value.

List the prestate from before the transaction, with no fee, nonce or value applied. Include the sender, the recipient with its code, the coinbase, and everything else the transaction can touch. An account that is not listed is empty, and a slot that is not listed is zero.

**List at least one nonzero slot for every listed account that has storage, even if the transaction never accesses that storage.** A creation must fail at an address that has storage (EIP-7610). The account record has no storage root, so a nonzero listed slot is the only sign of storage. Without one, a creation at an address with storage but no nonce or code can succeed when it must fail. The library cannot detect the omission. A listed slot with value zero does not count.

Storage at the address of a creation matters even when the transaction names that address nowhere. List that account and one of its nonzero slots too.

## Results

| Status | Meaning | `out` | `accounts_out`, `slots_out` | `logs_out` | `created_out` | `meta` |
| --- | --- | --- | --- | --- | --- | --- |
| 0 | Success | Return data, empty for a creation | Written | Written | Address, for a creation | Filled |
| 1 | Reverted | Revert data | Written | Unchanged | Unchanged | Filled |
| 2 to 7, 10 | Halted, all gas used | Unchanged | Written | Unchanged | Unchanged | Filled |
| 8 | Refused | Unchanged | Unchanged | Unchanged | Unchanged | Zero |
| 9 | Unsupported | Unchanged | Unchanged | Unchanged | Unchanged | Zero |
| 11 | Invalid transaction | Unchanged | Unchanged | Unchanged | Unchanged | Zero |

After statuses 0 to 7 and 10 the transaction belongs in a block: the nonce increment, the fee and the coinbase tip are in the poststate, even when execution failed. The base fee is burned. After 8, 9 and 11 nothing happened. Bytes of a buffer past the count in `meta` are never written.

The other halt codes are in the [package README](README.md). A creation that fails because of an address collision (EIP-7610) or because its code is refused (EIP-170, EIP-3541 or too little gas for the deposit) reports 2. Status 10 is listed for completeness: the first frame is never static, and a write in a nested static frame fails only that frame.

As with the other exports, check the runtime trap record after each call before trusting a zero return.

### meta

Exactly nine words:

| Index | Value |
| ---: | --- |
| 0 | Bytes written to `out` |
| 1 | Gas used, after the refund and the EIP-7623 floor. This is the receipt's gas. |
| 2 | Gas left: the gas limit minus the gas used |
| 3 | Refund applied, after the EIP-3529 cap. It is reported even when the floor then raises the gas used. |
| 4 | Bytes written to `logs_out` |
| 5 | Number of logs |
| 6 | Bytes written to `accounts_out` |
| 7 | Bytes written to `slots_out` |
| 8 | 1 for a successful creation, otherwise 0 |

Words 3, 4, 5 and 8 are zero unless the status is 0.

### Poststate

`accounts_out` and `slots_out` follow the [CALLS.md poststate rules](CALLS.md#poststate). First comes every listed record in input order, changed or not. Then comes every other account that is not empty, or slot that is not zero, once each, in the order the transaction first touched them. An unlisted coinbase that earned a tip is therefore reported. Neither order depends on the seed.

Both buffers, cut to their byte counts, have the input layouts, so they can start the prestate of the next transaction. Add everything else that the next transaction can touch, and keep one nonzero slot listed for every account that still has storage.

### logs_out and created_out

`logs_out` has the [CONTEXT.md](CONTEXT.md#logs_out) layout. `created_out` must be exactly 20 bytes long for every transaction, and is written only when `meta[8]` is 1.

## Which status is returned

The checks run in this order, and the first that fails decides:

1. `meta` does not have nine words: 8, and `meta` is not written.
2. `created_out` is not 20 bytes, or the length of `slots` is not a multiple of 84: 8.
3. `block` has a wrong length or more than 256 hashes: 8.
4. `tx` is empty: 8.
5. The type is 3 or 4: 9. The rest of `tx`, `accounts` and `slots` are not read.
6. `tx` does not follow its layout, or the type is above 4: 8.
7. `accounts` or `slots` is malformed or repeats a record: 8.
8. The transaction is invalid: 11.
9. The sender or recipient is unsupported: 9.
10. Execution reaches something unsupported: 9. A balance would pass 2^256 - 1 wei: 8.
11. A result does not fit its buffer: 8. The required size is not reported, so retry with larger buffers.

Status 11 covers:

- a chain ID other than the block's;
- a gas limit above 2^24 (EIP-7825), above the block's, or below the intrinsic gas or the EIP-7623 floor;
- a fee cap below the base fee, or a tip cap above the fee cap;
- init code longer than 49,152 bytes (EIP-3860);
- a nonce other than the sender's, or equal to 2^64 - 1 (EIP-2681);
- a sender with code that is not an EIP-7702 delegation (EIP-3607);
- a sender balance below `gas limit * fee cap + value`, or a sum of 2^256 or more.

Status 9 covers:

- types 3 (EIP-4844) and 4 (EIP-7702);
- a sender, recipient or call target with EIP-7702 delegated code;
- a recipient or call target that is an Osaka precompile, 0x01 to 0x11 or 0x100;
- a valid opcode that the package lacks.

Real chain state cannot reach the balance overflow. Keep the total of all balances below 2^256 when generating inputs.

## Blob transactions

The rules in [tx_rules.blood](src/tx_rules.blood) and `tx_run` in [tx_run.blood](src/tx_run.blood) handle type 3 envelopes: blob count, hash version, blob fee cap and blob gas cost. The `tx` layout has no field for blob hashes or the blob fee cap, so this entry point refuses them. Do not send a type 3 transaction as type 2: BLOBHASH and the fees would be wrong. The blob base fee in `block` only feeds the BLOBBASEFEE opcode.

## What the caller must do

- Decode the transaction, verify its signature and recover the sender.
- Supply the complete prestate, with [one nonzero slot for every account that has storage](#accounts-and-slots).
- Apply withdrawals, system calls and other block-level changes.
- Leave room for unlisted records. Each new slot costs at least 20,000 gas and 84 bytes.

## Reuse from Blood

`tx_abi_execute` is the whole entry point as an ordinary function. To run several transactions without packing the state each time, keep one `State` and one `CallJournal`, call `tx_run` for each transaction, and end each admitted one with `tx_run_finish`, which returns its logs.

Load initial code with `ctx_add_code` before taking any snapshots. During execution, only `call_set_code` records the undo entry needed to restore an address on revert. Leave the store's vectors and index untouched. The journal may keep a populated jump map for surviving code after a revert. This has no effect on EVM state or gas.

A direct caller of `tx_run` must also do two things that the export does:

- **Check the chain ID.** `TxEnvelope` has no chain ID field, so `tx_run` cannot check it. Before the call, reject a type 1, 2 or 3 transaction without a chain ID, and any transaction whose chain ID differs from `BlockContext.chain_id`. Otherwise a transaction signed for another chain runs.
- **Record existing storage.** For every account with storage, load at least one nonzero slot with `state_load_slot`, or add the account to `CallJournal.pre_storage`. `call_abi_load_slots` does both for the slots it is given.

## Tests

- [tx_abi_tests.blood](src/tx_abi_tests.blood) calls `tx_abi_execute` with hand-computed gas, balances and offsets.
- [tx_fuzz.py](fuzz/tx_fuzz.py) calls the exported C symbol in the built library and compares it with Zig. The [transaction campaign](fuzz/TX.md) gives the command, the checks and their limits.
- [verify_w4.py](verify/verify_w4.py) proves the refund cap and the calldata floor in the compiled IR. [W4.md](verify/W4.md) lists what it leaves out, including admission, balances and this ABI.
