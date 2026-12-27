# Verification status

Results through December 27, 2026 span several revisions. No single revision
has passed every check. See the [previous run log](https://github.com/evmts/guillotine/blob/fbdca3f432059e0f1d06619d35d86b0b5708e81d/tools/gpu-evm/STATUS.md)
for earlier results, commands and seeds. Run commands here from the repository root.

## Scope and gaps

- The GPU consumes decoded transactions and recovered senders. It does
  not validate a complete block or compute a state root. The [zEVM option](ZEVM.md)
  leaves validation, receipts and committed state with the CPU.
- Keep device refusals separate from passes. A refusal must preserve state.
  Run [acceptance and differential checks](README.md#commands) after changing
  shaders. The mutant kernel mentioned in `state_records.h` is missing.
- Repeat timings on idle hardware. See [transfer measurements](BENCHMARK.md)
  and [MEV search](MEV.md) for what each timer includes. Neither benchmark
  establishes a 10× end-to-end improvement.

## Official state fixtures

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

In a separate compiled-mode run over 11 Osaka groups, 2,680 cases matched
and 17 were refused. Only 173 transactions used compiled code. Seven groups
failed the coverage check because they ran entirely in the interpreter.
Keep the nonzero exit for these groups. The earlier [JIT differential](tests/jit_fuzz.zig)
run on seeds 27281–27288 exercised 1,446 compiled transactions and 1,626
interpreted transactions without a mismatch.

## Metal regressions

| Check | Observed result |
| --- | --- |
| [Address table reload](verify/smt/reload.py) | Partial buffer growth used to leave stale pointers. Injecting failures at allocation boundaries and reloading passed with all 65 acceptance tests on M4 Pro. |
| [Receipt views](verify/smt/receipts.py) | 14 host tests in Debug and ReleaseFast, plus device checks for validated views. The iterator handles unaligned topics and unpadded data. |
| [Fee settlement](verify/smt/fees.md) | Osaka seeds 2350 (normal) and 40232 (tight) now refuse overflow before partial state escapes. The isolated change matched serial execution over 249,228 transactions with 1,182 separate batch refusals. |
| [MODEXP byte output](tests/precompiles_modexp.zig) | A 17-byte case corrupted byte zero. Widths 1–65 now cover padded and sliced results. All 22 device precompile tests and 304 targeted fixtures passed on M3 Max. |
| [MEV rankings](mev_matrix.py) | Host, standalone and fused rankings agreed on 26 grids covering 10,326,456 measured candidates, including uneven grids and wrapping seeds. |

Earlier random tests missed the output defect despite 118,000 passing
cases. After the fix, an M3 Max run passed 15,000 cases covering 1,045,952
executed transactions with 4,428 refused batches, 114,172 retries and
471 splits. To repeat that run and the later ranking comparison:

```sh
zig build gpu-evm-build -Doptimize=ReleaseFast || exit 1
seed=274000000
for profile in mixed program conflict transfer create; do
  for fork in cancun prague osaka; do
    for limits in normal tight; do
      ./zig-out/bin/guillotine-gpu-fuzz --seed "$seed" --count 500 --fork "$fork" \
        --profile "$profile" --limits "$limits" --threads 2 --engine interpreter --tries 0 || exit 1
      seed=$((seed + 500))
    done
  done
done
python3 -B tools/gpu-evm/mev_matrix.py ./zig-out/bin/guillotine-gpu-mev --extra 16 --seed 901260
```

## CPU references

[Serial Guillotine and revm](ref/check.sh) run without Metal. From the root,
[cache both sets of crates](README.md#requirements) before building offline.
Set `GE_REF_SEED=320007622 GE_REF_CASES=1` to isolate a seed on all three forks.

```sh
GE_REF_SEED=320000000 GE_REF_CASES=25000 bash tools/gpu-evm/ref/check.sh
cargo test --locked --manifest-path tools/gpu-evm/revm/Cargo.toml
python3 -B tools/gpu-evm/verify/smt/reference.py
```

Linux x86-64 passed 39 reference tests and 15 Rust tests. Running the
range above in groups of 250 gave 75,000 cases, 4,697,216 transactions
and 1,584,877 logs with zero executor skips. The 22 fee refusals are
separate. When a synthetic balance overflows the miner tip, the harness
replays the prefix one transaction at a time. It requires a matching revm
beneficiary overflow at the same transaction and unchanged revm state.
The refused transaction and remaining suffix do not count as compared.

The [adapter](revm/src/oracle.rs) preserves capped refunds before the gas
floor, widens fee products and checks live balances. Regressions include
nested CALL (320007622), SELFDESTRUCT during creation (509), beneficiary
overflow (320004974) and pre-Osaka CLZ with low gas (320019148).
Storage-only creation collisions are checked at the top level.

[Comparisons](tests/ref_case.zig) normalize invalid reasons for revm and
accept a generic halt for any exceptional halt. Comparing finer reasons
experimentally exposed a difference on Prague seed 84, batch 1, transaction 8 (zero-based).
Guillotine reported out of gas and revm reported return data out of bounds.
The totals above do not establish exact halt reasons. Shards can refuse
dependent batches. MinimalEvm omits logs and cannot load some states.

## Scheduler proofs and differential model

The [Lean 4.35.0 audit](verify/lean/README.md) checked 1,291 declarations
and 54 required theorems. Its negative test rejected a private assumption.
The scheduler model matched sequential execution for 1,373,632 exhaustive
cases and 1,000,000 random batches. These proofs establish properties of
models under their hypotheses. They do not verify compiled Metal code.

```sh
bash tools/gpu-evm/verify/lean/test-audit.sh
cd tools/gpu-evm/verify/model || exit 1
python3 -B -m unittest test_check
python3 -B e2e_check.py
python3 -B prove_random_jobs.py  # requires z3-solver
python3 -B check.py --mutants
python3 -B check.py --random 1000000 --seed 2026122701
```
