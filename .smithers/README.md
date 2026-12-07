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
| Agent Flows | `.smithers/flows/**/flow.{mdx,ts}` | 16 bounded flows covering review, repro, PoC, PR triage, perf ablation, A/B perf gating, memory/fuzz hardening, Top-20 chain onboarding, multi-AI panel review, self-improvement, microarch audit, opt-loop, wiki refresh, release check, Uphill, and playground execution |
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

## Execution Trust Boundaries

- **Community & fork PRs (untrusted)** are encouraged to run the full build, test, differential, and Uphill audit suites locally and in CI with **read-only** cache access (`SMITHERS_CACHE_READ_TOKEN`). They never receive `SMITHERS_CACHE_WRITE_TOKEN`, release tokens, or gate-bypass permissions.
- **Smithers Cloud sandboxes** execute deterministic checks under scoped one-time PKCE tokens (`act: "agent"`) and cannot approve or merge changes.
- **Maintainers (`roninjin10`, `fucory`) and `main`** hold person-only `approve` and `merge` gates, populate the shared cache on `main` pushes, and trigger automated GitHub Releases, npm provenance publishing, and Vocs docs deploys.
