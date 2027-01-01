# PORT-4349: compile a contract in the page

Status: standalone experiment, written by Claude Code. Nothing in the engine, the runner or the benchmark harness imports it.

## The unmet job

`bench/compare/runners/tinygo` shows that compiling a contract ahead of time beats interpreting it. Its reader has to
be a maintainer with a native machine: each new contract needs Go, a TinyGo toolchain and a rebuild, and the runner is
not one of the engines `bench/compare/run.mjs` lists. The people without any compiled path are those in a browser. The docs send
them to `@tevm/guillotine-mini`, a complete interpreter. Fuzzing, simulating or replaying their own contract in a tab
runs at interpreter speed.

The question here: can a page compile unseen bytecode to fast, gas-exact code by itself, with nothing installed?

## What is compared

| | Design | New contract in a browser needs |
|---|---|---|
| Today | `@tevm/guillotine-mini` 0.2.1, an interpreter in Wasm | nothing |
| Best improvement on the TinyGo stack | the runner, unmodified, built with `-target=wasip1`: interpreter and ahead-of-time code | a TinyGo rebuild and a new download |
| Different approach | `evm2wasm.mjs`: one JavaScript file emits Wasm for the contract and the browser optimizes it | nothing |

The original's native TinyGo and Go binaries run beside them as the reference.

`evm2wasm.mjs` covers what the runner covers: one zero-value Osaka frame up to 2^24 gas, without accounts, storage,
logs, creation, nested calls or precompiles. Keccak-256 comes from the caller, here the `hash-wasm` library.

## Results

Measured on 25 December 2026 on a shared 4-core Intel Xeon at 2.30 GHz: Node 22.24.0, Bun 1.4.5 and headless Chrome 159,
five rounds with interleaved engines, one of them in reverse order. Median microseconds per call, with the
contract already loaded and warm. "TinyGo Wasm" and "native" are the original runner's ahead-of-time code.

| Contract | evm2wasm, Chrome | guillotine-mini, Chrome | TinyGo Wasm, Chrome | evm2wasm, Node | guillotine-mini, Node | TinyGo interpreter, native | TinyGo, native | Go, native | evm2wasm vs guillotine-mini, Chrome |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| bswap64 | 0.07 | 7.45 | 1.74 | 0.09 | 7.44 | 1.37 | 0.52 | 0.96 | 100.4x |
| bswap64_opt | 0.07 | 6.74 | 1.47 | 0.08 | 7.05 | 1.22 | 0.34 | 0.82 | 97.1x |
| factorial | 7.78 | 103.0 | 25.6 | 8.23 | 111.6 | 97.3 | 10.1 | 14.6 | 13.2x |
| fibonacci | 3.51 | 85.8 | 6.43 | 3.89 | 94.9 | 93.7 | 3.56 | 13.5 | 24.4x |
| loop_arithmetic | 66.2 | 367.5 | 98.1 | 65.2 | 387.6 | 265.2 | 62.2 | 90.0 | 5.5x |
| loop_keccak_unique | 1,190.0 | 1,040.0 | 1,135.8 | 1,306.4 | 1,020.2 | 1,315.1 | 1,121.0 | 1,043.8 | 0.9x |
| loop_memory | 12.3 | 325.0 | 57.3 | 22.7 | 350.5 | 247.3 | 47.7 | 69.8 | 26.4x |
| loop_transient_storage | 12.7 | 365.0 | 21.6 | 12.8 | 445.5 | 212.4 | 14.6 | 49.0 | 28.8x |
| checkedquote | 26.6 | 190.0 | 69.0 | 27.7 | 212.4 | 226.7 | 32.4 | 48.6 | 7.1x |
| merkle | 16.3 | 32.7 | 21.2 | 17.9 | 33.2 | 25.3 | 13.4 | 21.9 | 2.0x |
| pointers | 1.69 | 26.6 | 11.1 | 1.80 | 28.2 | 25.6 | 3.67 | 6.22 | 15.7x |
| quote | 7.50 | 41.0 | 21.4 | 7.55 | 45.2 | 31.2 | 9.38 | 7.85 | 5.5x |
| recursion | 5.00 | 71.4 | 18.4 | 5.05 | 82.1 | 96.4 | 5.91 | 12.4 | 14.3x |
| sort | 21.2 | 392.5 | 205.0 | 23.7 | 447.9 | 500.9 | 98.9 | 170.1 | 18.5x |
| bitwise (rust-suite) | 9.61 | 380.0 | 74.3 | 12.3 | 415.6 | 489.6 | 46.6 | 99.1 | 39.6x |
| fibonacci (rust-suite) | 1.02 | 43.2 | 9.95 | 1.30 | 49.3 | 55.6 | 3.73 | 8.63 | 42.4x |
| memory (rust-suite) | 18.3 | 245.0 | 107.8 | 19.4 | 288.6 | 253.5 | 56.5 | 116.6 | 13.4x |
| modulararithmetic (rust-suite) | 9.15 | 33.3 | 16.8 | 9.58 | 36.7 | 37.3 | 7.93 | 8.86 | 3.6x |
| shifts (rust-suite) | 1.32 | 65.0 | 9.42 | 1.33 | 69.6 | 68.8 | 8.59 | 20.6 | 49.4x |
| signedarithmetic (rust-suite) | 27.2 | 277.5 | 62.1 | 29.9 | 308.9 | 313.1 | 39.7 | 73.5 | 10.2x |

| Geometric mean speedup of evm2wasm over | Chrome | Node | Bun |
|---|---:|---:|---:|
| `guillotine-mini`, all 20 contracts | 14.4x | 14.1x | 14.9x |
| `guillotine-mini`, without the two `bswap64` contracts | 11.7x | 11.5x | 12.2x |
| the runner's ahead-of-time code in Wasm | 4.0x | 3.4x | 3.4x |
| the runner's native TinyGo code | 2.0x | 1.8x | 1.9x |

- The `bswap64` contracts are so short that the interpreter's fixed cost per call dominates, so the second row is the fairer one.
- It loses to `guillotine-mini` on `loop_keccak_unique` in every engine (0.87x in Chrome), and gains only 2.0x on `merkle`.
- It loses to native TinyGo on 4 of 20 contracts in Chrome and Bun and 5 in Node. It is not an argument against native code.
- Rounds in Node and native repeat within about 6% on the median contract. Chrome varies by 25% for evm2wasm and 75% for `guillotine-mini`;
  the all-contract Chrome mean ranged from 14.1x to 16.2x by round.

**First call.** In 100 fresh Node processes, unseen bytecode to first result took a median 11.8 ms (p95 16.0 ms), against
7.0 ms (p95 13.3 ms) to load `guillotine-mini` and make one call. A single call is better interpreted. Compiling pays for
itself after an estimated 23 to 470 calls on most contracts, about 800 on `merkle`, 1,500 on `bswap64`, and never on `loop_keccak_unique`.

**A new contract.** The TinyGo route took 19.7 s to rebuild for one contract with a warm cache, and its 1.3 GB toolchain does not run in a page.
The result is 652 KB gzipped. `evm2wasm.mjs` is 18 KB gzipped, and `guillotine-mini` 178 KB.

**Large and hostile contracts.** The canonical workloads hold 77 contract codes of about 2,000 bytes or more, 31 of them data only.
With out-of-scope opcodes stubbed in a scratch copy, emitting one took at most 134 ms. Of the 46 real contracts, 26 got
structured control flow and 20 fell back to the slower dispatcher. Maximum-size hostile inputs took at most 164 ms to emit.
One case is bad: in Node, a module with 6,000 dynamic jumps left V8 busy, and the *next*
compile stalled for 3.2 s. That needs a worker and a size limit before any use.

## Correctness

Every timing must match every other engine in status, gas and output, or `bench/run.mjs` fails.

- `test/evm2wasm.test.mjs`: 1,000 seeded programs against `reference.mjs`, an independent BigInt interpreter, in both
  code paths and twice per instance; every gas limit from zero to completion; the runner's own unit vectors; hostile
  contracts of maximum size; six Solidity contracts with the gas the original runner reports.
- Ten negative controls: each breaks one property of the compiler and must produce a wrong answer that the checks see.
- `test/geth.mjs`: the same generators against go-ethereum 1.17.10.

The fuzzers missed one miscompile that the fixtures found: `bswap64_opt` returned a wrong word with the right gas,
because a block entered at stack heights 0 and 1 shared one node. The `spaghetti` generator now finds that bug, and it is
one of the negative controls.

## Decision

**EXPERIMENT.** Keep the TinyGo runner as it is, and do not ship this prototype. It earns one bounded follow-up, a compiled
tier beside `guillotine-mini`, because it changes what a tab can do and not only how fast the runner is.

Next step: route `SLOAD`, `SSTORE`, `LOG*`, `*CALL`, `CREATE*` and account opcodes to `guillotine-mini`'s state, and
compile a contract in a worker once it has been called often enough.

SWITCH, meaning ship that tier, only if all of these hold in headless Chrome over the 45 canonical workloads:

1. Status, gas, output, logs and state changes equal `guillotine-mini` on every workload.
2. Geometric mean speedup over `guillotine-mini` is at least 5x on workloads with code at the target, and none is slower than 0.95x.
3. No contract up to 24,576 bytes, hostile ones included, blocks the page for more than 50 ms.
4. Gzipped download grows by less than 40 KB.

STAY if condition 1 fails, or if the speedup is below 3x once host calls are included. Between the two, publish the
numbers and stop.

## Run it

```sh
cd experiments/PORT-4349
npm install --ignore-scripts
npm test

# Demo: open http://127.0.0.1:8000/demo.html
python3 -m http.server 8000 --bind 127.0.0.1

# go-ethereum differential test, with the dependency versions the repository already pins
mkdir -p /tmp/geth-oracle && cp test/geth_oracle.go ../../bench/compare/runners/go-evms/go.{mod,sum} /tmp/geth-oracle
(cd /tmp/geth-oracle && go build -o geth-oracle geth_oracle.go)
node test/geth.mjs /tmp/geth-oracle/geth-oracle 1 1000

# The original runner for the same contracts, with Go 1.26.0 and TinyGo 0.45.0. DIR is a copy of bench/compare/runners/tinygo.
cd DIR
go run -tags generator vm.go generate.go CODE_HEX... > contracts.go.tmp && mv contracts.go.tmp contracts.go
FLAGS="-tags=purego -opt=2 -scheduler=none"
tinygo build $FLAGS -o tinygo-native . && go build -o go-native . && tinygo build $FLAGS -target=wasip1 -o tinygo.wasm .

# Back in this directory: timings, then time to first result
node bench/run.mjs --native DIR --modules . --chrome "$(command -v google-chrome)" --rounds 4 FIXTURE.json...
node bench/cold.mjs . 5 FIXTURE.json...
```

`run.mjs` also needs `bun`. Fixtures are the files in `fixtures/`, `bench/compare/workloads/` and
`bench/rust-suite/fixtures/`. `fixtures/build.mjs` regenerates the Solidity ones with solc 0.9.0.

## Limits

- Only 11 of the 45 canonical workloads run to completion here. Seven are bare precompile calls and 27 need storage, logs, calls or
  account data. Speed with host calls is unmeasured.
- Hash-heavy code loses. Each `KECCAK256` crosses from Wasm to JavaScript to a library in another Wasm module; how much the crossing
  costs and how much the library was not separated.
- `guillotine-mini` does more per call than this prototype (host interface, access lists, logs), so part of the gap is scope.
- The code needs Wasm SIMD, bulk memory and multi-value. Node 22, Bun 1.4 and Chrome 159 were tested. Safari and Firefox were not.
- A page whose content security policy forbids `wasm-unsafe-eval` cannot use it.
- One instance reserves 4 to 23 MB of address space for EVM memory and the transient table.
