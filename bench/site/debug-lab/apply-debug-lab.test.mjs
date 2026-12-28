import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";

const ENTRY_ID = "2026-12-06-debug-observatory";
const RUNNER_ANCHOR = '<section id="live-runner">';
const SCRIPT_ANCHOR = '<script src="/app.js"></script>';
const PAGE = `<link rel="stylesheet" href="/styles.css">
<nav><a href="#mini-size" class="nav-link">Size</a></nav>
<a href="#blocks-1000" class="hero-btn hero-btn-ghost">Blocks</a>
${RUNNER_ANCHOR}
<textarea id="byob-bytecode"></textarea>
<div id="live-parity-banner"></div>
</section>
<footer><a href="https://github.com/ziyadedher/evm-bench">evm-bench</a></footer>
${SCRIPT_ANCHOR}
`;

// Run a copy of the installer against stubs so the test needs no benchmark data.
function setup(t, page = PAGE) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "debug-lab-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const write = (name, text) => {
    const file = path.join(root, name);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, text);
  };
  const read = (name) => fs.readFileSync(path.join(root, "public", name), "utf8");
  const script = path.join(root, "bench/site/debug-lab/apply-debug-lab.mjs");

  write("bench/site/debug-lab/debug-lab.js", "");
  write("bench/site/debug-lab/debug-lab.css", ".debug-lab-chapter .dl-toolbar {}");
  write("bench/compare/lib/debug_core.mjs", "");
  write(
    "bench/compare/generate_debug_artifacts.mjs",
    "export const generateDebugArtifacts = () => ({ workloadSummaries: [], diffSummaries: [], issues: [] });",
  );
  fs.copyFileSync(path.join(import.meta.dirname, "apply-debug-lab.mjs"), script);
  write("public/index.html", page);
  write("public/styles.css", "body {}");
  write("public/app.js", "");
  write("public/site-data.json", JSON.stringify({ changelog: [{ id: "older" }] }));

  const apply = () =>
    spawnSync(process.execPath, [script, "--public-dir", path.join(root, "public"), "--version", "test"], {
      encoding: "utf8",
    });
  return { apply, read, write };
}

const count = (text, needle) => text.split(needle).length - 1;

test("first run adds footer links and a second run does not repeat them", (t) => {
  const site = setup(t);
  for (let run = 0; run < 2; run++) {
    const result = site.apply();
    assert.equal(result.status, 0, result.stderr);
    const footer = site.read("index.html").split("<footer>")[1];
    assert.equal(count(footer, 'href="/artifacts/llms.txt"'), 1);
    assert.equal(count(footer, 'href="/artifacts/index.json"'), 1);
  }
});

test("reapplying replaces an older marked section", (t) => {
  const site = setup(
    t,
    PAGE.replace(
      RUNNER_ANCHOR,
      `<!-- DEBUG_LAB_SECTION_START --><section id="debug-lab">old</section><!-- DEBUG_LAB_SECTION_END -->\n${RUNNER_ANCHOR}`,
    ),
  );
  const result = site.apply();
  assert.equal(result.status, 0, result.stderr);
  const html = site.read("index.html");
  assert.equal(count(html, 'id="debug-lab"'), 1);
  assert.ok(html.includes('id="dl-main-tabs"'));
});

test("unusable pages fail before any file changes", (t) => {
  for (const page of [
    PAGE.replace(RUNNER_ANCHOR, "<section>"),
    PAGE.replace(SCRIPT_ANCHOR, ""),
    PAGE.replace(RUNNER_ANCHOR, `<section id="debug-lab">old</section>\n${RUNNER_ANCHOR}`),
  ]) {
    const site = setup(t, page);
    assert.equal(site.apply().status, 1);
    assert.equal(site.read("index.html"), page);
    assert.equal(site.read("styles.css"), "body {}");
  }
});

test("a missing optional anchor is reported", (t) => {
  const site = setup(t, PAGE.replace(">Size</a>", ">Other</a>"));
  const result = site.apply();
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stderr, /skipped: nav link/);
});

test("reapplying keeps the changelog order", (t) => {
  const site = setup(t);
  const ids = () => JSON.parse(site.read("site-data.json")).changelog.map((c) => c.id);
  assert.equal(site.apply().status, 0);
  assert.deepEqual(ids(), [ENTRY_ID, "older"]);
  site.write("public/site-data.json", JSON.stringify({ changelog: [{ id: "newer" }, { id: ENTRY_ID }, { id: "older" }] }));
  assert.equal(site.apply().status, 0);
  assert.deepEqual(ids(), ["newer", ENTRY_ID, "older"]);
});
