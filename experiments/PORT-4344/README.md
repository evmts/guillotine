# evmscope: where do two EVMs first disagree?

An experiment beside `bench/compare/runners/go-evms`. Nothing in the benchmark uses it.

The go-evms binaries report a time, `gas_used` and the output, and `run.mjs` accepts an
engine when gas and output match. If they do not match, the developer learns that
something in up to 134 million instructions went wrong. If wrong storage, balances or
logs leave gas and output alone, nobody learns anything.

evmscope runs geth and gevm at the same time in one process, compares every instruction
(contract, depth, pc, opcode, gas, stack height, operands), and stops at the first
difference. If there is none it compares status, gas, output, logs, balances, nonces,
code and storage, then runs both engines again without tracing, since that is the loop
the benchmark times. Memory use does not grow with the length of the execution.

## Use

Needs Go 1.25.5 or later. `CGO_ENABLED=0` is required: both engines embed the same C
secp256k1 library and cannot be linked together with it.

```sh
./demo.sh                                                   # build and four examples
CGO_ENABLED=0 go build -o /tmp/evmscope .
/tmp/evmscope verify ../../bench/compare/workloads          # all 45 workloads
/tmp/evmscope check -trace - workload.json < trace.jsonl    # any engine's EIP-3155 trace against geth
CGO_ENABLED=0 go test ./...
```

Exit status is 0 for agreement, 1 for disagreement, 2 for an error. `-json` prints one
report per line.

## What it shows today

`fixtures/blockhash_to_storage.json` passes the unmodified `run.mjs` with "100%
differential verification passed", yet the two go-evms binaries leave different storage:
the geth runner answers `BLOCKHASH(n)` with `keccak256("n")`, the gevm runner with 0.
They also disagree on `BLOBBASEFEE` (1 and 0). `-env runner` reproduces both; the default
gives each engine 0 and 1, as the evmone and clever runners do. None of the 45 workloads
is affected.

## Measurements

Linux x86-64, 4-core Xeon 2.1 GHz virtual machine, Go 1.27.5, medians of 3
(`bench.sh`). "Pipes" streams both engines' EIP-3155 traces into `cmp`, the best that
can be done without new comparison code. "Gate" is one sample of each go-evms binary.

| Workload | Steps | evmscope | Pipes | Gate | Trace bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| usdt | 571 | 12 ms | 9 ms | 15 ms | 0.2 MB |
| aggregation_router_v6 | 19,606 | 23 ms | 61 ms | 25 ms | 11 MB |
| erc20_transfer | 675,244 | 162 ms | 1.36 s | 143 ms | 353 MB |
| burntpix | 17,647,983 | 1.12 s | 46.5 s | 0.53 s | 12.3 GB |
| snailtracer | 19,128,305 | 1.43 s | 111.7 s | 0.74 s | 27.5 GB |

`onchain_lm_v2` (133,832,441 steps) took 15.1 s with a peak of 29 MB; the highest peak
of the three runs measured was 66 MB.

Negative control, `evmscope study -faults 25` with seeds 1 and 2, 35 workloads. One bit
is flipped at a random known point of one engine:

| Fault | Fired | Changed something | Gate sees | evmscope sees | Within 1 step of the fault |
| --- | ---: | ---: | ---: | ---: | ---: |
| stack word | 1748 | 1748 | 1125 | 1748 | 1748 |
| storage read | 490 | 490 | 176 | 490 | 490 |
| storage write | 286 | 229 | 58 | 229 | 0 |
| memory byte | 1700 | 707 | 662 | 707 | 9 |

The rest were masked, such as a byte overwritten before use. For storage faults geth's
state root, which evmscope does not use, confirms it. For memory faults "changed
something" is evmscope's own judgement together with the gate's.

## Limits

- Memory is not compared. A wrong byte is found when it reaches the stack, a callee, a
  log, the output or storage, which may be long after it was written.
- The seven precompile workloads execute no instructions, so only results are compared.
- Tracing uses each engine's traced loop. The untraced loops are checked by result only.
- A trace from `check` has no logs or post-state, and the report says so. Only traces in
  geth's format and written here have been read; revm, evmone and Guillotine have not
  been tried, and Guillotine does not write EIP-3155 today.
- `CGO_ENABLED=0` selects other secp256k1 code than the benchmark binaries use.
- Transactions are legacy calls, as in the workloads. Forks after Osaka are not supported.

## Decision: EXPERIMENT

Keep go-evms for timing; tracing cannot replace it. Adopt evmscope as the check beside it
only if an EIP-3155 trace from Guillotine, with a known fault injected, is located by
`check` at the right instruction on at least 95 % of faults that change a stack operand,
and all 45 workloads verify in under 60 s on a CI machine. Drop it if either fails, or if
over three months of engine upgrades it reports nothing the gate had not.
