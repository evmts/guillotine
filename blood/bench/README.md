# Zig and Blood benchmark

Times the same bytecode through each library's C ABI in paired batches, alternating which engine goes first.

Run from the repository root, on an idle host, after the [fuzzer](../fuzz/README.md) passes on the same two libraries:

```sh
python3 -m unittest discover -s blood/bench   # harness checks, no library needed
python3 blood/bench/bench.py \
  --blood-lib blood/out/proved/libguillotine_blood.dylib --blood-build "<blood version>: <build command>" \
  --zig-lib zig-out/lib/libguillotine_ffi.dylib --zig-build "<zig version>: <build command>" \
  --revision "<commit>" --json /tmp/blood-bench.json
```

`--zig-tier` selects how Zig executes, and the report records the tiers the library says it used:

| Value | Zig path |
|---|---|
| `default` | Tier 0 first, then Tier 1 one basic block at a time |
| `warm` | Tier 0 off: whole Tier 1 schedules, already cached when timing starts |

The JIT must be off in both: the run stops before timing if the handle reports it on. Run each tier separately, with its own `--json` path.

| Workload | Loop body |
|---|---|
| `stop` | None: the fixed cost of one call |
| `arithmetic` | `MUL`, `ADD`, `XOR` |
| `branches` | Collatz step with a taken jump on both paths |
| `memory-steady` | `MSTORE` within a fixed 8 KiB, `MCOPY`, `MLOAD` |
| `memory-expanding` | `MSTORE` one word further each pass, `MCOPY`, `MLOAD` |
| `mulmod_exp` | `MULMOD`, `EXP` with a 16-bit exponent |

Before timing, both engines must match each other on gas and match Python integers on output. Every timed call is checked again after its batch. A difference, a trap, an unwritten result or an output length that does not match ends the run without a report.

The table shows the median, interquartile range and 95th percentile per engine, and the median paired ratio with its 95% confidence interval. If that interval contains 1, the run does not show which engine is faster.

The JSON report holds each batch's time, the hashes of the three harness files, the bytecode and its hash, gas, output, library hashes and sizes, Zig's execution tiers, the host and its load.

## Limits

The entry points are not equivalent. Zig runs a full transaction and allocates its result; Blood runs one frame into caller buffers. Zig's result is freed outside the timed region, while Blood allocates and frees its stack and jump table inside it. Use these ratios to check overhead, and [`scaling.py`](SCALING.md) as the primary metric. Compare the `stop` row before reading any ratio. `LIMITATIONS` in `bench.py` lists the rest and is copied into every report.
