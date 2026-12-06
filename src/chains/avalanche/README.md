# Avalanche C-Chain execution

The adapter targets Avalanche C-Chain mainnet (`43114`) and Fuji (`43113`) from genesis through Granite (`ApricotPhase1`..`ApricotPhasePost6`, `Banff`, `Cortina`, `Durango`, `Etna`, `Fortuna`, `Granite`). Both networks use `AVAX` as the native gas token, burn execution base fees to `0x0100000000000000000000000000000000000000`, disable EVM gas refunds from `ApricotPhase1` onward, raise the nominal block gas limit from `8,000,000` to `15,000,000` at `Cortina`, and tighten target block time from `2,000 ms` to `1,000 ms` at `Granite`.

## Module layout

- `mod.zig`: `chainSpec(network, fork)`, `MAINNET_SPEC`, `FUJI_SPEC`, `BLACKHOLE`, and Granite `P256VERIFY` precompile wiring (`6,900` gas).
- `hardforks.zig`: Mainnet (`43114`) and Fuji (`43113`) Coreth / AvalancheGo upgrade timestamps and `forkAt(timestamp)`.
- `acp176.zig`: ACP-176 dynamic fee capacity and gas-price adjustment state transitions.
- `precompiles.zig`: Avalanche Warp Messaging and C-Chain stateful precompile adapters.
- `host.zig`: Real-EVM Avalanche execution host across Guillotine `EvmProfile`s.

## Verification

```bash
zig build test-chains -Dtest-filter='Avalanche'
zig build test-fuzz -Dtest-filter='Avalanche'
```
