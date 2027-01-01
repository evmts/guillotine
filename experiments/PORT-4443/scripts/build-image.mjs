// Runs the slow trusted-setup load once, at build time, and stores the finished
// memory so that no user has to wait for it.
//
//   node scripts/build-image.mjs [--precompute 0,4]
//
// The load is deterministic: rerun this on any machine or JavaScript engine and
// compare the digests in dist/images.json to audit a published image.
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { gzipSync } from "node:zlib";
import { Engine } from "../src/engine.mjs";

const { values } = parseArgs({ options: { precompute: { type: "string", default: "0" } } });
const file = (name) => fileURLToPath(new URL(`../dist/${name}`, import.meta.url));
const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");

const wasm = readFileSync(file("ckzg.wasm"));
const setup = new Uint8Array(readFileSync(file("trusted_setup.bin")));
const manifestFile = file("images.json");
const manifest = { wasm: sha256(wasm), trustedSetup: sha256(setup), images: {} };
if (existsSync(manifestFile)) {
  const previous = JSON.parse(readFileSync(manifestFile, "utf8"));
  // An image only fits the exact module that made it.
  if (previous.wasm === manifest.wasm && previous.trustedSetup === manifest.trustedSetup) manifest.images = previous.images;
}

for (const precompute of values.precompute.split(",").map(Number)) {
  const engine = await Engine.instantiate(wasm);
  const start = performance.now();
  engine.loadTrustedSetup(setup, precompute);
  const image = engine.snapshot();
  const packed = gzipSync(image, { level: 9 });
  const name = `setup.p${precompute}.img.gz`;
  writeFileSync(file(name), packed);
  manifest.images[precompute] = { file: name, digest: sha256(image), bytes: image.length };
  console.log(
    `precompute ${precompute}: ${Math.round(performance.now() - start)} ms, image ${image.length}, packed ${packed.length}, sha256 ${manifest.images[precompute].digest}`,
  );
}
writeFileSync(manifestFile, `${JSON.stringify(manifest, null, 2)}\n`);
