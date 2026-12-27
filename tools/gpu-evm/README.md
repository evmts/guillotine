# GPU EVM

**Experimental review build.** Run batches of decoded Ethereum transactions on an Apple GPU with Metal.
The engine targets the same receipts and final state as serial Guillotine. The CPU implementation remains
the reference. The GPU steps are opt-in. Read [the verification status](STATUS.md) before using the engine.
Do not use this checkpoint for consensus or to settle funds.

```
host                                  GPU, one command buffer per round
encode -> schedule ──────────────────> execute ─> find conflicts ─> commit
             ^                                          │
             └──── merge the conflicting groups ────────┘
```

| Document | Content |
| --- | --- |
| [DESIGN.md](DESIGN.md) | execution model, correctness rules, binary interfaces |
| [RESULTS.md](RESULTS.md) | measurements and how to repeat them |
| [MEV.md](MEV.md) | two-venue arbitrage search with gas costs and a no-profit control |
| [BENCHMARK.md](BENCHMARK.md) | paired throughput benchmark and the 10× target |
| [STATUS.md](STATUS.md) | which checks ran on which revision, known gaps |
| [ZEVM.md](ZEVM.md) | configure local zEVM mining checks and plan offline replay experiments |
| [verify/](verify/) | proofs of the conflict rules |

## Requirements

| | Tested | Needed |
| --- | --- | --- |
| Machine | Mac mini, M4 Pro, 20 GPU cores, 64 GB | Apple silicon with Metal 3 and argument buffers tier 2 |
| System | macOS 26.6.2 | macOS 15 or later |
| Tools | Xcode 16.4, Zig 0.17.1, Rust 1.100.0 | Xcode with the Metal compiler, the Zig version of the repository, Rust for the revm reference |

The CPU references build offline. On a machine without their crates, fetch both sets once from the repository root.

```
cargo fetch --locked --manifest-path lib/voltaire/Cargo.toml
cargo fetch --locked --manifest-path tools/gpu-evm/revm/Cargo.toml
```

### Check the CPU references without Metal

With those crates cached, run serial Guillotine against revm on Cancun,
Prague and Osaka. Linux x86-64 needs Zig 0.17.1, Rust, GCC, GNU binutils
and `shasum`. A cold build takes several minutes. The second run reuses
`.scratch/ref`. The [checks](STATUS.md#cpu-references) cover receipts and
final state. They cannot validate a GPU driver or shader.

```sh
bash tools/gpu-evm/ref/check.sh
GE_REF_SEED=509 GE_REF_CASES=1 bash tools/gpu-evm/ref/check.sh
```

## Try it

```
zig build gpu-evm-example
```

builds a state with 4,096 accounts and two contracts, runs 4,096 mixed transactions on the GPU, runs them on the CPU, and compares
every receipt and the whole state. The source is one page: [example.zig](example.zig).

```
Apple M4 Pro: 4096 transactions, 37888 opcodes, 129785260 gas
success 3968, revert 64, invalid 64
  tx 0: success, 43130 gas, 0 logs, output 0x0000000000000000000000000000000000000000000000000000000000000001
  tx 1: revert, 21320 gas, 0 logs, output 0x
  tx 2: bad_nonce, 0 gas, 0 logs, output 0x
  ...
2 rounds, 63 conflicting records, 4033 groups of transactions at the end
all 4096 receipts and 4099 accounts equal the CPU reference
second batch: transaction 1 refused (unsupported_tx), state unchanged
```

The first run of a step compiles the CPU references, and Metal compiles each kernel for the GPU at the first start of a new
program (about a minute, longer on a busy machine). Both are cached.

## Commands

Run them at the repository root.

| Command | What it does | Expected result |
| --- | --- | --- |
| `zig build test-gpu-evm-cli` | command-line tests on the host, without Metal or CPU references | exit 0 |
| `zig build test-gpu-evm` | command-line and device test suites | exit 0 |
| `zig build gpu-evm-fuzz -Doptimize=ReleaseSafe -- --count 10000 --threads 4` | generated batches, GPU against CPU | exit 0 and a summary without failures |
| `zig build gpu-evm-eest -Doptimize=ReleaseSafe` | official state tests, after `scripts/fetch-eest-fixtures.sh` | counts of passed and refused cases, no failed case |
| `zig build gpu-evm -Doptimize=ReleaseFast -- --workload all` | benchmark, every batch checked against the CPU | a table per workload |
| `zig build gpu-evm-mev -Doptimize=ReleaseFast` | search 4,096 simulated round trips per snapshot | two JSON lines |
| `zig build gpu-evm-build -Doptimize=ReleaseFast` | installs `zig-out/bin/guillotine-gpu-{example,bench,mev,fuzz,eest}` | five programs |

Each program lists its options with `-- --help`. The example requires a committed first batch and a second batch
that refuses transaction 1 with `unsupported_tx`. The fuzzer requires positive values for `--count`,
`--failures` and `--threads`. A run with zero completed cases fails. Use `--show` to print a case without executing it.
A failing fuzz case prints its seed and a reduced case that can be pasted into a test.

Keep `.zig-cache/gpu-evm-ref` in place when using the installed programs. Their CPU reference libraries load
from absolute paths in that directory. After moving the checkout or clearing the cache, rebuild the programs.

The default GPU path starts in the interpreter and can compile hot contracts when
the device queue is idle. Automatic promotion skips compilation units above 8 KiB of EVM bytecode. Set `Options.promote_hot_contracts = false` with the
interpreter tier to stay there. The fuzzer and state tests use this setting when
checking the interpreter. The compiled tier attempts compilation eagerly and can
fall back for unsupported code. Multi-contract units can execute nested calls. A fuzz or state-test run with `--engine compiled` exits with
a failure if no transaction ran on the compiled tier, even if every interpreted result matched the CPU.
The benchmark also withholds `gpu-jit` rows when the measured batches contain no compiled transactions.
It exits nonzero if any requested measurement fails. Other successful rows are still available.

## Choose an execution path

For a single call use the ordinary CPU EVM. For batches, use the separate
`gpu.engine.Engine` API below. The [GPU build step](build_step.zig) registers
the `gpu` import, embeds the kernels and links Metal. Start from
[example.zig](example.zig). There is no GPU switch on the standard CPU
`EvmConfig`. For a zEVM development node, see [GPU shadow execution](ZEVM.md).

| Setting | Default | When to change it |
| --- | --- | --- |
| `fork` | `.osaka` | Match the block, including `.cancun` or `.prague` |
| `tier` | `.interpreter` | Use `.compiled` to attempt eager compilation with interpreter fallback |
| `promote_hot_contracts` | `true` | Disable with `.interpreter` to isolate interpreter behavior |
| `threads` | `0` | Zero selects one host thread per core, capped at eight |
| `blocking_wait` | `false` | Set true to avoid polling for up to 2 ms. Measure wake latency on small batches |

Set `accounts` and `slots` to initial table sizes, `data_bytes` to the
starting calldata capacity and `max_txs` to the largest batch you will submit.
For repeated searches with identical transactions, call `engine.reuse(previous)`
after completion to get a fresh handle. Read the old receipts before reuse.
If any transaction changes, encode again. This optimization only retains the
input grid. Load each new snapshot explicitly.

To run the [16,384-candidate synthetic MEV workload](MEV.md) from the repository root, use the following command.

```sh
zig build gpu-evm-mev -Doptimize=ReleaseFast -- --markets 256 --sizes 32 --reuse-input 1 --blocking-wait 1
# Optional large-grid search with on-device ranking and compact scratch
zig build gpu-evm-mev -Doptimize=ReleaseFast -- --markets 1024 --sizes 32 --reuse-input 1 --blocking-wait 1 --gpu-reduce 1 --fuse-reduce 1 --compact-lanes 1
```

The result measures simulated quotes per second. Timings exclude loading the
snapshot and checking the results. The two JSON lines cover dislocated and balanced markets.

## Use from Zig

```zig
const gpu = @import("gpu");

var engine: gpu.engine.Engine = try .init(allocator, .{
    .accounts = 1 << 20,
    .slots = 1 << 21,
    .max_txs = 65_536,
    .data_bytes = 16 << 20,
});
defer engine.deinit();
try engine.load(accounts); // []const gpu.types.Account
const batch = try engine.encode(transactions); // []const gpu.types.Transaction, senders already recovered
const outcome = try engine.execute(batch, block);
switch (outcome) {
    .committed => |stats| use(try engine.receipts(arena, outcome), stats),
    .refused => |r| std.log.warn("transaction {d}: {t}", .{ r.tx, r.status }), // the state did not change
}
```

The state stays in memory that CPU and GPU share, and the next batch continues on it. `engine.dump` returns it as a sorted list of
accounts. `submit` and `finish` are the halves of `execute`: the host can prepare the next batch while the GPU runs one.

A refusal leaves the engine usable. If a fee would overflow the beneficiary balance,
the engine replays in transaction order and refuses the offending transaction with
`unsupported_tx` and detail `0x100`. It rolls back the batch, including earlier fee
credits, and the caller can continue on the original state. A high balance alone
does not trigger a refusal. See the [fee settlement model](verify/smt/fees.md).

Fatal execution errors can still occur after a device write. After such an error,
`dump` and `submit` return `error.EngineFailed`. Reload the last trusted snapshot
with `load` before continuing.

## Reading receipts without allocating

Use `checkedView` after finishing a batch. It checks receipt status, output
bounds, log framing and applicable chunk totals. The declared events must
consume exactly `log_words`, including each payload’s last padded word.
Gaps between receipts are allowed. Iterate events without copying payloads.

```zig
const view = try engine.checkedView(outcome);
var logs = try view.logIterator(tx_index);
while (try logs.next()) |event| {
    // Address in wire order, up to four u256 topics and unpadded data.
    try consume(event.address, event.topics, event.data);
}
```

Topic slices have 4-byte alignment. Copy borrowed data before recycling the
flight or destroying the engine. For owned receipts, use `receipts` with an
arena. See the [projection benchmark](BENCHMARK.md#receipt-projection).

Refusal returns `error.BatchRefused`, a recycled handle `error.StaleBatch`
and malformed records `error.CorruptReceipt`. These checks cover the data
layout. Compare execution results separately.

## Intended coverage

- Forks Cancun, Prague and Osaka (the default), chosen when the engine starts.
- Transaction types 0, 1 and 2 with access lists, contract creation, transaction validation, the refund cap, the calldata floor of EIP-7623 and
  the gas cap of EIP-7825.
- Opcode families under test include 256-bit arithmetic, memory, storage with warm and cold prices, transient storage, logs, nested calls up to
  depth 1024, CREATE and CREATE2, SELFDESTRUCT after EIP-6780, rollback of every frame.
- Precompiles 0x01 to 0x05, 0x09 and, on Osaka, 0x100: ecrecover, SHA-256, RIPEMD-160, identity, MODEXP with a modulus of up to 1,024 bytes, BLAKE2 and
  P-256 verification.
- Independent and conflicting transactions. Conflicts may cause additional rounds and serial execution within a group.

## What it refuses

A batch that needs something unsupported is refused as a whole before the state changes. The outcome names the first such transaction
and the reason. The engine never runs a transaction on the CPU instead.

| Reason | Cases |
| --- | --- |
| `unsupported_tx` | blob transactions (type 3), set-code transactions (type 4), a fee above 2^128 - 1, a gas limit above 2^32 - 1 in a block that allows it, a transaction beyond the largest lane class |
| `unsupported_precompile` | bn254 (0x06 to 0x08), KZG (0x0a), BLS12-381 (0x0b to 0x11), MODEXP with a longer modulus |
| `unsupported_delegation` | a call to an account whose code is an EIP-7702 delegation |

Outside the engine: signature recovery of senders, RLP, state roots, block rewards, withdrawals, system calls, the cumulative block
gas limit, and storage of the state on disk.

## Performance

The GPU can run independent groups concurrently. Transactions that depend on a common state update can
serialize on one lane. Check [measurement conditions and limitations](RESULTS.md) before drawing conclusions
from device time or comparing it with end-to-end throughput.

## Troubleshooting

| Symptom | Reason | Fix |
| --- | --- | --- |
| `error.NoDevice` | no Metal device, for example in a virtual machine | run on the machine itself |
| `xcrun: error: unable to find utility "metal"` | the Metal compiler is not installed | `xcode-select -p` must name Xcode; with Xcode 26 `xcodebuild -downloadComponent MetalToolchain` |
| `XPC_ERROR_CONNECTION_INTERRUPTED` while a pipeline is built | the Metal back end crashed on a kernel, usually because a function that is not inlined returns a large struct by value | read the newest `MTLCompilerService` report in `~/Library/Logs/DiagnosticReports`, return big values through a `thread T&` parameter |
| the first `gpu-evm*` step takes many minutes | the CPU references are compiled in ReleaseFast | wait once; the objects stay in `.zig-cache/gpu-evm-ref` |
| cargo reports a missing crate | the revm reference builds offline | `cargo fetch`, see Requirements |
| `error.GpuFault` | the GPU stopped a command buffer: time limit, or an address outside of a buffer | run the same command with `MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1` and report the message |
| `refused` | an unsupported transaction, see above | split the batch before that transaction, or run it on the CPU yourself |
| unstable timings | other work on the machine, small batches, only efficiency cores in use | `-- --require-idle`, `-- --txs 65536`, compare the printed clock |

## Development without the repository build

`tools/gpu-evm/dev.sh test tests/acceptance.zig shaders/exec_interp.metal shaders/settle.metal` builds and runs one test root.
`GE_OPT=Debug` compiles fastest. Programs that use the CPU reference need `tools/gpu-evm/ref/build.sh` once and
`GE_LINK=.scratch/ref/libguillotine_ref.dylib`.

## Upgrade

- **New Zig version**: run `zig build test-gpu-evm`. The device layer needs `std` only.
- **New hard fork**: a value in `GE_FORK_*` and `types.Fork`, gas and opcode changes in `shaders/interp_*.h` and `shaders/tx.h`, the same change in
  `jit/`, then the fuzzer and the state tests of the new fork.
- **Change of `shaders/abi.h`**: change `abi.zig` with it. A compile-time check compares the sizes, `tests/device.zig` compares every field on
  the device.
- **New GPU**: run the tools in `perf/` again, then set the lane counts in `engine_lanes.zig`.

## Clean up

The main build uses `.zig-cache` and `zig-out`. The development scripts also use `.scratch`. `rm -rf .zig-cache/gpu-evm-ref` removes the reference libraries, `rm -rf .cache/eest-fixtures`
the state tests. To remove the GPU EVM delete `tools/gpu-evm`, the two statements of `build.zig` that name `gpu_evm_step`, and one line each in
`CLAUDE.md` and `docs/README.md`.
