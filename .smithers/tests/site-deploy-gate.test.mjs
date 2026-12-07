import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";

import { checkSite, validateSiteData } from "../../scripts/check-site-deploy.mjs";

const SCRIPT = resolve(import.meta.dirname, "..", "..", "scripts", "check-site-deploy.mjs");
const SHA = "a".repeat(64);

function siteData() {
  return {
    generated_at: "2026-12-06T06:48:00.000Z",
    engines: [{ id: "guillotine", name: "Guillotine", family: "guillotine" }],
    presets: [{ id: "all", label: "All", engines: ["guillotine"] }],
    wasm_engines: [{ id: "guillotine-wasm", name: "Guillotine WASM", wasm_bytes: 8 }],
    wasm_presets: [{ id: "wasm", engines: ["guillotine-wasm"] }],
    workloads: [{ name: "counter", file: "counter.json", ref_gas_used: 21000, ref_output_sha256: SHA }],
    bare_metal: { environment: {}, versions: {}, summaries: {}, verification: {}, results: {} }
  };
}

function makeSite(overrides = {}) {
  const dir = mkdtempSync(join(tmpdir(), "site-gate-"));
  mkdirSync(join(dir, "workloads"));
  mkdirSync(join(dir, "js"));
  const files = {
    "index.html": [
      "<!doctype html><html><head>",
      '<link rel="stylesheet" href="/styles.css?v=20261206-a1" />',
      '<link rel="preconnect" href="https://fonts.googleapis.com" />',
      "</head><body>",
      '<script src="/app.js?v=20261206-a1"></script>',
      '<script type="module" src="/js/lab.js"></script>',
      "<script>window.boot = () => 1;</script>",
      "</body></html>"
    ].join("\n"),
    "styles.css": "body { margin: 0 }\n",
    "app.js": 'const load = () => fetch("/site-data.json?v=20261206-a1");\nfetch("/api/health");\nnew Worker("/worker.js");\n',
    "worker.js": "self.onmessage = () => {};\n",
    "js/lab.js": "export const lab = 1;\n",
    "site-data.json": JSON.stringify(siteData()),
    "workloads/counter.json": "{}",
    ...overrides
  };
  for (const [name, body] of Object.entries(files)) {
    if (body !== null) writeFileSync(join(dir, name), body);
  }
  return dir;
}

function failuresOf(overrides, options) {
  const dir = makeSite(overrides);
  try {
    return checkSite(dir, options).failures;
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test("a healthy site passes every check", () => {
  assert.deepEqual(failuresOf({}), []);
});

test("a cache-buster regex that corrupts one line of app.js blocks the deploy", () => {
  // The incident: a regex rewrote a string literal mid-line and left it unterminated.
  const broken = 'const load = () => fetch("/site-data.json?v=20261206-a1);\nconst after = 1;\n';
  const failures = failuresOf({ "app.js": broken });
  assert.ok(failures.some((f) => f.check === "js" && f.file === "app.js" && /line\s*:?1/.test(f.message)), JSON.stringify(failures));
});

test("module scripts are checked as modules and inline scripts are checked", () => {
  assert.ok(failuresOf({ "js/lab.js": "export const = 1;\n" }).some((f) => f.check === "js" && f.file === "js/lab.js"));
  const html = '<html><body><script>function ( {</script><script src="/app.js"></script></body></html>';
  assert.ok(failuresOf({ "index.html": html }).some((f) => f.check === "js" && /inline/.test(f.message)));
});

test("invalid JSON and schema violations in site-data.json block the deploy", () => {
  assert.ok(failuresOf({ "site-data.json": '{"engines": [' }).some((f) => f.check === "json"));
  const data = siteData();
  delete data.workloads;
  data.presets[0].engines = ["ghost"];
  data.engines.push({ id: "guillotine", name: "Dup", family: "guillotine" });
  const failures = failuresOf({ "site-data.json": JSON.stringify(data) }).map((f) => f.message);
  assert.ok(failures.some((m) => m.includes("missing key `workloads`")), failures.join("|"));
  assert.ok(failures.some((m) => m.includes('unknown engines id "ghost"')), failures.join("|"));
  assert.ok(failures.some((m) => m.includes('repeats id "guillotine"')), failures.join("|"));
});

test("a workload that names a missing fixture file fails the data check", () => {
  const failures = failuresOf({ "workloads/counter.json": null });
  assert.ok(failures.some((f) => f.check === "data" && f.message.includes("workloads/counter.json")));
});

test("broken asset links are reported from HTML, CSS and JS", () => {
  assert.ok(failuresOf({ "styles.css": null }).some((f) => f.check === "links" && f.message.includes("/styles.css")));
  assert.ok(failuresOf({ "worker.js": null }).some((f) => f.check === "links" && f.message.includes("/worker.js")));
  const css = "body { background: url('img/missing.png') }\n";
  assert.ok(failuresOf({ "styles.css": css }).some((f) => f.check === "links" && f.message.includes("img/missing.png")));
});

test("a classic <script src> must be valid Script grammar, not a module or CommonJS", () => {
  assert.ok(failuresOf({ "app.js": "export const x = 1;\n" }).some((f) => f.check === "js" && f.file === "app.js"));
  assert.ok(failuresOf({ "app.js": "return;\n" }).some((f) => f.check === "js" && f.file === "app.js"));
  assert.deepEqual(failuresOf({ "worker.js": "export const lone = 1;\n" }), []);
});

test("fetch resolves against the page and static imports against the importing file", () => {
  const lab = 'import { helper } from "./helper.js";\nexport const lab = () => fetch("site-data.json").then(helper);\n';
  assert.deepEqual(failuresOf({ "js/lab.js": lab, "js/helper.js": "export const helper = (r) => r;\n" }), []);
  const missing = failuresOf({ "js/lab.js": lab });
  assert.ok(missing.some((f) => f.check === "links" && f.message.includes("./helper.js")), JSON.stringify(missing));
  const wrongBase = failuresOf({ "js/lab.js": 'export const lab = () => fetch("lab-data.json");\n', "js/lab-data.json": "{}" });
  assert.ok(wrongBase.some((f) => f.check === "links" && f.message.includes("lab-data.json")), JSON.stringify(wrongBase));
});

test("Worker routes are ignored by prefix and external URLs are never resolved", () => {
  const app = 'fetch("/METHODOLOGY.md?v=1");\nfetch("https://example.com/x.json");\n';
  assert.ok(failuresOf({ "app.js": app }).some((f) => f.message.includes("/METHODOLOGY.md")));
  assert.deepEqual(failuresOf({ "app.js": app }, { ignore: ["/METHODOLOGY.md"] }), []);
});

test("a malformed cache-buster token is reported", () => {
  const html = '<html><body><script src="/app.js?v=2026 12 06<x>"></script></body></html>';
  assert.ok(failuresOf({ "index.html": html }).some((f) => f.check === "version"));
});

test("dotenv files, empty assets and a missing index.html block the deploy", () => {
  assert.ok(failuresOf({ ".env.local": "TOKEN=abc\n" }).some((f) => f.check === "secrets" && f.file === ".env.local"));
  assert.ok(failuresOf({ "app.js": "" }).some((f) => f.check === "empty" && f.file === "app.js"));
  assert.ok(failuresOf({ "index.html": null }).some((f) => f.check === "empty" && f.file === "index.html"));
  assert.ok(failuresOf({ "site-data.json": null }, { requireData: true }).some((f) => f.check === "data"));
});

test("validateSiteData rejects a non-object and a bad sha256", () => {
  assert.deepEqual(validateSiteData([]), ["top level is not an object"]);
  const data = siteData();
  data.workloads[0].ref_output_sha256 = "xyz";
  assert.ok(validateSiteData(data).some((m) => m.includes("ref_output_sha256")));
});

test("the CLI exits 0 on a healthy site and 1 on a broken one", () => {
  const good = makeSite();
  const bad = makeSite({ "app.js": "const x = ;\n" });
  try {
    assert.equal(spawnSync(process.execPath, [SCRIPT, good], { encoding: "utf8" }).status, 0);
    const res = spawnSync(process.execPath, [SCRIPT, bad], { encoding: "utf8" });
    assert.equal(res.status, 1);
    assert.match(res.stderr, /DEPLOY BLOCKED/);
  } finally {
    rmSync(good, { recursive: true, force: true });
    rmSync(bad, { recursive: true, force: true });
  }
});

test("deploy-site.sh refuses to deploy a broken site and reaches the deploy step on a healthy one", () => {
  const wrapper = resolve(import.meta.dirname, "..", "..", "scripts", "deploy-site.sh");
  const stage = (overrides) => {
    const rootDir = mkdtempSync(join(tmpdir(), "site-root-"));
    const site = makeSite(overrides);
    spawnSync("mv", [site, join(rootDir, "dist")]);
    mkdirSync(join(rootDir, "public"));
    writeFileSync(join(rootDir, "public", "index.html"), "<html></html>");
    // The healthy-looking public/ is a decoy: wrangler uploads dist/, so dist/ is what must be gated.
    writeFileSync(join(rootDir, "wrangler.jsonc"), '{\n  // assets\n  "assets": { "directory": "./dist" }\n}\n');
    return rootDir;
  };
  const good = stage({});
  const bad = stage({ "app.js": 'fetch("/site-data.json?v=1);\n' });
  try {
    const ok = spawnSync("bash", [wrapper, good, "--dry-run"], { encoding: "utf8" });
    assert.equal(ok.status, 0, ok.stdout + ok.stderr);
    assert.match(ok.stdout, /dry run, would run in .*wrangler deploy/);
    const blocked = spawnSync("bash", [wrapper, bad, "--dry-run"], { encoding: "utf8" });
    assert.equal(blocked.status, 1);
    assert.match(blocked.stderr, /NOT DEPLOYED/);
    assert.doesNotMatch(blocked.stdout, /would run/);
  } finally {
    rmSync(good, { recursive: true, force: true });
    rmSync(bad, { recursive: true, force: true });
  }
});

test("the CLI still gates when it is invoked through a symlinked path", () => {
  // Regression: /tmp is a symlink on macOS; a string compare of argv[1] made the gate exit 0 unchecked.
  const bad = makeSite({ "app.js": "const x = ;\n" });
  const linkDir = mkdtempSync(join(tmpdir(), "site-gate-link-"));
  const link = join(linkDir, "scripts");
  symlinkSync(resolve(import.meta.dirname, "..", "..", "scripts"), link);
  try {
    const res = spawnSync(process.execPath, [join(link, "check-site-deploy.mjs"), bad], { encoding: "utf8" });
    assert.equal(res.status, 1, res.stdout + res.stderr);
    assert.match(res.stderr, /DEPLOY BLOCKED/);
  } finally {
    rmSync(bad, { recursive: true, force: true });
    rmSync(linkDir, { recursive: true, force: true });
  }
});
