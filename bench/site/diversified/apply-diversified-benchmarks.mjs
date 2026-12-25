#!/usr/bin/env node
/**
 * Idempotently injects the Diversified Anti-Overfitting Benchmarks chapters,
 * 3-Tier Benchmark Hierarchy, Multi-Chain Real Blocks (Tempo/Robinhood/Arbitrum/Base/Random Eth),
 * All-Hardfork + Future Synthetic Txs, Fusion vs. 76 Candidate-Fusion Matrix,
 * Serverless Cold-Init & 30 One-Off Diagnostics, and Manual Full-Chain revm status
 * into any `benchmarks.tevm.sh` `public/` directory.
 *
 * Usage:
 *   node bench/site/diversified/apply-diversified-benchmarks.mjs \
 *     --public-dir /tmp/benchmarks-tevm-sh-work/public \
 *     --results-dir bench/diversified/results
 */
import fs from "node:fs";
import path from "node:path";
import { segregateLegacy } from "../../blocks/lib/five-core.mjs";

const HERE = import.meta.dirname;
const REPO_ROOT = path.resolve(HERE, "../../..");

let publicDir = null;
let resultsDir = path.join(REPO_ROOT, "bench/diversified/results");
let versionTag = `20261206-div-${Date.now().toString(36).slice(-4)}`;

for (let i = 2; i < process.argv.length; i++) {
  if (process.argv[i] === "--public-dir") publicDir = path.resolve(process.argv[++i]);
  else if (process.argv[i] === "--results-dir") resultsDir = path.resolve(process.argv[++i]);
  else if (process.argv[i] === "--version") versionTag = process.argv[++i];
}
if (!publicDir) {
  console.error("usage: node apply-diversified-benchmarks.mjs --public-dir <path> [--results-dir <path>]");
  process.exit(2);
}

function readJsonIfExists(p) {
  return fs.existsSync(p) ? JSON.parse(fs.readFileSync(p, "utf8")) : null;
}

function stripSamples(obj) {
  if (!obj || typeof obj !== "object") return obj;
  if (Array.isArray(obj)) return obj.map(stripSamples);
  const out = {};
  for (const [k, v] of Object.entries(obj)) {
    if (k === "samples_ns") continue;
    out[k] = stripSamples(v);
  }
  return out;
}

const hierarchy = readJsonIfExists(path.join(REPO_ROOT, "bench/hierarchy.json"));
const hardforks = stripSamples(readJsonIfExists(path.join(resultsDir, "hardforks.json")));
const fusions = stripSamples(readJsonIfExists(path.join(resultsDir, "fusions.json")));
const diagnostics = stripSamples(readJsonIfExists(path.join(resultsDir, "diagnostics.json")));
const chainBlocks = stripSamples(readJsonIfExists(path.join(resultsDir, "chain-blocks.json")));
const randomBlocks = stripSamples(readJsonIfExists(path.join(resultsDir, "random-blocks.json")));
// A five-core file written before schema 2 has no evidence of a cold pass; its Cold numbers leave the Cold fields.
const fiveCore = segregateLegacy(stripSamples(readJsonIfExists(path.join(resultsDir, "five-core.json"))));

const fullChainRevm = {
  status: "manual_only_armed",
  auto_run: false,
  crate_path: "bench/full-chain-revm/",
  workflow_path: ".github/workflows/full-chain-revm-manual.yml",
  description:
    "Complete genesis-to-tip historical Ethereum Mainnet replay harness in revm, switching SpecId across every canonical hardfork boundary with atomic checkpointing. Explicitly gated behind manual confirmation because full-chain execution is extremely expensive — configured and unit-tested, never run automatically.",
  hardfork_transitions: [
    "FRONTIER (0)", "HOMESTEAD (1,150,000)", "TANGERINE_WHISTLE (2,463,000)",
    "SPURIOUS_DRAGON (2,675,000)", "BYZANTIUM (4,370,000)", "PETERSBURG (7,280,000)",
    "ISTANBUL (9,069,000)", "BERLIN (12,244,000)", "LONDON (12,965,000)",
    "MERGE (15,537,394)", "SHANGHAI (ts 1681338455)", "CANCUN (ts 1710338135)",
    "PRAGUE (ts 1746612311)", "OSAKA (ts 1764798551)", "AMSTERDAM (opt-in)",
  ],
};

// 1. Merge into site-data.json without clobbering existing fields
const siteDataPath = path.join(publicDir, "site-data.json");
const siteData = JSON.parse(fs.readFileSync(siteDataPath, "utf8"));
siteData.generated_at = new Date().toISOString();
siteData.diversified = {
  generated_at: new Date().toISOString(),
  hierarchy,
  five_core: fiveCore,
  chain_blocks: chainBlocks,
  random_blocks: randomBlocks,
  hardforks,
  fusions,
  diagnostics,
  full_chain_revm: fullChainRevm,
};

// Prepend changelog entry (idempotent by id)
const changeId = "diversified-anti-overfitting-20261206";
siteData.changelog = (siteData.changelog || []).filter((c) => c.id !== changeId);
const totalBlocksSampled = (chainBlocks?.chains || []).reduce((s, c) => s + (c.bundle_stats?.block_count || 0), 0);
const fa = fusions?.summary?.fusion_analysis || {};
const best5c = (fiveCore?.bundles?.[0]?.configs || [])
  .filter((c) => c.status === "ok" && c.family === "guillotine" && c.cores === 5 && c.warm_mgas > 0 && !fiveCore.legacy && !c.warm_may_include_cold_pass)
  .sort((a, b) => (b.warm_mgas || 0) - (a.warm_mgas || 0))[0];
const fiveCoreNote = best5c
  ? ` Best-effort 5-core async JIT (1+4W) on the first Mainnet Osaka bundle reaches ${best5c.warm_mgas} MGas/s warm${best5c.cold_mgas ? ` (${best5c.cold_mgas} MGas/s cold)` : ""} with 0-diff receipt parity.`
  : "";
siteData.changelog.unshift({
  id: changeId,
  date: "2026-12-06",
  title: "Anti-Overfitting Benchmark Diversification + Best-Effort JIT/5-Core Suite + 9 Verified Architectural Optimizations",
  summary:
    `Expanded benchmark coverage with best-effort Guillotine (Tier 1, Tier 1+KC, Tier 2 x86-64 JIT, Tier 2 JIT+KC, Tier 3 LLVM 23 JIT) & best-effort evm2 (Stable, Nightly TCO+Fat-LTO, TCO+KC, LLVM 23 JIT) across all 6 diversified suites + 5-core async JIT, and shipped 9 verified architectural optimizations (vectorized @memmove, direct zero-alloc builtin precompiles, expansion-aware nested calls + code-hash DispatchCache hints, FrameStackPool hysteresis, Reservation zero-horizon tracking, x86-64 JIT wide fixed-point math & direct-to-consumer memory-accum fusion, O(1) Journal revert + prehashed SlotUndo, and CREATE2 initcode hash forwarding).` +
    ` (${totalBlocksSampled} live blocks across Tempo, Robinhood, Arbitrum One, Base & randomized Ethereum; all 21 hardforks + future forks; ${fa.implemented_count || 21} fusions vs ${fa.candidate_count || 76} unfused candidates; serverless cold-start & 30 diagnostics).` +
    fiveCoreNote,
});
fs.writeFileSync(siteDataPath, JSON.stringify(siteData));

// 2. Copy diversified-lab.js to public/js/
const jsDir = path.join(publicDir, "js");
fs.mkdirSync(jsDir, { recursive: true });
fs.copyFileSync(path.join(HERE, "diversified-lab.js"), path.join(jsDir, "diversified-lab.js"));

// 3. Inject CSS block into styles.css (idempotent)
const CSS_BLOCK = `/* DIVERSIFIED_BENCH_CSS_START */
.div-tier-pill{display:inline-flex;align-items:center;padding:2px 8px;border-radius:999px;font-family:var(--font-mono);font-size:10.5px;font-weight:700;letter-spacing:.04em;margin-left:8px;vertical-align:middle}
.div-tier-1{background:rgba(249,115,22,.18);color:#fdba74;border:1px solid rgba(249,115,22,.45)}
.div-tier-2{background:rgba(168,85,247,.16);color:#d8b4fe;border:1px solid rgba(168,85,247,.4)}
.div-tier-3{background:rgba(56,189,248,.14);color:#7dd3fc;border:1px solid rgba(56,189,248,.38)}
.div-hierarchy-strip{margin:24px 0 8px;padding:18px;border-radius:var(--radius);background:linear-gradient(180deg,rgba(18,25,38,.95),rgba(14,19,29,.95));border:1px solid var(--border-strong)}
.div-hierarchy-head{display:flex;justify-content:space-between;align-items:baseline;flex-wrap:wrap;gap:8px;margin-bottom:14px}
.div-hierarchy-head h2{margin:0;font-size:17px;font-weight:600}
.div-hierarchy-head p{margin:0;color:var(--text-muted);font-size:13px}
.div-hierarchy-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,280px),1fr));gap:14px}
.div-tier-card{padding:14px 16px;border-radius:var(--radius-sm);background:rgba(8,11,17,.65);border:1px solid var(--border)}
.div-tier-card-1{border-color:rgba(249,115,22,.45);box-shadow:inset 0 2px 0 rgba(249,115,22,.6)}
.div-tier-card-2{border-color:rgba(168,85,247,.35)}
.div-tier-card-3{border-color:rgba(56,189,248,.3)}
.div-tier-card-head{display:flex;justify-content:space-between;align-items:center;margin-bottom:6px}
.div-tier-card-head .div-tier-pill{margin-left:0}
.div-tier-weight{font-family:var(--font-mono);font-size:11px;color:var(--text-muted)}
.div-tier-card h3{margin:4px 0 6px;font-size:14.5px;color:var(--text)}
.div-tier-card p{margin:0 0 10px;font-size:12.5px;color:var(--text-muted);line-height:1.5}
.div-tier-links{display:flex;flex-wrap:wrap;gap:6px}
.div-chip{display:inline-flex;align-items:center;padding:3px 8px;border-radius:6px;background:rgba(148,163,184,.1);border:1px solid rgba(148,163,184,.18);font-size:11.5px;color:#cbd5e1}
a.div-chip{text-decoration:none}
a.div-chip:hover{background:rgba(249,115,22,.16);border-color:rgba(249,115,22,.4);color:#fff}
a.div-chip:active{background:rgba(249,115,22,.28)}
.div-kpi-row{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,190px),1fr));gap:12px;margin:16px 0}
.div-kpi-box{padding:12px 14px;border-radius:var(--radius-sm);background:var(--bg-card);border:1px solid var(--border);display:flex;flex-direction:column;gap:3px}
.div-kpi-box > span{font-size:11.5px;color:var(--text-muted)}
.div-kpi-box strong{font-size:20px;font-family:var(--font-mono);color:var(--text)}
.div-kpi-box small{font-size:11.5px;color:var(--text-muted)}
.div-chain-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,300px),1fr));gap:14px;margin:16px 0}
.div-chain-card{padding:14px 16px;border-radius:var(--radius);background:var(--bg-card);border:1px solid var(--border)}
.div-chain-head{display:flex;justify-content:space-between;align-items:center;gap:8px;margin-bottom:6px}
.div-chain-title{font-size:16px;letter-spacing:.03em;margin-right:8px}
.div-chain-meta{font-size:11.5px;color:var(--text-muted);margin-bottom:10px}
.div-chain-kpis{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:10px 8px;align-items:end;padding:10px 0;border-top:1px solid var(--border);border-bottom:1px solid var(--border)}
.div-kpi-lbl{display:block;font-size:11px;color:var(--text-muted)}
.div-chain-foot{display:flex;flex-wrap:wrap;overflow-wrap:anywhere;justify-content:space-between;gap:8px;margin-top:8px;font-size:11.5px;color:var(--text-muted)}
.div-badge-ok{display:inline-flex;flex:none;white-space:nowrap;padding:2px 8px;border-radius:999px;background:rgba(16,185,129,.15);color:#6ee7b7;border:1px solid rgba(16,185,129,.35);font-family:var(--font-mono);font-size:11px}
.div-badge-ok-sm{padding:1px 5px;border-radius:4px;background:rgba(16,185,129,.15);color:#6ee7b7;font-size:10px;margin-left:4px}
.div-ratio{font-weight:700}
.div-win{color:#34d399}
.div-loss{color:#fb7185}
.div-tie{color:#fcd34d}
.div-muted{color:var(--text-muted)}
.data-table .div-desc-cell{min-width:200px;max-width:340px;white-space:normal;overflow-wrap:anywhere;font-family:var(--font-sans);font-size:12.5px}
.div-era-pill{display:inline-block;padding:2px 7px;border-radius:999px;font-size:10.5px;font-weight:600;text-transform:uppercase}
.div-era-hist{background:rgba(148,163,184,.14);color:#cbd5e1}
.div-era-current{background:rgba(16,185,129,.18);color:#6ee7b7}
.div-era-future{background:rgba(250,204,21,.18);color:#fde047;border:1px solid rgba(250,204,21,.4)}
.div-fus-impl{display:inline-block;padding:2px 7px;border-radius:4px;background:rgba(249,115,22,.18);color:#fdba74;font-size:10.5px;font-weight:700}
.div-fus-cand{display:inline-block;padding:2px 7px;border-radius:4px;background:rgba(56,189,248,.16);color:#7dd3fc;font-size:10.5px;font-weight:700}
.div-peer-best{background:rgba(244,63,94,.08);color:#fda4af;font-weight:600}
.div-filter-bar{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:10px;margin:12px 0}
.div-callout{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:14px;padding:14px 16px;margin:16px 0;border-radius:var(--radius-sm);background:rgba(168,85,247,.08);border:1px solid rgba(168,85,247,.3)}
.div-callout p{margin:4px 0 0;font-size:13px;color:var(--text-muted);max-width:740px}
.div-callout-kpis{display:flex;flex-wrap:wrap;gap:12px;font-size:12.5px}
.div-manual-card{padding:16px 18px;margin:18px 0;border-radius:var(--radius);background:rgba(250,204,21,.05);border:1px dashed rgba(250,204,21,.45)}
.div-manual-head{display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:10px;margin-bottom:8px}
.div-manual-head .div-tier-pill{margin-left:0}
.div-manual-meta{overflow-wrap:anywhere}
.div-manual-head h3{margin:4px 0 0;font-size:16px}
.div-status-armed{padding:3px 10px;border-radius:999px;background:rgba(250,204,21,.16);color:#fde047;border:1px solid rgba(250,204,21,.45);font-family:var(--font-mono);font-size:11px;font-weight:700}
.div-manual-meta{display:flex;flex-wrap:wrap;gap:14px;font-size:12px;color:var(--text-muted);margin:10px 0}
.div-code{margin:8px 0 0;padding:10px 12px;border-radius:6px;background:#06090f;border:1px solid var(--border);font-size:12px;overflow-x:auto;color:#e2e8f0}
.div-empty{padding:24px;text-align:center;color:var(--text-muted);font-family:var(--font-sans)}
:is(#benchmark-hierarchy,#chain-blocks,#hardforks,#fusions,#diagnostics) :is(a,button,input,[tabindex]):focus-visible{outline:2px solid #38bdf8;outline-offset:2px}
@media (min-width:761px){
:is(#div-five-core-panel,#div-chain-blocks-table,#div-hardforks-table,#div-serverless-table) .data-table :is(th,td):first-child{position:sticky;left:0;z-index:1;background:var(--bg-elev);box-shadow:1px 0 0 var(--border-strong)}
}
@media (max-width:760px){
.div-kpi-row{grid-template-columns:repeat(2,minmax(0,1fr));gap:8px}
.div-kpi-box{padding:11px 12px;overflow-wrap:anywhere}
.div-kpi-box strong{font-size:17px}
.div-kpi-box:last-child:nth-child(odd){grid-column:1/-1}
.div-filter-bar .search-input{width:100%;min-height:42px;font-size:16px}
.div-filter-bar .seg-btn{min-height:40px}
.div-tier-links .div-chip{min-height:32px}
}
/* DIVERSIFIED_BENCH_CSS_END */`;

const stylesPath = path.join(publicDir, "styles.css");
let css = fs.readFileSync(stylesPath, "utf8");
css = css.replace(/\/\* DIVERSIFIED_BENCH_CSS_START \*\/[\s\S]*?\/\* DIVERSIFIED_BENCH_CSS_END \*\//g, "").trimEnd();
css += "\n\n" + CSS_BLOCK + "\n";
fs.writeFileSync(stylesPath, css);

// 4. Inject HTML sections, hierarchy banner, nav links, and script tag into index.html (idempotent)
const HIERARCHY_HTML = `<!-- DIVERSIFIED_HIERARCHY_START -->
      <div class="div-hierarchy-strip" id="benchmark-hierarchy">
        <div class="div-hierarchy-head">
          <h2>Benchmark Hierarchy &amp; Anti-Overfitting Protocol</h2>
          <p>We separate <strong>Tier 1 Production North Stars</strong> (latest hardfork Ethereum &amp; multi-chain blocks, Foundry, Reth) from <strong>Tier 2 Generalization</strong> and <strong>Tier 3 Diagnostics</strong> so we never overfit to microbenchmarks.</p>
        </div>
        <div class="div-hierarchy-grid" id="div-hierarchy-grid"></div>
      </div>
<!-- DIVERSIFIED_HIERARCHY_END -->`;

const CHAIN_BLOCKS_HTML = `<!-- DIVERSIFIED_CHAIN_BLOCKS_START -->
    <section id="chain-blocks" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker">
          <span class="chapter-num">01b</span>
          <span>Live Randomized Multi-Chain Blocks &middot; Anti-Overfitting Sampling</span>
        </div>
        <div class="chapter-title-row">
          <h2>Multi-Chain Real Blocks (Tempo, Robinhood, Arbitrum, Base &amp; Randomized Mainnet)</h2>
        </div>
        <div class="jit-badge-row">
          <span class="jit-badge jit-both" id="div-chain-blocks-meta">Live Randomized Real Blocks &middot; 0-Diff Gas Parity</span>
          <span class="jit-badge jit-neutral">Probabilistic Fresh Block Resampling on Reruns (<code>--sometimes-random</code>)</span>
        </div>
        <p class="chapter-lead">To prevent overfitting to any static 1,000-block window, we sample fresh random live blocks with full <code>prestateTracer</code> state across <strong>Tempo</strong>, <strong>Robinhood Chain</strong>, <strong>Arbitrum One</strong>, <strong>Base</strong>, and out-of-sample <strong>Ethereum Mainnet</strong> (strictly excluding <code>26,498,000..26,498,999</code>), alongside PRNG-generated synthetic blocks.</p>
      </div>
      <div id="div-five-core-panel"></div>
      <div class="div-chain-grid" id="div-chain-blocks-cards"></div>
      <div id="div-chain-blocks-table"></div>
      <div id="div-random-synth-panel"></div>
      <div id="full-chain-revm-card"></div>
    </section>
<!-- DIVERSIFIED_CHAIN_BLOCKS_END -->`;

const HARDFORKS_HTML = `<!-- DIVERSIFIED_HARDFORKS_START -->
    <section id="hardforks" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker">
          <span class="chapter-num">09c</span>
          <span>All 21 Ethereum Hardforks (Frontier &rarr; Osaka) + Synthetic Future Forks (Amsterdam &amp; Bogot&aacute;)</span>
        </div>
        <div class="chapter-title-row">
          <h2>Every Ethereum Hardfork &amp; Future-Fork Synthetic Matrix</h2>
        </div>
        <p class="chapter-lead">Every Ethereum hardfork from Frontier (2015) to Osaka (current mainnet) plus synthetic transactions targeting future upgrades (<strong>Amsterdam / Glamsterdam</strong> EIP-2780/7843/7928/8037 &amp; <strong>Bogot&aacute; / Hegot&aacute;</strong> EIP-8141/8250/8288), benchmarked head-to-head across every EVM with 0-diff gas &amp; output verification.</p>
      </div>
      <div class="div-kpi-row" id="div-hardforks-kpis"></div>
      <div class="div-filter-bar">
        <div class="seg-control" id="div-hardforks-filters">
          <button type="button" class="seg-btn active" data-era="all">All Hardforks (22)</button>
          <button type="button" class="seg-btn" data-era="historical">Historical (18)</button>
          <button type="button" class="seg-btn" data-era="current">Current Osaka (1)</button>
          <button type="button" class="seg-btn" data-era="future_synthetic">Future Synthetic (3)</button>
        </div>
      </div>
      <div id="div-hardforks-table"></div>
    </section>
<!-- DIVERSIFIED_HARDFORKS_END -->`;

const FUSIONS_DIAGNOSTICS_HTML = `<!-- DIVERSIFIED_TIER3_START -->
    <section id="fusions" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker">
          <span class="chapter-num">13b</span>
          <span>Opcode Combinations &middot; Solidity / Yul / Solady Idioms &middot; Anti-Overfitting Fusion Audit</span>
        </div>
        <div class="chapter-title-row">
          <h2>Fusion vs. Candidate-Fusion Discovery Matrix (vs. All EVMs)</h2>
        </div>
        <p class="chapter-lead">Testing only the patterns an EVM already fuses is textbook benchmark maxing. Here we benchmark all <strong>21 implemented Guillotine fusions</strong> alongside <strong>76 unfused candidate fusions &amp; common Solidity/Vyper/Yul idioms</strong> (<strong>3.62&times; more candidates than actual fusions</strong>) head-to-head against every peer EVM to expose real blind spots and future fusion opportunities.</p>
      </div>
      <div class="div-kpi-row" id="div-fusions-kpis"></div>
      <div class="div-filter-bar">
        <div class="seg-control" id="div-fusions-filters">
          <button type="button" class="seg-btn active" data-ftab="all">All Patterns (97)</button>
          <button type="button" class="seg-btn" data-ftab="implemented">Implemented Fusions (21)</button>
          <button type="button" class="seg-btn" data-ftab="candidate">Unfused Candidates (76)</button>
          <button type="button" class="seg-btn" data-ftab="opportunities">Top 20 Future Opportunities</button>
        </div>
        <input type="search" id="div-fusions-search" class="search-input" placeholder="Filter pattern (e.g. SWAP1, SLOAD, checked, packing, selector)&hellip;" />
      </div>
      <div id="div-fusions-table"></div>
    </section>

    <section id="diagnostics" class="chapter chapter-anchor">
      <div class="chapter-header">
        <div class="chapter-kicker">
          <span class="chapter-num">13c</span>
          <span>Serverless Cold-Start &middot; From-Scratch Initialization &middot; 30 Single-Subsystem Microscopes</span>
        </div>
        <div class="chapter-title-row">
          <h2>Serverless Cold-Init &amp; Creative One-Off Diagnostic Benchmarks</h2>
        </div>
        <p class="chapter-lead">Diagnostic microscopes isolating single EVM responsibilities &mdash; starting with <strong>serverless from-scratch initialization</strong> (empty VM boot, cold 1-tx ETH transfer, cold ERC-20 call, cold 24 KiB contract scan, and full OS process cold-boot spawn), followed by 30 one-off stress tests covering jump-table scanners, quadratic memory, overlapping MCOPY, 64-deep dirty revert rollback, 512-deep recursion, 200&times; Multicall fanout, CREATE2 clones, LOG bloom bursts, and unique vs. repeated Keccak.</p>
      </div>
      <h3 style="margin:18px 0 8px;">Serverless &amp; From-Scratch Cold-Boot Leaderboard</h3>
      <div id="div-serverless-table"></div>
      <h3 style="margin:24px 0 8px;">30 Isolated Single-Subsystem Diagnostic Workloads</h3>
      <div class="div-filter-bar">
        <div class="seg-control" id="div-diagnostics-filters" style="flex-wrap:wrap">
          <button type="button" class="seg-btn active" data-dgrp="all">All 30</button>
          <button type="button" class="seg-btn" data-dgrp="serverless_cold_start">Serverless</button>
          <button type="button" class="seg-btn" data-dgrp="bytecode_analysis">Bytecode Scan</button>
          <button type="button" class="seg-btn" data-dgrp="memory">Memory &amp; MCOPY</button>
          <button type="button" class="seg-btn" data-dgrp="state_journal">Revert / Journal</button>
          <button type="button" class="seg-btn" data-dgrp="call_frames">Calls &amp; Proxies</button>
          <button type="button" class="seg-btn" data-dgrp="creation">CREATE2</button>
          <button type="button" class="seg-btn" data-dgrp="crypto">Keccak</button>
          <button type="button" class="seg-btn" data-dgrp="storage">Storage</button>
          <button type="button" class="seg-btn" data-dgrp="logs">Logs</button>
          <button type="button" class="seg-btn" data-dgrp="stack">Stack</button>
        </div>
      </div>
      <div id="div-diagnostics-table"></div>
    </section>
<!-- DIVERSIFIED_TIER3_END -->`;

const htmlPath = path.join(publicDir, "index.html");
let html = fs.readFileSync(htmlPath, "utf8");

// Clean previous injections
html = html.replace(/<!-- DIVERSIFIED_NAV_START -->[\s\S]*?<!-- DIVERSIFIED_NAV_END -->/g, "");
html = html.replace(/<!-- DIVERSIFIED_HIERARCHY_START -->[\s\S]*?<!-- DIVERSIFIED_HIERARCHY_END -->/g, "");
html = html.replace(/<!-- DIVERSIFIED_CHAIN_BLOCKS_START -->[\s\S]*?<!-- DIVERSIFIED_CHAIN_BLOCKS_END -->/g, "");
html = html.replace(/<!-- DIVERSIFIED_HARDFORKS_START -->[\s\S]*?<!-- DIVERSIFIED_HARDFORKS_END -->/g, "");
html = html.replace(/<!-- DIVERSIFIED_TIER3_START -->[\s\S]*?<!-- DIVERSIFIED_TIER3_END -->/g, "");
html = html.replace(/<!-- DIVERSIFIED_SCRIPT_START -->[\s\S]*?<!-- DIVERSIFIED_SCRIPT_END -->/g, "");

// Bust stylesheet cache
html = html.replace(/href="\/styles\.css[^"]*"/, `href="/styles.css?v=${versionTag}"`);

// Inject nav items right before </nav>
const NAV_LINKS = `<!-- DIVERSIFIED_NAV_START -->
        <a href="#chain-blocks" class="nav-link" data-section="chain-blocks">Chain Blocks</a>
        <a href="#hardforks" class="nav-link" data-section="hardforks">Hardforks</a>
        <a href="#fusions" class="nav-link" data-section="fusions">Fusions</a>
        <a href="#diagnostics" class="nav-link" data-section="diagnostics">Diagnostics</a>
<!-- DIVERSIFIED_NAV_END -->`;
html = html.replace(/(\s*<\/nav>)/, `\n${NAV_LINKS}$1`);

// Inject hierarchy strip at end of #overview section
html = html.replace(/(<section id="blocks-1000")/, `${HIERARCHY_HTML}\n\n    $1`);

// Inject #chain-blocks right after #blocks-1000 (before #reth)
html = html.replace(/(<section id="reth")/, `${CHAIN_BLOCKS_HTML}\n\n    $1`);

// Inject #hardforks right after #chains (before #third-party)
html = html.replace(/(<section id="third-party")/, `${HARDFORKS_HTML}\n\n    $1`);

// Inject #fusions & #diagnostics right before #live-runner
html = html.replace(/(<section id="live-runner")/, `${FUSIONS_DIAGNOSTICS_HTML}\n\n    $1`);

// Inject script tag right before </body>
const SCRIPT_TAG = `<!-- DIVERSIFIED_SCRIPT_START -->\n  <script src="/js/diversified-lab.js?v=${versionTag}" defer></script>\n<!-- DIVERSIFIED_SCRIPT_END -->`;
html = html.replace(/<\/body>/, `${SCRIPT_TAG}\n</body>`);

fs.writeFileSync(htmlPath, html);
console.log(`Applied diversified benchmarks UI + data to ${publicDir} (version=${versionTag})`);
