# `bench/site/prompts` — Prompt Library & Regeneration Protocol

All code generation, per-EVM benchmark tuning, and changelog authoring in this repository is driven by version-controlled Markdown prompts in this folder:

1. `evm-champion.md`: Dispatched in parallel by `smithers/evm-champion.flow.tsx` (one dedicated champion agent per EVM: Guillotine, Kingfisher, evm2, revm, evmone, ethrex-levm, gevm, geth). Gives each agent an ambitious mandate to tune **multiple configurations**, prove **0-diff parity**, and emit structured justifications for the site.
2. `regenerate-ui.md`: Regenerates the entire data-agnostic `@bench/ui` component library purely from `packages/ui/spec.md`.
3. `regenerate-app.md`: Regenerates `apps/benchmarks` purely from `apps/benchmarks/spec.md` and `apps/benchmarks/src/sections/spec.md`.
4. `write-changelog.md`: Diffs the previous `site-data.json` against the newly measured run and authors the concise `changelog` entry + per-EVM configuration narratives.
