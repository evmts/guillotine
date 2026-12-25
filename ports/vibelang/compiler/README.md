# VibeLang compiler for the native EVM

The EVM uses VibeLang 0.0.16's Effect syntax and ahead-of-time compiler. The
[maintenance revision](https://github.com/smithersai/vibelang/tree/1ac0a8445f6577b0d679a575c30fc0e1915e9347)
contains the Go backend. Current VibeLang main has a different compiler.
`native-preview.patch` is a downstream extension for this port. No VibeLang
installation or checkout is modified.

## Build

Use Go 1.27, a C compiler (Clang recommended), POSIX sh, curl, tar, patch and
either sha256sum or shasum. From `ports/vibelang/evm` run

```sh
work=$(mktemp -d)
VIBELANG=$(sh ../compiler/bootstrap.sh "$work/vibe")
"$VIBELANG" --version
"$VIBELANG" aot "$work/vibe/src/experiments/bench/aot/hello.vibe" \
  --target=native --preview-native -o "$work/hello"
"$work/hello"
```

Expect `VibeLang 0.0.16` and `Hello, VibeLang!`. To build the EVM with its
pinned Cargo dependencies, install Rust and run

```sh
bash native/build.sh "$VIBELANG" "$work/engine" "$work/evm"
```

This compiler also accepts Bun builds. Provide the same path for both
compiler arguments in `check.sh`. Bun and the port's npm dependencies are
needed for those checks.

The build refuses an existing destination. To upgrade, choose a fresh path
and rerun the bootstrap. Keep the old path to roll back. All build files
except normal Go dependency and object caches are inside the chosen path.
Set `VIBELANG_ARCHIVE` to a local copy of the pinned GitHub tarball to avoid
downloading it again. A digest mismatch stops the build before extraction.
Verify the archive and source revision before changing the checksum.

## Check the compiler

Use Bun to install the two locked dependencies for the CLI's resolver test.
The native tests use AddressSanitizer, so ensure the compiler on PATH has a
working sanitizer runtime. On macOS 27, Apple Clang 21 from Command Line Tools
worked where Clang 17 stalled in its runtime initializer.

```sh
(cd "$work/vibe/src/experiments" && bun install --frozen-lockfile --ignore-scripts)
(cd "$work/vibe/src/typescript/tsc" && go test -trimpath -count=1 \
  ./internal/vibelangaot/nativeemit ./internal/vibelangaot/cli)
```

The tests compile and execute emitted C, including an independently compiled
static library whose function writes to a mutable subarray. They also check
that invalid indexes stop execution, that byte and word stores wrap, that
overlapping views preserve values, and that absent or invalid library paths
cannot select an archive.

## Scope and limitations

The native preview implements the EVM's typed `Uint8Array` and `Uint32Array`
views, integer switches, module variable initialization, numeric operations,
string code units and pure C declarations. The patch keeps the native preview
flag and generated-code checks. It leaves Bun emission unchanged.

Native foreign calls accept `i32`, `u32`, `f64`, byte slices and void
returns. A slice crosses the ABI as a pointer to the start of its view
followed by a `size_t` element count. A declaration naming `libdemo` requires
a regular file `libdemo.a` under the absolute `VIBE_FFI_LIBRARY_PATH` set by
the caller. Only link trusted archives with matching signatures. The caller
must respect each foreign function's length and aliasing requirements.

This is a preview compiler. It does no full TypeScript check. The data model
uses exact integers through 2^53, stops on unrepresentable operations and
out-of-bounds typed-array accesses, and retains heap storage until exit.
General bigint, classes, arbitrary npm imports and a long-lived server are
outside this extension. Compare native output with the executable reference
when changing a port or this patch.

See [the VibeLang license](LICENSE.vibelang) and the upstream TypeScript
license and notices under `src/typescript` in the generated build tree.

## Verification and follow-up

The patch has SHA-256
`73b881b3409336ad07c1f086210fb2c06e478b3909df6246434ca65e43b3fe4d`.
On Apple silicon with Go 1.27.0, Bun 1.4.1 and Apple Clang 21, the two Go
packages passed 117 tests and subtests with no skips. A fresh archive build
ran the hello example and the original EVM suite (761 checks). The EVM tests
also passed with address and undefined-behavior sanitizers on the emitted C
at `-O1`. Leak detection was off because the preview retains allocations.
The upstream starter, editor installation and full compiler suite were
outside this check.

A separate experiment changed generated C for the original EVM. It gave
small fixed-size module arrays static storage, marked literal constants
immutable and combined simple constant-offset index checks. In alternating
runs on a shared Mac, median time fell from 4.83 to 3.81 ms for
`block_mainnet.case` and from 0.89 to 0.70 ms for `loop_arithmetic.case`.
Each variant had 120 warm samples per workload and matching output on those
two inputs. This experiment left the patch and all port benchmark binaries
unchanged. Any compiler implementation needs bounds proofs for the affected
expressions and a full parity run before its numbers can be used.
