// Exposes window.measure(kind, options) to bench/browser.mjs.
import { createEngine, createKzg, exportSnapshot } from "../src/index.mjs";

const CACHE = "ckzg-snapshot-v1";
const hex = (bytes) => `0x${Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("")}`;
const fromHex = (text) => Uint8Array.from(text.slice(2).match(/../g), (pair) => Number.parseInt(pair, 16));
const load = async (index) => new Uint8Array(await (await fetch(`/blob/${index}`)).arrayBuffer());

async function saved() {
  const cache = await caches.open(CACHE);
  const response = await cache.match("/snapshot");
  if (!response) return undefined;
  return { digest: response.headers.get("x-digest"), image: new Uint8Array(await response.arrayBuffer()) };
}

const kinds = {
  // The candidate, first visit: download the finished image, then keep a copy for later.
  async pool({ workers, precompute }) {
    const kzg = await createKzg({ workers, precompute });
    const { image, digest } = await exportSnapshot(kzg);
    const cache = await caches.open(CACHE);
    await cache.put("/snapshot", new Response(image, { headers: { "x-digest": digest } }));
    return (blobs) => kzg.createSidecar(blobs);
  },
  // The candidate, later visit: the snapshot comes from Cache Storage.
  async "pool-revisit"({ workers }) {
    const kzg = await createKzg({ workers, snapshot: await saved() });
    return (blobs) => kzg.createSidecar(blobs);
  },
  // Control: the same WebAssembly on the main thread must be caught as a freeze.
  async "main-thread"({ precompute }) {
    const engine = await createEngine({ precompute, snapshot: await saved() });
    return async (blobs) => ({
      commitments: blobs.map((blob) => engine.blobToKzgCommitment(blob)),
      cellProofs: blobs.flatMap((blob) => engine.computeCellsAndKzgProofs(blob)[1]),
    });
  },
  // What npm offers a browser developer today, bundled with esbuild.
  async "kzg-wasm"({ precompute }) {
    const { loadKZG } = await import("../dist/kzg-wasm/js/bundle.js");
    const kzg = await loadKZG(precompute);
    return async (blobs) => {
      const inputs = blobs.map(hex);
      return {
        commitments: inputs.map((blob) => fromHex(kzg.blobToKZGCommitment(blob))),
        cellProofs: inputs.flatMap((blob) => kzg.computeCellsAndKZGProofs(blob).proofs.map(fromHex)),
      };
    };
  },
  async "kzg-wasm-worker"({ precompute }) {
    const worker = new Worker(new URL("./kzg-wasm-worker.mjs", import.meta.url), { type: "module" });
    const ask = (message) =>
      new Promise((resolve, reject) => {
        worker.addEventListener("message", ({ data }) => resolve(data), { once: true });
        worker.addEventListener("error", (event) => reject(new Error(event.message)), { once: true });
        worker.postMessage(message);
      });
    await ask({ precompute });
    return async (blobs) => {
      const { commitments, cellProofs } = await ask({ blobs: blobs.map(hex) });
      return { commitments: commitments.map(fromHex), cellProofs: cellProofs.map(fromHex) };
    };
  },
};

// Longest time between two animation frames while `work` runs.
async function watchFrames(work) {
  let longest = 0;
  let frames = 0;
  let last = performance.now();
  let running = true;
  const tick = () => {
    const now = performance.now();
    longest = Math.max(longest, now - last);
    last = now;
    frames++;
    if (running) requestAnimationFrame(tick);
  };
  requestAnimationFrame(tick);
  const begin = performance.now();
  const value = await work();
  const ms = performance.now() - begin;
  // One more frame, so a freeze that ends with the work is still seen.
  await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
  running = false;
  return { value, ms, longest, frames };
}

window.measure = async (kind, options) => {
  const blobs = await Promise.all(Array.from({ length: options.blobs }, (_, index) => load(index)));
  const setup = await watchFrames(() => kinds[kind](options));
  const build = await watchFrames(() => setup.value(blobs));
  const { commitments, cellProofs } = build.value;
  const flat = new Uint8Array(48 * (commitments.length + cellProofs.length));
  [...commitments, ...cellProofs].forEach((item, index) => flat.set(item, index * 48));
  const digest = hex(new Uint8Array(await crypto.subtle.digest("SHA-256", flat))).slice(2, 18);
  return {
    setupMs: Math.round(setup.ms),
    setupLongestFrame: Math.round(setup.longest),
    buildMs: Math.round(build.ms),
    buildLongestFrame: Math.round(build.longest),
    frames: build.frames,
    digest,
    isolated: crossOriginIsolated,
  };
};
window.ready = true;
