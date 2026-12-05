# `bench/site/smithers` — Durable Smithers 1.0 Benchmark & Site Flows

## Architecture
Two modular Smithers 1.0 workflows automate the entire benchmark lifecycle:

1. **`evm-champion.flow.tsx`** (Run Benchmarks & Update Data):
   - **Stage 1 (Parallel Fan-Out):** Spawns one dedicated champion agent per EVM (`guillotine`, `kingfisher`, `evm2`, `revm`, `evmone`, `ethrex`, `gevm`, `geth`) using `prompts/evm-champion.md`. Each agent tunes `>= 2` configurations on the 1,000-block mainnet bundle and 45-workload suite, verifies 0-diff parity, and writes structured results + justifications.
   - **Stage 2 (Deterministic Parity & Schema Gate):** Verifies `298,346/298,346` exact receipt+gas parity on 1,000-block and `0` gas diffs on 45-suite across all champion outputs.
   - **Stage 3 (Changelog & Aggregation):** Merges all champion outputs into `site-data.json` and runs `prompts/write-changelog.md` to generate the new release diff entry.
   - **Stage 4 (Build & Deploy):** Runs `bun run typecheck && bun run build` and deploys to Cloudflare (`benchmarks.smithers.sh`, `benchmarks.tevm.app`) and Vercel (`benchmarks.tevm.sh`).

2. **`regenerate-site.flow.tsx`** (Spec-to-Code Regeneration Verification):
   - **Stage 1:** Regenerates `packages/ui/src/` from `packages/ui/spec.md` using `prompts/regenerate-ui.md` and enforces zero domain strings in `@bench/ui`.
   - **Stage 2:** Regenerates `apps/benchmarks/src/` from `apps/benchmarks/spec.md` using `prompts/regenerate-app.md`.
   - **Stage 3:** Runs `bun run typecheck && bun run build` to prove the spec files alone reproduce a clean, working production build.
