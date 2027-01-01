# Guillotine benchmarks

Guillotine ships **eight complementary benchmark suites** under `bench/`, organized into an explicit **3-tier anti-overfitting hierarchy** ([`bench/HIERARCHY.md`](HIERARCHY.md)):

1. **In-repo ReleaseFast runner (`zig build bench`, this directory)** — native, self-contained micro- and contract-benchmark runner for the public `src/root.zig` EVM.
2. **Component microbenchmarks (`zig build bench-micro`)** — isolates hot internal subsystems (bytecode analysis, storage, dispatch, pools) without full transaction harness overhead.
3. **Cross-EVM apples-to-apples suite (`bench/compare/README.md`) & `evm2` Criterion bridge** — in-process differentially verified comparison against `evm2`, `revm`, `evmone`, `ethrex`, `gevm`, `geth`, and Tier 2 JITs (`node bench/compare/run.mjs`), plus direct `alloy-rs/evm2` v1.0.0 Criterion integration ([`bench/compare/EVM2_CRITERION.md`](compare/EVM2_CRITERION.md)).
4. **Mainnet & Multi-Chain Real-Block Replay + Randomized Sampling (`bench/blocks/README.md`, `bench/blocks/fetch-chain-blocks.mjs`, `bench/blocks/generate-random-blocks.mjs`, `bench/blocks/replay-chain-blocks.mjs`)** — Tier 1 North Star offline replay of pinned Osaka mainnet blocks **plus** fresh randomly sampled live blocks across **Tempo, Robinhood Chain, Arbitrum One, Base, and out-of-sample Ethereum Mainnet** (`--random` / `--sometimes-random`), plus offline PRNG-seeded synthetic random blocks so reruns never overfit.
5. **Multi-chain & L2/SDK suites (`bench/chains/README.md`, `bench/{rust,cli,l2}-suite/`)** — 7-profile comptime sweeps + cross-EVM comparators per chain (`zig build bench-chains`, `zig build bench-chain-polygon`), plus Rust in-process, multi-language CLI, and OP Stack / Base / Arbitrum L2 benchmarks.
6. **All-Hardfork & Future-Fork Synthetic Suite (`bench/diversified/hardforks/`)** — Tier 2 cross-EVM suite covering all 21 Ethereum hardforks (`FRONTIER` → `OSAKA`) plus synthetic future-hardfork transactions (`AMSTERDAM` / Glamsterdam & `BOGOTA` / Hegotá).
7. **Fusion vs. Candidate-Fusion & Serverless/Diagnostic Suites (`bench/diversified/fusions/`, `bench/diversified/diagnostics/`)** — Tier 3 microscopes testing all 21 implemented Guillotine fusions alongside 76 unfused candidate fusions & Solidity/Yul idioms (3.62× ratio) vs all EVMs, plus serverless from-scratch cold initialization (`--mode init`, `--mode cold`, OS process cold-boot) and 30 single-subsystem one-off diagnostics.
8. **Manual-Only Full-Chain Historical Replay in `revm` (`bench/full-chain-revm/`)** — rare ultra-macro Genesis-to-Tip historical replay harness gated behind dual manual confirmation (`CONFIRM_FULL_CHAIN_REPLAY=1` + `--i-know-full-chain-is-expensive`); never executed automatically.

No external `evmts/evm-benchmarks` checkout, runtime compiler, zbench, or RPC is needed for `zig build bench`.
Run all commands from the repository root with Zig 0.17.1:

```sh
zig build test-bench
zig build bench -- --filter opcode/ADD --iterations 1000 --warmup 100
zig build bench -- --json bench/results/latest.json
zig build --build-file bench/build.zig bench -Dbench-hardfork=PRAGUE -- --filter contract/
```

`zig build bench-build` installs `zig-out/bin/guillotine-bench`. The runner defaults to
ReleaseFast (including the EVM and its Zig dependencies) and refuses timing runs in
other optimization modes. `--help` is available in any mode. Runtime errors go to stderr;
stdout is a Markdown table. Routine core warnings are disabled during timing
(`std_options.log_level = .err`).

`--filter` is a case-insensitive substring. Iterations must be 1–1,000,000;
warmup may be 0–1,000,000. Unknown flags, missing values, invalid counts, and
filters matching nothing produce a nonzero exit code.

The suite defaults to **Osaka** (`Hardfork.OSAKA`), including `CLZ` (`0x1E`) and
`P256VERIFY` (`0x100`), with EIP-7825's 16,777,216 transaction gas cap. Large
off-chain contract fixtures (such as `snailtracer`, ~235M gas) require
`-Dbench-hardfork=PRAGUE` (1B off-chain budget) via `bench/build.zig`. The chosen
fork is recorded in JSON; there is no automatic fork substitution.

## Root build integration

The root `build.zig` wires `bench`, `bench-build`, `bench-micro`, `bench-micro-build`, `test-bench`, `bench-compare-build`, `bench-blocks`, `bench-blocks-build`, `bench-jit-audit`, `bench-jit-audit-build`, `bench-evm2-bridge`, `bench-rust-bridge`, `bench-cli-zig`, `bench-l2-bridge`, `bench-l2-arbitrum`, `bench-chains`, `bench-chain-polygon`, `bench-chain-polygon-bridge`, and `bench-jit`. `bench/bench_step.zig` copies the EVM
import graph into ReleaseFast modules without changing modules shared with tests
or bindings and reuses the root build's generated Voltaire crypto archive.

`bench-chains` compiles every chain runner before timing starts, then runs the
chains one at a time. A failing chain stops the chains after it; use
`bench-chain-<slug>` to run one chain on its own.

`--compare` compares tailcall+fusions vs tailcall-no-fusions; the loop-dispatch
row reports `unavailable` because Guillotine's dispatch engine unconditionally
uses register-passing tailcalls.

## Workloads and validation

- Arithmetic: ADD, MUL, DIV, SDIV, MOD, EXP; AND, OR, XOR, SHL, SHR, SAR, CLZ.
- Wide arithmetic: ADDMOD with addends below a 256-bit modulus, with an addend
  above the modulus, and with one-limb operands; EXP of 10^18 and of 3 raised to a
  64-bit and to a 256-bit exponent.
- Calldata: CALLDATALOAD of a whole word and of a word that runs past the end of
  a 68-byte input.
- Memory/crypto: MLOAD, MSTORE, 32-byte MCOPY and KECCAK256.
- Storage: SLOAD and SSTORE, each with cold distinct keys or a warm repeated key.
  An untimed database seed gives each slot value 7. Each EVM invocation starts
  with a fresh access list. Warm cases prime the key within the timed bytecode;
  that priming overhead is included, with 128 measured target operations.
- Control/system: bounded JUMP/JUMPI loop, CALL and STATICCALL to a deployed
  child returning 42. Every nested call's success contributes to the checked sum.
- Existing repository fixtures: Snailtracer, ERC20 mint, ERC20 transfer, and
  ten-thousand-hashes. These files contain **initcode**. The runner executes
  CREATE during setup, verifies deployed code exists, and loads `calldata.txt`
  for the benchmark entry point. Constructor storage is preserved. Untimed constructors always run with fusion
  disabled, so all measured modes start from the same setup. This also avoids
  the baseline core's fused-constructor failure without retrying or changing
  fixture bytecode.
- Local EVM workloads generated in `workloads.zig`: 16-element BubbleSort with
  conditional swaps and an all-element checksum; Fibonacci(32); Factorial(20);
  256 dependent Keccak hashes; 64 constant-product AMM quotes including the
  0.3% swap fee. These cover workloads absent from the repository fixtures;
  the AMM case measures quote arithmetic, not a mainnet Uniswap replay.
- Precompiles: a nonzero ECRECOVER signature, SHA256 over 1 KiB, 256-bit MODEXP,
  non-infinity BN254 add/mul/pairing, BLS12-381 map-to-G1, and a valid generated
  deterministic P256 verification vector. BLS map-to-curve avoids infinity
  shortcuts. Signature generation and all input preparation happen before timing.

All cases default to Osaka (override with `-Dbench-hardfork=PRAGUE`), enabled gas accounting, disabled tracing, an EIP-7825 compliant 16,777,216 gas
budget on Osaka+ (1B for an explicit historical Prague build), and a 300M
instruction SafetyCounter. CLZ and P256 are capability
checked; absent implementations are explicitly unavailable. No stub substitutes
for an absent instruction, precompile, fixture, or dispatch implementation.

Setup/deployment, an initial successful validation call, and warmups precede
measurement. Each sample times `simulate()`: the ephemeral state overlay,
dispatch analysis/construction, execution, and owned result copying are included. Result
cleanup and validation are excluded. All samples start from identical state.
Every sample must succeed and match preflight gas/output; generated workloads
also check known results. Curve outputs must have the correct size and cannot
silently return infinity or empty bytes. A failed case records its stage,
sample index when applicable, remaining gas and output length when validation
fails, and exits nonzero after publishing the report. No failed/unavailable
case receives synthetic timing values.

## Results

JSON defaults to `bench/results/latest.json`; `--json` overrides it. Files are
replaced atomically after the full run. Schema version 1 contains compiler,
CPU/architecture/OS, optimization, fork, gas/tracing/safety settings, sample and
warmup counts, and per-case dispatch/fusion flags and status.

`statistics.median_ns`, `mean_ns`, and nearest-rank `p95_ns` describe one full
EVM call. `operations_per_call` is 128 for opcode batches and 1 for contract or
precompile invocations. `ns_per_op = median_ns / operations_per_call`;
`ops_per_sec = operations_per_call * 1e9 / mean_ns`;
`mgas_per_sec = gas_used * 1e3 / mean_ns`. Gas is `gas_limit - CallResult.gas_left`, including the intrinsic gas charged
by the public EVM API and its applied refunds. Median averages the two central
observations for even sample counts. Samples use a monotonic clock.

Warmup affects allocator/dispatch/CPU caches, not EIP-2929 storage warmth across
transactions. Small microbenchmarks include invocation and scaffolding costs;
compare the same workload/configuration on the same machine. CPU scheduling,
thermal state, and native dependency optimization also affect measurements.

## Standalone native dependencies

The root `zig build` automatically compiles `lib/voltaire`'s Rust crypto archive
into the Zig build cache; the standalone `bench/build.zig` entry point also uses
`bench/native/Cargo.toml` + lockfile when invoked directly. Cargo, a native C
toolchain, and the vendored submodules are needed at build time. Cross compilation
is explicitly rejected by the standalone benchmark entry point.

## Upstream `alloy-rs/evm2` Criterion Harness Integration

- Build the C-ABI bridge (`zig-out/lib/libguillotine_evm2bench.{so,dylib}`): `zig build bench-evm2-bridge -Dcpu=native`
- Run Guillotine inside [`evmts/evm2`](https://github.com/evmts/evm2) (`alloy-rs/evm2`'s own Criterion suite, including nightly `--cfg tco`, LLVM 23.1.7 JIT, 10-block mainnet replay, and Peak RSS): `./bench/run-evm2-criterion.sh`
- Verified results: [bench/compare/EVM2_CRITERION.md](compare/EVM2_CRITERION.md)
