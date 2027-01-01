#!/usr/bin/env node
/**
 * Idempotently apply the Debug Observatory (#debug-lab), Bytecode Disassembler,
 * Side-by-Side Diff, Agent Artifacts (/artifacts/), and AI "Why" hooks onto any
 * `benchmarks.tevm.sh` static `public/` directory without clobbering concurrent
 * data updates (such as chains_top20 additions).
 *
 * Usage:
 *   node bench/site/debug-lab/apply-debug-lab.mjs --public-dir /tmp/benchmarks-tevm-sh-deploy/public
 */
import fs from "node:fs";
import path from "node:path";
import { generateDebugArtifacts } from "../../compare/generate_debug_artifacts.mjs";

const HERE = import.meta.dirname;
const COMPARE_DIR = path.resolve(HERE, "../../compare");

let publicDir = null;
let versionTag = `20261206-debug-${Date.now().toString(36).slice(-4)}`;
for (let i = 2; i < process.argv.length; i++) {
  if (process.argv[i] === "--public-dir") publicDir = path.resolve(process.argv[++i]);
  else if (process.argv[i] === "--version") versionTag = process.argv[++i];
}
if (!publicDir) {
  console.error("usage: node apply-debug-lab.mjs --public-dir <path>");
  process.exit(2);
}

const SECTION_HTML = `<!-- DEBUG_LAB_SECTION_START -->
    <section id="debug-lab" class="chapter chapter-anchor debug-lab-chapter">
      <div class="chapter-header">
        <div class="chapter-kicker">
          <span class="chapter-num">13</span>
          <span>Observability &middot; Bytecode Disassembly &middot; Side-by-Side Diff &middot; Agent Artifacts</span>
        </div>
        <div class="chapter-title-row">
          <h2>Debug Observatory &amp; AI &ldquo;Why&rdquo; Explainer</h2>
        </div>
        <div class="jit-badge-row" id="dl-header-stats">
          <span class="jit-badge jit-both">45 Workloads Disassembled &amp; Profiled</span>
          <span class="jit-badge jit-off">Side-by-Side Bytecode &amp; Parity Diff</span>
          <span class="jit-badge jit-neutral">Telemetry-Grounded AI Explanations + /artifacts/llms.txt</span>
        </div>
        <p class="chapter-lead">Understand not just <em>what</em> each EVM scored, but <em>why</em>: inspect disassembled bytecode, Guillotine superinstruction fusion maps, JIT host trampolines, side-by-side diffs, flagged regressions, and machine-readable artifacts for AI coding agents.</p>
      </div>

      <div class="dl-toolbar">
        <div class="seg-control" id="dl-main-tabs" role="tablist" aria-label="Debug Observatory tabs">
          <button type="button" class="seg-btn active" data-tab="why" role="tab" aria-selected="true">1. Engine Diff &amp; AI Why</button>
          <button type="button" class="seg-btn" data-tab="bytecode" role="tab" aria-selected="false">2. Bytecode Inspector</button>
          <button type="button" class="seg-btn" data-tab="diff" role="tab" aria-selected="false">3. Bytecode &amp; Parity Diff</button>
          <button type="button" class="seg-btn" data-tab="issues" role="tab" aria-selected="false">4. Issue Radar &amp; Agent Artifacts</button>
        </div>
        <div class="dl-btn-row" style="margin-top:0">
          <a href="/artifacts/llms.txt" target="_blank" rel="noopener" class="btn-subtle">Agent llms.txt &#8599;</a>
          <a href="/artifacts/index.json" target="_blank" rel="noopener" class="btn-subtle">index.json &#8599;</a>
        </div>
      </div>

      <div id="dl-pane-why">
        <div class="dl-rivalry-row" id="dl-rivalry-presets">
          <span class="dl-rivalry-lbl">Quick Views:</span>
          <button type="button" class="filter-pill" data-rivalry="pairwise|guillotine-jit|revm|warm">Guillotine JIT vs revm (45w)</button>
          <button type="button" class="filter-pill" data-rivalry="pairwise|guillotine|kingfisher|warm">Guillotine T1 vs Kingfisher T1</button>
          <button type="button" class="filter-pill" data-rivalry="pairwise|guillotine-jit|kingfisher-jit|warm">Guillotine JIT vs Kingfisher JIT</button>
          <button type="button" class="filter-pill" data-rivalry="pairwise|guillotine|evm2-nightly|warm">Guillotine T1 vs evm2 TCO</button>
          <button type="button" class="filter-pill" data-rivalry="pairwise|guillotine|geth|warm">Guillotine vs geth</button>
          <button type="button" class="filter-pill" data-rivalry="blocks1000|||">1,000-Block Mainnet Why</button>
        </div>

        <div class="dl-controls-bar">
          <div class="dl-ctrl-group">
            <label>Comparison Scope</label>
            <div class="seg-control" id="dl-scope-seg">
              <button type="button" class="seg-btn active" data-val="workload">Single Workload</button>
              <button type="button" class="seg-btn" data-val="pairwise">All 45 Pairwise</button>
              <button type="button" class="seg-btn" data-val="blocks1000">1,000-Block</button>
            </div>
          </div>
          <div class="dl-ctrl-group" id="dl-wl-select-wrap">
            <label for="dl-wl-select">Workload (45 Canonical)</label>
            <select id="dl-wl-select" class="dl-select mono"></select>
          </div>
          <div class="dl-ctrl-group" id="dl-engine-pair-wrap">
            <label>Compare Engine A vs Engine B</label>
            <div class="dl-pair-row">
              <select id="dl-eng-a" class="dl-select"></select>
              <button type="button" id="dl-swap-engines" class="dl-swap-btn" title="Swap engines">&#8644;</button>
              <select id="dl-eng-b" class="dl-select"></select>
            </div>
          </div>
          <div class="dl-ctrl-group" id="dl-mode-wrap" style="min-width:120px">
            <label>Regime</label>
            <div class="seg-control" id="dl-mode-seg">
              <button type="button" class="seg-btn active" data-val="warm">Warm</button>
              <button type="button" class="seg-btn" data-val="cold">Cold</button>
            </div>
          </div>
        </div>
        <div id="dl-why-output"></div>
      </div>

      <div id="dl-pane-bytecode" class="hidden">
        <div class="dl-controls-bar">
          <div class="dl-ctrl-group">
            <label>Bytecode Source</label>
            <div class="seg-control" id="dl-bc-source-seg">
              <button type="button" class="seg-btn active" data-val="preset">Canonical Workload (45)</button>
              <button type="button" class="seg-btn" data-val="custom">Custom Hex Bytecode</button>
            </div>
          </div>
          <div class="dl-ctrl-group" id="dl-bc-preset-controls" style="flex:1;min-width:240px">
            <label for="dl-bc-wl-select">Select Workload</label>
            <select id="dl-bc-wl-select" class="dl-select mono"></select>
          </div>
          <div class="dl-ctrl-group hidden" id="dl-bc-custom-controls" style="flex:1;min-width:280px">
            <label for="dl-bc-custom-hex">Paste EVM Runtime Bytecode (hex)</label>
            <div class="dl-pair-row">
              <input type="text" id="dl-bc-custom-hex" class="byob-input mono" style="flex:1" value="0x5f355f60015b8215601a578181019150909160019003916005565b9150505f5260205ff3" />
              <button type="button" id="dl-bc-parse-custom" class="btn-subtle">Disassemble</button>
            </div>
          </div>
        </div>
        <div id="dl-bc-output"></div>
      </div>

      <div id="dl-pane-diff" class="hidden">
        <div class="dl-controls-bar">
          <div class="dl-ctrl-group">
            <label>Diff Mode</label>
            <div class="seg-control" id="dl-diff-sub-seg">
              <button type="button" class="seg-btn active" data-val="bytecode">Bytecode Disassembly Diff</button>
              <button type="button" class="seg-btn" data-val="parity">Parity, Gas &amp; Return-Data Diff</button>
            </div>
          </div>
        </div>

        <div id="dl-diff-bytecode-pane">
          <div class="dl-diff-inputs">
            <div class="dl-diff-col">
              <div class="dl-diff-col-head">
                <strong style="font-size:12.5px">Bytecode A</strong>
                <select id="dl-diff-wl-a" class="dl-select mono" style="flex:1"></select>
                <button type="button" id="dl-diff-load-a" class="btn-subtle">Load</button>
              </div>
              <textarea id="dl-diff-hex-a" class="byob-textarea mono" rows="3" spellcheck="false" placeholder="0x..."></textarea>
            </div>
            <div class="dl-diff-col">
              <div class="dl-diff-col-head">
                <strong style="font-size:12.5px">Bytecode B</strong>
                <select id="dl-diff-wl-b" class="dl-select mono" style="flex:1"></select>
                <button type="button" id="dl-diff-load-b" class="btn-subtle">Load</button>
              </div>
              <textarea id="dl-diff-hex-b" class="byob-textarea mono" rows="3" spellcheck="false" placeholder="0x..."></textarea>
            </div>
          </div>
          <div class="dl-action-bar" style="margin-top:0;margin-bottom:14px">
            <button type="button" id="dl-diff-run-bc" class="btn-primary-run" style="padding:8px 16px;font-size:13px">Compare Bytecodes</button>
          </div>
          <div id="dl-diff-bc-output"></div>
        </div>

        <div id="dl-diff-parity-pane" class="hidden">
          <div class="dl-diff-inputs">
            <div class="dl-diff-col">
              <strong style="font-size:12.5px;display:block;margin-bottom:8px">Execution Output A (Actual)</strong>
              <div class="byob-row-2" style="margin-bottom:8px">
                <div><label class="byob-label"><span>Gas Used A</span></label><input type="number" id="dl-par-gas-a" class="byob-input mono" value="43363" /></div>
                <div><label class="byob-label"><span>Success A</span></label><select id="dl-par-ok-a" class="byob-input mono"><option value="true">true</option><option value="false">false (revert)</option></select></div>
              </div>
              <label class="byob-label"><span>Return / Revert Data Hex A</span></label>
              <textarea id="dl-par-out-a" class="byob-textarea mono" rows="3" spellcheck="false">0x0000000000000000000000000000000000000000000000000000000000000001</textarea>
            </div>
            <div class="dl-diff-col">
              <strong style="font-size:12.5px;display:block;margin-bottom:8px">Execution Output B (Canonical Reference)</strong>
              <div class="byob-row-2" style="margin-bottom:8px">
                <div><label class="byob-label"><span>Gas Used B</span></label><input type="number" id="dl-par-gas-b" class="byob-input mono" value="43363" /></div>
                <div><label class="byob-label"><span>Success B</span></label><select id="dl-par-ok-b" class="byob-input mono"><option value="true">true</option><option value="false">false (revert)</option></select></div>
              </div>
              <label class="byob-label"><span>Return / Revert Data Hex B</span></label>
              <textarea id="dl-par-out-b" class="byob-textarea mono" rows="3" spellcheck="false">0x0000000000000000000000000000000000000000000000000000000000000001</textarea>
            </div>
          </div>
          <div class="dl-action-bar" style="margin-top:0;margin-bottom:14px">
            <button type="button" id="dl-diff-run-par" class="btn-primary-run" style="padding:8px 16px;font-size:13px">Diff Outputs &amp; Gas</button>
            <button type="button" id="dl-diff-demo-par" class="btn-subtle">Load Example Mismatch (SLOAD + Revert)</button>
          </div>
          <div id="dl-diff-parity-output"></div>
        </div>
      </div>

      <div id="dl-pane-issues" class="hidden">
        <div id="dl-issues-output"></div>
      </div>
    </section>
<!-- DEBUG_LAB_SECTION_END -->`;

// 0. Check the anchors the lab cannot work without before writing anything
const SECTION_RE = /<!-- DEBUG_LAB_SECTION_START -->[\s\S]*?<!-- DEBUG_LAB_SECTION_END -->/;
const htmlPath = path.join(publicDir, "index.html");
let html = fs.readFileSync(htmlPath, "utf8");
const problems = [];
if (!SECTION_RE.test(html)) {
  if (html.includes('id="debug-lab"')) {
    problems.push("existing #debug-lab section has no DEBUG_LAB_SECTION markers; remove it and retry");
  } else if (!html.includes('<section id="live-runner"')) {
    problems.push('missing <section id="live-runner"> anchor');
  }
}
if (!html.includes("/js/debug-lab.js") && !/<script src="\/app\.js[^"]*"><\/script>/.test(html)) {
  problems.push('missing <script src="/app.js"></script> anchor');
}
if (problems.length > 0) {
  console.error(`Cannot apply #debug-lab to ${htmlPath}:`);
  for (const problem of problems) console.error(`- ${problem}`);
  process.exit(1);
}

// 1. Copy JS modules
fs.mkdirSync(path.join(publicDir, "js"), { recursive: true });
fs.copyFileSync(path.join(COMPARE_DIR, "lib/debug_core.mjs"), path.join(publicDir, "js/debug-core.mjs"));
fs.copyFileSync(path.join(HERE, "debug-lab.js"), path.join(publicDir, "js/debug-lab.js"));

// 2. Patch styles.css idempotently
const cssPath = path.join(publicDir, "styles.css");
let css = fs.readFileSync(cssPath, "utf8");
const debugCss = fs.readFileSync(path.join(HERE, "debug-lab.css"), "utf8");
css = css.replace(/\n\/\* DEBUG_LAB_CSS_START \*\/[\s\S]*?\/\* DEBUG_LAB_CSS_END \*\//g, "");
if (!css.includes(".debug-lab-chapter .dl-toolbar")) {
  css += `\n/* DEBUG_LAB_CSS_START */\n${debugCss}\n/* DEBUG_LAB_CSS_END */\n`;
  fs.writeFileSync(cssPath, css);
}

// 3. Patch index.html idempotently
html = html.replace(/href="\/styles\.css(?:\?v=[^"]*)?"/, `href="/styles.css?v=${versionTag}"`);
if (!html.includes('data-section="debug-lab"')) {
  html = html.replace(
    /(<a href="#mini-size"[^>]*>Size<\/a>)/,
    `$1\n        <a href="#debug-lab" class="nav-link" data-section="debug-lab">Debug &amp; Diff</a>`,
  );
}
if (!html.includes('href="#debug-lab" class="hero-btn')) {
  html = html.replace(
    /(<a href="#blocks-1000" class="hero-btn hero-btn-ghost">[^<]*<\/a>)/,
    `$1\n        <a href="#debug-lab" class="hero-btn hero-btn-ghost">Bytecode, Diff &amp; AI Why &darr;</a>`,
  );
}
if (SECTION_RE.test(html)) {
  html = html.replace(SECTION_RE, () => SECTION_HTML);
} else {
  html = html.replace(
    /(<section id="live-runner")/,
    `${SECTION_HTML}\n\n    $1`,
  );
}
if (!html.includes('id="byob-live-fingerprint"')) {
  html = html.replace(
    /(<textarea id="byob-bytecode"[^>]*>[^<]*<\/textarea>)/,
    `$1\n            <div id="byob-live-fingerprint"></div>`,
  );
}
if (!html.includes('id="live-debug-panel"')) {
  html = html.replace(
    /(<div id="live-parity-banner"[^>]*><\/div>)/,
    `$1\n      <div id="live-debug-panel" class="hidden" style="margin-top:12px"></div>`,
  );
}
if (!html.includes('>Agent Artifacts (llms.txt)</a>')) {
  html = html.replace(
    /(<a href="https:\/\/github\.com\/ziyadedher\/evm-bench[^"]*"[^>]*>evm-bench<\/a>)/,
    `$1 &middot;\n        <a href="/artifacts/llms.txt" target="_blank" rel="noopener">Agent Artifacts (llms.txt)</a> &middot;\n        <a href="/artifacts/index.json" target="_blank" rel="noopener">Debug JSON</a>`,
  );
}
if (!html.includes("/js/debug-lab.js")) {
  html = html.replace(
    /(<script src="\/app\.js[^"]*"><\/script>)/,
    `$1\n  <script type="module" src="/js/debug-lab.js?v=${versionTag}"></script>`,
  );
} else {
  html = html.replace(/\/js\/debug-lab\.js(?:\?v=[^"]*)?/, `/js/debug-lab.js?v=${versionTag}`);
}
fs.writeFileSync(htmlPath, html);

// 4. Patch app.js idempotently
const appPath = path.join(publicDir, "app.js");
let app = fs.readFileSync(appPath, "utf8");
if (!app.includes("window.__benchState = state;")) {
  app = app.replace(/(\n  lastRun: null,\n\};)/, `$1\nwindow.__benchState = state;\nwindow.__benchToast = toast;`);
}
if (!app.includes("data-debug-wl=")) {
  app = app.replace(
    /<td class="act"><button class="btn-jump" type="button" data-jump-wl="\$\{esc\(w\.name\)\}"/,
    `<td class="act" style="white-space:nowrap"><button class="btn-jump" type="button" data-debug-wl="\${esc(w.name)}" title="Inspect bytecode disassembly, diffs & AI explanation">Why</button> <button class="btn-jump" type="button" data-jump-wl="\${esc(w.name)}"`,
  );
}
if (!app.includes("bench:live-results")) {
  app = app.replace(
    /(Inspect table above\.<\/div>\n      `;\n    \}\n  \}\n\})/,
    `Inspect inline diff &amp; table below.</div>\n      \`;\n    }\n  }\n  window.dispatchEvent(new CustomEvent("bench:live-results", { detail: { engineOrder, results, host, parity, totalWallMs, isFinal, target, workload: state.workload, custom: state.lastRun?.custom || null } }));\n}`,
  );
}
if (!app.includes("bench:drawer-opened")) {
  app = app.replace(
    '$("#info-drawer").classList.remove("hidden");\n  document.body.style.overflow = "hidden";\n}',
    '$("#info-drawer").classList.remove("hidden");\n  document.body.style.overflow = "hidden";\n  window.dispatchEvent(new CustomEvent("bench:drawer-opened", { detail: { kind, id } }));\n}',
  );
}
fs.writeFileSync(appPath, app);

// 5. Update site-data.json changelog idempotently (preserving all chains_top20 & existing entries!)
const sdPath = path.join(publicDir, "site-data.json");
const sd = JSON.parse(fs.readFileSync(sdPath, "utf8"));
const chEntry = {
  id: "2026-12-06-debug-observatory",
  date: "2026-12-06",
  title: 'Debug Observatory Live: Bytecode Disassembler, Side-by-Side Diff, Agent Artifacts & AI "Why" Explanations',
  banner_summary: "New #debug-lab: inspect disassembled bytecode & Guillotine fusion maps, diff any two EVMs or bytecodes, browse auto-flagged issues, read telemetry-grounded AI explanations, and fetch /artifacts/llms.txt.",
  summary: "Added full benchmark observability across the UI and machine-readable /artifacts/ for coding agents — explaining not just what each EVM scored, but why.",
  highlights: [
    "Annotated EVM Disassembler (Frontier → Osaka) with live Guillotine superinstruction fusion spans, loop back-edges, JUMPDESTs, Solidity selectors, precompiles, and JIT host-trampoline tags",
    "Side-by-Side Bytecode Diff & Parity/Return-Data Diff with EVM gas-rule delta hints (EIP-2929/3529) and Solidity Error/Panic decoding",
    "Telemetry-grounded AI Explanations (gemini-2.5-flash-lite) across all 45 canonical workloads, 11 head-to-head rivalries, and the 1,000-block Osaka mainnet replay",
    "Automated Issue Radar (anti-JIT regressions, speed outliers, LLVM JIT gaps, cold cliffs, fairness disclosures) with one-click GitHub Issue & Agent Prompt export",
    "Machine-readable Agent Artifacts published at /artifacts/llms.txt, /artifacts/index.json, /artifacts/issues.json, /artifacts/workloads/<name>.json, and /artifacts/diffs/<pair>.json",
  ],
};
const changelog = sd.changelog || [];
sd.changelog = changelog.some((c) => c.id === chEntry.id)
  ? changelog.map((c) => (c.id === chEntry.id ? chEntry : c))
  : [chEntry, ...changelog];
fs.writeFileSync(sdPath, JSON.stringify(sd, null, 2));

// 6. Regenerate /artifacts/ with grounded AI explanations
const artOut = generateDebugArtifacts({
  siteData: sd,
  workloadsDir: path.join(publicDir, "workloads"),
  explanationsPath: path.join(COMPARE_DIR, "ai-explanations.json"),
  outDir: path.join(publicDir, "artifacts"),
  baseUrl: "https://benchmarks.tevm.sh",
});

const skipped = [
  ["nav link", html.includes('data-section="debug-lab"')],
  ["hero button", html.includes('href="#debug-lab" class="hero-btn')],
  ["BYOB fingerprint", html.includes('id="byob-live-fingerprint"')],
  ["live debug panel", html.includes('id="live-debug-panel"')],
  ["footer artifact links", html.includes(">Agent Artifacts (llms.txt)</a>")],
  ["app.js state export", app.includes("window.__benchState = state;")],
  ["app.js Why button", app.includes("data-debug-wl=")],
  ["app.js live-results event", app.includes("bench:live-results")],
  ["app.js drawer event", app.includes("bench:drawer-opened")],
]
  .filter(([, present]) => !present)
  .map(([name]) => name);
if (skipped.length > 0) {
  console.warn(`Warning: anchors not found, skipped: ${skipped.join(", ")}`);
}
console.log(
  `Applied #debug-lab (v=${versionTag}) to ${publicDir}: ${artOut.workloadSummaries.length} workloads, ${artOut.diffSummaries.length} diffs, ${artOut.issues.length} issues`,
);
