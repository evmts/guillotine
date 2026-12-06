# Multi-Chain EVM Implementation & Benchmark Pattern (Top 20 Chains)

This document defines the production reference pattern established by **Polygon PoS (`src/chains/polygon/`)** so all 20 popular EVM chains can be implemented, fuzzed, and benchmarked in parallel across isolated `jj` branches (including via Cloudflare Containers `cfbox`, Claude, and Codex) and merged cleanly onto `main` with zero stubs and zero consensus regressions.

---

## 1. Architecture & Conflict-Free Module Layout

Zig enforces single-module file ownership (`src/root.zig` owns pure chain consensus modules; `src/chains_package.zig` owns `evm_profiles` and real-EVM execution hosts). Every new chain follows the exact Polygon PoS layout:

```text
src/chains/<chain>/
├── README.md              # Consensus deviations table, pinned upstream source, module index
├── mod.zig                # Public exports for `evm.chains.<chain>`
├── hardforks.zig          # Chain enum, SpecId enum, block/timestamp activation schedule
├── system_contracts.zig   # Canonical system, predeploy, coinbase, fee-collector addresses
├── eip1559.zig            # Chain-specific base-fee / dynamic-fee formula (if non-standard)
├── fees.zig               # Exact u256 wei-conserving fee settlement model
├── precompiles.zig        # Chain precompile entries & disabled built-in precompiles
├── config.zig             # `<Chain>Config` and comptime-validated `chainSpec(...) -> ChainSpec`
└── host.zig               # Owned by `src/chains_package.zig`; wraps `host_common.ChainHost` + E2E tests

test/fuzz/chains/<chain>_fuzz.zig   # 4+ leak-checked `std.testing.fuzz` + `fuzz-campaign` targets
bench/chains/<chain>/
├── bench_<chain>.zig               # ReleaseFast 7-profile Guillotine sweep + 0-tolerance parity gate
├── guillotine_<chain>_bridge.zig   # C-ABI bridge for in-process cross-EVM comparison
└── compare/                        # Rust (`revm` / `op-revm` / `evm2`) >=2-config head-to-head comparator
```

### Minimal Shared Registration Points (1 line each, mechanical merge)
1. `src/chains/mod.zig` — `pub const <chain> = @import("<chain>/mod.zig");`
2. `src/chains/registry.zig` — add `<chain>` to `ChainId`, `numericId`, `fromNumericId`, `name`, `specFor`
3. `src/chains/test_root.zig` — pin every pure `src/chains/<chain>/*.zig` file (compiled through `src/chains_test_root.zig`, whose `src/` module root lets OP Stack chains import `src/layer2/optimism/`)
4. `src/chains/host_root.zig` — `pub const <chain> = @import("<chain>/host.zig");`
5. `src/chains_package.zig` — `pub const <Chain>Host = hosts.<chain>.<Chain>Host;`
6. `test/fuzz/chains/root.zig` & `test/fuzz/fuzz_campaign.zig` — register fuzz targets
7. `bench/bench_step.zig` — add `bench-chain-<chain>` + `bench-chain-<chain>-bridge` and hook into `bench-chains`

---

## 2. Top 20 EVM Chains Specification Matrix

| # | Chain | Chain ID | Family | Status | Reference Client / Key Consensus Rules |
| :-: | :--- | ---: | :--- | :--- | :--- |
| 1 | **Ethereum** | `1` | `ethereum_l1` | Built-in (`src/evm.zig`, `registry.zig`, `bench/chains/ethereum/`) | Osaka/Fusaka, EIP-7825 16.77M tx cap, beacon/deposits/withdrawals, 7-profile sweep + `revm` comparator (`bench/chains/ethereum/`). |
| 2 | **Base** | `8453` | `op_stack` | Built-in (`src/layer2/base/`, `bench/chains/base/`) | Denim/Azul/Osaka, 200 ms blocks, Beryl/Cobalt/Denim stateful native precompiles, 7-profile sweep + `op-revm` comparator (`bench/chains/base/`). |
| 3 | **BNB Chain (BSC)** | `56` | `custom_l1` | Landed (`src/chains/bsc/`) | `bnb-chain/bsc`: Pascal through Pasteur, 140M+ block gas, `0x64..0x69` Tendermint/CometBFT/BLS/IAVL precompiles + `0x100` P256, BEP-95 `BSCValidatorSet.deposit` + `SystemAddress` fee routing, BEP-336/657 blobs. |
| 4 | **HyperEVM** | `999` | `custom_l1` | Landed (`src/chains/hyperevm/`) | Hyperliquid L1: dual blocks (small 2M/1s, big 30M/60s), Read Precompiles `0x0800..0x0810`, `CoreWriter` `0x3333...3333`, MRB precompile multipliers, HYPE gas, base & priority fees burned to zero addr. |
| 5 | **Arbitrum One** | `42161` | `arbitrum_orbit` | Built-in (`src/layer2/arbitrum/`, `bench/chains/arbitrum/`) | `OffchainLabs/nitro`: ArbOS 40 Callisto, `0x64..0x6f` precompiles (`803`-gas `ArbSys`), 2D gas, retryables, 7-profile sweep + `revm` comparator (`bench/chains/arbitrum/`). |
| 6 | **Monad** | `143` | `custom_l1` | Landed (`src/chains/monad/`) | `category-labs/monad`: **128 KiB** `max_bytecode_size` / **256 KiB** `max_initcode_size`, **`gas_limit_upfront`** billing, MIP-8 128-slot cold storage pages (`8100` / `100` gas), 150M–200M block gas, 30M tx cap, staking precompile `0x1000`. |
| 7 | **Robinhood Chain** | `4663` | `arbitrum_orbit` | Landed (`src/chains/robinhood/`) | Extends `src/layer2/arbitrum/`: Arbitrum Orbit/Nitro ArbOS 51/60/61, `803`-gas `ArbSys`, vendored Nitro Brotli-0 C encoder (`lib/nitro-brotli/`), 100 ms blocks, ETH gas, 4 real mainnet RWA/NVDA stock token fixtures. |
| 8 | **Polygon PoS** | `137` | `custom_l1` | **Pattern Reference (`src/chains/polygon/`)** | `0xPolygon/bor`: London..Salvador, `BurntContract` fee collector (`0x70bc...`→`0x7A8e...`→`0x3ef5...`), 32 KiB Ahmedabad code limit, PIP-58 denom=64, PIP-75 target=65%, PIP-79 ±5% Lisovo bound, Bor StateSync. |
| 9 | **Avalanche C-Chain** | `43114` | `custom_l1` | Landed (`src/chains/avalanche/`) | `ava-labs/coreth`: Etna/Granite/Cancun/Prague, ACP-176 dynamic fee, Warp precompile (`0x0200...0005`), native minter/fee manager interfaces, AVAX gas. |
| 10 | **Ink** | `57073` | `op_stack` | Landed (`src/chains/ink/`) | `ethereum-optimism/superchain-registry` `864c1508a49c`: Kraken OP Stack Superchain L2 (`763373` Sepolia), Granite at genesis..Jovian timestamps, 1s blocks, elasticity 6 / denominator 250, four fee vaults via `src/layer2/executor.zig`. Karst and Lagoon return `error.UnmodeledInkUpgrade`. |
| 11 | **Arc (Circle)** | `5042` | `custom_l1` | Landed (`src/chains/arc/`) | `circlefin/arc-node` v0.9.0 (Reth + Malachite BFT, 0.5s): native 18-decimal USDC gas, `0x3600...0000` 6-decimal ERC-20 genesis contract over the `0x1800...00`..`02` native-coin precompiles, whole fee to the block beneficiary, EMA base fee with a 20 gwei `ProtocolConfig` floor, blocklist, KZG kept. |
| 12 | **Plasma** | `9745` | `custom_l1` | Landed (`src/chains/plasma/`) | Stock Reth + PlasmaBFT (~1s): Prague from genesis (no Osaka), 36M block gas, XPL gas with burned EIP-1559 base fee, zero blob schedule. Zero-fee USDT0 lane (`BaseFeeSink.sponsored_zero`) and USDT0 gas-token lane are relayer/paymaster host models with configured limits, not consensus rules. |
| 13 | **OP Mainnet** | `10` | `op_stack` | Landed (`src/chains/op_mainnet/`) | Extends `src/layer2/optimism/`: OP Mainnet (`10`) & Sepolia (`11155420`) superchain-registry timestamps Bedrock..Jovian, EIP-1559 constants 50/250/6, four fee vaults, `L1Block` attributes model, `GasPriceOracle`, block gas pool + Jovian DA footprint limit. Karst (active since 8 Jul 2026) and Lagoon fail closed with `error.UnmodeledOpUpgrade`. |
| 14 | **Mantle** | `5000` | `op_stack` | Landed (`src/chains/mantle/`) | Extends `src/layer2/optimism/`: MNT native gas token, Mantle token-ratio L1 DA fee scaling, Arsia OP Stack rules, OP Succinct/EigenDA parameters. |
| 15 | **X Layer** | `196` | `op_stack` | Landed (`src/chains/xlayer/`) | `okx/xlayer-reth` (stock `op-revm` 20.0.0), extends `src/layer2/optimism/`: OKB native gas, re-genesis from Polygon CDK at block `42,810,021` with Isthmus active, Jovian at `1764691201`, 1s blocks, 210M block gas, EIP-1559 `50`/`1` with a 20,000,000 wei minimum base fee, zero L1 fee scalars, no token-ratio term. |
| 16 | **Tempo** | `4217` | `custom_l1` | Landed (`src/chains/tempo/`) | `tempoxyz/tempo`: host executes **T0** (schedule data T0–T14); 500M block gas, 16.77M tx cap, Simplex BFT (0.5s), no native gas token, TIP-20 6-decimal stablecoin gas + Fee AMM (`0.9970`), type `0x76` batched/sponsored tx with 2D nonces, P256/WebAuthn signers. T1+ needs TIP-1000 gas knobs `EvmConfig` lacks. |
| 17 | **Flare** | `14` | `custom_l1` | Landed (`src/chains/flare/`) | Coreth/Avalanche C-Chain derived EVM, FLR gas, `partition_storage`, enshrined `ContractRegistry` (`0xaD67...`), FTSO/FDC/FAssets system interfaces & native asset/gateway precompiles. |
| 18 | **Gnosis Chain** | `100` | `custom_l1` | Landed (`src/chains/gnosis/`) | xDAI gas, 5s blocks, 17M block gas, EIP-1559 fee collector (`0x1559000000000000000000000000000000000000`), Pectra/Osaka + blobs. |
| 19 | **Cronos** | `25` | `custom_l1` | Landed (`src/chains/cronos/`) | Ethermint/Cosmos EVM, CRO gas, 40M–80M block gas, Cosmos/IBC precompile hooks (`0x64..0x66`). |
| 20 | **World Chain** | `480` | `op_stack` | Landed (`src/chains/worldchain/`) | Extends `src/layer2/optimism/`: `superchain-registry` Ecotone–Jovian timestamps for `480` and Sepolia `4801` (Karst fails closed), 2s blocks, ETH gas, elasticity 10. PBH per `worldcoin/world-chain` v2.9.0: `handleAggregatedOps` bundles, monthly World ID nonce quota, depth-30 Semaphore proofs, 7-day root window, 70% verified blockspace, `spendNullifierHashes`. |

---

## 3. Production Quality Gates (Required for Every Branch)

Before any chain branch may merge onto `main`, ALL of the following must pass with zero warnings/errors:

1. **Zero Stubs & Consensus Accuracy:** Pin all hardfork numbers/timestamps, addresses, gas constants, and precompiles to the chain's canonical client or published spec. Never return `error.NotImplemented` or swallow errors (`catch {}`).
2. **TigerStyle, Memory Audit & Uphill Limits:**
   - Every production `.zig` file in `src/` under 500 lines; every runtime function <= 70 lines; every line <= 120 chars.
   - `zig fmt --check src/chains/<chain>/` passes.
   - `python3 scripts/check-tigerstyle.py` and `python3 scripts/check-memory-audit.py` exit `0` (add any new allocation/free/deinit scopes under `src/chains/<chain>/` to `MEMORY.md`).
   - Concise `src/chains/<chain>/README.md` + inline `test` blocks in every `.zig` file.
3. **Unit, E2E & Inventory Gates:**
   - `python3 scripts/check-unit-test-inventory.py` exits `0`.
   - `zig build && zig build test-chains && zig build test-opcodes` exits `0`.
   - Keep per-chain unit/fuzz CI fast at 20-chain scale: instantiate at most 3–4 `EvmProfile`s (`portable`, `optimized`, `jit_aggressive`, plus any historical fork flip) in `host.zig` and `<chain>_fuzz.zig`; sweep all 7 `EvmProfile`s with 0-tolerance parity in `bench/chains/<chain>/bench_<chain>.zig`.
4. **Fuzzing Gates:**
   - `zig build test-fuzz -Dtest-filter='<Chain>'` passes with leak checks (`fuzz_alloc.get()` — never raw `std.testing.allocator` in exported fuzz functions).
   - `zig build fuzz-campaign-chains -Dchain=<chain> -Doptimize=ReleaseSafe -Dstrip=true -- --iters=5000 --threads=4` passes with 0 crashes.
5. **Benchmark & Cross-EVM Parity Gates:**
   - `zig build bench-chain-<chain>` passes 0-tolerance parity across all 7 `EvmProfile`s (`portable`, `optimized`, `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`).
   - `zig build bench-chain-<chain>-bridge -Dcpu=native` + `cargo run --release --manifest-path bench/chains/<chain>/compare/Cargo.toml` passes 0-tolerance wei/gas/storage parity against `>= 2` tuned peer EVM configs (`revm` / `op-revm` / `evm2`).
   - Any Swift EVM (`evmts/guillotine-swift`) benchmark comparisons are **macOS (Apple Silicon / Darwin ARM64) only** — omit Swift EVM from Linux/container benchmark matrices.

---

## 4. Parallel 20-Branch Fan-Out Workflow (`jj` + `cfbox` / Claude / Codex)

1. **Create one isolated `jj` workspace per chain** off `main` (balanced across `nyc-01`, `nyc-02`, and `cfbox` Cloudflare Containers):
   ```sh
   jj workspace add /tmp/guillotine-chain-bsc -r main
   jj -R /tmp/guillotine-chain-bsc new -m "feat(chains): add BNB Chain (56) support, fuzzing, and benchmarks"
   ```
2. **Run one autonomous Claude (`claude-rr`) or Codex (`codex-rr`) worker per branch** pointing it directly at `src/chains/polygon/`, `test/fuzz/chains/polygon_fuzz.zig`, `bench/chains/polygon/`, and this spec, with Cloudflare Containers (`cfbox parallel`) or `nyc-01`/`nyc-02` executing isolated builds and tests.
3. **Verify each branch independently** against every gate in Section 3 (unit, E2E, fuzz, multi-config benchmark, cross-EVM comparator).
4. **Merge sequentially onto `main` with `jj`**:
   - Because each branch owns its own `src/chains/<chain>/`, `test/fuzz/chains/<chain>_fuzz.zig`, and `bench/chains/<chain>/`, only the 1-line registration lines in shared index files touch common files.
   - Rebase each verified branch onto `main`, re-run `zig build && zig build test-chains && zig build test-fuzz && zig build bench-chains`, update `main` bookmark, and push.
