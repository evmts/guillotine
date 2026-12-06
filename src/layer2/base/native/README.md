# `src/layer2/base/native`

Base stateful native precompiles (`Beryl`, `Cobalt`, and `Denim`), dispatched through `Evm.setStatefulPrecompileDispatcher` with bounded disjoint output/scratch buffers (`Context`) and EIP-2929 address warming (`warmAddresses`).

## Native Precompiles

- **Beryl+:**
  - `activation.zig` — `ActivationRegistry` (`0x8453..01`)
  - `policy.zig` — `PolicyRegistry` V1 (`0x8453..02`)
  - `b20_factory.zig`, `b20_core.zig`, `b20_token.zig` — `B20Factory` (`0xB20F00..00`) and `B20` Asset & Stablecoin tokens (`0xB2..`)
- **Cobalt+:**
  - `tx_context.zig` — `NonceManager` (`0x8130..aa01`) and `TxContext` (`0x8130..aa02`)
  - `PolicyRegistry` V2 (composite policies) and `B20` V2 (seize & UI multiplier)
- **Denim+:**
  - `PolicyRegistry` V3 (inverted IDs) and `B20` V3 (receiver & executor rules)
- **Shared infrastructure:**
  - `mod.zig` — Router (`lookup`, `execute`, `warmAddresses`, `DELEGATECALL`/`CALLCODE` rejection)
  - `context.zig` — `Context` with `inline_out: [256]u8`, growable `dyn_out`, and disjoint `scratch` (memory-safe, zero upfront 64 KiB DoS)
  - `abi.zig` — Strict ABI encoder/decoder
  - `storage.zig` — Typed storage slot helpers backed by `StatefulHost`

## Verification

- `zig build test-layer2`
- `zig build test-fuzz -Dtest-filter='Base native'` (`test/fuzz/base_native_fuzz.zig`)
- Formal proofs in `verify/lean/GuillotineVerify/MemoryAudit.lean` and `verify/smt/proofs/{b20_*,base_native_*}`
