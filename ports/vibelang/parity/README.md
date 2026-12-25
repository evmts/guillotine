# VibeLang port parity harness

Decides, by running things, how much of this repository's Zig has an equivalent VibeLang port and
whether that port is as fast. It holds no port of its own beyond small sample kernels, and it never
changes the Zig. Everything lives under `ports/vibelang/parity`; the same `lib/` serves
`evmts/guillotine` and `evmts/zevm`, and `config.json` holds what differs.

Needs Node 22 or later, clang, the pinned Zig and the pinned VibeLang compiler. No packages.

```sh
export ZIG=/path/to/zig VIBELANG_BINARY=/path/to/tsc     # versions and digests: toolchain.json
node parity.mjs inventory              # every Zig file, declaration, test and build step == the lock file
node parity.mjs oracle                 # build the unmodified Zig, ReleaseFast, behind the adapter protocol
node parity.mjs fixtures --dir EEST/fixtures/<suite> [--fork Osaka] [--candidate NAME]
node parity.mjs diff  [--candidate NAME] [--count N] [--seed 1]
node parity.mjs mutants --candidate NAME --file port.vibe [--limit 40]   # would diff notice a wrong port?
node parity.mjs suite --id NAME --file tests.vibe [--target bun|native]  # a port's own tests
node parity.mjs units --module src/x.zig                  # functions the unit oracle can call
node parity.mjs suites [--step NAME] [--write]            # the baseline's own build steps, see suites.json
node parity.mjs bench [--candidate NAME] [--workload NAME] [--pin CPU]
node parity.mjs baseline [--workload NAME] [--pin CPU]    # the times a port has to beat
node parity.mjs claim --id NAME --module src/x.zig        # skeleton of a claim
node parity.mjs coverage [--require-complete]
node parity.mjs verify [--dir EEST/fixtures]              # delete and reproduce every receipt the claims cite
node parity.mjs probes                 # what the pinned compiler supports, per target
node parity.mjs controls               # planted faults must be caught
node --test 'tests/*.test.mjs'
```

A command exits 0 only if it passed. Each writes a receipt under `.out/receipts/` with the baseline
commit, digests of compiler, sources, artifacts, corpus and answers, and removes the previous
receipt first, so an aborted run leaves nothing to rely on.

## What counts as a port

The implementation is `.vibe` source that this harness compiles itself with `vibelang aot`. It
inspects the executable that comes out:

| kind | how it is recognized | meaning |
| --- | --- | --- |
| `aot-native` | ELF with the native runtime's symbols and allowed C libraries, or thin Mach-O with those symbols and libSystem on macOS | machine code from `--target=native --preview-native` |
| `bun-standalone` | ELF with a `.bun` section or Mach-O with `__BUN,__bun` on macOS | JavaScript on a JIT; reported as `bun`, never as native |
| `unsupported` | anything else, or a baseline symbol inside | refused |

The source closure is checked too: no `eval`, `Function`, FFI, subprocess, `@ts-` directives or
packages. TypeScript may appear only as a declared `host` file for input and output.

## Interface for the other lanes

**1. Adapter.** Add an entry to `adapters/candidates.json`:

```json
{ "name": "evm-bun", "target": "bun", "transport": "stream", "entry": "../evm/adapter.vibe", "host": ["adapters/host.ts"], "ops": ["evm.call", "block.run"] }
```

`stream` programs read requests from stdin. `corpus` programs are for the native preview, which has
no input: the harness generates a driver that calls your exported kernels with the corpus as
literals. A kernel takes the line id and then each word as 16-bit numbers, least significant first,
and prints its own answer line (`example/opda_native.vibe`, `adapters/u256_native.vibe`).

**2. Protocol v1.** Lines of space-separated words; a word is lower-case hex without `0x`, empty
bytes are `-`.

```
adapter   vibelang-parity 1 <name> <op>[,<op>...]
harness   <id> <op> <word>...
adapter   <id> ok <word>...      or      <id> err <CODE>
adapter   end <count>
```

`bench <iterations> <op> <word>...` repeats the operation and answers `ok <nanoseconds> <word>...`.
Time only the operation, not parsing or state setup. The harness checks that clock against the
process's own wall time. Text on stderr, a nonzero exit or a line out of order is a failure.

| op | words | answer |
| --- | --- | --- |
| `u256.<opcode>` | operands, top of stack first, 32 bytes each | result |
| `chain.<opcode>` | `n a b c` | `x = a`, then n times `x = op(x, b, c) ^ a` |
| `evm.call` | `fork gas value32 calldata code` | `success gasUsed output logs` |
| `block.run` | below | results and post-state |
| `rpc.session` | `config genesis request...`, each the hex of a JSON text, genesis `-` for the dev accounts | one response per request, `-` for a notification; member order is free |
| any name in `adapters/units.json` | the function's parameters | its result, below |

**Units.** To compare one function, name it: `"flare.settle": "src/chains/flare/fees.zig::settle"`.
`units --module` prints the lines for a whole file. The harness then calls the unmodified function;
no Zig is written. Its types decide the words: integers in fixed-width hex, `bool` 0 or 1, bytes in
hex, an optional as `0` or `1 value`, a list as its length and items, a hash map the same with keys
and values, a float as its bits, a struct as its fields, an error as `err NAME` in upper snake case. `oracle/unit_main.zig` lists all rules. Cases come from the
types, from constants in the Zig file and from edge coverage of the baseline: a request that takes a
rare path is repeated with one argument changed. The oracle is ReleaseSafe, so a call the function
does not allow panics. Such cases, and those the baseline answers differently a second time, are
counted and not compared. A run with too few comparable cases fails. The oracle has no access to files,
processes or the network. When a function has at most 2^17 different inputs, all of them are asked.

A constant is an operation without parameters. `adapters/unit_cases.json` adds requests by hand. A
function that is generic, or takes a stream, a callback or a type with a pointer to itself, cannot be
a unit.

Forks are 15 Shanghai, 16 Cancun, 17 Prague, 18 Osaka (in hex). `evm.call` runs `code` at
`0x…1001`, called by `0x…ca` with 2^184 wei, in block 1 at time 1 of chain 1. A list is its length
followed by its items.

```
block.run  fork number timestamp gasLimit coinbase20 baseFee chainId prevRandao32 blobBaseFee32
           [blockHash32] [address20 balance32 nonce code [key32 value32]]
           [type from20 to20|- nonce gasLimit value32 gasPrice32 maxFee32|- maxPriorityFee32 data
            [address20 [key32]] [blobHash32] maxBlobFee32 [chainId address20 nonce yParity r32 s32]]
           block hashes newest first, at most 256
answer     [status gasUsed output [address20 [topic32] data]]        status: 1 success, 0 failed, 2 rejected
           [address20 balance32 nonce code [key32 value32]]          sorted; no empty accounts, no zero slots
```

A port need not write any of this. In guillotine `adapters/evm_codec.vibe` has the request types, the
writers and the loop, with the clock in the right place; in zevm `adapters/rpc_adapter.vibe` has the loop
for sessions:

```ts
import { serveEvm } from "../parity/adapters/evm_codec.vibe"        // guillotine
import { serveRpc } from "../parity/adapters/rpc_adapter.vibe"     // zevm
// load the request into fresh state, return the execution
serveEvm("evm-bun", (call) => { const vm = load(call); return () => vm.run() }, (block) => { const vm = loadBlock(block); return () => vm.runAll() })
serveRpc("node-bun", (config, genesis) => { const node = openNode(config, genesis); return (request) => node.handle(request) })
```

**3. Claim.** `node parity.mjs claim --id NAME --module src/x.zig > claims/NAME.json` prints a
skeleton that lists every public declaration and test of the module. Map each declaration to an
exported VibeLang name and each test to the receipt that replaces it, for a suite as
`suite-NAME-bun#test name`. List your test programs under `suites` as `{ "id", "file" }`. For each of the eight
obligations (`positive`, `negative`, `e2e`, `fuzz`, `differential`, `formal`, `fixtures`,
`benchmark`) give receipt ids as `evidence`, or a `gap` with its reason. A module is:

- `unported`: nobody claims it;
- `partial`: claimed, with every open point listed;
- `verified`: everything is mapped, and every receipt passed for this baseline, this target and the
  exact current sources.

Status is computed; it cannot be written. A changed source invalidates its receipts. Receipts are
files, so do not trust those of others: `verify` makes them again. A mapped function that no cited
differential run calls by name is listed as a note.

There is no prover for VibeLang. A function whose Zig has an SMT model meets the `formal` obligation
when a differential run compared it with that Zig on every input. Otherwise the module stays `partial`.

**Port tests.** A test program is `.vibe`, compiled like the port, and prints `ok NAME` or
`not ok NAME` per test and `end COUNT` last (`tests/sample_suite.vibe`).

**Mutants.** `mutants` changes one token of the port at a time and runs the same comparison. Every
survivor is a rule that no case tests, or a change that alters nothing; record the latter with its
reason in `<port>.vibe.equivalent.json`.
Run it with several `--seed` values: a mutant that survives one of them needs a case that random
input rarely makes, such as one address together with one selector. Put that case in
`adapters/unit_cases.json`, the baseline's own test cases first.

**Worked examples.** `example/` holds small ports with adapter, tests and equivalent mutants, claimed
by `claims/example-*.json`: `src/chains/flare/fees.zig` (Bun) and two functions of
`src/layer2/optimism/da_footprint.zig` (native) in guillotine, the arithmetic of `src/blob_fee.zig`
(Bun) in zevm. All are `partial`, and the coverage map says why.

For an example that also exercises boundaries not representable in the differential corpus, see the [DA and FastLZ test run](evidence/README.md). The optional `mutants --suite path/to/tests.vibe` argument runs that test program on the unchanged port and every differential survivor. The suite must import the implementation being changed.

## Rules the gates enforce

- **Baseline.** Module list and content come from `git ls-tree` of the pinned commit and must equal
  `inventory.lock.json`. The oracle builds only from a worktree with the same blobs.
- **Equality.** Same words, or the run fails. For `u256` and `chain` an independent BigInt model must
  agree with the Zig first. The baseline must itself pass the official fixtures.
- **Fixtures.** A pass requires every case. A case that cannot run is counted as skipped and prevents
  a pass; networks the baseline's C ABI cannot select are named in the receipt.
- **Baseline deviations.** Where the baseline itself fails an official fixture, `config.json` lists the
  test, the reason and the exact count per fork. The run fails if any of them changes. A port is
  judged there by the fixture, not by the baseline.
- **Speed.** Only workloads with equal answers are timed, and every timed answer is compared again.
  Baseline, candidate and a second baseline run interleaved in random order. PASS needs at least 15
  rounds, the 95% bootstrap interval of the paired ratio at or below 1, an A/A control around 1, low
  dispersion and a truthful clock, both warm (per iteration) and cold (whole process). Doubt is
  `INCONCLUSIVE`, which does not pass. `--max-ratio` can only make the gate stricter.
- **Workloads.** `adapters/workloads.json` pins the digest of each generated workload.

## Compiler limits to plan for

`probes/probes.json` lists what the pinned compiler does with each feature an EVM needs, and `probes`
fails when an upgrade changes one. The points that shape a port:

- The native preview has no arrays, bytes, bigint, records, `switch` or input. Only straight integer
  kernels compile, so an interpreter cannot be `aot-native` today.
- The native preview is silently wrong in two cases: it drops top-level statements, and it prints a
  `string` parameter as a pointer. Keep all statements in `main`, and compare output, not exit status.
- `aot` puts the top-level names of all modules in one scope. Private helpers need names that are
  unique in the whole program.
- Bind an effect call with `try`; `yield*` inside an expression does not lower.

`UPSTREAM.md` lists the changes needed in the compiler and the faults found in both baselines.

## Baseline suites

`suites.json` records what the baseline's own steps do at the pinned commit; `suites` without a step
prints it. `does-not-compile` and `fail` there are faults of the baseline and no obligation of a
port. zevm's official steps need `ethereum/tests` and `ethereum/execution-apis` at the revisions of
its CI under `lib/`. `tools/fetch-early-state.sh` and the `LegacyTests` submodule supply the older forks. Steps that check
Lean proofs need the release in `lean-toolchain` on `PATH`; guillotine's `EthLib` proofs also build
Mathlib. `suiteArgs` in `config.json` holds the arguments CI gives a step. Some steps need 10 GB of
memory for one compiler process; a run that is killed or times out is `unfinished` and is not recorded. `cached` counts test programs whose earlier result Zig reused; its
summary, and so `tests`, leaves those out. `rewrites` counts tracked files that the
step itself changed; restore them before you commit.

The list of steps is held against `zig build -l`: a step that `zig build` offers and the scan missed,
or one the scan found and `zig build` does not offer, stops the command. Build files of other builds,
which the root build never runs, are named in `otherBuilds`; their steps cannot be run from here.
