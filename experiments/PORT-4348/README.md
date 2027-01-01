# PORT-4348: compile only what runs

Standalone experiment beside `bench/compare/runners/rust-revmc`. Nothing in the repository depends on it.

**Decision: EXPERIMENT.** Do not replace the existing runner. It must keep reporting stock revmc.

## The user and the unmet job

The runner is a benchmark of a competitor engine. Its user is a developer deciding whether to put an LLVM EVM compiler behind a node, simulator or test suite. They need to know how long until a contract runs natively, and whether compiling ever pays for itself. Today's runner compiles every account's code in full before the first transaction and has no interpreter arm, so it answers neither. The wait is long: 6.4 s for `seaport` and 22.5 s for `aggregation_router_v6` here.

## Three designs

| | Start | What LLVM sees |
|---|---|---|
| Today (`eager`) | Blocks on every contract | All code |
| Best on the current stack (`full`) | Interprets, compiles executed contracts on one background thread. revmc's own runtime uses the same idea; this is a small model of it, not that runtime | All code of executed contracts |
| Candidate (`sliced`) | Same, with block coverage recorded while interpreting | Only basic blocks seen to run |

A slice has the original's length, with unseen blocks overwritten by `INVALID`. It behaves exactly like the original until control reaches a blanked block, where it halts exceptionally. **Any** exceptional halt inside a slice discards the uncommitted transaction and re-runs it in the interpreter. The rule covers every halt because revmc collapses halt reasons by default. The contract is then interpreted until a wider slice arrives. It is compiled in full after 4 slices, when a halt turns out to be genuine, or when a slice would keep over 75% of the bytes.

## Results

Base `b3ceefa75f95`, revmc `6860b6f7bbda`, LLVM 22.1.8, Rust 1.97.0, 4-core Intel Xeon 2.1 GHz VM shared with other jobs. Timed runs held a lock against other heavy builds, but the host was not idle. Per-transaction times moved by up to about 50% between identical runs, so treat small differences as noise.

Time until a transaction runs fully natively, in ms. Median of 3 runs, or one run where marked *.

| Workload | today | tiered full | sliced | bytes compiled |
|---|--:|--:|--:|--:|
| seaport | 6,350 | 5,460 | 22 | 187 / 24,367 |
| uniswap_v3_pool | 3,350 | 4,430 | 237 | 1,896 / 22,142 |
| usdt * | 588 | 602 | 49 | 1,146 / 11,075 |
| uniswap_v4_pool_manager * | 3,220 | 3,340 | 228 | 4,020 / 28,341 |
| curve_3pool * | 3,910 | 5,200 | 500 | 2,925 / 21,199 |
| usdc_proxy | 119 | 252 | 26.5 | 250 / 2,186 |
| aggregation_router_v6 * | 22,500 | 20,500 | 3,690 | 25,049 / 150,614 |
| weth | 204 | 203 | 39.9 | 663 / 3,124 |
| burntpix | 8,410 | 8,180 | 1,650 | 7,884 / 37,203 |
| entry_point_v0_7 * | 10,600 | 10,900 | 2,380 | 13,293 / 61,319 |
| balancer_vault * | 9,340 | 9,510 | 2,280 | 8,541 / 43,896 |
| erc20_transfer | 519 | 468 | 118 | 660 / 3,446 |
| universal_router * | 6,110 | 5,940 | 1,570 | 11,001 / 47,419 |
| curve_stableswap | 451 | 571 | 280 | 2,219 / 4,055 |
| fibonacci | 15.8 | 17.0 | 17.5 | 36 / 36 |
| snailtracer | 2,460 | 3,500 | 2,720 | 10,960 / 10,960 |
| cold_large_contract | 9.25 | 10.4 | 12.9 | 19 / 20,425 |

- Geometric mean over these 17: about 5.7x sooner than tiered full and 5.1x sooner than today. There is no gain when most code is hot, or when revmc already drops the dead code.
- The sub-millisecond first result comes from tiering, not from slicing. Profiling makes that first transaction up to 2.3x slower.
- Native code from a slice is about as fast as from the full contract.
- On one core, `uniswap_v3_pool` pays back its compile after about 12,600 calls instead of 178,800. `seaport`, `usdc_proxy` and `cold_large_contract` never pay it back: these calls are so short that the interpreter is as fast.

### Adverse: every transaction takes a different path

Inputs rotate through every 4-byte constant in the target contract, with and without arguments, plus junk and gas-starved calls. Transactions finished in 10 s, sliced relative to tiered full:

- One run on each of 10 workloads: geometric mean 0.92x, from 0.51x to 1.48x.
- Three repeats of the four worst: `weth` 0.91x, `usdt` 0.94x, `uniswap_v3_pool` 0.98x (all within noise), and **`universal_router` 0.72x, a real regression**. Its slices are wasted work queued ahead of the full compile. Going to full after one slice gave 0.88x there, with a wide spread.

### Correctness

Oracle: revm's interpreter. Compared: status, gas, output, logs and every state change, on all 38 non-precompile workloads.

| Check | Transactions | Deopts | Mismatches |
|---|--:|--:|--:|
| First slice kept, never widened | 6,432 | 6,118 | 0 |
| Normal policy | 6,432 | 109 | 0 |
| Tiered full | 6,432 | 0 | 0 |
| Control: guard removed | 6,432 | 0 | 5,832 |

- The control fails on 26 workloads. On the other 12, no input produced a wrong visible result without the guard, so they say little about it.
- Most first-slice transactions end in the interpreter after a deopt, so that row tests that no escape is missed, not that much native code is right.
- 6 halted transactions differ in which unchanged slots were loaded, for stock full compiles as well. Native code charges a section's gas up front and can stop before a load. This is counted as `load_diffs`, not as a mismatch.
- Base-call gas equals the published `RESULTS.md` figure on all 38 workloads. The unmodified original runner and the `eager` arm agree on gas and output on the 17 timed ones.

## Decision and threshold

Slicing changes how soon LLVM code is usable on stable traffic. It does not help shifting traffic. It also does not make a case against Guillotine's own JIT, whose documented compile time is 4–909 µs. That JIT was not run here because Zig is unavailable.

Move to SWITCH for an LLVM tier only if, on recorded mainnet traffic on an idle host, all of these hold. Drop the idea if any fails:

1. Median time to native is at least 3x better than revmc's own runtime.
2. No workload completes less than 0.95x as many transactions in the first 10 s. **Fails today**: `universal_router` is at 0.72x.
3. Fewer than 1 in 1,000 transactions are re-run after the first minute.
4. Zero visible mismatches over at least 1 million distinct transactions.

## Limits

- Inputs are fixtures and synthetic selectors, not recorded traffic. x86_64 Linux only.
- The guard needs an uncommitted transaction that can be re-run. Streaming tracers and hosts with outside effects would need more.
- The 75% cutoff was chosen after one slice of `snailtracer` (95% hot) took 11.9 s to compile against about 2.4 s in full. The cause was not found. The cutoff has not been validated on unseen contracts.
- Not done: formal proof, persistent caching, revmc's own runtime as an arm, ARM64.

## Run

```sh
export LLVM_SYS_221_PREFIX=/path/to/llvm-22
bash experiments/PORT-4348/demo.sh            # or: demo.sh uniswap_v3_pool
rustc --edition 2024 --test experiments/PORT-4348/src/slice.rs -o /tmp/slice_test && /tmp/slice_test

E=experiments/PORT-4348; B=$E/target/release/port-4348; W=bench/compare/workloads
python3 $E/bench.py correct --bin $B --workloads $W --out correct.json
python3 $E/bench.py time    --bin $B --workloads $W --out time.json --only seaport,weth   # --orig adds the original runner
python3 $E/bench.py adverse --bin $B --workloads $W --out adverse.json --ms 10000
python3 $E/bench.py report correct.json time.json adverse.json
python3 $E/adverse_repeat.py $B $W
```
