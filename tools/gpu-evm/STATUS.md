# Verification status

This branch is a work in progress. The results below came from successive development builds on an
Apple M4 Pro Mac mini and, where indicated, an M3 Max MacBook Pro. They establish component behavior. No single revision has passed the full suite.

## Compiled dispatch and arbitrage search

- At `ca7a67c50` all 47 acceptance cases passed with Metal validation.
  The six engine differential tests checked 958 batches and 25,941 transactions,
  including 301 on the compiled tier. The compiled fuzzer replayed seeds 6000–6002
  with 93 transactions and zero failures. JIT seeds 1–4 exercised 761 compiled
  and 755 interpreted transactions with no mismatches.
- The compiler originally emitted some resume blocks before assigning their stack
  offsets. Engine seed 6002 exhausted gas and JIT seeds 2 and 3 returned incorrect
  data. The fix lays out live values first. Regression tests exercise sequential
  calls, loops, rollback, selectors and fallback.
- The 8 KiB automatic compilation heuristic on `22d1a5490` passed 47 acceptance
  and 36 host tests. Another 20 ReleaseFast checks covered repeated senders,
  hot recipients, depth 1–3, compiled ERC-20, WETH, swaps and 65,536 transfers.
- [Paired transfer results](BENCHMARK.md) and [MEV search](MEV.md) cover the
  final implementation. Both transfer cases missed 10×. All measurements
  were taken on a busy machine and exclude initial compilation during warmup.

## Metal throughput changes

The native transfer kernels and fused settlement passed all 36 acceptance cases on
`71f613d40`. The expanded tests on `34447f700` passed all 39. The latter commit changes
tests only. The engine counts transactions committed by its native transfer kernels in
`Stats.native_transfers`. This is a subset of the interpreter tier. The public example
matched serial Guillotine for 4,096 receipts and the final state.

| Check | Outcome on the M4 Pro |
| --- | --- |
| GPU opcode tests | 55 passed, including aligned and unaligned memory, jumps and exact step counts across suspensions |
| Transfer eligibility and host workers | 3 encoding, 4 scheduling and 3 worker-pool tests passed |
| Commit and receipts | 4 settlement tests and all 8 tests in the receipt decoder module passed. A malformed chunk cannot write into the next worker's allocation. |
| State and replay | 5 state, 2 regroup, 5 engine differential and 5 end-to-end differential tests passed |
| Additional checks | 9 CLI, 5 device and 1 transaction-state test passed. Both the 311-transaction smoke test and the 5 official Cancun ADD cases passed. |
| Benchmark | 6 Python tests passed. See the [paired results](BENCHMARK.md) for the independent transfer runs. |

The experimental interpreter caches remain outside the branch. Both the register-caching
variant and the threadgroup-memory variant passed opcode tests but slowed down ERC-20
execution when measured with the GPU initially idle. The open issues below still apply.

## Combined review build

The combined Metal changes at `bc99fdbf1` passed 34 acceptance tests on an M4 Pro Mac mini. In particular,
32 withdrawals from a sufficiently funded contract completed in one round. At `7e9efae75` all 35 passed,
including a new test for a failed fee credit and recovery by reloading a trusted snapshot.

| Check | Result |
| --- | --- |
| CLI | 9 passed, including partial thread startup, empty fuzz runs and missing JIT coverage |
| Device | 5 passed. The jump bitmap test compared 256 inputs of lengths 0–127 against the host scanner. The old shader overwrote the first canary at length 29. |
| Host paths | Worker pool 2, receipt decoder 6, encoding 2 and scheduling 3 passed |
| Execution | Transaction model 1, settlement 3, state 5 and regrouping 2 passed |
| Differential | 5 engine tests and 5 end-to-end tests passed, including a deliberate mismatch |
| [Paired measurements](RESULTS.md) | All 48 rows verified. The busy host limits performance conclusions. |

All 50 GPU opcode tests passed during integration. On `7e9efae75` the Debug benchmark completed one
warm-up and ten measured batches at each of 128, 512 and 65,536 ETH transfers, matching serial Guillotine.
The two-worker interpreter smoke test passed seeds 1–4 (311 transactions), and all five Cancun ADD cases
in the official state fixtures passed. This covers a small subset of those fixtures.

## Known failures

- At `788d4023a`, 26 of 34 CPU reference tests passed. The eight disagreements with revm involved
  nonce limits, creation over existing storage, delegation and gas refunds. The device precompile suite
  passed 18 of 21. Three MODEXP comparisons failed on that build. The CPU
  reference disagreements remain open. See the output fix below for MODEXP.

## Fee settlement and refusal

On the M4 Pro, the synthetic Osaka seeds `2350` (normal) and `40232` (tight)
reproduced a fatal post-commit fee overflow on the earlier build. Both pass
after the [settlement change](verify/smt/fees.md). The engine can refuse
the overflowing transaction before a partial state becomes visible. Tests
cover a high beneficiary spending first, a zero tip, a later refusal undoing
earlier parts, four queued batches, a beneficiary change and a partial fee
chunk across reused inputs.

The isolated fee change passed a ReleaseFast interpreter comparison against
serial Guillotine for seeds 28100000–28103599. That covered 249,228 transactions
with zero differences and 1,182 device batch refusals. Refusals are checked for
unchanged state and replay behavior and are separate from completed transactions.
To repeat, use 120 cases per command. Increase the seed by 120 after each command.

```sh
zig build gpu-evm-build -Doptimize=ReleaseFast || exit 1
seed=28100000
for profile in mixed program conflict transfer create; do
  for fork in cancun prague osaka; do
    for limits in normal tight; do
      ./zig-out/bin/guillotine-gpu-fuzz --seed "$seed" --count 120 --fork "$fork" \
        --profile "$profile" --limits "$limits" --engine interpreter --tries 0 || exit 1
      seed=$((seed + 120))
    done
  done
done
```

## Scheduler proofs and differential model

The [GPU Lean library](verify/lean/README.md) builds with Lean 4.35.0. The audit
checked 1,291 declarations and 54 required theorems. Its negative test rejected
a private assumption outside the usual namespace. This covers the mathematical
model under the stated hypotheses. Device execution still needs independent
differential tests.

On the M4 Pro, the scheduler model matched sequential execution for 1,373,632
exhaustive cases and 1,000,000 random batches (seed 2026122701). The runner
distributes the requested count across twelve streams, including remainders,
and fails if the completed count differs. Run from `tools/gpu-evm/verify/model`:

```sh
python3 -B -m unittest test_check
python3 -B e2e_check.py
python3 -B prove_random_jobs.py  # requires z3-solver
python3 -B check.py --mutants
python3 -B check.py --random 1000000 --seed 2026122701
```

The tests compare 512 generated counts and seeds (seed `0xDD29FE74`) with a
case-by-case round robin. A separate CLI check runs all exhaustive sweeps and
requests 13 random cases, exposing the lost remainder from before `dd29fe74`.
The Z3 check executes `check.random_jobs` with symbolic integers for both
inputs. It proves the exact stream sizes and consecutive seeds for every
nonnegative count under the arithmetic assumptions in `prove_random_jobs.py`.
The proof ends at the plan. The CLI check exercises worker delivery.

## Checks observed on December 24–25, 2026

| Check | Observation |
| --- | --- |
| Mixed batch example | The GPU and the serial reference agreed on 4,096 receipts and 4,099 accounts. The GPU returned 3,968 successes, 64 reverts and 64 invalid transactions. A second batch with an unsupported transaction left the state unchanged. |
| Device tests | 4 passed, covering dispatch order, compiler diagnostics, data layout and hashing. |
| Arithmetic | 9 device tests passed on the initial implementation, including random and boundary cases for multiword operations. |
| Engine differential tests | 5 passed on a development build, covering restricted resources, retries, suspension, Cancun and Prague. |
| Transaction ordering | All 24 original acceptance tests passed after the retry fix. This includes changes to a slot or account that another transaction observes before the value returns to its initial state. |
| Expanded acceptance suite | 27 of 28 passed on the first expanded run: concurrent withdrawals from a sufficiently funded contract used two rounds where the test expects one, because no kernel emitted the PAY records of rule 13. |

## Payer records on the isolated correctness branch before integration

Debug host code on the M4 Pro, except where the table says otherwise.

| Check | Result |
| --- | --- |
| `acceptance` | 34 of 34, with the unchanged case above and 6 new ones |
| `txstate` | 1 of 1. The model computes shares in wei and checks each record. The test requires rounded shares. |
| `opcodes` | 50 of 50 |
| `engine_settle`, `engine_state`, `engine_batch`, `engine_regroup`, `engine_schedule` | 3, 5, 2, 2 and 3, all passed |
| `engine_differential` | 5 of 5 |
| `differential` | 5 of 5. The suite did not compile before this revision. |
| Mutants of `acct_covers` | Three of three found: a need that wraps, a share rounded down, no limit at 2^96 |
| Rounding proof | `GpuEvm.Shares` builds with the allowed axioms |
| Fuzzer, ReleaseSafe, interpreter | Osaka 3,052 cases, Prague 500, Cancun 500, Osaka with tight lanes 532. Two failures, both `error.BalanceOverflow` below, both also on `788d4023a`. |
| Compiled tier | Not checked. WETH9 still compiles as a unit. `--engine compiled` ran 60 cases and reported 0 compiled transactions. |

## Outstanding checks

- Resolve the CPU reference and device precompile disagreements and rerun the complete GPU suite on one clean revision.
- Expand compiled differential fuzzing, official state fixture coverage and proof checks.
  Count refusals separately from passes. The mutant kernel mentioned in `state_records.h` is missing.
- Repeat the verified end-to-end measurements on an idle host.

The example and benchmark accept decoded transactions with a supplied sender. They do not validate an
entire block or calculate a state root.

## December 27 Metal reduction checks

The [optional quote path](MEV.md#on-device-ranking) passed seven directed
Metal tests in both Debug and ReleaseFast on the M4 Pro. Cases include
partial threadgroups, ties, high words, overflow, poisoned uncommitted
buffers, stale requests, retries, split execution and refusal. A twenty-grid
matrix compared host, standalone and fused rankings over 6,708,528 measured
candidates. Every run also checked the reference receipts and post-state.

An independent interpreter campaign ran 100 consecutive cases for each
combination of profile (mixed, program, conflict, transfer, create), fork
(Cancun, Prague, Osaka) and limits (normal, tight), in that order with limits
varying fastest. Use the [fuzzer](fuzz.zig) with `--engine interpreter --tries 0`
and starting seed `271000000 + 100 * combination_index`, starting at index zero.
All 3,000 cases passed. The counters reported 207,135 executed transactions,
22,234 retries, 85 splits and 779 refused batches. Refusals do not count as
successful transactions. This campaign covers the underlying execution
engine. Use the separate matrix to exercise on-device ranking.

### Account index and machine words

The one-pass [loader](state.zig) passed nine state tests in Debug and
ReleaseFast, twelve engine differential tests and 63 acceptance tests.
These cover the transition from code to plain accounts, sparse storage,
reserved capacity, reordered addresses and recovery from a failed load.
The [Lean proof](verify/lean/GpuEvm/Reload.lean) starts from a valid
index. The [loader bit-vector checks](verify/smt/reload.py) include
counterexamples to omitting any one address word or checking capacity
only after addition.

Z3 and Bitwuzla agreed on all eight checks of the fixed-width
[quote model](verify/smt/mev_words.py), covering byte order, strict
comparison, addition, subtraction, bounds and the dispatch grid.
Both found counterexamples for each of three deliberate faults (reversing
the limbs, losing a borrow and allowing a wrapping offset). These are
proofs about an independent encoding of the operations. The compiled
shader is checked separately against CPU execution.

A ReleaseFast interpreter run on the M3 Max checked 12,000 cases
(763,137 transactions) with no differences. It recorded 94,822 retries,
650 splits and 3,831 refused batches. To repeat, run 24 groups of 500
cases from seed `272600000 + 500 * group`, starting with group zero.
Use `--threads 1 --engine interpreter --tries 0`, normal limits on even
groups and tight limits on odd groups. Leave the fork and profile unset
so the generator selects them from the seed.

On the M4 Pro the [compiled differential test](tests/jit_fuzz.zig) also
passed seeds 27281–27288 in pairs, with 12 programs per scene. The counters
reported 1,446 compiled and 1,626 interpreted transactions, 803 retries and
zero mismatches. That test compares both the receipts and the full state
against serial execution.

## Metal precompile output

On `8934e451`, returning the 17 bytes `01 02 … 11` through MODEXP gave
`11 02 … 11` on both the M3 Max and the M4 Pro. The
[writer](shaders/precompile_modexp.h) now addresses each four-word
vector and component explicitly. The arithmetic and gas rules are unchanged.

The [regression](tests/precompiles_modexp.zig) uses exponent one and a
larger modulus so the expected bytes follow directly from the input.
It checks widths 1–65, both full and left-padded results, and both
uninterrupted and sliced execution. The M3 Max passed all 22 device
precompile tests and all 304 cases in the Cancun and Prague
`stPreCompiledContracts/modexp` fixtures. The [Z3 model](verify/smt/output_bytes.py)
checks word indices, shifts and the four output byte positions up to
1,024 bytes. It assumes an already computed result and does not verify
the calculation that produced it.

```sh
GE_OPT=fast bash tools/gpu-evm/dev.sh test tests/precompiles.zig shaders/precompile_unit.metal
python3 -B tools/gpu-evm/verify/smt/output_bytes.py
```

### Official state fixtures

On December 27 the ReleaseFast interpreter at `44e91f3e` (binary SHA-256
prefix `6e59561b0f57fc09`) ran the three complete state-test directories
below on an M4 Pro. The pinned `tests@v21.0.3` release produced zero failed
cases and zero broken files. The 88 cases outside the engine required
signature or chain ID checks. Refusals include unsupported transaction
types, precompiles and resource limits.

| Fork | Cases | Passed | Refused | Outside engine |
| --- | ---: | ---: | ---: | ---: |
| Cancun | 11,569 | 10,155 | 1,388 | 26 |
| Prague | 13,919 | 10,730 | 3,158 | 31 |
| Osaka | 14,664 | 11,576 | 3,057 | 31 |
| Total | 40,152 | 32,461 | 7,603 | 88 |

Run from the repository root. For the first download, omit `--offline`.
Offline mode requires a matching release stamp and installed state tests.
It does not rehash extracted files. Use `--force` online to replace an
edited tree.

```sh
fixtures=$(bash scripts/fetch-eest-fixtures.sh --offline --print-dir) || exit 1
zig build gpu-evm-build -Doptimize=ReleaseFast || exit 1
for fork in cancun prague osaka; do
  ./zig-out/bin/guillotine-gpu-eest --engine interpreter --threads 2 --explain \
    --fixtures "$fixtures/for_$fork" || exit 1
done
```

These directories include the earlier `ported_static` subset. After the
MODEXP fix the M3 Max and M4 Pro each passed 19,689 cases there with 606
refusals. The M4 Pro had previously failed 167. These figures overlap
the table and should not be added to it.

### Limits of random comparisons

The pre-fix loader build passed 118,000 interpreter cases across 7,438,019
executed transactions, with 38,511 refused batches counted separately.
This includes the 12,000 cases above. Those campaigns missed the output
defect found by the official fixtures. The other two campaigns used the
following settings with `--engine interpreter --tries 0`.

- M4 Pro, 200 cases per combination in the order of the reduction checks
  above, starting at `272500000 + 200 * combination_index`.
- M3 Max, 100 groups of 1,000, starting at `273000000 + 1000 * group`.
  Use the seed-selected fork and profile. Alternate normal and tight limits.
  Use one thread for groups 0 and 1, two threads for 2 and 3, then repeat
  the four-group cycle.

After the output fix, the M3 Max repeated the 30 profile, fork and limit
combinations with a new ReleaseFast binary (SHA-256 prefix
`2c0c02f8f9890148`). Each combination used 500 cases, two threads, the
interpreter, zero shrink attempts and seed `274000000 + 500 * combination_index`.
All 15,000 cases agreed across 1,045,952 executed transactions. The GPU
reported 4,428 refused batches, 114,172 retries and 471 splits.

The corrected build also passed the ten default [MEV matrix](mev_matrix.py)
grids with 1,509,156 measured candidates across three ranking modes. With
separate execution and settlement timing enabled, host and standalone GPU
ranking matched at 2, 258, 4,096 and 65,536 candidates. The CLI rejected
a request for both profiling and fusion.
