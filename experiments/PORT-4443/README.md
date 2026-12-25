# PORT-4443: c-kzg for every JavaScript runtime

An experiment beside `lib/voltaire/lib/c-kzg-4844/bindings/node.js`. It changes no existing file.

Since Fusaka, every blob transaction carries 128 cell proofs per blob. The job to be done is: **turn up to six blobs
into a ready sidecar, wherever the JavaScript runs, without freezing it.** Today's binding cannot do that in a browser
or an edge runtime at all. In Node.js it needs a C++ compiler at install time and blocks the event loop while it works.

This directory holds one API with two engines:

| engine | what it is | where it runs |
| --- | --- | --- |
| `wasm` | the vendored c-kzg and blst sources, unmodified, as WebAssembly behind a worker pool | browsers, Bun, Deno, Node.js; single-threaded in edge runtimes |
| `native` | the same sources behind an asynchronous Node-API addon | Node.js and Bun, where a prebuilt file fits |

```js
import { createKzg } from "./src/index.mjs";

const kzg = await createKzg();
const { commitments, cellProofs, versionedHashes } = await kzg.createSidecar(blobs, { signal, onProgress });
```

All ten c-kzg functions are there under their usual names and return promises. `createEngine()` gives the same functions
synchronously, for runtimes without workers.

## How it works

- **No cryptography was written.** `wasm/exports.c` and `native/async_addon.cc` only pass pointers to public c-kzg functions.
- **The slow start is moved to build time.** Loading the trusted setup processes 8,192 curve points, which takes
  WebAssembly about ten seconds. `scripts/build-image.mjs` does it once and stores the finished linear memory. At run
  time an instance adopts that image after a SHA-256 check. `test/module.test.mjs` proves that the module keeps no other
  state.
- **Every worker starts from the same image**, so starting one costs a memory copy. That also makes real cancellation
  possible: an abort stops the worker in the middle of a proof, and a fresh one takes its place.
- **Verification batches are cut into shards.** Any shard error rejects the call, so the answer is the one that a single
  batch gives.
- **Urgent calls overtake bulk proof work**, with a limit that keeps bulk work moving.
- **No cross-origin isolation is needed.** Workers share no memory, so the page needs no COOP or COEP header.

## Build and run

You need Node.js 22, a C++ compiler for the comparison addons, and Zig as the WebAssembly compiler
(`pip install --target <dir> ziglang==0.17.1` provides one; set `ZIG` to it).

```sh
CKZG=lib/voltaire/lib/c-kzg-4844
cd experiments/PORT-4443
npm install --ignore-scripts
node scripts/build-wasm.mjs --ckzg ../../$CKZG
node scripts/build-image.mjs --precompute 0,4
node scripts/build-native.mjs --ckzg ../../$CKZG --addon-api node_modules/node-addon-api

node demo/server.mjs            # open the printed address and press the button

# The consensus fixtures are not vendored; take tests/ from ethereum/c-kzg-4844.
CKZG_FIXTURES=<c-kzg-4844>/tests npm test
node bench/compare.mjs --passes 2
node bench/browser.mjs          # needs Playwright and its Chromium
```

Tests skip a runtime that is not installed. `BUN`, `DENO` and `WORKERD` can point at a binary.

## Results

Measured on 25 December 2026 on a shared 4-core Intel Xeon at 2.30 GHz (Linux x64, glibc). Other jobs ran at the same time
(1-minute load 1.6–11.2), so read the ranges as well as the medians. Two passes that ran while
the machine was known to be overloaded were left out and repeated. Every backend returned identical bytes in every run.

**Six blobs to a sidecar in Chromium 159**, 4 workers, files served from localhost with a strict content security policy:

| | runs | ready | six blobs | longest freeze |
| --- | --- | --- | --- | --- |
| this pool, first visit | 3 | 197 ms (146–262) | 4.8 s (3.8–5.8) | 37 ms (33–55) |
| this pool, image already in the browser cache | 3 | 61 ms (57–97) | 4.6 s (3.8–4.8) | 34 ms (27–36) |
| this pool, `precompute: 4` | 3 | 402 ms (249–422) | 4.3 s (3.6–4.4) | 51 ms (40–58) |
| `kzg-wasm` 1.0.0 as documented | 3 | 14.9 s (14.7–15.6) | 17.2 s (16.8–18.9) | 17.2 s (16.8–18.9) |
| `kzg-wasm` 1.0.0 moved into a worker | 3 | 14.7 s (13.4–15.7) | 16.9 s (16.7–19.0) | 130 ms (126–149) |

"Ready" is the time from the call to a usable instance. "Longest freeze" is the longest gap between two animation frames in
the whole run. c-kzg itself has no row: bundling it for a browser fails with 5 errors, the first being `Could not resolve "fs"`.

**The same job in Node.js 22**, with an HTTP server in the same process answering a separate client process:

| | rounds | ready | six blobs | request p99 | memory |
| --- | --- | --- | --- | --- | --- |
| today's binding | 6 | 2.2 s (1.8–2.5) | 2.5 s (2.0–2.9) | 2.8 s (2.4–2.8) | 73 MB |
| today's binding, `precompute` 8 | 6 | 3.0 s (2.6–3.7) | 1.6 s (1.4–2.5) | 1.6 s (1.5–2.5) | 172 MB |
| today's binding, yielding between calls | 6 | 2.2 s (2.1–2.4) | 2.3 s (2.0–2.8) | 2.6 s (2.0–2.7) | 72 MB |
| today's binding, one copy per worker thread | 6 | 3.2 s (2.5–4.1) | 1.2 s (0.73–1.3) | 9 ms (7–13) | 136 MB |
| asynchronous addon in `native/` | 12 | 2.0 s (1.8–2.5) | 1.0 s (0.64–1.4) | 12 ms (6–19) | 78 MB |
| asynchronous addon, `precompute` 8 | 6 | 2.5 s (2.4–3.9) | 0.69 s (0.56–1.1) | 10 ms (9–18) | 178 MB |
| `@crate-crypto/node-eth-kzg` 0.10.0 | 6 | 1.7 s (1.7–1.9) | 1.0 s (0.61–1.2) | 12 ms (7–13) | 78 MB |
| this WebAssembly pool | 6 | 153 ms (118–233) | 7.1 s (3.5–10.4) | 11 ms (6–19) | 216 MB |
| this WebAssembly pool, `precompute` 4 | 6 | 216 ms (203–334) | 6.3 s (4.3–7.6) | 11 ms (7–16) | 301 MB |
| `kzg-wasm` 1.0.0 | 3 | 14.4 s (13.9–16.5) | 15.9 s (15.4–17.9) | 15.7 s (15.3–19.6) | 83 MB |

**What this says**

- In Node.js the best engine is native, not WebAssembly. An asynchronous addon beats today's binding on time and removes the
  freeze. `@crate-crypto/node-eth-kzg` already ships that, with prebuilt files for glibc Linux, macOS and Windows on x64 and
  arm64. **A Node.js server needs nothing from this experiment today.**
- In a browser the pool is about 3.5 times as fast as the published `kzg-wasm`, even when that runs in a worker, and it is
  ready in well under a second instead of 15 seconds. Its slowest run was still about 2.9 times as fast as the fastest `kzg-wasm` run.
- The price is the download: 3.45 MB compressed, against 0.52 MB for `kzg-wasm`. On this machine the pool is ready later
  than `kzg-wasm` on connections slower than about 1.6 Mbit/s. This is computed from the sizes and times above, not measured.
- Yielding between calls does not help today's binding. Each call holds the event loop for one whole blob, and a new
  connection probably needs several turns of the loop.

**Installing `c-kzg` 4.1.0 on Linux x64**

| how | install | `require("c-kzg")` |
| --- | --- | --- |
| npm, with Python and a C++ compiler (vendored source) | succeeds, compiles for several seconds | works |
| npm, without Python and a compiler | fails, asks for Python | – |
| pnpm 10.28, defaults | succeeds, build script ignored | fails, no bindings file |
| Bun 1.4.5, defaults | succeeds, postinstall blocked | fails, no bindings file |
| npm `--ignore-scripts` | succeeds | fails, no bindings file |

This package installs with scripts disabled. Vite 8.4.6 bundled it without configuration, and the bundle ran in Chromium.

**Checks**

- All 325 consensus fixtures pass on today's binding, the asynchronous addon, the pool with both shipped images, and the
  synchronous engine.
- Node.js, Bun, Deno (read permission only) and workerd, the Cloudflare Workers runtime, return the same bytes as today's
  binding for the test blobs. The full fixture set ran in Node.js only.
- Controls that must fail do: one flipped image bit is refused by its digest, and changes fixture results when forced in;
  reordered results and a dropped shard are noticed; the stall probe catches synchronous work.
- Every 20,000 `recoverCellsAndKzgProofs` calls that fail on a cell of the wrong length grow today's binding by about 21 MB,
  over 100,000 calls, because it leaks the index array. The asynchronous addon levels off. Upstream's main branch has the fix.

## Decision

**Keep the vendored binding as it is.** It is a copy of upstream `ethereum/c-kzg-4844` from between v2.1.1 and v2.1.2.
Changes belong upstream. No user of it was found in guillotine:

- The source archive of the base commit has no reference that builds, tests or imports it. It only travels along in the Zig package,
  which includes all of `lib/`.
- That archive leaves out `sdks/`, `.github/`, `test/`, `specs/`, `fixtures/` and `guillotine-cli/`. Read one by one, the TypeScript
  SDK's manifest, lockfile, build scripts and the sources its entry point reaches do not mention c-kzg, and neither do `ci.yml`,
  `release.yml`, `verify.yml` and `full-chain-revm-manual.yml`. The other files in those directories were not checked.

**Continue the browser and edge package as an experiment.** It makes a new product possible: a wallet or dapp that builds the
sidecar on the user's device. Adopt it only if all of these hold, and drop it if one fails:

1. 325 of 325 fixtures pass in every supported runtime, including Firefox and Safari.
2. Six blobs take at most 20 s on a mid-range phone, with no freeze above 100 ms.
3. On the same device it stays at least twice as fast as the best published browser package.
4. At least one wallet or dapp wants it, and accepts the download.

## Not measured, and limits

- Firefox, Safari, phones, macOS, Windows, ARM and musl (Alpine). Only workerd was run, not a Cloudflare deployment, whose
  CPU and memory limits may be too small for cell proofs.
- One blob is not split across cores, so a single blob gains nothing from the pool except a free main thread.
- Each worker holds its own copy of the setup: 7.8 MB, or 16.3 MB with `precompute: 4`.
- Digests use `crypto.subtle`, which browsers offer only on HTTPS and localhost.
- With the native engine an abort releases the caller, but the running job finishes. File and DNS work shares its threads.
- `precompute: 4` made no clear difference: its ranges overlap those of the default in Chromium and in Node.js. It does not justify
  its 6.3 MB larger download.
