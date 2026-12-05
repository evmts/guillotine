# Prompt: Generate Changelog Diff & Per-EVM Configuration Narratives

Given the previous `site-data.json` and the newly aggregated `results/*.json` from all EVM champion agents:
1. Compute exact before→after deltas for every engine and mode (45-suite warm/cold geomean vs `revm`, 1,000-block warm/cold MGas/s, Peak RSS, and any harness fixes).
2. Prepend a new versioned entry `{ id, date, title, banner_summary, summary, rows[] }` to `site-data.json#changelog`.
3. Preserve each EVM champion's `justification` field on every 1,000-block configuration entry so the UI can display why each configuration was chosen and what trade-offs it makes.
4. Keep prose crisp, data-first, and strictly backed by verified 0-diff measurements.
