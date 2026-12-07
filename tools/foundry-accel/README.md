# Foundry fuzz and invariant accelerator

`guillotine-foundry` runs the `test*`, `testFuzz*`, and `invariant*` functions of
a Foundry project on the Guillotine EVM. It reads the artifacts `forge build`
writes to `out/`, so it needs no Solidity compiler of its own.

```bash
# One command: forge build, build the runner in ReleaseFast, run it.
node scripts/guillotine-foundry.mjs --project <foundry-project> --runs 10000 --threads 8

# Or drive the build system directly.
zig build foundry-accel -Doptimize=ReleaseFast -- --project <foundry-project> --runs 10000
zig build test-foundry-accel
```

The user guide, including the supported cheatcodes and the differences from
`forge test`, is
[docs/src/pages/guides/foundry-and-reth.mdx](../../docs/src/pages/guides/foundry-and-reth.mdx).

## Layout

| File | Responsibility |
| --- | --- |
| `main.zig` | Command line, `foundry.toml` defaults, exit status |
| `artifacts.zig` | `foundry.toml` settings and `out/**/*.json` artifacts |
| `abi.zig` | ABI types, random values, calldata encoding, argument formatting |
| `cheatcodes.zig` | Native cheatcodes behind the EVM's stateful precompile dispatcher |
| `engine.zig` | One EVM and in-memory state per worker and test contract; `Engine(true)` enables the Tier 2 JIT |
| `fuzz.zig` | Unit tests and stateless fuzz tests |
| `invariant.zig` | Target discovery, call sequences, sequence shrinking |
| `shrink.zig` | Argument shrinking |
| `campaign.zig` | Options, per-test tallies, run splitting, seeds |
| `runner.zig` | Worker threads and deterministic merge |
| `report.zig` | Text and JSON reports |
| `tests.zig` | Test root: module tests and end-to-end runs of `fixture/` |
| `fixture/` | Sample Foundry project with its compiled `out/` artifacts |

## Fixture

`fixture/` holds one test contract whose properties hold (`CounterTest`), one
whose properties are false (`BuggyVaultTest`), and one that uses an unsupported
cheatcode (`PrankTest`). The compiled artifacts are checked in so the tests need
neither `forge` nor `solc`. After editing the Solidity sources, regenerate them:

```bash
forge build --root tools/foundry-accel/fixture
```
