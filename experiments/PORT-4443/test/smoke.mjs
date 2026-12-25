// The same program for Node.js, Bun and Deno. Prints a digest of real results.
//
//   node test/smoke.mjs [auto|wasm|native]
//   bun  test/smoke.mjs
//   deno run --allow-read test/smoke.mjs
import { createKzg } from "../src/index.mjs";
import { digest, makeBlob } from "./helpers.mjs";

const engine = globalThis.process?.argv?.[2] ?? "auto";
const blobs = [0, 1].map((index) => makeBlob(`smoke-${index}`));
const start = performance.now();
const kzg = await createKzg({ engine, workers: 2 });
const ready = performance.now() - start;
const { commitments, cellProofs } = await kzg.createSidecar(blobs);
const [cells, proofs] = await kzg.computeCellsAndKzgProofs(blobs[0]);
const valid = await kzg.verifyCellKzgProofBatch(Array(128).fill(commitments[0]), [...Array(128).keys()], cells, proofs);
const forged = await kzg.verifyCellKzgProofBatch(Array(128).fill(commitments[1]), [...Array(128).keys()], cells, proofs);
console.log(JSON.stringify({ engine: kzg.engine, readyMs: Math.round(ready), valid, forged, digest: digest([...commitments, ...cellProofs]) }));
kzg.close();
