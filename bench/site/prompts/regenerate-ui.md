# Prompt: Regenerate `@bench/ui` Component Library From Spec

Read `bench/site/spec.md` and `bench/site/packages/ui/spec.md` carefully.
Assume `bench/site/packages/ui/src/` is empty or deleted, and regenerate the entire `@bench/ui` React 19 + TypeScript component library from scratch strictly following `packages/ui/spec.md`.

## Constraints
1. **100% Data-Agnostic:** `@bench/ui` must NEVER contain EVM names (`guillotine`, `evm2`, `revm`, `geth`, `kingfisher`, `evmone`), benchmark metrics (`MGas/s`), or hardcoded copy. Every component must accept generic typed props.
2. **All Required Exports:** Implement `tokens.css`, `KpiStrip.tsx`, `RankingCard.tsx`, `HorizontalBarChart.tsx`, `DataTable.tsx`, `SegmentedControl.tsx`, `JargonTooltip.tsx`, `CalloutBanner.tsx`, `ChangelogDrawer.tsx`, `SectionShell.tsx`, and `index.ts`.
3. **Visual & UX Polish:** Crisp dark editorial theme, tabular numerals, vertically-stacked right-hand chart values (zero right-edge clipping), sticky table headers & sticky first columns, and accessible hover/focus tooltips.
4. **Verification:** Run `bun run typecheck` and verify zero TypeScript errors and zero domain strings (`grep -iE "guillotine|kingfisher|evm2|revm|geth|evmone" packages/ui/src/` returns empty).
