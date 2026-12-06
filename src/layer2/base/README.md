# `src/layer2/base`

Base Mainnet (`8453`) and Base Sepolia (`84532`) hardfork schedules, fee settlement, predeploys, irregular fork transitions, and Base mainnet tip stateful native precompiles (`BEDROCK` through `DENIM`).

## Modules

- **`hardforks.zig`** — `MAINNET` (`8453`) and `SEPOLIA` (`84532`) timestamp activation schedules (`Bedrock` through `Azul`, `Beryl`, `Cobalt`, `Denim`), `specAt()`, `timestampFollows()` (allowing equal-second timestamps on 200 ms Denim blocks), and fail-closed `error.UnmodeledBaseUpgrade` for unmodeled future upgrades (`Everest`).
- **`config.zig`** — `BaseConfig` presets and chain metadata.
- **`fees.zig`** — Base L1, base, operator, and coinbase fee vault settlement with exact wei conservation.
- **`precompiles.zig`** — Base precompile tables across OP Stack and Azul (Osaka) upgrades.
- **`predeploys.zig`** — Full 25-contract Base predeploy registry.
- **`transitions.zig`** — Irregular fork transitions: Canyon CREATE2 deployer and Denim 200 ms `BaseTimeSchedule` (`base_time.hex`).
- **`native/`** — Stateful native precompiles introduced in Beryl, Cobalt, and Denim (`ActivationRegistry`, `PolicyRegistry` V1–V3, `B20Factory`, `B20Token` V1–V3, `TxContext`, `NonceManager`; see [native/README.md](./native/README.md)).
- **`mod.zig`** — Public exports re-exported under `evm.layer2.base`.

## Verification

- `zig build test-layer2`
- `zig build test-fuzz -Dtest-filter='Base'`
