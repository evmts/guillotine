// The same files must give the same bytes in every runtime that is installed.
// Set BUN, DENO or WORKERD to a binary to override the lookup.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createRequire } from "node:module";
import { test } from "node:test";
import { digest, loadAddon, makeBlob, path } from "./helpers.mjs";

const require = createRequire(import.meta.url);
const addon = loadAddon("baseline");
const skip = addon ? false : "dist/baseline.node is not built";
if (addon) addon.loadTrustedSetup(0, path("../dist/trusted_setup.txt"));

function locate(name, variable) {
  if (process.env[variable]) return process.env[variable];
  try {
    return require(name).default ?? require(name);
  } catch {
    return undefined;
  }
}
const found = (command) => command && spawnSync(command, ["--version"], { encoding: "utf8" }).status === 0;
const deno = process.env.DENO ?? "deno";
const workerd = locate("workerd", "WORKERD");

const runtimes = {
  "Node.js, WebAssembly": [process.execPath, ["test/smoke.mjs", "wasm"]],
  "Node.js, prebuilt addon": [process.execPath, ["test/smoke.mjs", "native"]],
  "Bun, WebAssembly": [process.env.BUN ?? "bun", ["test/smoke.mjs", "wasm"]],
  "Bun, prebuilt addon": [process.env.BUN ?? "bun", ["test/smoke.mjs", "native"]],
  "Deno with read access only": [deno, ["run", "--allow-read", "--no-lock", "test/smoke.mjs"]],
};

for (const [name, [command, args]] of Object.entries(runtimes)) {
  test(`${name} matches today's binding`, { skip: skip || (found(command) ? false : `${command} is not installed`) }, () => {
    const blobs = [0, 1].map((index) => makeBlob(`smoke-${index}`));
    const commitments = blobs.map((blob) => addon.blobToKzgCommitment(blob));
    const proofs = blobs.flatMap((blob) => addon.computeCellsAndKzgProofs(blob)[1]);
    const run = spawnSync(command, args, { cwd: path(".."), encoding: "utf8", timeout: 120_000 });
    assert.equal(run.status, 0, run.stderr);
    const result = JSON.parse(run.stdout.trim().split("\n").at(-1));
    assert.equal(result.digest, digest([...commitments, ...proofs]));
    assert.equal(result.valid, true);
    assert.equal(result.forged, false);
    console.log(`${name}: ${result.engine} engine ready in ${result.readyMs} ms`);
  });
}

test("workerd, the Cloudflare Workers runtime, matches today's binding", { skip: skip || (found(workerd) ? false : "workerd is not installed") }, async () => {
  const server = spawn(workerd, ["serve", path("./edge/config.capnp")], { stdio: ["ignore", "inherit", "inherit"] });
  try {
    const blob = makeBlob("edge");
    let response;
    for (let attempt = 0; attempt < 50 && !response; attempt++) {
      await new Promise((resolve) => setTimeout(resolve, 200));
      response = await fetch("http://127.0.0.1:44430/", { method: "POST", body: blob }).catch(() => undefined);
    }
    assert.equal(response?.status, 200);
    const { commitment, proof, valid } = await response.json();
    const expected = addon.blobToKzgCommitment(blob);
    assert.deepEqual(Buffer.from(commitment), Buffer.from(expected));
    assert.deepEqual(Buffer.from(proof), Buffer.from(addon.computeBlobKzgProof(blob, expected)));
    assert.equal(valid, true);
  } finally {
    server.kill();
  }
});
