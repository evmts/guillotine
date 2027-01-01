// Everything that needs Node.js built-ins. Bundlers for the browser replace this
// module with node.browser.mjs, see package.json.
import { abortError, KzgError } from "./engine.mjs";

export async function readFileUrl(url) {
  const { readFile } = await import("node:fs/promises");
  return new Uint8Array(await readFile(url));
}

// Every pool in this thread shares one addon instance and one setup, so the first
// caller's precompute value stands.
let loading;

/** The addon with a loaded setup, or undefined where no addon fits this runtime. */
export async function openAddon(precompute = 0) {
  if (typeof process === "undefined" || !import.meta.url.startsWith("file:")) return undefined;
  const { existsSync } = await import("node:fs");
  const { createRequire } = await import("node:module");
  const { fileURLToPath } = await import("node:url");
  const file = (name) => fileURLToPath(new URL(`../dist/${name}`, import.meta.url));
  if (!existsSync(file("async.node"))) return undefined;
  let addon;
  try {
    addon = createRequire(import.meta.url)(file("async.node"));
  } catch (error) {
    // Built for another platform or libc, or refused by Deno's permissions: the
    // WebAssembly engine takes over. Anything else is a real fault.
    if (error.code === "ERR_DLOPEN_FAILED" || error.name === "NotCapable") return undefined;
    throw error;
  }
  loading ??= addon.loadTrustedSetup(precompute, file("trusted_setup.txt"));
  await loading;
  return addon;
}

export async function startThread() {
  const { Worker } = await import("node:worker_threads");
  // Without execArgv, flags such as --input-type reach the worker and break it.
  const worker = new Worker(new URL("./worker.node.mjs", import.meta.url), { execArgv: [] });
  return {
    post: (message, transfer) => worker.postMessage(message, transfer),
    onMessage: (listener) => worker.on("message", listener),
    onFailure: (listener) => {
      worker.on("error", (error) => listener(error.message));
      worker.on("exit", (code) => listener(`worker exited with code ${code}`));
    },
    stop: () => worker.terminate(),
    // An idle pool must not keep a Node.js process alive.
    hold: (busy) => (busy ? worker.ref() : worker.unref()),
  };
}

/** The job interface of KzgPool, backed by native/async_addon.cc on the libuv thread pool. */
export class NativePool {
  #addon;
  #closed = false;

  constructor(addon, size) {
    this.#addon = addon;
    this.size = size;
    this.workers = size;
  }

  submit(method, args, { signal }) {
    if (this.#closed) return Promise.reject(new KzgError("The KZG pool is closed", "POOL_CLOSED"));
    if (signal?.aborted) return Promise.reject(abortError(signal));
    // A thread-pool job cannot be stopped; an abort only releases the caller.
    return new Promise((resolve, reject) => {
      const onAbort = () => reject(abortError(signal));
      signal?.addEventListener("abort", onAbort, { once: true });
      this.#call(method, args)
        .then(resolve, (error) => reject(error instanceof TypeError ? error : NativePool.#wrap(error)))
        .finally(() => signal?.removeEventListener("abort", onAbort));
    });
  }

  close() {
    this.#closed = true;
  }

  async #call(method, args) {
    if (method !== "sidecar") return this.#addon[method](...args);
    const [commitment, [, proofs]] = await Promise.all([
      this.#addon.blobToKzgCommitment(...args),
      this.#addon.computeCellsAndKzgProofs(...args),
    ]);
    return { commitment, proofs };
  }

  static #wrap(error) {
    return new KzgError(error.message, /C_KZG_\w+$/.exec(error.message)?.[0] ?? "C_KZG_ERROR");
  }
}
