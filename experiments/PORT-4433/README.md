# PORT-4433: Guillotine on Windows and every other platform

`@tevm/guillotine-win32-x64-msvc` is a placeholder: it holds a manifest and a README, and
`release.yml` does not build it. This experiment asks what a TypeScript developer on Windows,
Alpine, Windows on Arm or in a browser could have instead: one npm package with the whole engine
as WebAssembly, behind the SDK's own `NativeBackend` interface.

Nothing outside this directory changes. The build edits a copy of the sources.

## Build

Needs Zig 0.17.1, Node.js 20+, Bun, and cargo with the `wasm32-unknown-unknown` target.

```sh
bash scripts/build-wasm.sh out/engine -Doptimize=small  # about 8 minutes and 8 GB of memory
bun scripts/build-js.ts out/engine/zig-out/bin/guillotine.wasm out/package
(cd out/package && npm install && npm pack)             # one tarball for every platform
```

The default `-Doptimize=fast` build was never finished or measured.

`portable-gates.json` lists every edit made to the copy. Most of them fix 32-bit builds. The
`kzg` and `bls*` entries turn on precompiles that the sources stub out on wasm32 today.

## Check

```sh
export GUILLOTINE_NAPI_PATH=/path/to/guillotine.node    # from `zig build napi`
PACKAGE=out/package node --test test/parity.test.mjs    # native and wasm must agree
PACKAGE=out/package WORK=out/installs node --test test/loader.test.mjs
node bench/bench.mjs out/package 15
```

`test/browser.test.mjs` also needs Playwright and `NOBLE=out/package/node_modules/@noble/hashes`.

Negative controls: `node scripts/damage.mjs out/package out/bad keccak` (or `gas`,
`created-address`, `storage-order`) breaks one thing in a copy. The parity test must fail on each.
A build with `STAGE_SKIP=kzg,bls-signature,bls12-381` keeps the stubs and must fail too, but that
build has not been run.

## Check on Windows (not run yet)

The experiment had no Windows machine. On one, in an empty directory:

```sh
npm install <tarball>
node check-platform.mjs                                 # scripts/check-platform.mjs
```

It prints one JSON line. `"ok":true,"runtime":"wasm"` means the portable engine works there.

## Which engine a user gets

`GUILLOTINE_BACKEND` is `auto` (default), `native` or `wasm`. `auto` uses a native package when
one is installed and loads, and WebAssembly otherwise. A native package that is installed but
does not load gives one warning. An explicit native path never falls back.

## Known limits

- The small-stack test in `loader.test.mjs` failed once in about 30 runs. The cause is not known.
- A block runs on one thread, whatever `threads` asks for. Results are the same.
- No JIT.
- All EVMs share one instance. A trap (for example, a host stack that is too small) ends every open
  EVM with an error. New ones work.
- The engine needs WebAssembly tail calls and SIMD.
