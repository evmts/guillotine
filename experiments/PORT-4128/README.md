# PORT-4128: settling a block's pairing checks at once

Experiment next to `lib/ark`. Nothing in production links to it.

**Job.** Replaying or indexing rollup traffic spends its time in `0x08`
(BN254 pairing). Today each call is settled alone. This crate measures how much
faster a block's calls can be when settled together, with the same verdicts.

**Role of `lib/ark` today.** The EVM's `0x06`–`0x08` precompiles call the pure-Zig
`crypto.bn254`, and `0x0B`–`0x11` call `blst`. `lib/ark` is linked into the
artifacts, but no precompile calls it: its Zig callers are the optional
`bn254_arkworks` wrapper and test oracles. So the bar is `production(zig)`, not
just `original(lib/ark)`.

## Engines

| Lane | What it is |
|---|---|
| `original(lib/ark)` | the exported `bn254_ecpairing`, unchanged |
| `production(zig)` | `crypto.bn254.bn254Pairing`, unchanged |
| `ark+cache` | current stack improved: arkworks with cached lines for recurring G2 points |
| `mcl`, `mcl+cache` | [herumi/mcl](https://github.com/herumi/mcl), without and with that cache |
| `block(kzg)+zig` | two-pair calls sharing both G2 points go to ark-poly-commit's `KZG10::batch_check`; the rest go to production Zig |

The cache is exact. Block settlement is not: a batch holding a false call passes
with probability about 2^-128. `false` and error verdicts always come from the
exact engine. Do not use it for consensus without a cryptographer's review.

## Results

us per call on a shared 4-vCPU Xeon VM; each value is the median of 7 rounds, 256 calls, seed 4128,
one thread. A second run differed by under 3% except where noted.

| Workload | original | production | ark+cache | mcl+cache | block |
|---|--:|--:|--:|--:|--:|
| KZG/PLONK shape, all true | 1194 | 417 | 797 | 345 | **102** |
| same, 1 in 128 false | 1194 | 417 | 796 | 344 | **217** |
| same, 1 in 8 false | 1201 | 418 | 801 | **345** | 456 |
| Groth16 shape, 4 keys | 1882¹ | 626 | 1290 | 729 | 625 |
| Groth16, 25% malformed | 1454 | 498 | 1008 | 573 | 495 |
| every G2 point new | 1209 | 417 | 1212 | 642 | 417 |
| 586 new pairs (Granite cap) | 216391 | 62352 | 221969 | 132010 | 62062 |

¹ 2034 in the second run.

With four threads the KZG shape takes 108–121 (production) and 33–38 (block).
Four calls on four threads are a loss for block settlement: 435 against 143,
because one batch runs on one thread.

## Run

```sh
cd experiments/PORT-4128
cargo test --release              # arkworks lanes only
cargo run --release --bin bench   # [seed] [calls] [rounds]
```

Optional lanes, built from sources you fetch yourself:

```sh
# mcl v4.50, in its source directory
make lib/libmcl.a MCL_FP_BIT=256 MCL_FR_BIT=256 CXX=clang++
export MCL_LIB_DIR=/path/to/mcl/lib

# production Zig, Zig 0.17.1, in an empty directory; R is the repository root
zig build-lib -OReleaseFast -fPIC -lc --name zigbn254 --dep bn254 \
  -Mroot=$R/experiments/PORT-4128/zig/bn254_ffi.zig \
  -Mbn254=$R/lib/voltaire/src/crypto/bn254.zig
export ZIG_BN254_LIB_DIR=$PWD

# go-ethereum v1.14.0 core/vm/testdata/precompiles/bn256Pairing.json
export GETH_VECTORS=/path/to/directory   # otherwise that test prints SKIPPED
PROOFLANE_CASES=20000 cargo test --release -- --nocapture
```

## Decision: EXPERIMENT

Keep the per-call engine. Try block settlement in a replay tool. Adopt it only
if, on at least 1000 consecutive recorded rollup blocks:

- total pairing time falls at least 2x against `production(zig)`, and
- no verdict differs from the exact engine.

Drop it if two-pair calls with a recurring key take less than 66% of recorded
pairing time: at 4.1x per settled call, 2x overall needs at least that share.
The real share has not been measured. Replay must also know the
calls before execution, from a trace or a deferred check; that part is not built.
