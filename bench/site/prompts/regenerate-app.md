# Prompt: Regenerate `apps/benchmarks` Application From Spec

Read `bench/site/spec.md`, `bench/site/packages/ui/spec.md`, `bench/site/apps/benchmarks/spec.md`, and `bench/site/apps/benchmarks/src/sections/spec.md`.
Regenerate `bench/site/apps/benchmarks/src/` strictly composing components from `@bench/ui` and binding them to `site-data.json`.

## Constraints
1. **Compose From `@bench/ui` Only:** Do not hand-roll tables, bar charts, KPI tiles, segmented controls, or changelog drawers — import them from `@bench/ui`.
2. **Always Surface `geth`:** Include `geth` in the Hero x86-64 45-Suite, Hero x86-64 JIT, and Hero 1,000-Block cards, and display both `vs geth` and `vs revm` on every 1,000-block chart bar and table row.
3. **Interactive Jargon Tooltips:** Wrap benchmark jargon (`Warm Steady-State`, `Cold First-Pass`, `MGas/s`, `Peak RSS`, `0-Diff Parity`, and every config tag) with `JargonTooltip` / tooltip props.
4. **Returning-Visitor Notifications:** Wire `ChangelogDrawer` with `storageKey="bench_seen_release"` and a header `Changes` button with an unread indicator dot.
5. **Verification:** Run `bun run typecheck && bun run build` and confirm 0 errors.
