import { BYTES_PER_BLOB, createKzg } from "../src/index.mjs";

const $ = (id) => document.getElementById(id);
const hex = (bytes) => `0x${Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("")}`;

const started = performance.now();
const kzg = await createKzg();
$("status").textContent = `Ready after ${Math.round(performance.now() - started)} ms, up to ${kzg.pool.size} workers.`;
$("build").disabled = false;

// Random data, because regular data has much cheaper proofs than a real blob.
function randomBlob() {
  const blob = new Uint8Array(BYTES_PER_BLOB);
  for (let offset = 0; offset < blob.length; offset += 32) {
    crypto.getRandomValues(blob.subarray(offset, offset + 32));
    blob[offset] &= 0x3f; // keeps the field element below the modulus
  }
  return blob;
}

let controller;
$("cancel").addEventListener("click", () => controller?.abort());
$("build").addEventListener("click", async () => {
  const count = Math.min(6, Math.max(1, Number($("count").value) || 1));
  const blobs = Array.from({ length: count }, randomBlob);
  controller = new AbortController();
  $("build").disabled = true;
  $("cancel").disabled = false;
  $("progress").value = 0;
  $("status").textContent = `Building ${count * 128} cell proofs…`;
  const begin = performance.now();
  try {
    const sidecar = await kzg.createSidecar(blobs, {
      signal: controller.signal,
      onProgress: (finished, total) => ($("progress").value = finished / total),
    });
    $("status").textContent = `${sidecar.cellProofs.length} cell proofs in ${Math.round(performance.now() - begin)} ms.`;
    $("result").textContent = sidecar.versionedHashes.map(hex).join("\n");
  } catch (error) {
    $("status").textContent = error.name === "AbortError" ? "Cancelled." : `Failed: ${error.message}`;
  } finally {
    $("build").disabled = false;
    $("cancel").disabled = true;
  }
});
