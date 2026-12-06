# Guillotine & Tevm Benchmark Hierarchy & Anti-Overfitting Protocol

> **Core Principle:** Not all benchmarks carry equal weight. Optimizing microbenchmarks or a single static 1,000-block window risks **benchmark maxing and overfitting**. Every benchmark in this repository and on [`benchmarks.tevm.sh`](https://benchmarks.tevm.sh) is explicitly assigned to one of three tiers so engineers and users always know **what matters most in production** vs. **what exists for generalization, discovery, and micro-diagnostic analysis**.

---

## Tier 1 — Production North Star (What Matters Most)

Tier 1 benchmarks are the **primary optimization objective** and release-gating north stars. A change that improves Tier 3 microbenchmarks while regressing Tier 1 is a **net regression**.

| Benchmark | What It Measures | Why It Is Tier 1 |
| :--- | :--- | :--- |
| **Latest Hardfork Ethereum Mainnet Blocks** (`bench/blocks/`, Osaka + **Randomized Out-of-Sample Windows**) | Cold, Realistic Warm, and Ultra-Realistic execution across real mainnet blocks (`26,498,000..26,498,999` + freshly randomized out-of-sample windows on reruns) | Real mainnet transaction distribution, contract cold-start pressure, storage/keccak/precompile mix, and anti-overfitting out-of-sample verification |
| **Latest Hardfork Multi-Chain Real Blocks** (`bench/blocks/fetch-chain-blocks.mjs`, `bench/chains/{base,arbitrum,robinhood,tempo}/`) | Real captured blocks & randomized block windows on **Base**, **Arbitrum One**, **Robinhood Chain**, **Tempo**, and top-20 EVM chains | Production L2/app-chain workloads (OP Stack fees, ArbOS precompiles/poster fees, Tempo TIP-20/Fee AMM, Robinhood stock-token & AMM txs) |
| **Foundry (`forge test`) Integration** | End-to-end wall-clock execution of real Solidity test suites (2,356+ tests, Solady/OpenZeppelin/Uniswap) inside Foundry | Real developer workflow performance with full cheatcodes, fuzzing, fork tests, and C-ABI host transitions |
| **Reth Node Integration** | End-to-end block execution inside Reth with full MPT receipts root, EIP-7685 requests hash, and post-state MPT trie root verification | Real Ethereum execution-client integration where host DB, state root, and EVM execution interact |

---

## Tier 2 — Generalization, Hardfork Coverage & Anti-Overfitting Breadth

Tier 2 benchmarks prevent overfitting to any single fork, static block window, or contract family.

| Benchmark | What It Measures | Anti-Overfitting Role |
| :--- | :--- | :--- |
| **Every Ethereum Hardfork + Synthetic Future Hardforks** (`bench/diversified/hardforks/`) | All 21 Ethereum hardforks (`FRONTIER` → `OSAKA`) **plus** synthetic future-hardfork transactions (`AMSTERDAM`/Glamsterdam EIP-2780/7843/7928/8037 & `BOGOTA`/Hegotá EIP-8141/8250/8288) across all EVMs | Ensures historical sync accuracy/speed and forward-looking readiness for upcoming protocol upgrades |
| **Randomized Block Sampling & Synthetic Random Blocks** (`bench/blocks/fetch-chain-blocks.mjs --random`, `bench/blocks/generate-random-blocks.mjs`) | Probabilistically or explicitly samples fresh random mainnet/L2 blocks and generates fresh PRNG-seeded synthetic blocks on reruns | Makes it impossible to overfit JIT thresholds, PGO/BOLT profiles, or caches to one pinned block window |
| **Cross-EVM Application Suites** (`bench/compare/`, Criterion, WASM, 16T, ARM64, Bun, DoS) | 45 canonical contracts + third-party suites + multi-arch + adversarial DoS workloads | Cross-engine regression detection across interpreters, JITs, architectures, and adversarial inputs |
| **Full-Chain Historical Replay in `revm` (Manual-Only)** (`bench/full-chain-revm/`) | Complete genesis-to-tip historical Ethereum mainnet execution switching specs across every fork boundary | Ultra-macro historical validation (**manual-only**, explicitly gated behind `CONFIRM_FULL_CHAIN_REPLAY=1`, never run automatically) |

---

## Tier 3 — Diagnostic, Fusion Discovery & Micro-Optimization Suites

Tier 3 benchmarks are **microscopes**, not scoreboards. We explicitly prefer **high diversity and breadth** over narrow perfection so blind spots surface quickly.

| Benchmark | What It Measures | Diagnostic Purpose |
| :--- | :--- | :--- |
| **Fusion vs. Candidate-Fusion Matrix (vs. All EVMs)** (`bench/diversified/fusions/`) | All **21 implemented Guillotine fusions** tested alongside **75+ unfused candidate fusions & common Solidity/Vyper/Yul/Solady idioms** (~3.5× more candidates than implemented fusions) across every peer EVM | Proves we are not just testing patterns we fused, quantifies real speedup of existing fusions vs `guillotine-nofusion`, and surfaces the highest-value unfused candidate patterns where peers beat Guillotine |
| **Serverless & From-Scratch Cold Initialization** (`bench/diversified/diagnostics/`, `--mode init`, process cold-start) | Empty EVM init+teardown, cold-boot + 1 ETH transfer, cold-boot + 1 ERC-20 call, cold 24KB contract analysis, and full OS process spawn cold-start across all EVMs | Measures cold-start latency critical for serverless/edge/FaaS (`eth_call` lambdas, Cloudflare Workers, CLI tools, short-lived sandboxes) |
| **One-Off Single-Subsystem Diagnostics** (`bench/diversified/diagnostics/`) | 27+ isolated one-off tests: JUMPDEST-dense vs PUSH32-sled analysis, linear/quadratic/sparse memory growth, overlapping MCOPY, 64-deep dirty revert rollback, TSTORE rollback, 512-deep recursion, 200× Multicall fanout, CREATE2 EIP-1167 clones, LOG0–LOG4 bloom/payload bursts, unique vs repeated Keccak, cold vs warm SLOAD, SSTORE refund cap, 64-selector binary search, deep DUP16/SWAP16 stack churn, 8-hop DELEGATECALL diamond, OOG subcall catch | Pinpoints exact subsystem bottlenecks without conflating unrelated EVM work |
| **Hardware Microarchitecture & Component Microbenches** (`bench/micro_bench.zig`, `bench/microarch_bench.zig`) | Dispatch loop, PMU counters, instruction retirement, allocator & cache-line behavior | Low-level CPU/compiler tuning after Tier 1–3 profiles identify a hot spot |
