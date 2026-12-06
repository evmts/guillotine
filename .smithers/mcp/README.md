# Guillotine Agent MCP & Smithers Cloud MCP

Guillotine provides **two complementary MCP surfaces** for coding agents (Claude Code, Codex, Cursor, Antigravity):

1. **Local VibeLang Codebase Agent MCP (`scripts/guillotine-mcp`)** — compiled from `.smithers/mcp/server.vibe` + `.smithers/mcp/tools.vibe` with VibeLang + Effect. Exposes **14 structured codebase tools**, **6 live resources**, and **5 engineering prompts** over stdio with zero cold-build latency.
2. **Public Smithers Cloud MCP (`https://smithers.sh/evmts/guillotine/mcp`)** & local `scripts/smthrs --mcp` — manages durable flows, TODOs, issues, PRs, stacked changesets, wiki pages, and shared agent memory.

## 1. Local Guillotine Codebase Agent MCP (`scripts/guillotine-mcp`)

Register in Claude Code or Codex from repository root:

```bash
claude mcp add guillotine-codebase -- "$(pwd)/scripts/guillotine-mcp"
codex mcp add guillotine-codebase -- "$(pwd)/scripts/guillotine-mcp"
```

### Tool Catalog (14 Tools)

| Tool | Purpose |
| --- | --- |
| `guillotine_repo_map` | Architectural map, Zig `0.17.1` commands, subsystem layout, protected paths, verification scorecard |
| `guillotine_affected_targets` | Bazel-like impact analysis from explicit files or live `jj diff --name-only` -> minimal `smthrs` targets & Zig suites |
| `guillotine_run_target` | Execute an allowlisted Bazel target (`//.smithers:*`, `//evals:*`) with content-addressed caching & telemetry |
| `guillotine_explain_cache` | Explain a target's SHA-256 cache key, cacheability, inputs, and local cache state (`smthrs explain`) |
| `guillotine_preflight_gates` | Run fast deterministic gates (`review-gates`, `tigerstyle`, `memory-audit`, `c-abi-parity`, `lean-hygiene`, `smt-pins`, `observability`) |
| `guillotine_inspect_bytecode` | Disassemble EVM bytecode, detect Guillotine dispatch fusions (`PUSH_MSTORE`, `ISZERO_JUMPI`), or run bounded sandbox calls |
| `guillotine_memory_audit` | Query `MEMORY.md` ownership scopes, proof tiers (`FV`/`FUZZ`/`TEST`/`ARG`), and live `check-memory-audit.py` stats |
| `guillotine_verify_status` | Query 4-tier formal verification (Zean, EthLib, Lean 4, SMT `model_pins.json`) and map Zig files to affected pins |
| `guillotine_chain_matrix` | List all Top-20 EVM chain adapters under `src/chains/` and render production onboarding briefs |
| `guillotine_perf_audit` | Verify `bench/evm2-publish.mjs --check`, committed microarch baselines, and `audit-handler-asm.py` / `wasm-analyze.py` |
| `guillotine_lighthouse_opportunities` | Return Uphill Lighthouse category scores and ranked highest-ROI improvement opportunities |
| `guillotine_eval_status` | List Smithers eval suites (`evals/*.eval.ts`), baselines, DevX cases, and run deterministic self-checks |
| `guillotine_factory_catalog` | List all VibeLang workflows, agent flows, triggers, dispatch rules, and person-only approval boundaries |
| `guillotine_self_improve` | Run the VibeLang self-improving factory analyzer live and return `FactoryHealthScore` + ranked P0/P1/P2 proposals |

### Resources & Prompts

- **Resources**: `guillotine://architecture`, `guillotine://factory`, `guillotine://lighthouse-summary`, `guillotine://chains`, `guillotine://verify-map`, `guillotine://self-improve`
- **Prompts**: `perf-ablation-checklist`, `chain-onboard-brief`, `panel-review-brief`, `self-improve-factory-brief`, `formal-verify-triage`

## 2. Smithers Cloud MCP (OAuth 2.1 DCR + PKCE)

```text
https://smithers.sh/evmts/guillotine/mcp
```

- **Claude Code**:
  ```bash
  claude mcp add --transport http smithers-guillotine https://smithers.sh/evmts/guillotine/mcp
  ```
- **Codex CLI**:
  ```bash
  codex mcp add smithers-guillotine --url https://smithers.sh/evmts/guillotine/mcp
  ```
- **Cursor / Antigravity / generic MCP clients**:
  Import `.smithers/mcp/clients.json` for both local and Cloud servers.

Verify live connectivity at any time:

```bash
node scripts/smithers-auth.mjs verify
node --test .smithers/tests/mcp-server.test.mjs
```

## 3. One-Time-Use Sandbox & BYOA Agent Authentication

For ephemeral sandboxes and one-off agent runs, Smithers Cloud mints a single-use, 10-minute Crockford base32 attach reference (`XXXX-XXXX`). The reference carries zero authority by itself until the human verifies the 6-digit pairing code in their browser session.

```bash
node scripts/smithers-auth.mjs print-prompt --ref K7QF-2MXD --client guillotine-sandbox
node scripts/smithers-auth.mjs claim --ref K7QF-2MXD --client guillotine-sandbox
node scripts/smithers-auth.mjs redeem --code <ONE_TIME_CODE>
```

Security invariants enforced by the protocol, `scripts/smithers-auth.mjs`, and `scripts/guillotine-mcp`:

1. Bearer tokens (`sma_...` / `smat_...`) are written strictly to mode-`0600` files under `.smithers/.auth/` (gitignored) and never printed to stdout or passed on `argv`.
2. Every agent grant carries `act: "agent"`. Person-only actions (`approve`, `merge`, `secret` writes, token minting, and role changes) are always refused with `403 person_only`.
3. `guillotine-codebase` refuses arbitrary shell execution, validates target labels (`^//(\.smithers|evals):[a-z0-9-]+$`), chain slugs, and hex bytecode strictly, and redacts any secret/host-path pattern before writing responses.
4. Untrusted sandboxes and fork PRs run with attenuated environments (`node scripts/smithers-auth.mjs sandbox-env --trust untrusted`) that strip `SMITHERS_CACHE_WRITE_TOKEN`, `NPM_TOKEN`, `VERCEL_TOKEN`, `SMITHERS_FEED_KEY`, and `GH_TOKEN` while keeping read-only cache access enabled.
