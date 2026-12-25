// An edge worker: no file system, no threads, no runtime compilation of
// WebAssembly. It commits to the blob in the request body.
import { Engine } from "engine.mjs";
import module from "ckzg.wasm";
import packed from "setup.img.gz";

let engine;

async function open() {
  const stream = new Blob([packed]).stream().pipeThrough(new DecompressionStream("gzip"));
  const ready = await Engine.instantiate(module);
  ready.restore(new Uint8Array(await new Response(stream).arrayBuffer()));
  return ready;
}

export default {
  async fetch(request) {
    engine ??= await open();
    const blob = new Uint8Array(await request.arrayBuffer());
    const commitment = engine.blobToKzgCommitment(blob);
    const proof = engine.computeBlobKzgProof(blob, commitment);
    return Response.json({
      commitment: Array.from(commitment),
      proof: Array.from(proof),
      valid: engine.verifyBlobKzgProof(blob, commitment, proof),
    });
  },
};
