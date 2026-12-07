# Guillotine Optimization Hill-Climb Loop Prompt

Run this disciplined, evidence-driven loop for every performance optimization wave on `evmts/guillotine`. Never guess; reject complex changes without statistically confirmed wins.

## Before you start

- Read `docs/research/failed-experiments.md` and search it for your mechanism. Do not rebuild a logged dead end.
- Admit the work: `bash scripts/factory-host-guard.sh admit --kind build --json`. Exit 10 names the remote host to build on (`bash scripts/factory-host-guard.sh offload -- <cmd>`); exit 20 means wait. Never start a Zig or Rust build on a Mac the guard refused.
- Mainnet-replay timings come only from `bash scripts/bench-pinned.sh` on `nyc-01` / `nyc-02`, and the keep/discard verdict only from `python3 scripts/ab-perf-gate.py decide` (see `.smithers/flows/ab-perf-gate/flow.mdx`).

## Protocol

1. **Isolate your lane & bootstrap exact toolchain**
   ```bash
   jj --no-pager workspace add /Users/williamcory/devx-lanes/<topic> -r main
   source scripts/agent-env.sh
   bash scripts/agent-env.sh --doctor
   ```
2. **Capture baseline before touching code**
   ```bash
   zig build bench-microarch-build
   ./zig-out/bin/guillotine-microarch-bench --iterations=25 --warmup=5 --json /tmp/base_microarch.json
   python3 scripts/arch-profile.py static --binary ./zig-out/bin/guillotine-microarch-bench --json-out /tmp/base_static.json
   ```
   - On Apple Silicon (M3 Max): also run `python3 scripts/arch-profile.py xctrace -- ./zig-out/bin/guillotine-microarch-bench --filter branch/evm_dispatch --iterations=15` to capture hardware CPU Counters.
   - Across architectures (Apple M3 Max + AMD EPYC 7443P `nyc-01`/`nyc-02`):
     `node scripts/fanout-bench.mjs --hosts local,best-remote --iterations 20 --out /tmp/base_cross_arch.json`
3. **Generate unseen procedural stress workloads (prevent overfitting)**
   ```bash
   python3 scripts/bench-gen.py --seed <N> --count 12 --steps 128 --out /tmp/procedural.json
   ```
4. **Implement one focused hypothesis** (data-oriented layout, branchless selection, I-cache tightening, prefetch/hot-cold splitting, dispatch/JIT register allocation).
5. **Verify correctness & observability**
   ```bash
   bash scripts/check-fast.sh
   python3 scripts/check-observability.py --stats
   zig build test-microarch && zig build test-unit && zig build test-opcodes
   node evals/runner.mjs --self-check
   ```
6. **Statistically gate the delta (Mann-Whitney U + 95% bootstrap CI)**
   ```bash
   zig build bench-microarch-build
   ./zig-out/bin/guillotine-microarch-bench --iterations=25 --warmup=5 --check-invariants --json /tmp/cand_microarch.json
   python3 scripts/arch-profile.py compare /tmp/base_microarch.json /tmp/cand_microarch.json --max-regression-pct 5.0
   python3 scripts/arch-profile.py static --binary ./zig-out/bin/guillotine-microarch-bench --baseline /tmp/base_static.json
   ```
7. **Keep only statistically confirmed wins** (`IMPROVED`, `p < 0.05`, zero cache-knee/branch-penalty/I-cache/spill regressions). Rebase onto `main` and push via `jj`.
8. **Gate the 1,000-block replay and log every discard**
   ```bash
   bash scripts/bench-pinned.sh ab --measure-slice --base "$BASE" --cand "$BASE" --out-dir /tmp/ab/aa --rounds 4 -- --bundle "$BUNDLE" --warmup 0 --iterations 1 --jit --jit-threshold 256
   bash scripts/bench-pinned.sh ab --measure-slice --base "$BASE" --cand "$CAND" --out-dir /tmp/ab/ab --rounds 6 -- --bundle "$BUNDLE" --warmup 0 --iterations 1 --jit --jit-threshold 256
   python3 scripts/ab-perf-gate.py decide --ab /tmp/ab/ab/ab.json --aa /tmp/ab/aa/ab.json --title "<mechanism>" --who "<agent>" --hypothesis "<predicted gain>" --root-cause "<why it lost>" --lesson "<what to check first>"
   ```
   `DISCARD` appends the entry to `docs/research/failed-experiments.md`; land that entry on `main` even though the code is reverted.
