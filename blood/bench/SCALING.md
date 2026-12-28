# Marginal cost per gas

`scaling.py` runs each loop from [`bench.py`](README.md) at N and 5N passes and divides the added time by the added gas. Per-call costs that do not depend on N cancel: the Zig transaction, the Python call, and analysis of the code, which has the same length at both sizes.

The result is marginal cost through each C ABI. It is not pure interpreter speed.

Run from the repository root, on an idle host, with the same optimized libraries as `bench.py`:

```sh
python3 -m unittest discover -s blood/bench   # harness checks, no library needed
python3 blood/bench/scaling.py \
  --blood-lib blood/out/proved/libguillotine_blood.dylib --blood-build "<blood version>: <build command>" \
  --zig-lib zig-out/lib/libguillotine_ffi.dylib --zig-build "<zig version>: <build command>" \
  --revision "<commit>" --json /tmp/blood-scaling.json
```

## Zig references

All three handles come from `guillotine_evm_create_with_options`. The report records the configured options and the effective ones the handle returns, and the run stops if they differ.

| Reference | Tier 0 start | Fusion | JIT | What runs once warm |
|---|---|---|---|---|
| `tier0-start-unfused` | on | off | off | Mostly Tier 1, built block by block, unfused |
| `tier1-fused` | off | on | off | Tier 1, whole schedule built up front, fused |
| `default` | library default | library default | library default, must be off | Read `tiers` in the report |

Before timing anything, `scaling.py` opens all three references and stops if any handle reports its JIT on. Background compilation could change the code between rounds, and the harness cannot isolate it.

No reference isolates Tier 0. A block runs in Tier 1 from its second counted visit, and a loop that keeps repeating moves there inside one call, and the handle keeps its schedule for later calls. The C ABI does not report which tier ran a block.

## Memory workloads

| Workload | Memory at N, 5N | Added gas |
|---|---|---|
| `memory-steady` | 8 KiB, 8 KiB | Linear: 93 a pass |
| `memory-expanding` | 32 KiB, 160 KiB | Loop gas plus quadratic expansion gas |

Quote `memory-steady` for cost per gas. The ns/gas of `memory-expanding` mixes loop work with expansion pricing; use it only to compare the engines on growing memory.

## Method

- A round times N and 5N on both engines. The order of the engines and the order of the sizes both alternate.
- `bench.measure` checks status, gas and output of every timed call. One mismatch or failed call ends the run without a report.
- Each round gives one time growth per engine. The report holds the median growth divided by the added gas, a 95% interval from order statistics, and the raw samples.
- `median_time_growth_ns` is the plain difference between the median times at 5N and N.
- Blood/Zig is the median of the per-round ratios. Below 1, Blood costs less per added gas.

The verdict is `inconclusive` when the interval includes 1, when there are fewer than 6 rounds, or when any round took no longer at 5N than at N. Rerun on a quieter host or with a larger `--batch`; do not quote the ratio.

`LIMITATIONS` in `scaling.py` is copied into every report.
