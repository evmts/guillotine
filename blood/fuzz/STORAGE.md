# Storage and Keccak fuzzer

Runs one frame on `blood_evm_exec_storage` and on the Zig C ABI, and exits with code 1 when they disagree about success, gas, refund, output or storage.

Run from the repository root:

```sh
python3 -m unittest discover -s blood/fuzz    # harness checks, no library needed
python3 blood/fuzz/storage_fuzz.py --blood-lib blood/out/proved/libguillotine_blood.dylib \
  --zig-lib zig-out/lib/libguillotine_ffi.dylib --seed 20261222 --count 25000 \
  --out /tmp/storage-failures.jsonl
```

`README.md` gives the build commands. `--count` counts seeded cases; the fixed cases always run first, unless `--replay FILE` replaces both.

## How Zig's frame is recovered

`guillotine_call` runs a transaction. Its `gas_left` already includes the refund, capped at a fifth of the gas used (EIP-3529), and on Osaka the calldata floor (EIP-7623). Neither the frame's gas nor the refund counter is in the result. Each case therefore runs as up to three Zig transactions:

| Transaction | Shows |
|---|---|
| A wrapper contract calls `0x1234` and reads `GAS` before and after | The frame's gas, independent of any refund |
| A direct call | Settlement with the cap and floor in force |
| A direct call with an access list of unrelated addresses | The exact refund: 2,400 gas per address lifts the cap and floor out of the way |

A direct call with less gas than the calldata floor is not a valid transaction, so that run is skipped. The padded run still happens.

`read_only = 1` maps to `call_type = 3` (STATICCALL), directly and in the wrapper. `guillotine_simulate` accepts only `call_type = 0`, so it is not used.

Before fuzzing, the run checks the wrapper against programs of known gas. It also injects nine wrong results, including gas and refund errors that cancel out in `gas_left`, and fails if any goes unnoticed.

## Inputs

| Input | Checked against |
|---|---|
| One to three SSTOREs over four values, cold and warm, ending in STOP, REVERT or INVALID | EIP-2200/2929/3529 prices in Python, Zig on Osaka and Cancun |
| Exact gas, one gas less, and 2,299 to 2,302 gas left at an SSTORE | Same |
| Keys and values that differ in one 64-bit limb | Same |
| Static frames, transient storage, refunds over several slots | Same |
| KECCAK256 of 0 to 1,024 bytes; unaligned offsets and exact gas around 136, 272, 408 and 1,024 | Keccak in Python, Zig on Osaka and Cancun |
| A Solidity mapping slot, fresh memory, an empty range at a huge offset | Same |
| Seeded programs: loops, branches, computed keys and values, random opcodes | Zig on Osaka |
| Bad seed, slots, meta, flag or output size; repeated keys; an unsupported opcode | The status the Blood ABI assigns |

Every case runs on Blood with two hash map seeds, and the results must match. The Python Keccak permutation is tested against `hashlib.sha3_256`, which differs only in padding.

## Limits

- Blood reports only the keys in `slots`. When Zig writes another key, the harness adds it with a zero prestate and runs the case again. A write that only Blood makes to an unlisted key is invisible.
- Zig reports success or failure, not the reason. Only fixed cases check which halt occurred.
- Every slot starts cold. The Blood ABI takes no access list, so EIP-2930 warm slots are not covered.
- Zig forks are Cancun and Osaka, whose storage and Keccak prices are the same. Seeded programs run on Osaka only. Earlier and later storage rules are not covered.
- `call_type` 1, 2, 4 and 5 (CALLCODE, DELEGATECALL, CREATE, CREATE2) have no counterpart in the Blood ABI and are not run. Neither are nested storage frames, reentrancy, logs, or two frames sharing one transaction.
- Transient storage is visible only through TLOAD in the same frame. Clearing it between transactions is not checked for Blood, whose every call is a new transaction.
- Zig uses its default execution tiers. No run forces a tier.
- Transaction gas is limited to 2^24, the EIP-7825 cap. Seeded frames use under 1,000,000 gas.
