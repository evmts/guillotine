// Keccak-256 from the established hash-wasm package. Nothing here implements a hash.
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

/** @param {string} [modules] directory that holds node_modules; defaults to this experiment */
export async function keccak(modules = process.env.EVM2WASM_MODULES ?? fileURLToPath(new URL("..", import.meta.url))) {
  const hash = await createRequire(resolve(modules, "package.json"))("hash-wasm").createKeccak(256);
  return (bytes) => { hash.init(); hash.update(bytes); return hash.digest("binary"); };
}
