// One adapter per way of doing the same job: turn N blobs into N commitments and
// N x 128 cell proofs. Each returns { ready, sidecar(blobs), verify(...), close }.
import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import { Worker } from "node:worker_threads";
import { createKzg } from "../src/index.mjs";
import { loadAddon, path } from "../test/helpers.mjs";

const require = createRequire(import.meta.url);
const SETUP = path("../dist/trusted_setup.txt");

function need(name) {
  const addon = loadAddon(name);
  if (!addon) throw new Error(`dist/${name}.node is missing; run scripts/build-native.mjs`);
  return addon;
}

export const backends = {
  // Today: bindings/node.js/src/kzg.cxx, unmodified, called as its README shows.
  async baseline({ precompute }) {
    const kzg = need("baseline");
    kzg.loadTrustedSetup(precompute, SETUP);
    return {
      async sidecar(blobs) {
        const commitments = blobs.map((blob) => kzg.blobToKzgCommitment(blob));
        return { commitments, cellProofs: blobs.flatMap((blob) => kzg.computeCellsAndKzgProofs(blob)[1]) };
      },
      verify: async (...columns) => kzg.verifyCellKzgProofBatch(...columns),
      close() {},
    };
  },

  // Today, letting the event loop turn between calls.
  async "baseline-yield"({ precompute }) {
    const kzg = need("baseline");
    kzg.loadTrustedSetup(precompute, SETUP);
    const turn = () => new Promise((resolve) => setTimeout(resolve, 1));
    return {
      async sidecar(blobs) {
        const commitments = [];
        const cellProofs = [];
        for (const blob of blobs) {
          commitments.push(kzg.blobToKzgCommitment(blob));
          await turn();
          cellProofs.push(...kzg.computeCellsAndKzgProofs(blob)[1]);
          await turn();
        }
        return { commitments, cellProofs };
      },
      close() {},
    };
  },

  // Today, with the work a careful user adds: one addon instance per worker thread.
  async "baseline-threads"({ precompute, workers }) {
    const source = `
      const { parentPort, workerData } = require("node:worker_threads");
      const kzg = require(workerData.addon);
      kzg.loadTrustedSetup(workerData.precompute, workerData.setup);
      parentPort.on("message", ({ id, blob }) => {
        const commitment = kzg.blobToKzgCommitment(blob);
        parentPort.postMessage({ id, commitment, proofs: kzg.computeCellsAndKzgProofs(blob)[1] });
      });
      parentPort.postMessage({ ready: true });`;
    const workerData = { addon: path("../dist/baseline.node"), setup: SETUP, precompute };
    const threads = Array.from({ length: workers }, () => new Worker(source, { eval: true, workerData }));
    await Promise.all(threads.map((thread) => new Promise((resolve) => thread.once("message", resolve))));
    return {
      async sidecar(blobs) {
        const parts = new Array(blobs.length);
        let next = 0;
        await Promise.all(
          threads.map(async (thread) => {
            while (next < blobs.length) {
              const id = next++;
              parts[id] = await new Promise((resolve) => {
                thread.once("message", resolve);
                thread.postMessage({ id, blob: blobs[id] });
              });
            }
          }),
        );
        return { commitments: parts.map((p) => p.commitment), cellProofs: parts.flatMap((p) => p.proofs) };
      },
      close: () => threads.forEach((thread) => thread.terminate()),
    };
  },

  // Best improvement in the same stack: native/async_addon.cc on the libuv pool.
  async async({ precompute }) {
    const kzg = need("async");
    await kzg.loadTrustedSetup(precompute, SETUP);
    return {
      async sidecar(blobs) {
        const [commitments, cells] = await Promise.all([
          Promise.all(blobs.map((blob) => kzg.blobToKzgCommitment(blob))),
          Promise.all(blobs.map((blob) => kzg.computeCellsAndKzgProofs(blob))),
        ]);
        return { commitments, cellProofs: cells.flatMap(([, proofs]) => proofs) };
      },
      verify: (...columns) => kzg.verifyCellKzgProofBatch(...columns),
      close() {},
    };
  },

  // The candidate: c-kzg as WebAssembly behind a snapshot-started worker pool.
  async pool({ precompute, workers, snapshot }) {
    const kzg = await createKzg({ engine: "wasm", precompute, workers, snapshot });
    return {
      sidecar: (blobs) => kzg.createSidecar(blobs),
      verify: (...columns) => kzg.verifyCellKzgProofBatch(...columns),
      close: () => kzg.close(),
      kzg,
    };
  },

  // Published alternatives, for orientation.
  async "kzg-wasm"({ precompute }) {
    const { loadKZG } = await import("kzg-wasm");
    const kzg = await loadKZG(precompute);
    const hex = (value) => `0x${Buffer.from(value).toString("hex")}`;
    const bytes = (value) => new Uint8Array(Buffer.from(value.slice(2), "hex"));
    return {
      async sidecar(blobs) {
        const inputs = blobs.map(hex);
        return {
          commitments: inputs.map((blob) => bytes(kzg.blobToKZGCommitment(blob))),
          cellProofs: inputs.flatMap((blob) => kzg.computeCellsAndKZGProofs(blob).proofs.map(bytes)),
        };
      },
      close() {},
    };
  },
  async "eth-kzg"({ precompute }) {
    const { DasContextJs } = require("@crate-crypto/node-eth-kzg");
    const kzg = DasContextJs.create({ usePrecomp: precompute > 0 });
    return {
      async sidecar(blobs) {
        const [commitments, cells] = await Promise.all([
          Promise.all(blobs.map((blob) => kzg.asyncBlobToKzgCommitment(blob))),
          Promise.all(blobs.map((blob) => kzg.asyncComputeCellsAndKzgProofs(blob))),
        ]);
        return { commitments, cellProofs: cells.flatMap(({ proofs }) => proofs) };
      },
      close() {},
    };
  },
};

export const available = (name) =>
  !(name.startsWith("baseline") || name === "async") ||
  existsSync(path(`../dist/${name === "async" ? "async" : "baseline"}.node`));
