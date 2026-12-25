# `@bench/ui` — Data-Agnostic React Component Library Specification

## Purpose & Hard Boundary
`@bench/ui` is a standalone, completely **data-agnostic** React 19 + TypeScript UI component library designed for editorial performance dashboards and comparative telemetry UIs.
- **ZERO domain coupling:** No imports from `apps/`, no references to `guillotine`, `evm2`, `revm`, `geth`, `kingfisher`, `MGas/s`, or any specific dataset.
- **Composable & idiomatic React:** Clean TypeScript interfaces, accessible ARIA attributes, keyboard navigation, tabular numerals (`font-variant-numeric: tabular-nums`), and CSS custom property theming (`tokens.css`).

## Design Tokens (`src/tokens.css`)
- Canvas: `--ui-bg: #080b11`, elevated surface `--ui-bg-elev: #0e131d`, card `--ui-bg-card: #121926`, hover `--ui-bg-hover: #172032`.
- Borders: `--ui-border: rgba(148, 163, 184, 0.14)`, strong `--ui-border-strong: rgba(148, 163, 184, 0.26)`.
- Typography: `--ui-font-sans` (Inter / system-ui), `--ui-font-serif` (Instrument Serif / Georgia), `--ui-font-mono` (JetBrains Mono / ui-monospace).
- Accent tokens: `--ui-accent-primary: #f97316`, `--ui-accent-gold: #facc15`, `--ui-accent-emerald: #10b981`, `--ui-accent-purple: #a855f7`, `--ui-accent-sky: #38bdf8`, `--ui-accent-teal: #14b8a6`.
- Radius: `--ui-radius: 12px`, `--ui-radius-sm: 8px`.
- `tokens.css` styles every `ui-*` class the components render. Panel, card and accordion share one surface; `ui-pill`, `ui-rk-pill` and `ui-tag` share one badge.
- Every focusable element shows a `--ui-accent-sky` focus ring. Buttons are at least `36px` tall (`44px` for coarse pointers).

## Exported Components (`src/index.ts`)

### 1. `KpiStrip` (`src/KpiStrip.tsx`)
- Renders a responsive 4-column (`2-col <= 900px`, `1-col <= 560px`) strip of summary KPI tiles.
- Props: `items: KpiItem[]` where `KpiItem = { label: string; value: string; sub?: string; tone?: "default" | "gold" | "orange" | "emerald"; tooltip?: string }`.

### 2. `RankingCard` (`src/RankingCard.tsx`)
- Renders a compact leaderboard card with title, pill badge, optional `href`, and ranked horizontal bar rows.
- Props: `title: string; href?: string; pill?: string; tooltip?: string; compact?: boolean; rows: RankingRow[]` where `RankingRow = { rank: string; label: string; valueLabel: string; pct: number; color: string; highlight?: boolean; tooltip?: string }`.

### 3. `HorizontalBarChart` (`src/HorizontalBarChart.tsx`)
- Wide horizontal comparison bar chart with rank column, color dot, label, animated bar track with optional `baselinePct` dashed marker, and vertically-stacked right-hand primary value + secondary ratio label (preventing right-edge clipping at all viewports).
- Props: `rows: BarRow[]; baselinePct?: number; emptyText?: string` where `BarRow = { id: string; rank: number; label: string; primaryValue: string; secondaryValue?: string; pct: number; color: string; tag?: { text: string; tone?: TagTone; tooltip?: string }; tooltip?: string; highlight?: boolean }`.

### 4. `DataTable<T>` (`src/DataTable.tsx`)
- Generic typed data table with sticky `<thead>`, optional sticky first column (`stickyFirstCol`), zebra row tinting, hover highlight, tabular numeric columns, and optional scroll container (`maxHeight`). The scroll container is focusable, so it scrolls from the keyboard.
- Props: `columns: DataColumn<T>[]; rows: T[]; rowKey: (row: T) => string; rowHighlight?: (row: T, index: number) => boolean; stickyFirstCol?: boolean; maxHeight?: number`.
- `DataColumn<T> = { key: string; header: string; align?: "left" | "right"; tooltip?: string; render: (row: T, index: number) => React.ReactNode }`.

### 5. `SegmentedControl` & `PillFilter` (`src/SegmentedControl.tsx`)
- `SegmentedControl`: mutually exclusive button group (`label`, `options: { value: string; label: string; tooltip?: string }[]`, `value`, `onChange`).
- `PillFilter`: pill-style filter bar with identical generic contract.

### 6. `JargonTooltip` (`src/JargonTooltip.tsx`)
- Inline dotted-underline term (`cursor: help`) displaying a crisp hover/focus explanation popover (`term: string; definition: string`).

### 7. `CalloutBanner` (`src/CalloutBanner.tsx`)
- Highlighted editorial callout box with `tone?: "emerald" | "orange" | "neutral"`, `title: string`, and `children: React.ReactNode`.

### 8. `ChangelogDrawer` (`src/ChangelogDrawer.tsx`)
- Generic `localStorage`-backed release notification banner + collapsible changelog table.
- Props: `storageKey: string; entries: ChangelogEntry[]; onOpenSection?: () => void`.
- Behavior: compares `localStorage.getItem(storageKey)` against `entries[0].id`. If different, renders an unread notification banner (with "Updated Since Last Visit" for returning visitors or "What's New" otherwise), exposes `hasUnread` state for a header dot, auto-expands the changelog accordion for returning visitors, and persists `entries[0].id` on dismiss/view.

### 9. `SectionShell` (`src/SectionShell.tsx`)
- Editorial chapter wrapper with numbered kicker (`01`, `02`, ...), title, badge strip, lead copy, and panel container (`Panel`).
