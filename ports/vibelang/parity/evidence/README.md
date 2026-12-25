# Optimism DA footprint and FastLZ verification

The reference is Guillotine b3ceefa75f953820689e2cd2aa8bbbe917d2c387, compiled with Zig 0.17.1 in ReleaseSafe mode.
The candidate is VibeLang 0.0.16 from the clean revision in toolchain.json, ahead-of-time compiled to a Bun standalone executable. The EVM native compiler extension is separate.
The Linux run used GCC for the C guard. Seed 1 used a clang command shim pointing to GCC. Seed 2 used the explicit CC option.

From the parity directory with the compiler, Zig and Bun available as described in the parent README, run

```sh
export CC=gcc
node --test tests/*.test.mjs
node parity.mjs suite --id da-test --file example/da_test.vibe --target bun
for seed in 1 2; do
  node parity.mjs diff --candidate opda-bun --count 400 --seed "$seed"
  node parity.mjs mutants --candidate opda-bun --file example/da_footprint.vibe \
    --suite example/da_test.vibe --limit 150 --count 400 --jobs 4 --seed "$seed"
done
```

| Seed | Equal valid results | Outside Zig contract | Detected | Equivalent | Compile failures | Open |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 2729 | 120 | 100 | 14 | 1 | 0 |
| 2 | 2736 | 113 | 100 | 14 | 1 | 0 |

The two runs share deterministic inputs and the same mutation set. Empty matches fall outside the Zig helper contract. The suite covers all six DA tests, all nine FastLZ tests and the u64 saturation boundary. Generated data uses a deterministic LCG in place of Zig's random generator. The sample contract call independently checks flooring before scaling.

The test corpus covers a one-byte deposit, a 262-byte token boundary, an 8192-byte match distance, conflicting hash slots and a multiplier rounding boundary. Inputs alone cannot conveniently overflow a block total. The supplemental suite therefore tests the final clamp independently and runs against each mutant surviving differential comparison. The 14 equivalent edits have explicit reasons in the adjacent equivalence file in example/. The unbuildable mutant is excluded from both counts.

This evidence applies only to the two Bun kernels. It does not establish parity for native code, full Optimism blocks or the rest of the EVM.
