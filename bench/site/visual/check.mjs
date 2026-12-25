#!/usr/bin/env node
/**
 * Render the local fixture at each supported size, save screenshots, and fail on page overflow, a script
 * error or a broken keyboard journey. Needs `playwright` with Chromium, plus `bun`, `react` and `react-dom`.
 *
 * Usage: node bench/site/visual/check.mjs <fixture-public-dir> <screenshot-dir> [--port 11014]
 */
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import { createRequire } from "node:module";
import path from "node:path";

const { chromium } = createRequire(import.meta.url)("playwright");
const [pub, shots] = process.argv.slice(2, 4).map((p) => path.resolve(p));
const port = Number(process.argv[process.argv.indexOf("--port") + 1]) || 11014;
const HERE = import.meta.dirname;
fs.mkdirSync(shots, { recursive: true });

execFileSync("bun", ["build", path.join(HERE, "gallery.tsx"), "--outdir", path.join(pub, "js"), "--target", "browser"], { stdio: "ignore" });
fs.copyFileSync(path.join(HERE, "../packages/ui/src/tokens.css"), path.join(pub, "tokens.css"));
fs.writeFileSync(path.join(pub, "gallery.html"), `<!DOCTYPE html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>LOCAL UI GALLERY - sample data</title>
<link rel="icon" href="data:,"><link rel="stylesheet" href="/tokens.css"><style>*{box-sizing:border-box}
body{margin:0;background:var(--ui-bg);color:var(--ui-text);font:15px/1.55 var(--ui-font-sans)}main{max-width:1200px;margin:auto;padding:16px}
.gallery-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,300px),1fr));gap:16px;margin-block:16px}</style>
<div id="root"></div><script type="module" src="/js/gallery.js"></script></html>`);

const TYPES = { ".html": "text/html", ".css": "text/css", ".js": "text/javascript", ".mjs": "text/javascript", ".json": "application/json" };
const server = http.createServer((req, res) => {
  const name = path.normalize(decodeURIComponent(new URL(req.url, "http://localhost").pathname));
  fs.readFile(path.join(pub, name), (err, body) => {
    res.writeHead(err ? 404 : 200, { "content-type": TYPES[path.extname(name)] ?? "text/plain" });
    res.end(err ? "" : body);
  });
}).listen(port, "127.0.0.1");

const failures = [];
const expect = (ok, what) => {
  console.log(`${ok ? "ok  " : "FAIL"} ${what}`);
  if (!ok) failures.push(what);
};
const url = (page) => `http://127.0.0.1:${port}/${page}`;
const browser = await chromium.launch();

async function open(options) {
  const context = await browser.newContext({ reducedMotion: "reduce", ...options });
  const page = await context.newPage();
  page.errors = [];
  page.on("pageerror", (e) => page.errors.push(e.message));
  await page.goto(url("index.html"));
  await page.waitForSelector("#dl-why-output .dl-kpi-grid");
  await page.waitForSelector("#div-diagnostics-table table");
  return page;
}

try {
  // 200% zoom of a 1440x900 window is a 720x450 CSS viewport at twice the pixel density.
  for (const [tag, width, height, deviceScaleFactor] of [["320", 320, 900, 1], ["390", 390, 900, 1], ["768", 768, 900, 1], ["1440", 1440, 900, 1], ["1440-zoom200", 720, 450, 2]]) {
    const page = await open({ viewport: { width, height }, deviceScaleFactor });
    const capture = async (name, target) => {
      await page.waitForTimeout(150);
      await (target ? page.locator(target).screenshot({ path: path.join(shots, `${name}-${tag}.png`) }) : page.screenshot({ path: path.join(shots, `${name}-${tag}.png`), fullPage: true }));
      const over = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      expect(over === 0, `${tag} ${name}: page overflow ${over}px`);
    };
    await page.selectOption("#dl-eng-a", "guillotine");
    await capture("lab-why", "#debug-lab");
    const impact = page.locator("#dl-why-output .dl-impact-pill");
    expect(await impact.evaluateAll((items) => items.length > 0 && items.every((item) =>
      getComputedStyle(item).whiteSpace === "nowrap" && item.offsetWidth >= item.scrollWidth
    )), `${tag} impact labels fit on a single line`);
    expect(await page.locator("#dl-why-output .dl-ai-meta").first().innerText().then((t) => t.includes("saved run")),
      `${tag} saved analysis is distinguished from selected measurements`);
    for (const scope of ["pairwise", "blocks1000"]) {
      await page.click(`#dl-scope-seg [data-val=${scope}]`);
      await capture(`lab-${scope}`, "#debug-lab");
    }
    for (const tab of ["bytecode", "issues", "diff"]) {
      await page.click(`#dl-main-tabs [data-tab=${tab}]`);
      await page.waitForSelector(`#dl-pane-${tab} .dl-kpi-grid`);
      await capture(`lab-${tab}`, "#debug-lab");
    }
    await page.click("#dl-diff-sub-seg [data-val=parity]");
    await page.click("#dl-diff-demo-par");
    await capture("lab-parity", "#debug-lab");
    for (const id of ["benchmark-hierarchy", "chain-blocks", "hardforks", "fusions", "diagnostics"]) await capture(`div-${id}`, `#${id}`);
    await page.goto(url("gallery.html"));
    await page.waitForSelector(".ui-whats-new-banner");
    await capture("ui-banner");
    await page.click(".ui-accordion-summary");
    await capture("ui");
    expect(page.errors.length === 0, `${tag}: script errors ${page.errors.join("; ") || "none"}`);
    await page.context().close();
  }

  const page = await open({ viewport: { width: 1440, height: 900 } });
  const focused = () => page.evaluate(() => {
    const el = document.activeElement;
    const style = getComputedStyle(el);
    return { tag: el.tagName, id: el.id, text: el.textContent.trim().slice(0, 40), pressed: el.getAttribute("aria-pressed"), ring: style.outlineStyle !== "none" && parseFloat(style.outlineWidth) >= 1 };
  });
  await page.locator('#dl-main-tabs [data-tab="why"]').focus();
  await page.keyboard.press("ArrowRight");
  await page.waitForSelector("#dl-bc-search");
  expect((await focused()).id === "dl-tab-bytecode" && (await page.isVisible("#dl-pane-bytecode")), "ArrowRight opens and focuses the next tab");
  await page.keyboard.press("End");
  await page.waitForSelector("#dl-issue-search");
  expect((await focused()).id === "dl-tab-issues" && (await focused()).ring, "End reaches the last tab with a visible focus ring");
  await page.locator("#dl-issue-search").focus();
  await page.keyboard.type("push0");
  expect((await page.inputValue("#dl-issue-search")) === "push0" && (await focused()).id === "dl-issue-search", "issue search keeps focus while typing");
  await page.keyboard.type(" none such");
  expect(await page.isVisible(".dl-issue-list .dl-empty"), "issue search without a match shows an empty state");
  await page.click('#dl-main-tabs [data-tab="bytecode"]');
  await page.locator("#dl-bc-search").focus();
  await page.keyboard.type("jumpi");
  expect((await page.inputValue("#dl-bc-search")) === "jumpi", "opcode search keeps focus while typing");
  await page.locator('[data-bc-filt="loops"]').focus();
  await page.keyboard.press("Enter");
  expect((await focused()).pressed === "true", "a filter pill keeps focus and reports itself pressed");
  await page.locator(".dl-disasm-wrap").first().focus();
  await page.keyboard.press("PageDown");
  await page.waitForTimeout(300);
  expect(await page.evaluate(() => document.querySelector("#dl-pane-bytecode .dl-disasm-wrap").scrollTop > 0), "the disassembly scrolls from the keyboard");
  await page.click('#dl-main-tabs [data-tab="why"]');
  await page.selectOption("#dl-eng-a", "guillotine");
  await page.locator('[data-dl-pick-eng="evm2"]').focus();
  await page.keyboard.press("Enter");
  expect((await page.inputValue("#dl-eng-b")) === "evm2" && (await focused()).pressed === "true", "Enter on an engine row selects it as Engine B");
  await page.locator("#dl-eng-b").focus();
  await page.keyboard.press("Tab");
  await page.keyboard.press("Shift+Tab");
  expect((await focused()).id === "dl-eng-b" && (await focused()).ring, "the engine select shows a visible focus ring");
  await page.locator('#div-hardforks-filters [data-era="current"]').focus();
  await page.keyboard.press("Space");
  expect((await focused()).pressed === "true" && (await page.locator("#div-hardforks-table tbody tr").count()) === 1, "Space filters the hardfork table");
  await page.fill("#div-fusions-search", "none such");
  expect(await page.isVisible("#div-fusions-table .div-empty"), "fusion search without a match shows an empty state");
  await page.goto(url("gallery.html"));
  await page.waitForSelector(".ui-whats-new-banner");
  await page.keyboard.press("Tab");
  await page.keyboard.press("Tab");
  await page.keyboard.press("Enter");
  expect((await page.locator(".ui-whats-new-banner").count()) === 0, "Tab and Enter dismiss the release banner");
} finally {
  await browser.close();
  server.close();
}
if (failures.length) {
  console.error(`${failures.length} check(s) failed`);
  process.exit(1);
}
