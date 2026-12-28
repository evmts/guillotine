# Blood migration evidence (FAILED · DEPRECATED)

> [!CAUTION]
> **Experiment failed and deprecated (2026-12-28).** On the evidence recorded below (4×–24× slower than Zig Guillotine with JIT disabled, 34% of Osaka state tests unsupported, pre-alpha compiler), the Blood migration experiment was marked failed and all Blood projects were discontinued on 2026-12-28. The measurements below are preserved as a historical record.

## Single frames

The [raw samples](results/frames/scaling.json) show that the Blood interpreter took more time per additional unit of gas on every loop. This implementation rebuilds its jump map and uses an opcode interpreter. Guillotine's Zig engine uses warm schedules and can fuse instructions. The measurements cannot isolate the compiler or the language.

| Loop | Zig ns/gas | Blood ns/gas | Paired Blood / Zig time, 95% interval |
|---|---:|---:|---:|
| Arithmetic | 0.782 | 10.153 | 13.00× (12.98–13.08) |
| Branches | 0.387 | 7.872 | 20.37× (20.21–20.42) |
| Fixed memory | 0.595 | 9.486 | 15.94× (15.88–16.00) |
| Growing memory | 0.681 | 8.298 | 12.18× (12.08–12.38) |
| MULMOD and EXP | 1.856 | 7.829 | 4.22× (4.20–4.24) |

[Scaling method](bench/SCALING.md) with default Zig settings, JIT disabled, on an Apple M4 Pro Mac mini running macOS. Each pair compares N and 5N loop iterations. There were 30 rounds of two calls per batch. The report also includes unfused and whole-schedule references. The [end-to-end call samples](results/frames/bench.json) used 30 rounds of six calls. They include a whole Zig transaction and a Blood frame, so their fixed costs differ. These synthetic loops say nothing about real block throughput.

- Blood source `005282c7e58258ac2aa52c44a6c59d8ddfce4dac`, version 0.0.19, release library built by `python3 blood/verify/prove.py --out blood/out/proved`. [Source, library and tool hashes](results/frames/ir_pins.json) identify the build. Temporary directory prefixes are removed from the reports.
- Zig source `20b4c244081fef4beb8cafea632d82989cc3e787`, version 0.17.1, `zig build shared -Doptimize=ReleaseFast -j3`. Both benchmark scripts record the Blood source in the revision field and identify the Zig reference in the build field.
- [Core](results/frames/full2-fuzz.json), [storage](results/frames/full2-storage_fuzz.json) and [context](results/frames/full2-ctx_fuzz.json) ran 209,950, 27,940 and 10,569 cases respectively. All passed. The scripts in `blood/fuzz` used `--seed 20261222` with `--count` of 200000, 25000 and 10000 respectively, plus fixed cases. The ABI only observes selected state. See the campaign documents for coverage.
- `make -C blood check test` passed 221 tests in each build mode. The same 221 passed with `blood test --release --asan --timeout 40` using Homebrew clang 22 for sanitizer instrumentation. Apple clang 17 hung during sanitizer initialization even for an empty C executable. Lint reported large copied structures.
- Python unittest discovery in `blood/fuzz`, `blood/bench` and `blood/verify` passed 99, 35 and 94 tests. The [scalar](results/frames/verify_ir.json), [word](results/frames/verify_words.json), [storage](results/frames/storage.json) and [context](results/frames/context.json) proofs cover 16 compiled functions. The interpreter, rollback and allocator remain outside the proofs.

## Nested frames

Revision `37990a5171f62d812a28a133a176b518d8390713` introduces nested call and creation frames, rollback, account destruction and full reporting of touched state. Both test modes passed 312 tests. The [nested campaign](results/calls/nested1.json) passed 10,583 cases including 10,000 generated with seed 20261222. The [pinned library](results/calls/ir_pins.json) has [two additional gas proofs](results/calls/calls.json). See [CALLS.md](CALLS.md) for prestate requirements.

## Transactions

The executable sources at `3380f77db10b8b0df47600cf8e4d81a26abd1ab2` match the [55 pinned source files](results/transactions/ir_pins.json). All 400 Blood tests passed in both development and release mode. The C entry point covers Osaka transaction types 0, 1 and 2 with a recovered sender and caller-supplied state. It explicitly refuses delegated execution and precompiles. Use the [transaction ABI](TX.md) for its precise input contract.

### Differential checks

Both [transaction](results/transactions/r7a-tx_fuzz.json) [runs](results/transactions/r7b-tx_fuzz.json) used the same reference build as the frame benchmark. Each included 10,000 generated and 1,251 fixed cases. The two runs repeat the fixed cases. No comparison failed.

| Seed | Compared successes | Compared execution failures | Compared admission rejections | Blood-only boundary checks |
|---|---:|---:|---:|---:|
| 20261222 | 6,062 | 4,045 | 1,097 | 47 |
| 20261223 | 6,039 | 4,025 | 1,140 | 47 |

The Blood-only checks exercise malformed inputs and unsupported features, including chain IDs outside Zig's ABI. See [campaign limits](fuzz/TX.md) for the fields that cannot be compared. To replay, use the [commands in the package guide](README.md#compare-with-zig) with either seed. On this same library, seed 20261222 also passed 209,950 [core](results/transactions/r7c-fuzz.json), 27,940 [storage](results/transactions/r7c-storage_fuzz.json), 10,569 [context](results/transactions/r7c-ctx_fuzz.json) and 10,583 [nested](results/transactions/r7c-call_fuzz.json) checks, with the same counts and flags as above. Together the six runs executed 281,544 checks.

### Verification

The [proof commands](README.md#prove) checked 21 functions in normalized LLVM IR. [Transaction helpers](results/transactions/tx.json) cover the calldata gas floor and refund cap. The [settlement proof](results/transactions/settlement.json) covers all four 64-bit inputs and refuted all 16 generated mutants. It proves the gas accounting arithmetic only. No proof establishes that the transaction executor supplies the correct arguments, debits balances correctly, or rolls back every failed frame. There is no Lean refinement proof of the Blood interpreter.

The first gas-floor proof could not model two standard-library helper calls. Explicit overflow checking made the compiled expression verifiable. A separate uniqueness test timed out on a 64-bit division query. Splitting the claims and checking non-wrapping integer arithmetic made the same domain tractable. All 19 settlement tests passed. The other verifier, differential and benchmark suites passed 126, 167 and 67 tests respectively using Python unittest discovery.

### Official state tests

The adapter scanned all 10,693 files from Ethereum execution-specs `tests@v21.0.3` after verifying the archive SHA-256. It selected Osaka only. Of 14,664 Osaka entries, **9,636 passed, 0 failed, 5,003 were unsupported and 25 were inapplicable**. The other 68,895 entries target different forks. See the [whole-tree summary](results/transactions/eest-summary.json) and [directory counts](results/transactions/ee3.json). The summary omits the per-directory breakdown and temporary command paths.

Unsupported entries comprised 799 type 4 transactions, 708 type 3 transactions, 32 delegated senders, 21 direct precompile recipients and 3,443 refusals during execution. A diagnostic replay of the last group is detailed below. The 25 inapplicable entries have invalid signatures or chain IDs outside the wire format. Neither category counts as passing.

The [adapter](conformance/README.md) checks state roots and log hashes. It cannot tell whether an invalid transaction was rejected for the expected reason. For accounts empty both before and after execution, it uses the fixture to decide whether the account remains in the trie. This limits independence of that part of the root comparison. The 38 adapter tests passed. To reproduce on the pinned fixture tree, run the documented command without a path or limit.

### Diagnostic replay

A disposable copy of the pinned transaction sources returned distinct fatal codes for nested calls to precompiles and delegated code. The binding translated each code back to status 9 before validating the result. The adapter recorded the first refusal for each transaction. Running the same `for_osaka` selection with this library reproduced every directory count, the rejection breakdown and the failure list. This identifies which check in Blood refused execution. It does not independently verify that the refusal was correct.

Diagnostic library SHA-256 `b9cb7addc0e34c9cfadc47faf978b2279acc2e1d51cc139834cbadbcd92a9741`. These figures come from a separate build and are excluded from the speed comparisons.

| First unsupported nested target | Entries |
|---|---:|
| precompile 0x100 | 415 |
| precompile 0xe | 367 |
| precompile 0xc | 351 |
| precompile 0x1 | 325 |
| precompile 0x5 | 299 |
| precompile 0x8 | 261 |
| precompile 0xa | 207 |
| precompile 0x7 | 150 |
| precompile 0xd | 130 |
| precompile 0xf | 129 |
| precompile 0xb | 124 |
| precompile 0x3 | 120 |
| precompile 0x6 | 114 |
| precompile 0x9 | 106 |
| precompile 0x2 | 92 |
| precompile 0x4 | 87 |
| precompile 0x11 | 74 |
| precompile 0x10 | 73 |
| delegated code | 19 |

### Sanitizer and mutation checks

All 400 tests passed in `blood test --release --asan --timeout 60` with `BLOOD_CC` set to a wrapper invoking Homebrew clang 22 with `-isysroot "$SDKROOT"`, `BLOOD_RELEASE_CC=clang`, `BLOOD_OBJ_CACHE=0` and `BLOOD_NO_VERDICT_CACHE=1`. To check the caller of the proved settlement function, a disposable build reversed the final two arguments of `tx_settle_gas` in `tx_run.blood`. Exactly 35 of 400 release tests failed. The unmodified release build passed all 400.

### Whole transactions

The [transaction benchmark](bench/TX_BENCH.md) uses the transaction entry points of both libraries. It checks each timed result. The [raw samples](results/transactions/txbench.json) use the original Zig reference with JIT off. The table shows median elapsed time in microseconds and median paired ratios, with 95% intervals. Each ratio compares equal transaction inputs. A ratio above one means the Blood implementation took longer.

| Transaction | Zig µs | Blood µs | Blood / Zig time |
|---|---:|---:|---:|
| Plain transfer | 4.8 | 39.2 | 8.20× (7.89–8.36) |
| Synthetic token transfer | 8.8 | 46.7 | 5.33× (5.17–5.62) |
| 5,000 storage iterations | 767.1 | 6,624.2 | 8.62× (8.56–8.65) |
| 1,000 calls to 1 byte | 192.5 | 4,838.8 | 24.97× (24.23–25.52) |
| 1,000 calls to 24 KiB | 215.8 | 167,851.4 | 787.48× (744.59–819.13) |
| 100 contract creations | 204.2 | 1,114.2 | 5.46× (5.41–5.51) |
| 100 creations with 10,000 slots | 255.7 | 8,597.6 | 33.67× (31.87–34.95) |
| 2,500 Keccak iterations | 1,266.3 | 5,274.4 | 4.16× (4.10–4.18) |

The largest gap involves repeated calls. In a separate single observation, a transaction using 16,777,097 gas made 117,158 calls to the same 24 KiB contract. Blood took 19.651 s and Zig took 0.023 s. There is no confidence interval for that observation. The marginal cost per call for 24 KiB versus 1 byte was 34.91× in Blood and 1.02× in Zig. The Blood call path copies callee code and makes a fresh jump map on every invocation.

Both libraries process a transaction through Python ctypes. Blood parses and writes state buffers inside the measurement. Zig keeps a warm handle and copies its account and storage maps. For creation with 10,000 slots, the marginal ratio after subtracting fixed costs is 15.51× (14.18–17.58). These are synthetic workloads. None establishes a production block speed or a language-wide advantage.

### Compiler flags

The [flag sweep](results/flags/) used the nested-frame revision and compared the same loops against default Zig at `20b4c244`. Each release build passed 19,950 core cases with seed 20261222 before timing. The table gives Blood's marginal nanoseconds per gas. The rows ran sequentially. Small differences across rows can reflect drift between runs.

| Release build | Arithmetic | Branches | Fixed memory | Growing memory | MULMOD and EXP |
|---|---:|---:|---:|---:|---:|
| Default | 10.278 | 7.915 | 9.555 | 8.388 | 7.904 |
| `--opt 3` | 10.300 | 7.945 | 9.560 | 8.369 | 7.875 |
| Thin LTO | 10.268 | 7.948 | 9.661 | 8.540 | 7.881 |
| Both options | 10.309 | 7.947 | 9.596 | 8.366 | 7.865 |
| Built through `prove.py` | 10.131 | 7.932 | 9.611 | 8.430 | 7.851 |

No flag combination materially reduced the gap on these loops. Only the build through `prove.py` has a proof capture.

### Checks against the parent revision

The complete build on the parent Zig sources at `54a30e0c2b7015ebb2f278736b6eb2c1e77470a2` passed `zig build check`, `zig build` (29 steps), `zig build test-opcodes` (885 tests) and `zig build check-memory-audit`. The scanner covers Zig and Rust. See [MEMORY.md](../MEMORY.md) for Blood ownership and limits.

A fresh `zig build shared -Doptimize=ReleaseFast -j3` yielded a different library hash. We repeated all 281,544 checks with that reference, the same Blood artifact and the same seeds, with zero failures. The [first](results/transactions/head-tx_fuzz.json) and [second](results/transactions/second-tx_fuzz.json) transaction summaries and the other `head-*.json` files identify both binaries. The [repeat benchmark](results/transactions/txbenchhead.json) again found the same large gap for repeated calls. Its single probe took 19.628 s in Blood and 0.024 s in Zig.

## Shared account code

Revision `c71681155efb8f855f219a7ee70054ddbcd3fea2` uses an immutable code index for nested calls and stored transaction roots. The first JUMP or JUMPI builds a destination map. Reverting a deployment discards its code and map together. Each frame still gets a fresh 32 KiB stack. The C transaction export builds a new journal per transaction.

The [manifest](results/shared-code/ir_pins.json) binds the release library to 56 input files. The same seven compiled-code reports passed for all 21 functions in the [proof inventory](verify/PARITY.md). The [separate Z3 model](verify/CACHE.md) passed 124 invariant and transition checks and six lemmas. All ten mutations had counterexamples with unsatisfiable matching controls. The [model results](results/shared-code/cache9.json) assume correct map construction, valid snapshots and container semantics. They give no guarantee about allocation failures, machine code or memory safety.

All 417 Blood tests passed in development, release and the separate clang 22 AddressSanitizer build. Lint still reports large copied structures. Removing map truncation in an earlier disposable build broke three tests, including the deployment and revert property on seed 0. Python discovery passed 156 verifier tests (including 11 for the cache model), 167 fuzz harness tests, 67 benchmark tests and 38 conformance adapter tests.

The [six campaigns](results/shared-code/) repeated the counts, seeds and Zig reference from the parent-revision check. All 281,544 checks passed. The [first](results/shared-code/f9-tx_fuzz.json) and [second](results/shared-code/s9-tx_fuzz.json) transaction runs include 22,408 comparisons to Zig and 94 Blood-only boundary checks. The fixed cases repeat. See the [comparison limits](fuzz/TX.md).

The [whole-tree replay](results/shared-code/eest-summary.json) matched the prior build's directory counts, refusal reasons, rejection counts and failure list across 10,693 files. Osaka still has 9,636 passes, 0 failures, 5,003 unsupported and 25 inapplicable entries. The same fixture-assisted empty-account and rejection-reason limitations apply.

### First paired run

The [transaction samples](results/shared-code/speedbench.json) compare the candidate with the old Blood library (`3380f77d`) and Zig (`54a30e0c`) on the same host in the same 24 rounds. All sizes completed. The single observation with 117,158 calls took 0.540 s, down from 19.572 s. Zig took 0.022 s. The marginal cost of a call to 24 KiB relative to 1 byte fell from 34.74× to 0.91×. The latter is a noisy ratio of differences.

| Transaction | Zig µs | Earlier Blood µs | Shared code µs | Shared / earlier time, 95% interval |
|---|---:|---:|---:|---:|
| Plain transfer | 4.6 | 36.5 | 36.2 | 0.989 (0.979–1.005) |
| Synthetic token transfer | 8.5 | 49.6 | 48.7 | 0.985 (0.976–0.996) |
| 5,000 storage iterations | 776.0 | 6,586.2 | 7,203.7 | 1.095 (1.088–1.103) |
| 1,000 calls to 1 byte | 194.3 | 4,861.2 | 4,821.5 | 0.990 (0.950–0.996) |
| 1,000 calls to 24 KiB | 220.0 | 168,049.9 | 4,805.8 | 0.029 (0.028–0.030) |
| 100 creations | 205.0 | 1,093.8 | 1,101.0 | 1.009 (0.998–1.013) |
| 100 creations with 10,000 slots | 263.1 | 8,471.5 | 8,629.5 | 1.017 (1.011–1.025) |
| 2,500 Keccak iterations | 1,268.4 | 5,278.6 | 5,549.1 | 1.053 (1.043–1.059) |

The [standalone opcode loops](results/shared-code/paired9.json) showed median paired ratios of 0.973–1.007. These use the raw ABI, which does not exercise the transaction driver. The separate measurement used the five programs and sizes in `scaling.py`, four warmup batches and 60 paired rounds of three calls to each Blood release via `bench.blood_batch`. Order alternated by round and size order every two rounds. Both versions had to match Zig's gas and expected output before timing. For each pair the ratio is (5N time − N time) for p9 divided by that difference for p7. Intervals use `bench.median_interval`.

The storage and Keccak transaction loops exceeded the proposed 3% regression limit despite the large improvement in repeated calls.

## Transaction driver

Revision `4441ea2f3851291460dcb477098139b14be77a69` borrows the running code and jump map for a sequence of ordinary opcodes. A call, creation or missing map ends the borrow. The first jump can then build its map and resume at the same program counter. The [driver model](verify/DRIVER.md) compares this loop with `c7168115` one transition at a time.

- The [release manifest](results/driver/ir_pins.json) covers all 56 build inputs from the package. All 21 compiled helper proofs passed again. Both the [cache](results/driver/cache10.json) and [driver](results/driver/driver10.json) models passed, with 10 and 8 negative controls respectively. Neither model proves the compiled interpreter.
- `make -C blood check test lib` and the separate release AddressSanitizer run passed all 421 tests per mode. The four new cases include a gas-bounded jump loop and a randomized comparison against the context interpreter. Lint still advises against large copies.
- All [six campaigns](results/driver/) passed again on this library with the same seeds and 281,544 checks. The [official replay](results/driver/eest10.json) matched the directory counts, rejection breakdown, refusal reasons and failure list of `3380f77d`. The same limitations and 5,003 unsupported Osaka cases remain.
- Python discovery passed 166 tests in `blood/verify`, 167 in `blood/fuzz`, 67 in `blood/bench` and 38 in `blood/conformance`.

### Final paired run

[Transaction samples](results/driver/driverbench.json) from the same machine and method, with the original Blood library and Zig timed again in the same rounds as the revised driver. The table uses medians in microseconds. The last column gives paired time ratios with 95% intervals.

| Transaction | Zig µs | Original Blood µs | Revised Blood µs | Revised / original time |
|---|---:|---:|---:|---:|
| Plain transfer | 4.5 | 35.5 | 36.0 | 1.024 (1.014–1.032) |
| Synthetic token transfer | 8.8 | 48.5 | 49.5 | 1.015 (1.001–1.026) |
| 5,000 storage iterations | 772.7 | 6,589.9 | 6,604.1 | 1.008 (1.000–1.011) |
| 1,000 calls to 1 byte | 195.8 | 4,859.6 | 4,583.8 | 0.955 (0.929–0.976) |
| 1,000 calls to 24 KiB | 209.0 | 167,265.6 | 4,888.8 | 0.029 (0.028–0.030) |
| 100 creations | 204.2 | 1,088.6 | 1,100.1 | 1.008 (1.003–1.014) |
| 100 creations with 10,000 slots | 261.0 | 8,504.1 | 8,748.2 | 1.015 (1.008–1.033) |
| 2,500 Keccak iterations | 1,268.3 | 5,218.8 | 5,182.4 | 0.991 (0.987–0.996) |

The marginal ratio for large versus tiny callees was 1.00 in revised Blood, 34.62 in original Blood and 1.03 in Zig. We did not count allocations. The single 117,158-call probe took 0.532 s in revised Blood, 19.615 s in original Blood and 0.0218 s in Zig. That is a 36.9× improvement over original Blood on this one input. On the repeated 1,000-call workload the revised interpreter still took 23.1× Zig's time. All eight workloads were faster on Zig.

The [five standalone loops](results/driver/paired10.json) used the first paired run's method, substituting p10 for p9. Median ratios ranged from 0.977 to 1.006. The largest median slowdown among all transaction sizes was 2.7% for 20 creations with 10,000 slots. Some intervals extend past 3%. The speedup comes from changing how frames share code. This experiment cannot isolate the language or predict block throughput.

### Repository checks

The final driver and verifier sources passed `zig build check`, `zig build --summary all` (29/29 steps), `zig build test-opcodes --summary all` (885/885 tests) and `zig build check-memory-audit` on the M4 Pro Mac mini. The audit found 1,072 covered Zig scopes and 30 Rust exports. It does not inspect Blood. [MEMORY.md](../MEMORY.md) describes the lifetime of code, jump maps and frame data.
