# PGO and BOLT builds

`scripts/build-pgo-bolt.sh` rebuilds `guillotine-bench-blocks` with LLVM
profile-guided optimization (PGO) and then rewrites the binary with BOLT. Both
profiles come from blocks that the timed benchmark never executes.

## Result

Measured on 1,000 Osaka mainnet blocks (26,498,000..26,498,999, 298,346
transactions, 30.29 billion gas) on one core of an AMD EPYC 7443P. The profile
came from the 100 preceding blocks (26,497,900..26,497,999). Every run of every
build reproduced all 298,346 receipts (status and gas).

```
Cold 1,000-block replay, single thread, lower is better

Interpreter   stock            12,330 ms  ████████████████████████████████████████
              + BOLT           11,882 ms  ██████████████████████████████████████▌   -3.6%
              + PGO            11,887 ms  ██████████████████████████████████████▌   -3.6%
              + PGO + BOLT     11,496 ms  █████████████████████████████████████▎    -6.8%

Tier 2 JIT    stock            11,407 ms  █████████████████████████████████████
              + BOLT           11,440 ms  █████████████████████████████████████     +0.3%
              + PGO            11,543 ms  █████████████████████████████████████▍    +1.2%
              + PGO + BOLT     10,995 ms  ███████████████████████████████████▋      -3.6%
```

### Interpreter (no JIT)

| Build | Runs | Cold 1,000 blocks | vs stock | MGas/s | Blocks 500..999 | vs stock | Fully cached | vs stock |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Stock ReleaseFast (Zig 0.17.1, LLVM 22) | 4 | 12,330 ms | | 2,456 | 6,073 ms | | 11,785 ms | |
| LLVM 23 `-O3`, no profile (control) | 4 | 12,073 ms | -2.1% | 2,509 | 6,000 ms | -1.2% | 11,735 ms | -0.4% |
| Stock + BOLT | 4 | 11,882 ms | -3.6% | 2,549 | 5,918 ms | -2.6% | 11,353 ms | -3.7% |
| PGO | 4 | 11,887 ms | -3.6% | 2,548 | 5,973 ms | -1.7% | 11,058 ms | -6.2% |
| **PGO + BOLT** | 4 | **11,496 ms** | **-6.8%** | **2,635** | **5,753 ms** | **-5.3%** | **11,063 ms** | **-6.1%** |

### Tier 2 JIT (`--jit --jit-threshold 256`)

| Build | Runs | Cold 1,000 blocks | vs stock | MGas/s | Blocks 500..999 | vs stock | Fully cached | vs stock |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Stock ReleaseFast (Zig 0.17.1, LLVM 22) | 3 | 11,407 ms | | 2,655 | 5,623 ms | | 10,656 ms | |
| LLVM 23 `-O3`, no profile (control) | 3 | 11,388 ms | -0.2% | 2,660 | 5,581 ms | -0.7% | 10,716 ms | +0.6% |
| Stock + BOLT | 3 | 11,440 ms | +0.3% | 2,648 | 5,615 ms | -0.1% | 10,282 ms | -3.5% |
| PGO | 3 | 11,543 ms | +1.2% | 2,624 | 5,487 ms | -2.4% | 10,210 ms | -4.2% |
| **PGO + BOLT** | 3 | **10,995 ms** | **-3.6%** | **2,755** | **5,448 ms** | **-3.1%** | **9,946 ms** | **-6.7%** |

Columns: "Cold" is the first pass over all 1,000 blocks with an empty dispatch
cache. "Blocks 500..999" is the second half of that pass. "Fully cached" is the
fastest of the three later passes. Each cell is the minimum over the runs;
"Method" below explains why. Peak RSS is 2,522 MiB for every build because
parsing the 781 MiB bundle sets the peak, so the builds cannot be told apart by
it.

What the rows say:

- PGO + BOLT is the only build that is faster on every column in both modes.
- The control row isolates the compiler change. Moving from Zig's LLVM 22 to
  LLVM 23 without a profile is worth at most 2%, so the profile, not the
  compiler version, produces the gain.
- With the JIT on, PGO alone and BOLT alone do not improve the cold pass. Hot
  contract code runs in JIT-emitted machine code that neither tool can see; the
  gain is in the interpreter tiers, the JIT compiler and the host bridge.
- BOLT removes 14.4% of taken branches from the PGO binary and 51.8% from the
  stock binary on the training replay (`llvm-bolt -dyno-stats`).

### Variants

Same method, same timed blocks. The percentages compare with stock ReleaseFast
in the same mode.

| Build | Interpreter cold | vs stock | JIT cold | vs stock | Runs (interp./JIT) |
|---|--:|--:|--:|--:|--:|
| Stock, `-Dbench-keccak-cache=true` | 11,293 ms | -8.4% | 10,522 ms | -7.8% | 3 / 3 |
| PGO + BOLT, `-Dbench-keccak-cache=true` | 10,607 ms | -14.0% | 10,071 ms | -11.7% | 3 / 3 |
| PGO + BOLT, `PGO_CFLAGS="-fno-pie -fno-pic"` | 11,332 ms | -8.1% | 10,793 ms | -5.4% | 3 / 3 |
| PGO + BOLT, more BOLT passes | 11,543 ms | -6.4% | 10,800 ms | -5.3% | 2 / 2 |
| Stock, `-mcpu=x86_64_v3` | 12,106 ms | -1.8% | 11,270 ms | -1.2% | 1 / 1 |
| PGO + BOLT, `-mcpu=x86_64_v3` | 11,553 ms | -6.3% | 11,109 ms | -2.6% | 1 / 1 |

- The keccak cache and PGO + BOLT stack: 8.4% and 6.8% separately, 14.0%
  together in the interpreter.
- Non-PIC code generation is legal because Zig links a non-PIE executable. It
  measured 1 to 2 points faster on the cold pass and the same on the cached
  pass, which is inside the run-to-run spread, so the script keeps Zig's PIC
  default. `PGO_CFLAGS` selects it.
- "More BOLT passes" adds `-indirect-call-promotion=all -peepholes=all
  -frame-opt=hot -inline-small-functions -plt=hot -jump-tables=aggressive
  -simplify-rodata-loads -align-functions=32`. It is not faster than the
  default flags.
- `x86_64_v3` and the native `znver3` target are within 2% of each other with
  and without the profile. One run each: treat this row as a smoke test.

## Run it

Linux only: `llvm-bolt` rewrites ELF binaries. You need Zig 0.17.1, Cargo,
Python 3, and an LLVM release at least as new as the LLVM inside Zig. Zig 0.17.1
emits LLVM 22.1.8 bitcode; the official `LLVM-23.1.7-Linux-X64` tarball has
`clang`, `llvm-profdata`, `llvm-bolt`, `merge-fdata` and
`libclang_rt.profile.a` and is the tested toolchain.

```console
$ ETHEREUM_RPC_URL=https://... node bench/blocks/fetch.mjs --start 26497900 --count 100
$ scripts/build-pgo-bolt.sh \
    --train .cache/mainnet-blocks/26497900-26497999.json \
    --llvm /opt/LLVM-23.1.7-Linux-X64/bin
$ zig-out/pgo-bolt/bin/guillotine-bench-blocks-pgo-bolt \
    --bundle .cache/mainnet-blocks/26498000-26498999.json --warmup 1 --iterations 3
```

The script takes about five minutes on an EPYC 7443P and writes to
`zig-out/pgo-bolt/` (`--out` changes it):

| File | Build |
| --- | --- |
| `bin/guillotine-bench-blocks-stock` | `zig build bench-blocks-build`, linked with `--emit-relocs` |
| `bin/guillotine-bench-blocks-pgo` | LLVM `-O3 -fprofile-use` |
| `bin/guillotine-bench-blocks-pgo-bolt` | the PGO binary after `llvm-bolt` |
| `bin/guillotine-bench-blocks-bolt` | stock after `llvm-bolt`, only with `--bolt-only` |
| `merged.profdata`, `pgo-bolt.fdata` | the two profiles |
| `logs/` | every compiler, BOLT and replay log |

Arguments after `--` go to every `zig build`. `-- -Dbench-keccak-cache=true`
builds the replay with `EvmConfig.enable_keccak_cache`.

The script stops with a nonzero exit code when any binary, including the two
instrumented ones, fails to reproduce every mainnet receipt of the training
bundle (status and gas) in interpreter mode or with `--jit`.

## How it works

Zig 0.17.1 has no `-fprofile-generate` or `-fprofile-use`. The script moves
only the optimizer and code generator to an external LLVM; Zig still parses the
source and still links.

```
zig build bench-blocks-build -Dbench-emit-relocs --verbose
        │   stock binary; the log holds the exact `zig build-exe` command
        ▼
zig build-exe <same arguments> -fno-emit-bin --verbose-llvm-bc=blocks.bc
        │   Zig's unoptimized LLVM bitcode, one module with all Zig code
        ├──► clang -O3 -fprofile-generate blocks.bc ─► generate.o
        │        zig build -Dbench-blocks-object=generate.o -Dbench-profile-runtime=libclang_rt.profile.a
        │        replay the training bundle: interpreter, then --jit --jit-threshold 256
        │        llvm-profdata merge ─► merged.profdata
        ▼
clang -O3 -fprofile-use=merged.profdata blocks.bc ─► use.o
zig build -Dbench-blocks-object=use.o -Dbench-emit-relocs      ─► ...-pgo
        ▼
scripts/bolt-sanitize-symbols.py, llvm-bolt -instrument
replay the training bundle again ─► pgo-bolt.fdata
llvm-bolt -data=pgo-bolt.fdata -reorder-blocks=ext-tsp -reorder-functions=cdsort
          -split-functions -split-all-cold -icf=1                  ─► ...-pgo-bolt
```

`bench/bench_step.zig` adds four build options for this, all off by default:

| Option | Effect on `guillotine-bench-blocks` |
| --- | --- |
| `-Dbench-emit-relocs` | Link with `--emit-relocs`. BOLT needs relocations to move functions. |
| `-Dbench-blocks-object=<file.o>` | Link this object instead of compiling Zig. The module graph still supplies `libcrypto_wrappers.a`, `libblst.a`, `libc-kzg-4844.a`, `libbn254_wrapper.a`, libunwind and libc, so the link line matches the stock build. |
| `-Dbench-profile-runtime=<libclang_rt.profile.a>` | Add the profile runtime and force `__llvm_profile_runtime`. |
| `-Dbench-keccak-cache` | Set `EvmConfig.enable_keccak_cache`. |

The handler calling convention survives the round trip. Zig's bitcode defines
3,218 `preserve_none` functions and holds 6,122 `musttail` calls. LLVM 23
verifies the module; after `-O3 -fprofile-use` it still has 2,974
`preserve_none` definitions (the rest were inlined) and 7,260 `musttail` calls.

## Four things that break without the script

**1. Optimized bitcode is not a safe input.** `std.Build` can emit bitcode
(`getEmittedLlvmBc`, `-femit-llvm-bc`), but that is the module after Zig's own
LLVM 22 `-O3` run. That module holds nested `llvm.lifetime.start`/`end` pairs
on a single alloca. In `Evm.executeNestedCallCode` the nested-call `Frame` has
an inner `lifetime.end` on every path to the JIT entry call, so the frame is
formally dead while `JitBridge.run` still points at it. Recompiling that module
with a profile changed block layout, LLVM's stack coloring gave the `Frame` and
the `JitContext` the same stack slot, and the first JIT `MSTORE` helper
dereferenced a null `buffer_ptr`. `-mllvm -no-stack-coloring` hides the crash.
A dataflow check over the module flags 106 allocas in about 30 functions,
including Zig standard-library code, so this is not specific to Guillotine.

The frontend bitcode from `--verbose-llvm-bc` has no lifetime markers. One LLVM
version then makes every inlining and lifetime decision, and the same check
reports no accessed-while-dead alloca in its output. `std.Build` has no API for
`--verbose-llvm-bc`, which is why the script reruns the logged `zig build-exe`
command.

**2. The profile is never written.** Clang's driver passes
`-u __llvm_profile_runtime` so the linker keeps the runtime object that
registers the at-exit writer. A Zig link does not, and the instrumented binary
exits without a `.profraw`. `-Dbench-profile-runtime` forces the symbol.

**3. BOLT rejects the binary.** Zig writes comptime configuration into symbol
names, for example `Evm(.{ ... .cold_tier0_osr_gas = 50000 ... }).init`. BOLT
treats any symbol containing `.cold` or `.warm` as a fragment of a split
function and stops with `parent function not found`.
`scripts/bolt-sanitize-symbols.py` rewrites the dot to an underscore in
`.strtab` (about 4,900 names) and leaves real `.cold` suffixes from GCC and
LLVM alone. Every string keeps its length, so no offset or relocation changes.

**4. Value-profile counters run out.** The default two counters per indirect
call site overflow on the opcode dispatch sites and the runtime prints
`Unable to track new values`. The script compiles the instrumented object with
`-mllvm -vp-counters-per-site=16`.

## Method

- Host: AMD EPYC 7443P (Zen 3), Linux 7.0, shared with other workloads.
- Source: Guillotine `main` at `cbf0abf9`, Zig 0.17.1, LLVM 23.1.7 for the
  PGO and BOLT stages.
- Training set: mainnet blocks 26,497,900..26,497,999 (29,415 transactions).
  Two replays per profile: interpreter, and `--jit --jit-threshold 256`; each
  runs two passes so the cold dispatch cache and the cached steady state are
  both sampled.
- Timed set: mainnet blocks 26,498,000..26,498,999 (298,346 transactions,
  30.29 billion gas). No block is in both sets.
- Each run: `taskset -c 20`, a keeper that re-applies the affinity every 0.2 s,
  `--warmup 1 --iterations 3` (one cold pass, three cached passes).
- Variants run interleaved, round by round.
- The tables report the minimum over all runs of a build. Interference from
  other processes only adds time, so the minimum is the best estimate of the
  undisturbed time. The harness waits for three quiet seconds before each run.
- The host was shared and often busy. Of the 64 runs, 44 were quiet (the SMT
  sibling of core 20 at most 6% busy on average and process wall time within
  2% of CPU time). Even quiet runs of one build spread by up to 8% on the cold
  pass, so a single-digit difference between two rows needs the paired
  evidence below, not the minimum alone.
- Paired evidence: in the two rounds where the stock run and the PGO + BOLT
  run were both quiet, PGO + BOLT was 5.9% and 7.7% faster on the interpreter
  cold pass and 4.0% and 7.1% faster fully cached. With the JIT there was one
  such round: 3.6% faster cold and 6.7% faster fully cached. The JIT cold
  number therefore rests on one clean pair.
