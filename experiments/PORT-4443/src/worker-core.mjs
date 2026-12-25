// Runs one Engine behind a message port. worker.mjs and worker.node.mjs connect
// it to a Web Worker (browser, Bun, Deno) and to a Node.js worker thread.
import { Engine } from "./engine.mjs";

let engine;

const unpack = (value) =>
  value?.flat instanceof Uint8Array
    ? Array.from({ length: value.count }, (_, i) => value.flat.subarray(i * value.size, (i + 1) * value.size))
    : value;

const operations = {
  // Everything an EIP-7594 blob transaction needs for one blob, in one round trip.
  sidecar(blob) {
    const commitment = engine.blobToKzgCommitment(blob);
    return { commitment, proofs: engine.computeProofs(blob) };
  },
};

function buffersOf(value, found = new Set()) {
  if (value instanceof Uint8Array) found.add(value.buffer);
  else if (value && typeof value === "object") Object.values(value).forEach((item) => buffersOf(item, found));
  return found;
}

const handlers = {
  async boot({ module, setup, precompute, snapshot, shared }) {
    engine = await Engine.instantiate(module);
    if (snapshot) {
      engine.restore(snapshot);
      return { memoryBytes: engine.memoryBytes };
    }
    engine.loadTrustedSetup(setup, precompute);
    return { memoryBytes: engine.memoryBytes, snapshot: engine.snapshot({ shared }) };
  },
  run({ method, args }) {
    const inputs = args.map(unpack);
    return operations[method] ? operations[method](...inputs) : engine[method](...inputs);
  },
};

export async function receive(data, post) {
  const { id, type } = data;
  try {
    const result = await handlers[type](data);
    const transfer = [...buffersOf(result)].filter((buffer) => buffer instanceof ArrayBuffer);
    post({ id, result }, transfer);
  } catch (error) {
    // A trap leaves the instance in an unknown state; the pool must replace it.
    const fatal = error instanceof WebAssembly.RuntimeError || error instanceof RangeError || type === "boot";
    post({ id, error: { name: error.name, message: error.message, code: error.code, fatal } });
  }
}
