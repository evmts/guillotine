# Differential fuzzer

Runs the same input on Blood and on the Zig library (`src/evm_c_api.zig`), and stops with exit code 1 when they disagree.

| Input | Checked against |
|---|---|
| 26 `U256` operations (`0x01`-`0x0b`, `0x10`-`0x1e`, CLZ included), edge values and seeded operands | Python integers, for `blood_u256_op`, the Blood VM and Zig |
| Fixed programs, one or more per status | Hand-computed status, gas and output, and Zig |
| Seeded programs: loops, jumps, memory, calldata, reverts, faults, random opcodes | Zig: success, gas and output |
| Bad lengths, small or zero-length output, empty buffers, unsupported opcode, memory limit | The status the Blood ABI assigns |
| A NULL operand | A trap that `blood_cdylib_last_trap()` reports, and that the next call clears |

Run from the repository root. Use the [proof build](../verify/WORDS.md) for all comparisons and match the library SHA-256 in each result to `ir_pins.json`. The output directory must be new. Linux uses `.so` in place of `.dylib`.

```sh
python3 -m unittest discover -s blood/fuzz    # harness checks, no library needed
mkdir -p blood/out
python3 blood/verify/prove.py --out blood/out/proved
```

## U256 diagnostic, without Zig

```sh
python3 blood/fuzz/fuzz.py --u256-only --blood-lib blood/out/proved/libguillotine_blood.dylib --seed 1 --count 100000
```

This checks `blood_u256_op` against Python integers on every edge value and 100,000 seeded operations. It runs no bytecode. Its summary says `"mode": "u256-only"`, and it does not replace the differential run.

## Differential run

```sh
zig build shared -Doptimize=ReleaseFast
python3 blood/fuzz/fuzz.py --blood-lib blood/out/proved/libguillotine_blood.dylib \
  --zig-lib zig-out/lib/libguillotine_ffi.dylib --seed 1 --count 100000
```

`--zig-lib` is required here. The summary says `"mode": "differential"`.

## Replay

- A mismatch is shrunk and appended to `--out` as one JSON line. Pass that file to `--replay`, with a different `--out`.
- `--seed S --start I --count 1` regenerates case `I`, after the contract, fixed and boundary cases.
- A trapped Blood call returns 0, the same value as success, so the harness reads `blood_cdylib_last_trap()` after every call.
- If a library crashes the process, or Blood traps or returns an impossible length or gas value, the run ends and `<out>.inflight` holds the case that was running. Pass it to `--replay`, with a different `--out`.
- Seeds depend on Python's `random` module. The summary records the Python version; the JSON lines do not depend on it.

## Limits

- The Zig C ABI reports success or failure, not the reason. Only the fixed programs check which halt occurred. A revert with no gas left and no output is indistinguishable from a halt.
- Zig runs programs with calldata on Cancun and the rest on Osaka, because Osaka's calldata floor (EIP-7623) hides the frame's gas. CLZ exists only in Osaka, so no seeded program combines the CLZ opcode with calldata. A `0x1e` byte in push data is allowed.
- Four fixed programs cover CLZ of calldata on Osaka with exact status, gas and output. Each uses more gas than the floor adds (24 per nonzero byte, 6 per zero byte). The harness stops if the reported gas could be the floor's.
- The frame's gas is the transaction gas minus 21,000 and the calldata cost. Frames above 16,756,216 gas exceed Osaka's transaction cap and cannot be compared.
- The core generator excludes state, calls, logs, Keccak and environment opcodes. The [storage campaign](STORAGE.md) tests storage and Keccak separately.
