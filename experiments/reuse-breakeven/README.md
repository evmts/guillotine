# When does compiling a contract pay for itself?

For 100 pinned public contracts, this experiment measures how many calls of one
contract Guillotine must run before compiling it to native code beats interpreting it.

## Protocol

Written on 2026-12-25, before the first timed session.

| Choice | Value |
| --- | --- |
| Source | `evmts/guillotine` main at `b3ceefa75f953820689e2cd2aa8bbbe917d2c387`, engine sources unmodified, ReleaseFast |
| Engine `interp` | Fused interpreter, `enable_jit = false` |
| Engine `jit` | Tier 2 x86-64 native code compiled on the first call, `TierPolicy.eager` |
| Reuse counts | 1, 2, 4, ... 1,024 |
| Sample | New `Evm`, one call of an unrelated 24 KB contract, then the timed block of N calls through `Evm.simulate` |
| Paid inside the block | First-call analysis (`interp`) or compilation (`jit`), callees included |
| Session | One process pinned to one CPU, own seed, contracts and counts reshuffled every round, engines back to back in random order; 11 rounds up to N = 32, 5 rounds above |
| Cell value | Median of the rounds. Across sessions: median of the five |

**Why the unrelated first call?** A new `Evm` maps its compile scratch and caches once. A node pays
that once per process, not per contract, so charging it to every contract would overstate the cost
of compiling. A sixth, unprimed session shows how much this choice matters. It does not enter the verdict.

**Decision rules**

- *Flip*: at some N the interpreter's time is at least 15% lower (`jit >= 1.15 x interp`), and at a larger N
  the reverse holds. It must hold in each of the five sessions, not only in their median.
- *Rerun noise*: the coefficient of variation of a cell across the five sessions, median over all
  2,200 cells. Above 5%: kill. The 90th percentile, RMS and maximum are reported beside it.
- *Output check*: both engines must match revm's return data, and every timed call must repeat the
  interpreter's status, gas and output. (Gas against revm was added after run 1; all 100 matched.) A `jit` run that interprets any deployed code also fails. More than 10
  failed contracts: kill. Failed contracts never count as flips.
- *Go*: at least 20 flips. Fewer: no-go.

**Corpus** (`scripts/corpus.py`; sources, versions and hashes in `corpus.manifest.json`)

1. Guillotine's own `bench/compare` workloads for Osaka that call contract code and take at most 1 ms
   per interpreted call, with their recorded state and calldata.
2. Published npm build artifacts from 12 pinned packages, taken one package at a time in rotation, deduplicated
   without compiler metadata. Storage is empty and constructors have not run. Each contract gets one call: of the
   ABI functions that succeed with fixed arguments, the one with the median gas.

The selection reads gas, success and interpreter time only. No `jit` time is looked at.

## Result: kill

Rerun noise exceeded the 5% limit in the measured run and again in one replicate with new seeds.
Separately from the noise, too few contracts flip.

| | Run 1 | Run 2 (replicate) | Limit |
| --- | ---: | ---: | ---: |
| Rerun noise, median cell | **14.1%** | **7.6%** | 5% |
| Rerun noise, 90th percentile | 20.0% | 15.2% | |
| Contracts failing the output check | 0 | 0 | 10 |
| Flips holding in all five sessions | 8 | 9 | 20 |
| Flips by the five-session median | 11 | 12 | |
| Compiled code ahead at 1,024 calls, by any margin | 18 | 18 | |

**The noise comes from the host.** This shared 4-vCPU VM slowed both engines by up to 1.7x for
stretches within a session. A quieter machine could pass the noise rule, so that rule alone does not settle
the question. The flip count nearly does: a flip needs compiled code to be ahead by 1,024 calls, and
only 18 contracts got there at all. Taking the fastest round of each cell instead of the median (chosen after seeing the data)
brings noise down to 4.0% and 3.2%, and still gives only 10 flips in all sessions, with 18 and 19 contracts ahead at 1,024.

**What the pilot shows on this corpus**

- Compilation never pays within 1,024 calls for 82 of 100 contracts. At one call the interpreter won on all 100.
- Compiling adds a median of about 0.3 ms to the first call, roughly 90 ns per bytecode byte. The four contracts below cost 3.6 to 11 ms.
- Tiny hot loops pay back in 1 to 4 calls. Four large mainnet contracts flip in every session of both runs:

| Contract | Break-even calls, run 1 / run 2 |
| --- | ---: |
| ERC-4337 EntryPoint v0.7 | 138 / 119 |
| 1inch AggregationRouter v6 | 165 / 172 |
| Uniswap UniversalRouter | 175 / 168 |
| Balancer V2 Vault | 199 / 198 |

- For those four, break-even came after about 15 to 54 million gas of calls. The default admission budget
  (`gas_min` 500,000 + 512 per byte) is 9 to 13 million for them, so it may compile too early. This is a lead, not a
  finding: the measured gas includes callees and the 21,000 base cost, and the budget counts neither.

`results/contracts.csv` has every contract; `results/summary.json` has both runs' verdicts and noise.

## Limits

- **Corpus mix drives the count.** 32 contracts come from the project's workloads and 68 from npm. Of the 18 that
  pay back, 16 are project workloads. The npm calls are median-gas functions on empty storage, mostly short getters
  that leave little to speed up. Heavier calls on live state would flip more often.
- One repeated call per contract. Real traffic mixes functions, which spreads the same compile cost over more work.
- x86-64 only, on one shared VM. AArch64, bare metal and the LLVM tier were not measured.
- `jit` compiles on the calling thread. Background compilation changes the trade-off.
- Skipping the unrelated first call (one session) gave 11 flips and 15 contracts paid back, so that choice does not decide the result.
- Return data and gas are compared with revm. Logs and storage are not.

To retry, use a dedicated pinned core and require under 5% noise on a dry run first.

## Reproduce

```console
$ npm install --ignore-scripts
$ sh scripts/build.sh work
$ node flow/run.ts --runner work/out/bin/guillotine-compare-fast \
    --revm work/src/bench/compare/runners/rust-revm/target/release/compare-revm \
    --corpus work/corpus.json --work work/run-1
$ npm test
```

The build needs Node 22.19+, Python 3, cargo, a C compiler and Zig 0.17.1 (`pip download ziglang==0.17.1`
carries it). A run takes about 4 minutes. The flow (`flow/flow.ts`) runs on Smithers' in-memory engine: output
check, five sessions strictly one after another, then the verdict. No step calls a model.
