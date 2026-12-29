# Guillotine Agent Productivity & DevX Evals

Deterministic, zero-LLM-judge evaluation suite measuring whether AI coding agents can effectively use Guillotine's microarchitecture telemetry, static LLVM-MCA/I-cache profiler, procedural benchmark generator, observability linters, and incremental Smithers build graph.

## Run

Validate suite structure, fixtures, and deterministic reference checkers (fast, CI-safe, cached by Smithers):

```bash
node evals/validate-suite.mjs
scripts/smthrs test //evals:check-suite
```

To run one case, use an exact ID from [the suite](suite.jsonl).

```bash
node evals/runner.mjs --self-check --case microarch-cache-knee
```

Expect `1/1 passed` and exit code 0. A failed evaluation exits 1. A missing,
blank, repeated or unknown `--case`, or an empty suite, exits 2 before any
agent starts or report is written. Omit `--case` to run the full suite.

Replace `my-agent-command` with a coding agent command available on your PATH.

```bash
node evals/runner.mjs --agent-cmd 'my-agent-command' --output evals/results/latest.json
```

The command runs in a temporary directory with the case fixtures. It receives
the entire prompt as one literal argument. Resolve repository tools relative
to `$GUILLOTINE_REPO_ROOT` and write answers in the temporary directory. The
workload checker regenerates the requested suite with seed 2026 and compares
the full `generated.json` byte for byte before checking the diagnosis. Cache
and branch self-checks require the profiler to identify the expected probe
and derived pair. A profiler failure with exit code 1 fails the case.

With `--output`, the report records the starting Git commit in
`source.revision`, local changes in `source.dirty`, and the SHA-256 of the
suite file in `source.suite_sha256`. A `null` Git field means the information
was unavailable. Use a clean checkout when reporting a score for a commit.

The [runner tests](runner.test.mjs) check the exit codes, prompt delivery, seed
comparison and report fields described above.

Check that each deterministic reference solution passes its checker.

```bash
node evals/runner.mjs --self-check
```

## Smithers Eval Suites (`evals/*.eval.ts`)

Five native `smthrs eval` suites verify the VibeLang factory, review gates, Bazel-like incremental target graph, 14-tool Agent MCP server, and self-improving telemetry loop against committed `evals/*.baseline.json` baselines (`mean = 1.0`, `min = 1.0`):

| Suite | File | Baseline | What It Verifies |
| --- | --- | --- | --- |
| `factory-workflows` | `evals/factory-workflows.eval.ts` | `evals/factory-workflows.baseline.json` | At least 13 `.vibe` workflows (zero legacy `.ts`), VibeLang compiler + zero `compiled/` drift, `factory-check`, person-only policy, `home.json` hygiene |
| `review-gates` | `evals/review-gates.eval.ts` | `evals/review-gates.baseline.json` | All 6 deterministic review gates (`scripts/check-review-gates.py`) + negative-proof unit suite (`scripts/test_check_review_gates.py`) |
| `incremental-graph` | `evals/incremental-graph.eval.ts` | `evals/incremental-graph.baseline.json` | `cacheable: true` without macOS `SDKROOT` poisoning, `rdeps` blast-radius decoupling, 5-way opcode shards, high-value targets, warm cache hits |
| `agent-mcp` | `evals/agent-mcp.eval.ts` | `evals/agent-mcp.baseline.json` | Live `scripts/guillotine-mcp` JSON-RPC 2.0 handshake, 14 tools, 6 resources, 5 prompts, bytecode disassembly, preflight gates, and self-improve tool |
| `self-improve` | `evals/self-improve.eval.ts` | `evals/self-improve.baseline.json` | VibeLang `self-improve-cli.js` deterministic JSON output, factory health score >= 95, clean telemetry, and secret-free output |

The [MCP server tests](../.smithers/tests/mcp-server.test.mjs) check the tool,
resource and prompt counts.

Run or refresh all 5 Smithers eval suites:

```bash
# Discover suites
scripts/smthrs eval list

# Gate all 5 suites against committed baselines (CI target: //evals:smthrs-evals)
node evals/run-smthrs-evals.mjs --compare
scripts/smthrs test //evals:smthrs-evals

# Refresh committed baselines after intentional suite updates
node evals/run-smthrs-evals.mjs --baseline
```
