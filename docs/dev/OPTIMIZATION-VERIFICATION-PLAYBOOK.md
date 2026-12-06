# Optimization Verification & Velocity Playbook

> **Thesis**: Speed of shipping aggressive EVM optimizations is **bounded by verification trust and feedback latency**, not by how fast engineers can write assembly or IR passes. Every bug class that slips into a JIT lowering, crypto kernel, fusion pass, or undo log either burns days of debugging or risks consensus splits / fund loss. Our defense-in-depth stack turns verification into a **fast, automated safety net** so the team can push performance hard and land to `main` daily with zero fear.

## The 5-Layer Optimization Defense Stack

```text
Layer 1: Static & Hygiene Gate (~3s)
  scripts/check-fast.sh
  ├── zig ast-check + zig fmt --check
  ├── TigerStyle audit (no @panic, unreachable, debug.assert, swallowed catch, stubs)
  ├── Unit-test inventory & MEMORY.md allocation proof audit
  ├── C ABI / EVMC parity & Lean hygiene (0 sorry / axiom / native_decide)
  └── SMT model_pins.json source-hash enforcement (catches proof-vs-code drift!)

Layer 2: Formal Verification (10–30s incremental, full CI gate)
  ├── SMT-LIB2 (Bitwuzla + Z3, verify/smt/run_smt_suite.py)
  │     Source-pinned bit-vector & QF_LIA proofs + vacuity (sat) checks
  │     Supports fast subsystem filtering: --only 'jit_|barrett_|bn254_'
  ├── LLVM 20 IR Translation Validation (zig build verify-ir, parallel Alive2/Z3)
  │     Proves ReleaseFast LLVM IR equivalence + poison/UB-freedom (incl. ICF aliases)
  ├── Lean 4.35.0 Kernel Proofs (zig build verify-lean)
  │     Inductive / unbounded mathematical theorems (Barrett, AbsStack lattice,
  │     AsyncCompiler reservation, EvmcHostDb nested rollback, bitvec bounds)
  └── Zean Direct Zig AIR -> Lean 4 (zig build verify-zean)
        Zero-translation-gap proofs lifted directly from Zig 0.17.1 AIR to ethereum/EthLib

Layer 3: Multi-ISA & Multi-Tier Differential Fuzzing (5s local, continuous CI)
  ├── Dual-ISA JIT Machine-Code Fuzzer (test/fuzz/jit_cross_isa_fuzz.zig)
  │     Compiles EVERY fuzzed contract to BOTH AArch64 AND x86-64 under
  │     (inline_return=false/true x budget=true/false), executes in a64_sim & x86_64_sim,
  │     and cross-checks against Tier 1 Frame on every run
  ├── Perf-Kernel Differential Fuzzers (test/fuzz/perf_kernels_fuzz.zig)
  │     Barrett MULMOD vs Knuth-D, Round-0 Keccak vs std.crypto, BN254 FpMont CIOS vs u512,
  │     NEON calldata gas vs scalar oracle, AsyncCompiler OOM/concurrent drain
  └── Multi-Threaded Havoc Campaign + Auto Delta-Debugging Minimizer
        zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=N --threads=M
        Auto-minimizes crashes to *_min.bin, prints copy-paste Zig seed, supports --replay=<file>

Layer 4: Differential & Official Spec Conformance
  ├── Targeted Unit & Dual-ISA Edge Tests (zig build test-jit, test-unit, test-fusions)
  ├── Per-Opcode Differential Tests vs MinimalEvm (zig build test-opcodes)
  └── Official EEST State Tests (66,652/66,652 Frontier -> Osaka; zig build state-tests)

Layer 5: Statistically Gated Performance & Codegen Audits
  ├── Component Microbenchmarks with Raw Sample JSON (zig build bench-micro -- --json <path>)
  │     28 kernels incl. Barrett MULMOD, Keccak-256 fast paths, BN254 CIOS, JIT dual-ISA, NEON calldata
  │     Reports median, mean, p95, p99, MAD, IQR, stddev, and CV%
  ├── Statistical A/B Regression Comparator (scripts/bench-compare.py)
  │     Mann-Whitney U two-sided p-value + deterministic bootstrap 95% CI + geomean speedup
  │     Distinguishes real regressions from noisy runs (IMPROVED / REGRESSED / NOISY / UNCHANGED)
  └── Preserve-None Handler Assembly Spill Gate (scripts/audit-handler-asm.py)
        Audits both x86-64 and AArch64 disassemblies for non-tail calls and stack spills,
        with JSON baseline regression gating (--baseline / --write-baseline / --max-dirty)
```

---

## Fast Developer Inner Loop (`zig build opt-gate`)

Never wait 10 minutes to discover a subtle lowering bug or source-pin drift. Use the **diff-aware optimization gate** (`scripts/opt-gate.py`), which inspects `jj --no-pager diff --name-only` and runs the exact verification stack for the subsystems you touched:

| Tier | Typical Wall Time | When to Run | What It Runs |
|---|---:|---|---|
| `--tier fast` (default) | ~15s | Every local edit iteration | `scripts/check-fast.sh` + subsystem-filtered SMT proofs (`--only`) + subsystem unit/JIT/fusion/bench tests |
| `--tier standard` | ~45s | Before committing / pushing | Everything in `fast` + `zig build verify-ir` (54 ReleaseFast IR pairs) + targeted 5s multi-threaded `ReleaseSafe` `fuzz-campaign` |
| `--tier full` | ~3–5m | Large architectural waves / releases | Everything in `standard` + full SMT suite + `zig build verify-lean` + `test-opcodes` + `test-fuzz` |

```bash
# Auto-detect touched subsystems via jj diff (fast inner loop)
zig build opt-gate

# Pre-commit / pre-push confidence gate (IR validation + targeted ReleaseSafe fuzzing)
zig build opt-gate -- --tier standard

# Explicit subsystem override or dry run
python3 scripts/opt-gate.py --profile jit --profile crypto --tier standard --dry-run
```

---

## Mandatory Checklist by Optimization Class

Every new optimization PR or wave must attach the matching verification artifacts from the table below before pushing to `main`:

### 1. Tier 2 / Tier 3 Native JIT Lowering, Analysis, & Cache (`src/jit/`)

- **Bit-vector / Guard / Lowering Proof**: Add a source-pinned theorem in `verify/smt/run_smt_suite.py` (with a vacuity check!) covering every newly added fast path (e.g., narrow arithmetic `#DE`-freedom, shift/mask bit widths, `u64` wraparound guards, `Options.bits()` packing, cache budget eviction). Update pins with `--update-pins --strict-audit`.
- **Unbounded / Inductive Invariant**: If the optimization relies on lattice termination (`AbsStack`), concurrent pre-reservation (`AsyncCompiler`), or multi-step cache invariants, add a zero-`sorry`, zero-`bv_decide` pure-kernel proof in [`verify/lean/GuillotineVerify/PerfOptimizations.lean`](../../verify/lean/GuillotineVerify/PerfOptimizations.lean) following [`.agents/skills/writing-lean-proofs/SKILL.md`](../../.agents/skills/writing-lean-proofs/SKILL.md) and pass `zig build verify-lean-lint` ([`GuillotineLint/AxiomCheck.lean`](../../verify/lean/GuillotineLint/AxiomCheck.lean)).
- **Dual-ISA Simulation Parity**: Add explicit boundary unit tests in `test/jit/edge_and_opt_test.zig` exercising BOTH `a64_sim` and `x86_64_sim` with the optimization flag toggled `false` vs `true`.
- **Dual-ISA Fuzz Coverage**: Ensure `test/fuzz/jit_cross_isa_fuzz.zig` exercises the new opcode/CFG/flag combination across both ISAs under `ReleaseSafe`.
- **Compile & Codegen Cost**: Verify `jit/analyze_4kb_static_cfg` and `jit/assemble_dual_isa_4kb` in `bench/micro_bench.zig` via `scripts/bench-compare.py`.

### 2. Tier 0 / Tier 1 Dispatch, Superinstructions, & Branchless Ops (`src/instructions/`, `src/preprocessor/`, `src/core/verified_ops.zig`)

- **LLVM 20 ReleaseFast IR Validation**: Export the fast kernel and scalar reference in `verify/zig/verify_exports.zig` and verify with `zig build verify-ir` (proves both functional equivalence AND absence of `nsw`/`nuw`/`exact` poison/UB in compiled `-OReleaseFast` IR).
- **Handler Spill Audit**: Disassemble `guillotine-compare` (or `guillotine-bench`) on x86-64 / AArch64 and run `scripts/audit-handler-asm.py --baseline <baseline.json>` to confirm zero new `preserve_none` non-tail calls or stack spills in hot handlers.
- **Differential Fusion Fuzzing**: Run `zig build test-fusions` and `zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=10 --threads=4 --target=differential`.

### 3. Crypto, Precompiles, & SIMD Kernels (`src/core/barrett_mulmod.zig`, `lib/voltaire/src/crypto/`, `src/eips_and_hardforks/`)

- **Algebraic Proof**: Prove reduction bounds and carry-freedom in Lean 4 (e.g. [`barrett_mulmod_correct`](../../verify/lean/GuillotineVerify/PerfOptimizations.lean#L259-L289) in [`PerfOptimizations.lean`](../../verify/lean/GuillotineVerify/PerfOptimizations.lean), [`barrett_normalized_quotient_bound`](../../verify/lean/GuillotineVerify/Arithmetic.lean#L362) in [`Arithmetic.lean`](../../verify/lean/GuillotineVerify/Arithmetic.lean)) and/or SMT-LIB2 (`verify/smt/run_smt_suite.py`).
- **Oracle Differential Fuzzer**: Add a direct differential fuzz target in `test/fuzz/perf_kernels_fuzz.zig` against an independent reference (`wide_arith`, `std.crypto`, `u512`, scalar loop) plus boundary seeds (`0`, `1`, `p-1`, `maxInt(u256)`).
- **Microbenchmark Kernel**: Add a deterministic kernel in `bench/micro_bench.zig` and gate A/B improvements with `scripts/bench-compare.py`.

### 4. Storage, Host DB, Snapshots, & Parallel Block-STM (`src/storage/`, `src/block/`, `src/evmc_host_db.zig`)

- **State-Machine / Rollback Proof**: Prove nested checkpoint/commit/revert invariants (like `EvmcHostDb` undo preservation in `PerfOptimizations.lean`) so child commits never destroy parent rollback state.
- **Stateful Sequence Fuzzing**: Run `zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=10 --threads=4 --target=storage` and `zig build test-evmc`.
- **OOM & Leak Audit**: Verify zero leaks under `std.testing.FailingAllocator` and update `MEMORY.md` if any production allocation/free was added (`zig build check-memory-audit`).

---

## Reproducing & Minimizing Fuzz Crashes

When `fuzz-campaign` finds a failure, it automatically runs a **delta-debugging minimizer** (chunk deletion + single-byte deletion + byte zeroing/shrinking) and saves both the raw and minimized inputs under `.fuzz-crashes/`:

```bash
# Run a targeted ReleaseSafe fuzz campaign (auto-minimizes any crash)
zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=15 --threads=4 --target=jit_dual_isa

# Replay a saved crash artifact deterministically on any target
zig build fuzz-campaign -Doptimize=ReleaseSafe -- --target=jit_dual_isa_cfg --replay=.fuzz-crashes/<crash>_min.bin
```

Every minimized crash MUST be promoted directly into a permanent regression seed in the corresponding `test/fuzz/*_fuzz.zig` corpus and/or `test/jit/edge_and_opt_test.zig` before fixing the bug.

---

## Statistically Gated Benchmarking Workflow

Always compare optimizations with **interleaved or paired runs** and statistical significance gating instead of eyeballing a single median:

```bash
# 1. Capture baseline microbenchmarks with raw per-iteration samples
zig build bench-micro -- --iterations=30 --warmup=5 --json /tmp/base_micro.json

# 2. Apply optimization and capture candidate
zig build bench-micro -- --iterations=30 --warmup=5 --json /tmp/cand_micro.json

# 3. Run statistical A/B comparison (Mann-Whitney U + 95% bootstrap CI; exits 1 on confirmed regression > 5%)
python3 scripts/bench-compare.py /tmp/base_micro.json /tmp/cand_micro.json --max-regression-pct 5.0
```

`scripts/bench-compare.py` also natively accepts JSON reports from `zig build bench -- --json <path>` and `zig build bench-blocks` JSON summaries.

---

## Next-Wave Verification Roadmap

As Guillotine executes its upcoming performance moonshots, extend this architecture along four concrete tracks:

1. **Tier 3 LLVM JIT (`src/jit/llvm_*`)**:
   - Feed emitted Tier 3 LLVM IR modules directly into `verify/llvm/llvm_ir_verify.py` (extending our Alive2/Z3 validator from static Zig exports to JIT-compiled basic blocks) and add Tier 3 as a 4th oracle alongside Reference, AArch64 Tier 2, and x86-64 Tier 2 in `jit_cross_isa_fuzz.zig`.
2. **Dynamic-Jump Superblocks & Speculative Inline Caches**:
   - Formally prove guard-failure rollback and gas-accounting equivalence in Lean 4 (`PerfOptimizations.lean`) before enabling speculative jump-target caches in production; fuzz adversarial polymorphic `JUMP` tables in `jit_cross_isa_fuzz.zig`.
3. **Multi-Core Async JIT + Block-STM Concurrency**:
   - Extend `AsyncCompiler` and `JitCache` concurrent state-machine proofs in Lean 4 to cover lock-free pointer publication and `ExecPool` reclamation lifetimes, backed by deterministic TSan / stress-interleaving tests.
4. **PGO / BOLT & Handler Codegen Regression Tracking**:
   - Commit per-architecture (`x86_64`, `aarch64`) handler-spill baselines generated by `scripts/audit-handler-asm.py --write-baseline` into CI so any LLVM upgrade or handler refactor that silently introduces a `preserve_none` stack spill fails PR validation immediately.
