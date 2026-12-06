# Guillotine Agent Productivity & DevX Evals

Deterministic, zero-LLM-judge evaluation suite measuring whether AI coding agents can effectively use Guillotine's microarchitecture telemetry, static LLVM-MCA/I-cache profiler, procedural benchmark generator, observability linters, and incremental Smithers build graph.

## Run

Validate suite structure, fixtures, and deterministic reference checkers (fast, CI-safe, cached by Smithers):

```bash
node evals/validate-suite.mjs
scripts/smthrs test //evals:check-suite
```

Run against a live coding agent CLI (e.g., `codex`, `claude`, or custom command):

```bash
node evals/runner.mjs --agent-cmd 'codex exec -m gpt-6.2-astra' --concurrency 2 --output evals/results/latest.json
```

Run deterministic reference self-check (proves every checker passes on a valid diagnosis and rejects invalid/fabricated answers):

```bash
node evals/runner.mjs --self-check
```
