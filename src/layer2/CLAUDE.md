# CLAUDE.md - Layer2 module

L2 fee or rule errors cause fund loss or chain divergence. Every formula must match the
L2 client exactly: op-revm for OP Stack, base/base for Base.

## Layout

```
src/layer2/
├── layer2_config.zig   Layer2Config = none | optimism: OptimismConfig | base: BaseConfig
├── mod.zig             public exports (the `evm` module exports it as `layer2`)
├── executor.zig        transaction boundary: deposits, fees, nonce, host contract
├── evm_host.zig        host backed by the real EVM; own test artifact, imports `evm` only
├── test_root.zig       test aggregator
├── optimism/           OP Stack rules (see optimism/CLAUDE.md)
└── base/
    ├── config.zig      BaseChain (8453, 84532), BaseConfig, SystemContracts
    ├── hardforks.zig   Base Mainnet / Sepolia activation timestamps (Bedrock..Azul), specAt
    ├── fees.zig        upfront cost and fee-vault settlement
    ├── precompiles.zig P256VERIFY (3450/6900) / BN254 / BLS12-381 limits by chain + timestamp
    ├── predeploys.zig  all 25 canonical Base predeploys + system/upgrade addresses
    └── transitions.zig Canyon CREATE2 deployer transition + Denim 200 ms BaseTimeSchedule
```

## Zero-cost selection

`Layer2Config` is comptime. Branch with `if (comptime cfg.isOpStack())` so `.none` builds
contain no L2 code. `opSpec()` returns the `OpSpecId` for `.optimism` and `.base`.

## Base

- Chain IDs: mainnet 8453, Sepolia 84532.
- Timestamps come from base/base `crates/common/chains/src/config.rs`, cross-checked with
  the last superchain-registry revision that listed Base (720185c3).
- Regolith activates at genesis, so Base never runs Bedrock rules.
- Azul (Ethereum Osaka: EIP-7825 user-tx gas cap, EIP-7951 P256VERIFY at 6900 gas,
  EIP-7883 ModExp, EIP-7939 CLZ), Beryl (ActivationRegistry, PolicyRegistry V1, B-20
  factory & V1 tokens), Cobalt (PolicyRegistry V2 composite, B-20 V2 seize & UI
  multiplier, TxContext & NonceManager), and Denim (200 ms BaseTime predeploy,
  PolicyRegistry V3 inverted IDs, B-20 V3 rules) are modeled. Future unmodeled Base
  upgrades (`Everest`, EIP-8130) return `error.UnmodeledBaseUpgrade` when scheduled.

## Wiring status

- `src/root.zig` exports `layer2`; `zig build test-layer2` runs `layer2-tests`
  (test_root.zig) and `layer2-evm-host-tests` (evm_host.zig).
- `evm_host.zig` must not be imported from mod.zig or test_root.zig: the `evm` module
  owns those files, and a file may belong to one module only.
- `evm_host.Host` runs Bedrock through Azul. `src/evm.zig` consults
  `EvmConfig.precompile_overrides` in every frame, nested calls included.
- `Host.runFrame` drives `Evm.inner_call` on the frame stack, not `Evm.call`: `call`
  has no access list or authorization list input and resets its refund counter, so the
  host applies intrinsic gas (EIP-2930 lists, EIP-7702 tuples), EIP-7825 gas caps
  (exempting deposits on Azul), the warm set, the authorization list (outside the call's
  snapshot, so a revert keeps it), refunds and the EIP-7623 floor itself.

## Testing

`zig build test-layer2` from the repository root. New tests in evm_host.zig must use the
host through `executor.execute`/`executeBase`, not the EVM directly.
