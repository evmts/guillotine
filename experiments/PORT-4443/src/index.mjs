// c-kzg for any JavaScript runtime. No compiler and no install script.
//
//   const kzg = await createKzg();
//   const sidecar = await kzg.createSidecar(blobs);
//
// Two ways in:
//   createKzg()    promises; a worker pool, so nothing blocks the calling thread
//   createEngine() synchronous, one thread, for runtimes without workers
import { Engine, KzgError } from "./engine.mjs";
import { NativePool, openAddon, readFileUrl } from "./node.mjs";
import { Kzg, KzgPool } from "./pool.mjs";

export * from "./constants.mjs";
export { Engine, Kzg, KzgError };

const MAX_DEFAULT_WORKERS = 8;
const ENGINES = ["auto", "native", "wasm"];

// Each URL is spelled out so that bundlers can find and copy the file.
const ASSETS = {
  wasm: new URL("../dist/ckzg.wasm", import.meta.url),
  setup: new URL("../dist/trusted_setup.bin", import.meta.url),
  manifest: new URL("../dist/images.json", import.meta.url),
  images: {
    0: new URL("../dist/setup.p0.img.gz", import.meta.url),
    4: new URL("../dist/setup.p4.img.gz", import.meta.url),
  },
};

async function readUrl(url) {
  // Node.js cannot fetch file: URLs.
  if (url.protocol === "file:") return readFileUrl(url);
  const response = await fetch(url);
  if (!response.ok) throw new KzgError(`Could not load ${url}: HTTP ${response.status}`, "ASSET");
  return new Uint8Array(await response.arrayBuffer());
}

async function gunzip(bytes) {
  const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"));
  return new Uint8Array(await new Response(stream).arrayBuffer());
}

export async function sha256(bytes) {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  return Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

/**
 * A snapshot decides every later result, so an image from outside this process
 * must match the digest that was recorded when it was made.
 */
async function openSnapshot({ image, digest } = {}) {
  if (!(image instanceof Uint8Array) || typeof digest !== "string") {
    throw new TypeError("Expected snapshot to be { image: Uint8Array, digest: string }");
  }
  if ((await sha256(image)) !== digest) throw new KzgError("Snapshot digest mismatch", "SNAPSHOT");
  return image;
}

async function shippedSnapshot(precompute) {
  const url = ASSETS.images[precompute];
  if (!url) return undefined;
  const [manifest, packed] = await Promise.all([readUrl(ASSETS.manifest), readUrl(url)]);
  const { digest } = JSON.parse(new TextDecoder().decode(manifest)).images[precompute];
  return openSnapshot({ image: await gunzip(packed), digest });
}

// What an engine starts from: a finished image if there is one, else the raw setup.
async function prepare({ precompute = 0, trustedSetup, wasm, snapshot }) {
  const compile = async () =>
    wasm instanceof WebAssembly.Module ? wasm : WebAssembly.compile(wasm ?? (await readUrl(ASSETS.wasm)));
  const image = async () => {
    if (snapshot) return openSnapshot(snapshot);
    // Shipped images fit only the shipped module and the Ethereum mainnet setup.
    return trustedSetup || wasm ? undefined : shippedSnapshot(precompute);
  };
  const [module, ready] = await Promise.all([compile(), image()]);
  if (ready) return { module, snapshot: ready };
  return { module, precompute, setup: trustedSetup ?? (await readUrl(ASSETS.setup)) };
}

export async function createKzg({ workers, engine = "auto", ...source } = {}) {
  if (!ENGINES.includes(engine)) throw new TypeError(`Expected engine to be one of ${ENGINES.join(", ")}`);
  const size = workers ?? Math.min(globalThis.navigator?.hardwareConcurrency ?? 1, MAX_DEFAULT_WORKERS);
  if (!Number.isInteger(size) || size < 1) throw new TypeError("Expected workers to be a positive integer");

  const custom = source.trustedSetup || source.wasm || source.snapshot;
  const addon = engine === "wasm" || (engine === "auto" && custom) ? undefined : await openAddon(source.precompute);
  if (addon) return new Kzg(new NativePool(addon, size), "native");
  if (engine === "native") throw new KzgError("No native addon for this platform", "ASSET");
  return new Kzg(await KzgPool.create({ ...(await prepare(source)), size }), "wasm");
}

/** The memory image of a running pool, ready to store and to pass back later. */
export async function exportSnapshot(kzg) {
  if (kzg.engine !== "wasm") throw new KzgError("Only the WebAssembly engine has a snapshot", "SNAPSHOT");
  const image = new Uint8Array(kzg.pool.snapshot);
  return { image, digest: await sha256(image) };
}

export async function createEngine(source = {}) {
  const { module, snapshot, setup, precompute } = await prepare(source);
  const engine = await Engine.instantiate(module);
  if (snapshot) engine.restore(snapshot);
  else engine.loadTrustedSetup(setup, precompute);
  return engine;
}
