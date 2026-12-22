# Guillotine Smithers Cloud Factory

Guillotine runs as a public Smithers Cloud coding factory at [smithers.sh/evmts/guillotine](https://smithers.sh/evmts/guillotine), mirroring to [github.com/evmts/guillotine](https://github.com/evmts/guillotine) and publishing documentation at [guillotine.tevm.sh](https://guillotine.tevm.sh).

## Architecture

| Surface | Path | Purpose |
| --- | --- | --- |
| Workspace & Shared Cache | `.smithers/WORKSPACE.ts` | Wires `https://build.smithers.sh` with split `SMITHERS_CACHE_READ_TOKEN` and `SMITHERS_CACHE_WRITE_TOKEN` (unsetting macOS `SDKROOT` in `scripts/smthrs` so 100% of targets stay cacheable) |
| Incremental Build Graph | `.smithers/PACKAGE.ts` | Surgical filegroups (`rust-crate-sources`, `c-api-sources`, `lean-sources`, `smt-sources`, `memory-audit-sources`, `chains-sources`, `layer2-sources`, `jit-sources`, `vibelang-sources`, `mcp-sources`, `review-gates-sources`), 5-way sharded opcode differential targets, and `fast-check` suite |
| Personalized Factory & Home | `.smithers/FACTORY.ts` | Projects `.smithers/factory.json` and `.smithers/home.json` across 16 flows, 25 trigger bindings, 8 dispatch rules, and 9 issue views tailored for Maintainers, Contributors, and Viewers |
| VibeLang Workflow Library | `.smithers/workflows/*.vibe` | 14 QuickJS-safe VibeLang workflows: `ci`, `self-improve`, `perf-ablation`, `memory-and-fuzz`, `chain-onboard`, `panel-review`, `formal-verify`, `microarch-audit`, `opt-loop`, `ab-perf-gate`, `uphill`, `gardening`, `wiki`, and `release` |
| Self-Improving Engine | `.smithers/vibelang/*.vibe` | VibeLang factory telemetry analyzer (`self-improve.vibe`) scoring factory health 0–100 and emitting ranked P0/P1/P2 improvement proposals + drift verifier (`check-vibe.mjs`) |
| Agent Flows | `.smithers/flows/**/flow.{mdx,ts}` | 20 bounded flows covering review, repro, PoC, PR triage, perf ablation, A/B perf gating, memory/fuzz hardening, Top-20 chain onboarding, multi-AI panel review, self-improvement, microarch audit, opt-loop, wiki refresh, release check, Uphill, playground execution, hotpath profiling, cache analysis, trace-bench pairing, and codegen inspection |
| Perf Toolkit | `scripts/perf-toolkit.py` | Portable stdlib Python CLI (>= 3.9.6) for hotpath ranking (`perf report`), cache analysis (HW: `perf stat`, SW: application JSON), paired Guillotine trace+bench with semantic parity, and ELF x86 codegen inspection (`objdump`). Tests: `scripts/test_perf_toolkit.py`. Fixtures: `scripts/perf-samples/`. Docs: [Performance Toolkit](#performance-toolkit) |
| Deterministic Review Gates | `scripts/check-review-gates.py` | 6 sub-second deterministic linters with negative proofs (`scripts/test_check_review_gates.py`) preventing fuzz allocator bugs, incomplete chain adapters, workflow/cache regressions, handler drift, and eval/VibeLang drift |
| Factory Guards & A/B Perf Gate | `scripts/factory-host-guard.sh`, `scripts/bench-pinned.sh`, `scripts/ab-perf-gate.py`, `scripts/check-site-deploy.mjs`, `scripts/deploy-site.sh` | Host admission and offload (disk floor, load, concurrency cap, `nyc-01`/`nyc-02` ranking), pinned noise-rejecting replay runner with exact `298,346/298,346` parity, fixed keep/discard rule that logs every discard to `docs/research/failed-experiments.md`, and the static-site pre-deploy gate |
| Smithers Eval Suites | `evals/*.eval.ts` | 5 deterministic `smthrs eval` suites (`factory-workflows`, `review-gates`, `incremental-graph`, `agent-mcp`, `self-improve`) gated against committed `evals/*.baseline.json` baselines |
| VibeLang Codebase Agent MCP | `.smithers/mcp/*.vibe`, `scripts/guillotine-mcp` | 14 structured codebase tools, 6 `guillotine://*` resources, and 5 prompts over stdio JSON-RPC 2.0, paired with Smithers local & Cloud MCP |
| EVM Playground | `.smithers/playground/` | CSP-hardened interactive bytecode analyzer and sandboxed runner |
| Automated CI Scorecard | `.smithers/reports/audit.mjs` | Renders Uphill backpressure telemetry into `docs/public/audit.html` and `.smithers/reports/lighthouse-audit.html` |
| Engineering Wiki & History | `.smithers/wiki/` | Obsidian-compatible knowledge base, `Mythical-History.md`, feed validator, and `docs/public/wiki.html` |
| Cloud MCP & One-Time Auth | `.smithers/mcp/`, `scripts/smithers-auth.mjs` | Live MCP verification, PKCE S256 BYOA attach claim/redeem (mode-`0600`), and attenuated sandbox env isolation |

## Common Commands

Always run from the repository root using the toolchain-aware wrapper (`scripts/smthrs` pins Zig `0.17.1` and strips macOS `SDKROOT` cache-busters):

```bash
# List all incremental build/test/lint/docs/factory targets
scripts/smthrs targets

# Run the entire Bazel-like cached static gate suite (0.5s warm!)
scripts/smthrs test //.smithers:fast-check

# Run only targets affected by your current working tree changes
scripts/smthrs affected

# Validate or regenerate factory.json and home.json from FACTORY.ts
scripts/smthrs target //.smithers:factory-check
scripts/smthrs target //.smithers:factory-write --write

# Typecheck VibeLang workflows/engines and verify zero compiled/ drift
node .smithers/vibelang/check-vibe.mjs --check

# Run the self-improving factory analyzer and emit ranked proposals
node .smithers/vibelang/compiled/self-improve-cli.js --write --check

# Run all 5 Smithers eval suites against committed baselines
node evals/run-smthrs-evals.mjs --compare

# Launch the 14-tool Guillotine Codebase Agent MCP server over stdio
scripts/guillotine-mcp

# Run fast local factory, MCP, wiki, and Lighthouse backpressure checks
node .smithers/wiki/build-feed.mjs --write --check
node .smithers/reports/audit.mjs --write --run-uphill --check
node --test .smithers/tests/*.test.mjs

# Verify live Smithers Cloud MCP, OAuth, shared cache, and docs endpoints
node scripts/smithers-auth.mjs verify
```

## Performance Toolkit

`scripts/perf-toolkit.py` — pure stdlib Python >= 3.9.6, four composable JSON-in/JSON-out subcommands. No third-party dependencies or installations.

### First Success (offline smoke with committed fixtures)

```bash
# Hotpath: rank symbols from a perf report
python3 scripts/perf-toolkit.py hotpath scripts/perf-samples/perf-report-sample.txt --dso guillotine --top 3
# → {"symbols": [{"symbol": "dispatch", "overhead_pct": 75.42, ...}, ...]}

# Cache hardware: compute miss rate from perf stat
python3 scripts/perf-toolkit.py cache scripts/perf-samples/perf-stat-hw-sample.txt --mode hardware
# → {"analysis": {"miss_rate": 0.05, "misses_per_reference": "12500/250000"}}

# Cache software: validate application-level counters
python3 scripts/perf-toolkit.py cache scripts/perf-samples/sw-cache-sample.json --mode software
# → {"counters": [{"name": "dispatch", "hits": 8, "misses": 2, "hit_rate": 0.8, ...}]}

# Codegen: inspect ELF x86 objdump for actionable candidates
python3 scripts/perf-toolkit.py codegen scripts/perf-samples/objdump-elf64-sample.txt
# → {"candidates": [{"symbol": "dispatch", "indirect_branches": 2, "actionable": true, ...}]}
```

### Tracebench (paired trace+bench with parity)

```bash
python3 scripts/perf-toolkit.py tracebench \
  --executable ./zig-out/bin/guillotine \
  --code 0x600160020100 --rounds 2 --op ADD --pc 4
```

Expects `parity: true` and a filtered step with `op: "ADD"` at `pc: 4`. Parity is checked across all seven fields: `success`, `reverted`, `output`, `logs`, `gas_used`, `chain`, `hardfork`. Each round alternates sim-first / trace-first ordering. `overhead_ns` is the median of paired `(trace_ns - sim_ns)` deltas—process wall time including startup, CLI/serialization, and noise, not per-op timing. `bench.median_ns_per_op` is per full EVM call. Gas is a protocol cost model; never equate `gas_cost` with wall-clock time.

### Fixture Hotpath → Codegen Cross-Reference

```bash
python3 scripts/perf-toolkit.py hotpath scripts/perf-samples/perf-report-sample.txt \
  --dso guillotine -o /tmp/hotpath.json
python3 scripts/perf-toolkit.py codegen scripts/perf-samples/objdump-elf64-sample.txt \
  --hotpath /tmp/hotpath.json --require-dso guillotine
```

`--require-dso` pins analysis to symbols from that DSO. The codegen report separates measured observations (instruction counts, stack ops, indirect branches with addresses) from unverified hypotheses (optimization candidates with concrete verification suggestions).

### Manual Capture Commands (Linux)

```bash
# Hotpath capture (single event, no call graph overhead)
LC_ALL=C perf record -e cycles:u -o /tmp/perf.data -- ./zig-out/bin/guillotine bench --code 0x600160020100 --iters 1000
LC_ALL=C perf report --stdio --no-children --no-call-graph --sort comm,dso,symbol -i /tmp/perf.data > /tmp/perf-report.txt

# Hardware cache counters
LC_ALL=C perf stat -x ';' --no-big-num -e '{cache-references,cache-misses}' -o /tmp/perf-stat.txt -- ./zig-out/bin/guillotine bench --code 0x600160020100 --iters 1000

# GNU objdump disassembly with source info
objdump -d -l --no-show-raw-insn zig-out/bin/guillotine > /tmp/objdump.txt
```

### Prerequisites, Compatibility and Cleanup

- **Python**: >= 3.9.6 (macOS system Python works). No pip install needed.
- **perf**: Linux only for capture; analysis works on any OS with captured files.
- **objdump**: GNU objdump. Only `elf64-x86-64` and `elf32-i386` formats accepted.
- **Guillotine CLI**: required for `tracebench` only. Must already be built (`zig build`); do not build implicitly.
- **Output**: JSON to stdout (pipe or `-o file`). Clean up any `-o` output files and manually generated captures (`/tmp/perf-report.txt`, `/tmp/perf-stat.txt`, `/tmp/objdump.txt`, etc.) when done.
- **Upgrade**: This adds a standalone tool. No existing state changes or migrations are required.
- **Provenance**: every JSON result includes `format` version and `subcommand`. File-based subcommands (`hotpath`, `cache`, `codegen`) also include `input` path. The `tracebench` subcommand does not emit an input path. Record workload identifier and matching binary revision separately. Run measurements on an idle machine to avoid scheduling noise.
- **Rates and matching**. Software cache hit rate uses hits + misses as denominator and is null when total is zero. Hardware miss rate is `cache-misses / cache-references`, reported only when both counters have 100% coverage. Hardware counters are CPU-model-specific and do not imply a separate "hits" counter. Hotpath-to-codegen symbol matching requires the same binary, exact DSO via `--require-dso`, and exact symbol name. Ambiguous duplicates within the same DSO are rejected.
- **Reuse in other projects**: copy `scripts/perf-toolkit.py` and `scripts/perf-samples/`. The four `.smithers/flows/` directories (`hotpath-profile`, `cache-analysis`, `trace-bench-pair`, `codegen-inspect`) are self-contained and can be copied to another project's `.smithers/flows/`. `hotpath`, `cache`, and `codegen` work with any binary. Only `tracebench` is Guillotine-specific.

### Tests

```bash
python3 -m unittest scripts/test_perf_toolkit.py
```

Integrated into the `test-devx-scripts` target in `.smithers/PACKAGE.ts`.

### Smithers Flows

- `hotpath-profile` — profile and rank hot paths
- `cache-analysis` — hardware and software cache counter analysis
- `trace-bench-pair` — paired Guillotine trace+bench with parity validation
- `codegen-inspect` — ELF x86 codegen inspection with hotpath cross-reference

## Execution Trust Boundaries

- **Community & fork PRs (untrusted)** are encouraged to run the full build, test, differential, and Uphill audit suites locally and in CI with **read-only** cache access (`SMITHERS_CACHE_READ_TOKEN`). They never receive `SMITHERS_CACHE_WRITE_TOKEN`, release tokens, or gate-bypass permissions.
- **Smithers Cloud sandboxes** execute deterministic checks under scoped one-time PKCE tokens (`act: "agent"`) and cannot approve or merge changes.
- **Maintainers (`roninjin10`, `fucory`) and `main`** hold person-only `approve` and `merge` gates, populate the shared cache on `main` pushes, and trigger automated GitHub Releases, npm provenance publishing, and Vocs docs deploys.
