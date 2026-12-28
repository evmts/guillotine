# `bench/site` — Spec-Driven, Smithers-Powered EVM Benchmarks Architecture

## Core Principle: Spec-Is-Source (Regenerable From Markdown)
Every folder in `bench/site/` contains a `spec.md` file that completely specifies the module's public API, data contracts, visual design tokens, behavioral invariants, and verification gates. If all generated source code under `packages/ui/src/` and `apps/benchmarks/src/` were deleted, running the documented prompts in `prompts/` (or `smthrs flow run smithers/regenerate-site.flow.tsx`) regenerates an equivalent, type-checked, production-ready application.

## Verifying the checked-in UI
From `bench/site`, run `bun install`, `bun run typecheck`, `bun test packages/ui`, and `bun run build:ui`.
The component bundle and tokens go to `packages/ui/dist`. The full `bun run build` command requires
the separate `apps/benchmarks/src/main.tsx` host, which is absent in this checkout. Keep the visual
fixtures out of deployment artifacts.

Run the debug lab tests with
`node --test debug-lab/debug-core.test.mjs debug-lab/apply-debug-lab.test.mjs` (Node 20.11 or later).

## Directory Layout
```
bench/site/
├── spec.md                         # This file — system contract & regeneration invariants
├── packages/
│   └── ui/                         # 100% DATA-AGNOSTIC React UI component library (@bench/ui)
│       ├── spec.md                 # Component APIs, props, CSS tokens, a11y, zero-data rule
│       └── src/                    # Pure React + TypeScript components (zero EVM/benchmark imports)
├── apps/
│   └── benchmarks/                 # Benchmark site composed purely from @bench/ui + site-data.json
│       ├── spec.md                 # Page architecture, section order, state, localStorage rules
│       └── src/
│           ├── sections/spec.md    # Section-level data bindings & layout contracts
│           └── ...                 # Thin data-binding components composing @bench/ui
├── visual/                         # Local-only fixture page, UI gallery and Playwright check (`fixture.mjs`, `check.mjs`); never deployed
├── harnesses/
│   ├── spec.md                     # Global benchmarking & 0-diff parity rules
│   ├── blocks-1000/spec.md         # 1,000-block Osaka mainnet multi-config protocol
│   └── suite-45/spec.md            # 45-workload + 66-JIT pinned-core sweep protocol
├── prompts/
│   ├── spec.md                     # Prompt contract & regeneration verification protocol
│   ├── evm-champion.md             # Per-EVM champion prompt: maximize perf across >=2 configs & justify each
│   ├── regenerate-ui.md            # Regenerate packages/ui purely from packages/ui/spec.md
│   ├── regenerate-app.md           # Regenerate apps/benchmarks purely from apps/benchmarks/spec.md
│   └── write-changelog.md          # Generate changelog diff & AI config narratives from before/after JSON
└── smithers/
    ├── spec.md                     # Smithers 1.0 orchestration DAG & durability guarantees
    ├── evm-champion.flow.tsx       # Parallel fan-out: 1 champion agent per EVM -> parity gate -> aggregate -> deploy
    └── regenerate-site.flow.tsx    # End-to-end regeneration + typecheck + build verification flow
```

## Non-Negotiable Invariants
1. **Strict Separation of UI and Data:** `@bench/ui` (`packages/ui/`) MUST contain **zero** EVM names, **zero** hardcoded benchmark numbers, and **zero** domain-specific business logic. Every component accepts generic typed props (`items`, `columns`, `rows`, `entries`, `options`).
2. **Zero-Diff Consensus Parity Gate:** No benchmark result may enter `site-data.json` unless every transaction matches mainnet receipt status and exact gas used (`298,346/298,346` on 1,000-block; `45/45` gas parity on 45-suite).
3. **Multi-Configuration Mandate:** Every EVM benchmarked on the 1,000-block mainnet suite MUST be tested in **at least two configurations** (e.g., default/portable vs native-CPU/TCO/JIT/threshold/fusion variants), and the per-EVM champion agent must justify and explain each configuration in structured metadata rendered directly on the site.
4. **Always Show `geth` Reference:** Even in compact/hero cards and filtered views, `go-ethereum` (`geth`) MUST be visible (either as a ranked row or via explicit `vs geth` ratios) so readers always have an intuitive Ethereum reference baseline.
5. **Returning-Visitor Changelog Notifications:** Every release appends a versioned entry to `site-data.json#changelog`. Client-side `localStorage` (`bench_seen_release`) surfaces a top notification banner + header unread dot for returning visitors until dismissed or viewed.
6. **Built-In Debug Observability, Bytecode Diffing, Agent Artifacts & AI Explanations:** Every benchmark release MUST publish machine-readable agent artifacts under `/artifacts/` (`index.json`, `llms.txt`, `issues.json`, `workloads/<name>.json`, `diffs/<pair>.json`, `blocks-1000-debug.json`), expose an interactive `#debug-lab` Bytecode Inspector, Side-by-Side Diff Tool (engine-vs-engine, bytecode-vs-bytecode, and parity/return-data diff), Automated Issue Radar with one-click GitHub Issue / Agent Prompt export, and telemetry-grounded AI-generated explanations citing exact measured timings and bytecode properties.
7. **Deploy Targets:** Cloudflare Workers (`benchmarks.smithers.sh`, `benchmarks.tevm.app`) and Vercel (`benchmarks.tevm.sh`) serve identical static assets with cache-busting query versions.
8. **Pre-Deploy Gate (mandatory):** Run `node scripts/check-site-deploy.mjs <site-dir> --require-data` immediately before every deploy and deploy only on exit 0. It runs `node --check` on every script, parses every JSON file, validates `site-data.json` against its schema, resolves every local asset link, and rejects `.env*` files inside the deploy directory. Deploy only through `scripts/deploy-site.sh <site-root> [--target wrangler|vercel]`, which runs the gate and then the deploy command; never call `wrangler deploy` or `vercel deploy` directly.
