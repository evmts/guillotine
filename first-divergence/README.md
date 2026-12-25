# first-divergence

Runs one Ethereum state-test case on several EVM implementations and reports the first step at which
they disagree. The fixture's expected post-state, not a majority vote, says which side is right.

    node first-divergence.mjs --fixture <state-test.json> --fork Cancun --engines <config.json> [--case ID] [--json]

Exit codes: `0` traces agree, `1` disagreement, `2` usage error or fewer than two traces.
`npm test` runs offline with no engines installed (Node 22+).

## Result

Official fixture: `static/state_tests/stExtCodeHash/dynamicAccountOverwriteEmpty_Paris.json`, EEST v5.4.0
(`scripts/fetch-fixture.sh` downloads and checks it). Cancun and Prague give the same result:

| Engine | Interpreter | Steps | Outcome | Fixture storage |
| --- | --- | --- | --- | --- |
| `@tevm/guillotine` 0.1.1 | guillotine | 42 | fails | matches |
| guillotine-mini main `cf9f2960` | guillotine-mini | 42 | fails | matches |
| `@evmts/zevm` 0.2.0 | guillotine-mini | 42 | fails | matches |
| tevm main `68ee3387` engine wrapper, over zevm 0.2.0 | guillotine-mini | 42 | fails | matches |
| `tevm` 1.0.0-next.149 (npm `latest`) | EthereumJS | 84 | succeeds | **differs** |

All five agree up to step 35, `CREATE2` at pc 137. At step 36 tevm 1.x is executing the new contract's
init code; the others have rejected the creation. The target address has nonce 0 and no code but does
have storage, so EIP-7610 requires the creation to fail.

Only three interpreters are independent. zevm traces with guillotine-mini, and tevm main replaced
EthereumJS with zevm, so those rows confirm integration and are not extra votes.

`repro/tevm-public-api.mjs` repeats the check without the adapters, by mining a transaction through tevm's
public client. As published: status `success`, 241,623 gas, 7 slots written. The fixture expects no slots.
EthereumJS detects this collision through `account.storageRoot`, which tevm 1.x does not derive from
stored slots. Passing the correct root to `tevmSetAccount` gives `reverted`, 400,000 gas and no slots.

    export STORAGE_ROOTS='{"0xc5691dc90d9fd2a2e9a5fa5bd28bf77ffd60aa78":"0xf38f9f63c760d088d7dd04f743619b6291f63beebd8bdf530628f90e9cfa52d7"}'
    TEVM_DIR=<engines> node repro/tevm-public-api.mjs <fixture.json> Cancun

`fixtures/create2-nonempty-storage.json` is an authored 13-byte reduction, not an official fixture. It
disagrees at step 5, right after `CREATE2`. `*.traces.json` holds the recorded traces the tests replay.

## Builds that were not compared

| Build | Reason |
| --- | --- |
| zevm main `c65784dd` | Needs the `libwally-core` and `secp256k1` submodules, which were out of bounds for this pilot. Published 0.2.0 was used; main is 0.3.0. |
| tevm main over its pinned zevm | Depends on building zevm. The wrapper was run over published zevm. |
| guillotine main `b3ceefa7` on this fixture | The CLI builds, but it installs one contract and this case needs storage on a second account. |

guillotine main did run on simpler cases, listed below.

## False-positive check

Sampled EEST v5.4.0 cases, at most 8 per file, bounded gas, plain calls only:

| Engines | Cases | Disagreements |
| --- | --- | --- |
| guillotine 0.1.1, guillotine-mini, zevm, tevm 1.x | 668 | 1 (the fixture above) |
| the same plus guillotine main | 202 | 0 |

In 609 of the 668 cases all four engines produced a trace and agreed. In 58, one engine refused or failed and
the others agreed. guillotine main's CLI could represent 161 of its
202 cases. The two rows overlap. This is a sample, not a conformance result.

## Reading a report

- `note tracer reporting only`: some tracers omit the instruction that ends a frame, and guillotine omits a
  whole basic block that it refuses to enter. The comparator skips such steps only if position, gas and
  stack then match in every trace, and always prints a note.
- `unsupported-case`: the engine's interface cannot represent the case. Examples: guillotine's SDK traces
  only Osaka rules; its CLI fixes the block, coinbase, contract balance and nonce.
- `unsupported-build`, `error`: no trace. These never count as agreement.

Not modelled: contract-creation, access-list, blob and set-code transactions, rejected transactions, state
roots and logs. Gas is compared at every step, but refunds and final fees are not.

## Setup used

    npm install --ignore-scripts tevm@1.0.0-next.149 @evmts/zevm@0.2.0 @evmts/zevm-linux-x64-gnu@0.2.0 \
      @tevm/guillotine@0.1.1 @tevm/guillotine-mini@0.2.1

`npm` failed to resolve these together here; `pnpm add` worked, one directory per engine. The guillotine SDK
needs Bun on Linux. Copy `engines.example.json`, set the variables it names, and delete rows you do not have.

- `GUILLOTINE_MINI_WASM`: `zig build wasm` with Zig 0.17.1. The run used the module before `wasm-opt`.
- `GUILLOTINE_BIN`: the `guillotine` executable from `zig build -Doptimize=ReleaseSafe`. It needs about 9 GB
  of memory. Offline, its Solidity wrapper needs `SVM_RELEASES_LIST_JSON`; the EVM does not use it.
- `TEVM_MAIN_ENGINE`: tevm main's `packages/node/src/createZevmEngine.js`, bundled with `bun build`.
