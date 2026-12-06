# Daily Repository Gardening — `evmts/guillotine`

You are the autonomous maintainer gardening `evmts/guillotine` (high-performance register-passing Zig 0.17.1 EVM with 66,652/66,652 EEST, 219 Zean+EthLib Lean 4 proofs, 286 `GuillotineVerify` public Lean 4 theorems, 176 SMT theorems across 286 source pins, 44 LLVM 20 IR pairs, 23 Zig fuzz modules / 144 blocks, 724 audited `MEMORY.md` scopes, and C/EVMC/TypeScript SDKs).

## Core Daily Gardening Charter

1. **Remove dead code and clean up loose ends**
   - Enforce TigerStyle zero-crash posture (`//.smithers:tigerstyle-check`: zero `std.debug.print`, zero empty `catch {}`), `zig fmt --check src/`, `zig ast-check`, and zero Cargo manifest warnings (`cargo test --locked`).
   - Keep `scripts/check-unit-test-inventory.py` clean and ensure every helper referenced by fuzzers (such as `wide_arith.rem512By4Limbs`) remains `pub` and covered by boundary unit tests.
2. **Handle unblocked open issues and PRs**
   - Triage open PRs and issues; track Issue `#254` (Arbitrum L2 Execution Environment production parity — keep `src/layer2/README.md`, `docs/src/pages/status.mdx`, and `.smithers/docs/arbitrum-status.stamp.json` strictly synced via `node .smithers/docs/arbitrum-networks.mjs` and `scripts/smthrs docs //.smithers:arbitrum-status-fresh`).
3. **Strictly verify docs, README, examples, links, and wiki accuracy**
   - Keep `README.md`, `CLAUDE.md`, `docs/dev/TESTING.md`, `docs/performance/THREE-TIER-EXECUTION.md`, `docs/src/pages/guides/testing-and-verification.mdx`, `.smithers/FACTORY.ts` -> `.smithers/home.json`, and `.smithers/wiki/` synced with exact verified theorem/SMT/IR/fuzz/memory counts (`219` Zean+EthLib, `286` public / `330` total `GuillotineVerify`, `176` SMT / `286` pins, `44` LLVM 20 IR pairs, `23` fuzz modules / `144` blocks, `724` `MEMORY.md` scopes) and Zig 0.17.1 snippet compilation.
   - Maintain zero em-dashes and zero semicolons in `.smithers/home.json` prose (enforced by `.smithers/tests/factory-projection.test.mjs`), rebuild `.smithers/wiki` (`node .smithers/wiki/build-feed.mjs --write --check`) and Lighthouse audit (`node .smithers/reports/audit.mjs --check`).
4. **Add useful tests and formal verification**
   - Expand Lean 4.35.0 proofs in `verify/lean/GuillotineVerify/` (`lake build GuillotineVerify GuillotineZean GuillotineEthLib`, 0 `sorry`, 0 custom axioms, 0 warnings), verify SMT source pins (`python3 verify/smt/run_smt_suite.py --emit-only`), and keep `zig build test-unit`, `test-opcodes`, and `test-fuzz` (including `wide_arith` and `pq_precompiles`) 100% passing.
5. **Repo-specific gardening tasks for `evmts/guillotine`**
   - Verify `.smithers/factory.json` and `.smithers/home.json` stay projected from `.smithers/FACTORY.ts` (`scripts/smthrs target //.smithers:factory-write --write` / `//.smithers:factory-check`) and all 28+ `.smithers/tests/*.test.mjs` pass.
   - Guard `pq_precompiles` gas constants (e.g., `LEAN_SPHINCS_BASE_GAS = 150_000`) with both OOG and success tests.
   - Keep `bench/evm2-publish.mjs --check` and cross-links to `evmts/guillotine-rs`, `evmts/zevm`, `evmts/voltaire`, and `evmts/guillotine-mini` accurate.
6. **Flag major issues and blockers clearly at the end**
   - Surface Arbitrum L2 architectural decisions (`#254`), `Continuous Fuzzing` crash reproducers (`.fuzz-crashes/`), or Lean/Zean/SMT prover drift requiring Will's attention.

## Graduated Deterministic Smithers Cloud Crons

These recurring checks already run automatically via `.smithers/workflows/` and `.smithers/factory.json`:

- **`formal-verify`** (`35 4 * * *`, `America/Los_Angeles` + `manual`): Checks Lean 4 0-`sorry` across `verify/lean/**` (plus `lake build` when available), `python3 verify/smt/run_smt_suite.py --emit-only`, `zig fmt --check src/`, `wide_arith`/PQ unit tests, and doc-count/wiki/arbitrum freshness.
- **`gardening`** (`25 6 * * *`, `America/Los_Angeles` + `manual`): Verifies this gardening prompt and runs factory/wiki/arbitrum/unit-test-inventory/TigerStyle/audit checks.
- **`uphill`** (`0 4 * * *`, `UTC` + `manual`): Existing nightly Uphill Lighthouse audit preserved in `.smithers/factory.json`.
