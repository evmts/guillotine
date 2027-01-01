// Measures a sidecar build in Chromium, served like an ordinary site: strict
// content security policy and no cross-origin isolation headers.
//
//   node bench/browser.mjs [--blobs 6] [--workers 4] [--precompute 0] [--kinds pool,pool-revisit,main-thread,kzg-wasm,kzg-wasm-worker]
import { copyFileSync, mkdirSync } from "node:fs";
import { createRequire } from "node:module";
import { parseArgs } from "node:util";
import { build } from "esbuild";
import { serve } from "../demo/server.mjs";
import { digest, loadAddon, makeBlob, path } from "../test/helpers.mjs";

const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT ?? "playwright");
const { values } = parseArgs({
  options: {
    blobs: { type: "string", default: "6" },
    workers: { type: "string", default: "4" },
    precompute: { type: "string", default: "0" },
    passes: { type: "string", default: "1" },
    kinds: { type: "string", default: "pool,pool-revisit,main-thread,kzg-wasm,kzg-wasm-worker" },
  },
});
const options = { blobs: Number(values.blobs), workers: Number(values.workers), precompute: Number(values.precompute) };

// Today's binding cannot be bundled for a browser at all. Set CKZG_PACKAGE to an
// installed c-kzg package to record how that fails.
if (process.env.CKZG_PACKAGE) {
  try {
    await build({
      stdin: { contents: `import * as kzg from ${JSON.stringify(process.env.CKZG_PACKAGE)}; console.log(kzg)`, resolveDir: path("..") },
      bundle: true, platform: "browser", write: false, logLevel: "silent",
    });
    console.log("c-kzg bundled for the browser");
  } catch (error) {
    console.log(`c-kzg in a browser bundle: ${error.errors.length} errors, first: ${error.errors[0].text.split("\n")[0]}`);
  }
}
await build({
  entryPoints: [path("../node_modules/kzg-wasm/dist/browser/index.js")],
  bundle: true, format: "esm", platform: "browser", outfile: path("../dist/kzg-wasm/js/bundle.js"),
  external: ["node:fs/promises", "node:url", "node:path", "fs", "path", "url"], logLevel: "error",
});
// The package looks for its module at ../wasm/ next to the script.
mkdirSync(path("../dist/kzg-wasm/wasm"), { recursive: true });
copyFileSync(path("../node_modules/kzg-wasm/dist/wasm/kzg.wasm"), path("../dist/kzg-wasm/wasm/kzg.wasm"));

const addon = loadAddon("baseline");
let expected;
if (addon) {
  addon.loadTrustedSetup(0, path("../dist/trusted_setup.txt"));
  const blobs = Array.from({ length: options.blobs }, (_, index) => makeBlob(`bench-${index}`));
  const commitments = blobs.map((blob) => addon.blobToKzgCommitment(blob));
  expected = digest([...commitments, ...blobs.flatMap((blob) => addon.computeCellsAndKzgProofs(blob)[1])]).slice(0, 16);
}

const { server, origin } = await serve();
const browser = await chromium.launch();
console.log(`Chromium ${browser.version()}, expected digest ${expected ?? "unknown (no baseline.node)"}`);
const context = await browser.newContext();
let failed = false;
for (let pass = 0; pass < Number(values.passes); pass++) {
  for (const kind of values.kinds.split(",")) {
    const page = await context.newPage();
    page.on("pageerror", (error) => console.log(`page error: ${error.message}`));
    await page.goto(`${origin}/bench/browser-page.html`);
    await page.waitForFunction(() => window.ready === true);
    try {
      const result = await page.evaluate(([name, given]) => window.measure(name, given), [kind, options]);
      const correct = expected === undefined || result.digest === expected;
      failed ||= !correct;
      console.log(JSON.stringify({ kind, ...options, ...result, correct }));
    } catch (error) {
      failed = true;
      console.log(JSON.stringify({ kind, error: error.message.split("\n")[0] }));
    }
    await page.close();
  }
}
await browser.close();
server.close();
process.exitCode = failed ? 1 : 0;
