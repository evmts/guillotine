import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

export const BYTES_PER_BLOB = 131072;
export const path = (relative) => fileURLToPath(new URL(relative, import.meta.url));

/** A valid, incompressible blob that is the same on every run and in every backend. */
export function makeBlob(seed) {
  const blob = new Uint8Array(BYTES_PER_BLOB);
  for (let index = 0; index < 4096; index++) {
    const element = createHash("sha256").update(`${seed}:${index}`).digest();
    element[0] &= 0x3f; // keeps the element below the field modulus
    blob.set(element, index * 32);
  }
  return blob;
}

export const digest = (parts) => {
  const hash = createHash("sha256");
  parts.forEach((part) => hash.update(part));
  return hash.digest("hex");
};

export function median(values) {
  const sorted = [...values].sort((a, b) => a - b);
  const middle = sorted.length >> 1;
  return sorted.length % 2 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2;
}

export function loadAddon(name) {
  const file = path(`../dist/${name}.node`);
  if (!existsSync(file)) return undefined;
  return createRequire(import.meta.url)(file);
}
