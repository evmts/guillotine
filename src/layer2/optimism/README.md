# `src/layer2/optimism`

OP Stack execution rules, fee formulas, deposit handling, and precompile overrides (`BEDROCK` through `JOVIAN`, plus Base's `AZUL`/`BERYL`/`COBALT`/`DENIM` variants on `OpSpecId`), matching `op-revm`.

## Modules

- **`spec.zig`** — `OpSpecId` hardfork enum, ordering helpers, and mapping to underlying Ethereum `Hardfork`.
- **`constants.zig`** — Canonical OP Stack predeploy, fee-vault, and system addresses.
- **`l1_block_info.zig`** — `L1Block` predeploy storage decoding and L1 data fee calculation across Bedrock, Ecotone, Fjord, Isthmus, and Jovian.
- **`fast_lz.zig`** — FastLZ compressed-size estimator for Fjord+ L1 data fees (verified via SMT and LLVM 20 IR proofs).
- **`da_footprint.zig`** — Jovian data-availability footprint gas metering.
- **`eip1559.zig`** — Holocene+ dynamic EIP-1559 elasticity and denominator rules.
- **`deposit.zig`** — Type `0x7e` deposit transaction parsing, minting, and Bedrock/Regolith failure rules.
- **`transaction.zig`** — OP Stack transaction envelope and fee helpers.
- **`precompiles.zig`** — Fork-gated precompile overrides (`P256VERIFY` from Fjord, BN254 pairing cap from Granite, BLS12-381 overrides on Isthmus).
- **`mod.zig`** — Public exports re-exported under `evm.layer2.optimism`.

## Verification

- `zig build test-layer2`
- `zig build test-fuzz -Dtest-filter='layer2'`
