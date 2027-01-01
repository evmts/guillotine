// The published kzg-wasm package behind one hand-written worker: what a careful
// browser developer can reach today.
import { loadKZG } from "../dist/kzg-wasm/js/bundle.js";

let kzg;
globalThis.addEventListener("message", async ({ data }) => {
  if (data.precompute !== undefined) {
    kzg = await loadKZG(data.precompute);
    return globalThis.postMessage("ready");
  }
  const commitments = data.blobs.map((blob) => kzg.blobToKZGCommitment(blob));
  const cellProofs = data.blobs.flatMap((blob) => kzg.computeCellsAndKZGProofs(blob).proofs);
  return globalThis.postMessage({ commitments, cellProofs });
});
