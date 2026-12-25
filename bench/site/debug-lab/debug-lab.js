/**
 * benchmarks.tevm.sh — Interactive Debug Observatory, Bytecode Inspector,
 * Side-by-Side Diff Engine, Issue Radar, Agent Artifacts & AI "Why" Explainer.
 */
import {
  CATEGORY_META,
  ENGINE_PROFILES,
  analyzeBytecode,
  analyzeWorkloadJson,
  buildAgentDebugPrompt,
  buildGitHubIssueMarkdown,
  diffBytecodes,
  diffEnginePairAcrossSuite,
  diffEnginesOnWorkload,
  diffExecutionOutputs,
  disassembleBytecode,
  fmtNsShort,
  getEngineProfile,
} from "./debug-core.mjs";

const $ = (sel, root = document) => root.querySelector(sel);
const $$ = (sel, root = document) => Array.from(root.querySelectorAll(sel));

function esc(s) {
  return String(s ?? "")
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

function showToast(msg) {
  if (typeof window.__benchToast === "function") {
    window.__benchToast(msg);
    return;
  }
  const el = $("#toast");
  if (!el) return;
  el.textContent = msg;
  el.classList.add("show");
  setTimeout(() => el.classList.remove("show"), 2600);
}

/** Smooth-scroll to the lab or runner, or jump there when the visitor asked for reduced motion. */
function scrollToSection(sel) {
  const still = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  $(sel)?.scrollIntoView({ behavior: still ? "auto" : "smooth" });
}

/** Mark one button of a group selected, both visually and for assistive technology. */
function setPressed(buttons, isActive) {
  for (const b of buttons) {
    b.classList.toggle("active", isActive(b));
    b.setAttribute("aria-pressed", String(isActive(b)));
  }
}

const FOCUS_KEYS = ["data-bc-filt", "data-iss-cat", "data-dl-pick-eng"];

/**
 * Run a render that replaces its own controls, then return focus (and the text caret) to the
 * same control, so typing in a filter or stepping through pills by keyboard is not interrupted.
 */
async function keepFocus(render) {
  const el = document.activeElement;
  const attr = FOCUS_KEYS.find((k) => el?.hasAttribute(k));
  const sel = el?.id ? `#${CSS.escape(el.id)}` : attr ? `[${attr}="${CSS.escape(el.getAttribute(attr))}"]` : null;
  const caret = el?.type === "search" ? [el.selectionStart, el.selectionEnd] : null;
  await render();
  if (!sel || document.activeElement !== document.body) return;
  const next = $(sel);
  next?.focus({ preventScroll: true });
  if (next && caret) next.setSelectionRange(...caret);
}

async function copyText(text, label = "Copied to clipboard") {
  try {
    await navigator.clipboard.writeText(text);
    showToast(label);
  } catch {
    const ta = document.createElement("textarea");
    ta.value = text;
    document.body.appendChild(ta);
    ta.select();
    document.execCommand("copy");
    ta.remove();
    showToast(label);
  }
}

function downloadJson(filename, obj) {
  const blob = new Blob([JSON.stringify(obj, null, 2)], { type: "application/json" });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  a.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

function buildGhNewIssueUrl(title, body) {
  const base = "https://github.com/evmts/guillotine/issues/new";
  const params = new URLSearchParams({
    title: title.slice(0, 180),
    body: body.slice(0, 5800),
  });
  return `${base}?${params.toString()}`;
}

// ---------------------------------------------------------------------------
// State & Lazy Artifact Caches
// ---------------------------------------------------------------------------

const lab = {
  tab: "why", // why | bytecode | diff | issues
  whyScope: "workload", // workload | pairwise | blocks1000
  workload: "snailtracer",
  engineA: "guillotine-jit",
  engineB: "revm",
  mode: "warm",
  // Bytecode tab
  bcSource: "preset", // preset | custom
  bcWorkload: "snailtracer",
  bcContractIdx: 0,
  bcFilter: "all", // all | fusions | loops | host | keccak
  bcSearch: "",
  bcCustomHex: "0x5f355f60015b8215601a578181019150909160019003916005565b9150505f5260205ff3",
  // Diff tab
  diffSubTab: "bytecode", // bytecode | parity
  diffWlA: "bswap64",
  diffWlB: "bswap64_opt",
  diffOnlyChanges: true,
  // Issues tab
  issueCat: "all",
  issueSearch: "",
  // Caches
  index: null,
  issuesData: null,
  blocks1000Debug: null,
  llmsTxt: null,
  workloadArtifactCache: new Map(),
  rawWorkloadCache: new Map(),
  pairDiffCache: new Map(),
};

const EMPTY_HTML = `<div class="dl-empty" role="status">No matching entries.</div>`;

const COMPARE_ENGINES = [
  "guillotine-jit",
  "guillotine",
  "kingfisher",
  "kingfisher-jit",
  "evm2-nightly",
  "evm2",
  "revm",
  "evmone-advanced",
  "evmone-baseline",
  "ethrex-levm",
  "gevm",
  "geth",
  "guillotine-nofusion",
];

async function fetchJsonCached(url) {
  const r = await fetch(url);
  if (!r.ok) throw new Error(`HTTP ${r.status} for ${url}`);
  return r.json();
}

async function ensureIndex() {
  if (!lab.index) {
    lab.index = await fetchJsonCached("/artifacts/index.json");
  }
  return lab.index;
}

async function ensureIssues() {
  if (!lab.issuesData) {
    lab.issuesData = await fetchJsonCached("/artifacts/issues.json");
  }
  return lab.issuesData;
}

async function ensureBlocks1000Debug() {
  if (!lab.blocks1000Debug) {
    lab.blocks1000Debug = await fetchJsonCached("/artifacts/blocks-1000-debug.json");
  }
  return lab.blocks1000Debug;
}

async function ensureWorkloadArtifact(name) {
  if (!lab.workloadArtifactCache.has(name)) {
    const data = await fetchJsonCached(`/artifacts/workloads/${encodeURIComponent(name)}.json`);
    lab.workloadArtifactCache.set(name, data);
  }
  return lab.workloadArtifactCache.get(name);
}

async function ensureRawWorkload(name) {
  if (!lab.rawWorkloadCache.has(name)) {
    const data = await fetchJsonCached(`/workloads/${encodeURIComponent(name)}.json`);
    lab.rawWorkloadCache.set(name, data);
  }
  return lab.rawWorkloadCache.get(name);
}

async function ensurePairDiff(pairId) {
  if (!lab.pairDiffCache.has(pairId)) {
    const data = await fetchJsonCached(`/artifacts/diffs/${encodeURIComponent(pairId)}.json`);
    lab.pairDiffCache.set(pairId, data);
  }
  return lab.pairDiffCache.get(pairId);
}

function getSiteData() {
  return window.__benchState?.data || null;
}

function populateSelects(index) {
  const workloads = index?.workloads || [];
  const wlOptionsHtml = workloads
    .map((w) => `<option value="${esc(w.name)}">${esc(w.name)} (${esc(w.category)} · ${w.code_bytes} B)</option>`)
    .join("");
  const engOptionsHtml = COMPARE_ENGINES.map((id) => `<option value="${esc(id)}">${esc(getEngineProfile(id).name)}</option>`).join("");

  for (const selId of ["#dl-wl-select", "#dl-bc-wl-select", "#dl-diff-wl-a", "#dl-diff-wl-b"]) {
    const el = $(selId);
    if (el && !el.dataset.populated) {
      el.innerHTML = wlOptionsHtml;
      el.dataset.populated = "1";
    }
  }
  for (const selId of ["#dl-eng-a", "#dl-eng-b"]) {
    const el = $(selId);
    if (el && !el.dataset.populated) {
      el.innerHTML = engOptionsHtml;
      el.dataset.populated = "1";
    }
  }

  if ($("#dl-wl-select")) $("#dl-wl-select").value = lab.workload;
  if ($("#dl-bc-wl-select")) $("#dl-bc-wl-select").value = lab.bcWorkload;
  if ($("#dl-diff-wl-a")) $("#dl-diff-wl-a").value = lab.diffWlA;
  if ($("#dl-diff-wl-b")) $("#dl-diff-wl-b").value = lab.diffWlB;
  if ($("#dl-eng-a")) $("#dl-eng-a").value = lab.engineA;
  if ($("#dl-eng-b")) $("#dl-eng-b").value = lab.engineB;

  const badge = $("#dl-header-stats");
  if (badge && index?.counts) {
    const aiModel = index.ai_explanations_meta?.model || "telemetry-grounded";
    badge.innerHTML = `
      <span class="jit-badge jit-both">${index.counts.workloads} Workloads Disassembled &amp; Profiled</span>
      <span class="jit-badge jit-off">${index.counts.issues} Flagged Issues &amp; Optimization Targets</span>
      <span class="jit-badge jit-neutral">AI Explanations: ${esc(aiModel)} (Telemetry-Grounded)</span>
    `;
  }
}

// ---------------------------------------------------------------------------
// Tab 1: Engine Diff & AI "Why" Explainer
// ---------------------------------------------------------------------------

function renderAiCardHtml(ai, subtitle) {
  if (!ai) return "";
  const tags = (ai.key_mechanism_tags || []).map((t) => `<span class="dl-mech-tag">${esc(t)}</span>`).join("");
  const opts = (ai.optimization_opportunities || []).map((o) => `<li>${esc(o)}</li>`).join("");
  return `
    <div class="dl-ai-card">
      <div class="dl-ai-head">
        <div class="dl-ai-badge-row">
          <span class="dl-ai-pill">AI Explanation</span>
          <span class="dl-ai-meta">Generated from a saved run &middot; <code>${esc(ai.model || "telemetry-v1")}</code></span>
        </div>
        ${subtitle ? `<span class="dl-ai-sub">${esc(subtitle)}</span>` : ""}
      </div>
      <p class="dl-ai-meta">This analysis may cover different engines or timings. Use the selected benchmark results for comparisons.</p>
      <p class="dl-ai-summary">${esc(ai.summary || "")}</p>
      <div class="dl-ai-grid">
        ${ai.why_fastest ? `<div class="dl-ai-box"><strong>Why Fastest Wins</strong><p>${esc(ai.why_fastest)}</p></div>` : ""}
        ${ai.why_slowest ? `<div class="dl-ai-box"><strong>Why Trailing Engines Lag</strong><p>${esc(ai.why_slowest)}</p></div>` : ""}
        ${ai.where_a_wins ? `<div class="dl-ai-box"><strong>Where Engine A Leads</strong><p>${esc(ai.where_a_wins)}</p></div>` : ""}
        ${ai.where_b_wins ? `<div class="dl-ai-box"><strong>Where Engine B Leads / Closes Gap</strong><p>${esc(ai.where_b_wins)}</p></div>` : ""}
        ${ai.guillotine_vs_peers ? `<div class="dl-ai-box dl-ai-box-wide"><strong>Guillotine vs Peers</strong><p>${esc(ai.guillotine_vs_peers)}</p></div>` : ""}
        ${ai.key_takeaway ? `<div class="dl-ai-box dl-ai-box-wide"><strong>Engineering Takeaway</strong><p>${esc(ai.key_takeaway)}</p></div>` : ""}
      </div>
      ${opts ? `<div class="dl-ai-opts"><strong>Actionable Optimization Targets</strong><ul>${opts}</ul></div>` : ""}
      ${tags ? `<div class="dl-mech-row">${tags}</div>` : ""}
    </div>
  `;
}

async function renderWhyTab() {
  const out = $("#dl-why-output");
  if (!out) return;
  out.innerHTML = `<div class="dl-loading" role="status">Loading telemetry &amp; bytecode attribution&hellip;</div>`;

  // Show/hide controls based on scope
  const wlWrap = $("#dl-wl-select-wrap");
  const pairWrap = $("#dl-engine-pair-wrap");
  const modeWrap = $("#dl-mode-wrap");
  if (wlWrap) wlWrap.classList.toggle("hidden", lab.whyScope !== "workload");
  if (pairWrap) pairWrap.classList.toggle("hidden", lab.whyScope === "blocks1000");
  if (modeWrap) modeWrap.classList.toggle("hidden", lab.whyScope === "blocks1000");

  try {
    const index = await ensureIndex();

    // Scope C: 1,000-Block Mainnet Replay Attribution
    if (lab.whyScope === "blocks1000") {
      const b1k = await ensureBlocks1000Debug();
      const rows = (b1k.configs || [])
        .filter((c) => c.cold_ms > 0)
        .sort((a, b) => a.cold_ms - b.cold_ms);
      out.innerHTML = `
        <div class="dl-kpi-grid">
          <div class="dl-kpi"><div class="dl-kpi-lbl">1-Core Cold Leader</div><div class="dl-kpi-val speedup-win">${b1k.fastest_1core_cold ? `${b1k.fastest_1core_cold.cold_mgas} MGas/s` : "—"}</div><div class="dl-kpi-sub">${esc(b1k.fastest_1core_cold?.name || "")}</div></div>
          <div class="dl-kpi"><div class="dl-kpi-lbl">1-Core Realistic Warm</div><div class="dl-kpi-val">${b1k.fastest_1core_realistic_warm ? `${b1k.fastest_1core_realistic_warm.realistic_warm_mgas} MGas/s` : "—"}</div><div class="dl-kpi-sub">${esc(b1k.fastest_1core_realistic_warm?.name || "")}</div></div>
          <div class="dl-kpi"><div class="dl-kpi-lbl">Dataset Scale</div><div class="dl-kpi-val">15,136 Contracts</div><div class="dl-kpi-sub">298,346 txs &middot; 30.29 GGas &middot; Osaka</div></div>
          <div class="dl-kpi"><div class="dl-kpi-lbl">Agent Artifact</div><div class="dl-kpi-val"><a href="/artifacts/blocks-1000-debug.json" target="_blank" rel="noopener">blocks-1000-debug.json &#8599;</a></div><div class="dl-kpi-sub">All ${rows.length} configs attributed</div></div>
        </div>
        ${renderAiCardHtml(b1k.ai_explanation, "1,000-Block Osaka Mainnet Replay")}
        <div class="panel dl-subpanel">
          <div class="panel-head"><div><h4>Per-Config Speed Attribution &amp; Realism Disclosures</h4><p class="panel-sub">Why each configuration lands at its exact Cold, Realistic Warm, and Cached throughput</p></div></div>
          <div class="table-wrap">
            <table class="data-table">
              <thead><tr><th>Configuration</th><th class="num">Cold MGas/s</th><th class="num">Real Warm</th><th class="num">Cached</th><th class="num">vs geth</th><th class="num">RSS</th><th>Key Speed Drivers</th></tr></thead>
              <tbody>
                ${rows
                  .map(
                    (c) => `
                  <tr>
                    <td><strong>${esc(c.short_name || c.name)}</strong> ${c.unrealistic ? '<span class="pill pill-amber">⚠</span>' : ""} ${c.cores > 1 ? `<span class="pill">${c.cores}c</span>` : ""} ${c.keccak_cache !== "off" ? `<span class="pill pill-sky">KC ${esc(c.keccak_cache)}</span>` : ""}</td>
                    <td class="num">${c.cold_mgas ?? "—"}</td>
                    <td class="num">${c.realistic_warm_mgas ?? "—"}</td>
                    <td class="num">${c.warm_mgas ?? "—"}</td>
                    <td class="num speedup-pos">${c.vs_geth_cold ? `${c.vs_geth_cold}×` : "—"}</td>
                    <td class="num">${c.rss_mib ? `${c.rss_mib.toFixed(0)} MiB` : "—"}</td>
                    <td class="dl-factors-cell">${(c.key_factors || []).map((f) => `<div>&bull; ${esc(f)}</div>`).join("") || "—"}</td>
                  </tr>`,
                  )
                  .join("")}
              </tbody>
            </table>
          </div>
        </div>
      `;
      return;
    }

    // Scope B: Full 45-Suite Pairwise Engine Diff
    if (lab.whyScope === "pairwise") {
      const siteData = getSiteData();
      const modeResults = siteData?.bare_metal?.results?.[lab.mode] || {};
      const wlMetaMap = Object.fromEntries((siteData?.workloads || []).map((w) => [w.name, w]));
      const waStubMap = Object.fromEntries(
        (index.workloads || []).map((w) => [
          w.name,
          {
            totalCodeBytes: w.code_bytes,
            aggregate: { dispatchReductionPct: w.dispatch_reduction_pct, loopCount: w.loop_count },
            primaryContract: { bottleneck: { primaryRegime: w.primary_regime, primaryRegimeLabel: w.primary_regime_label } },
          },
        ]),
      );

      // Check if we have a pre-generated AI pair explanation matching this rivalry
      const prePair = (index.diffs || []).find((d) => d.engineA === lab.engineA && d.engineB === lab.engineB && d.mode === lab.mode);
      let pairArtifact = null;
      if (prePair) {
        try {
          pairArtifact = await ensurePairDiff(prePair.id);
        } catch {}
      }

      const suiteDiff =
        pairArtifact ||
        diffEnginePairAcrossSuite({
          modeResults,
          workloadMetaMap: wlMetaMap,
          workloadAnalysisMap: waStubMap,
          engineAId: lab.engineA,
          engineBId: lab.engineB,
          mode: lab.mode,
        });

      const profA = getEngineProfile(lab.engineA);
      const profB = getEngineProfile(lab.engineB);
      const gm = suiteDiff.geomeanAOverB;

      out.innerHTML = `
        <div class="dl-kpi-grid">
          <div class="dl-kpi">
            <div class="dl-kpi-lbl">${esc(profA.name)} vs ${esc(profB.name)} (${esc(lab.mode)})</div>
            <div class="dl-kpi-val ${gm >= 1.05 ? "speedup-win" : gm <= 0.95 ? "dl-loss" : ""}">${gm ? `${gm.toFixed(2)}×` : "—"}</div>
            <div class="dl-kpi-sub">Geomean across ${suiteDiff.count} workloads (&gt;1× favors ${esc(profA.name)})</div>
          </div>
          <div class="dl-kpi">
            <div class="dl-kpi-lbl">Win / Loss / Tie (±5%)</div>
            <div class="dl-kpi-val">${suiteDiff.winsA}W &middot; ${suiteDiff.winsB}L &middot; ${suiteDiff.ties}T</div>
            <div class="dl-kpi-sub">${esc(profA.name)} wins ${suiteDiff.winsA}/${suiteDiff.count}</div>
          </div>
          <div class="dl-kpi">
            <div class="dl-kpi-lbl">Biggest ${esc(profA.name)} Win</div>
            <div class="dl-kpi-val speedup-win">${suiteDiff.topWinsA?.[0] ? `${suiteDiff.topWinsA[0].speedupAOverB.toFixed(2)}×` : "—"}</div>
            <div class="dl-kpi-sub mono">${esc(suiteDiff.topWinsA?.[0]?.workload || "—")}</div>
          </div>
          <div class="dl-kpi">
            <div class="dl-kpi-lbl">Strongest ${esc(profB.name)} Case</div>
            <div class="dl-kpi-val">${suiteDiff.topWinsB?.[0] ? `${(1 / suiteDiff.topWinsB[0].speedupAOverB).toFixed(2)}×` : "—"}</div>
            <div class="dl-kpi-sub mono">${esc(suiteDiff.topWinsB?.[0]?.workload || "—")}</div>
          </div>
        </div>
        ${
          pairArtifact?.ai_explanation
            ? renderAiCardHtml(pairArtifact.ai_explanation, `${profA.name} vs ${profB.name} · ${lab.mode}`)
            : `<div class="dl-ai-card"><div class="dl-ai-head"><span class="dl-ai-pill">Architecture Diff</span><span class="dl-ai-meta">${esc(profA.tier)} vs ${esc(profB.tier)}</span></div><p class="dl-ai-summary"><strong>${esc(profA.name)}:</strong> ${esc(profA.dispatch)}<br/><strong>${esc(profB.name)}:</strong> ${esc(profB.dispatch)}</p></div>`
        }
        <div class="panel dl-subpanel">
          <div class="panel-head">
            <div><h4>Per-Workload Speedup Breakdown (${suiteDiff.count} Workloads)</h4><p class="panel-sub">Click any workload to open its annotated bytecode disassembly &amp; AI explanation</p></div>
            <div class="dl-btn-row">
              <button type="button" class="btn-subtle" id="dl-download-pair-json">Download Diff JSON</button>
            </div>
          </div>
          <div class="table-wrap">
            <table class="data-table">
              <thead><tr><th>Workload</th><th>Category</th><th>Primary Bottleneck</th><th class="num">Fusion %</th><th class="num">${esc(profA.name)}</th><th class="num">${esc(profB.name)}</th><th class="num">Speedup (A/B)</th><th></th></tr></thead>
              <tbody>
                ${(suiteDiff.rows || [])
                  .map(
                    (r) => `
                  <tr>
                    <td class="mono">${esc(r.workload)}</td>
                    <td class="hbar-subval">${esc(r.category)}</td>
                    <td><span class="dl-regime-pill">${esc(r.regimeLabel)}</span></td>
                    <td class="num">${r.dispatchReductionPct != null ? `-${r.dispatchReductionPct}%` : "—"}</td>
                    <td class="num">${fmtNsShort(r.medianA)}</td>
                    <td class="num">${fmtNsShort(r.medianB)}</td>
                    <td class="num ${r.speedupAOverB >= 1.05 ? "speedup-win" : r.speedupAOverB <= 0.95 ? "dl-loss" : ""}">${r.speedupAOverB.toFixed(2)}×</td>
                    <td><button type="button" class="btn-jump" data-dl-inspect-wl="${esc(r.workload)}">Inspect &rarr;</button></td>
                  </tr>`,
                  )
                  .join("")}
              </tbody>
            </table>
          </div>
        </div>
      `;
      const dlBtn = $("#dl-download-pair-json");
      if (dlBtn) {
        dlBtn.onclick = () => downloadJson(`diff-${lab.engineA}-vs-${lab.engineB}-${lab.mode}.json`, suiteDiff);
      }
      return;
    }

    // Scope A: Single Workload Deep Diff + AI Why
    const art = await ensureWorkloadArtifact(lab.workload);
    const bucket = art.telemetry?.[lab.mode] || art.telemetry?.warm || {};
    const coldBucket = art.telemetry?.cold || {};
    const diff = diffEnginesOnWorkload({
      workloadName: art.workload,
      workloadAnalysis: art.bytecode_analysis,
      mode: lab.mode,
      engineAId: lab.engineA,
      engineBId: lab.engineB,
      resultA: bucket[lab.engineA],
      resultB: bucket[lab.engineB],
      extraContext: {
        coldA: coldBucket[lab.engineA],
        coldB: coldBucket[lab.engineB],
        nofusionNs: art.telemetry?.warm?.["guillotine-nofusion"]?.median_ns ?? null,
      },
    });

    const wa = art.bytecode_analysis || {};
    const agg = wa.aggregate || {};
    const pc = wa.primaryContract || {};
    const factors = pc.bottleneck?.factors || [];

    const allRanked = Object.entries(bucket)
      .filter(([, r]) => r?.median_ns > 0)
      .sort((a, b) => a[1].median_ns - b[1].median_ns);
    const maxNs = allRanked.length ? allRanked[allRanked.length - 1][1].median_ns : 1;

    out.innerHTML = `
      <div class="dl-kpi-grid">
        <div class="dl-kpi">
          <div class="dl-kpi-lbl">${esc(diff.engineA.name)} (${esc(lab.mode)})</div>
          <div class="dl-kpi-val">${fmtNsShort(diff.engineA.median_ns)}</div>
          <div class="dl-kpi-sub">${diff.engineA.mgas_per_sec ? `${diff.engineA.mgas_per_sec.toFixed(0)} MGas/s` : esc(diff.engineA.tier)}</div>
        </div>
        <div class="dl-kpi">
          <div class="dl-kpi-lbl">${esc(diff.engineB.name)} (${esc(lab.mode)})</div>
          <div class="dl-kpi-val">${fmtNsShort(diff.engineB.median_ns)}</div>
          <div class="dl-kpi-sub">${diff.engineB.mgas_per_sec ? `${diff.engineB.mgas_per_sec.toFixed(0)} MGas/s` : esc(diff.engineB.tier)}</div>
        </div>
        <div class="dl-kpi">
          <div class="dl-kpi-lbl">Relative Speed (A vs B)</div>
          <div class="dl-kpi-val ${diff.speedupAOverB >= 1.05 ? "speedup-win" : diff.speedupAOverB <= 0.95 ? "dl-loss" : ""}">${diff.speedupAOverB ? `${diff.speedupAOverB.toFixed(2)}×` : "—"}</div>
          <div class="dl-kpi-sub">${diff.isTie ? "Statistical tie (±5%)" : diff.winner === lab.engineA ? `${esc(diff.engineA.name)} faster` : diff.winner ? `${esc(diff.engineB.name)} faster` : "Missing sample"}</div>
        </div>
        <div class="dl-kpi">
          <div class="dl-kpi-lbl">Bytecode &amp; Fusion Profile</div>
          <div class="dl-kpi-val">-${agg.dispatchReductionPct ?? 0}% Dispatches</div>
          <div class="dl-kpi-sub">${(wa.totalCodeBytes || 0).toLocaleString("en-US")} B &middot; ${agg.totalOps || 0} ops &middot; ${agg.loopCount || 0} loops</div>
        </div>
      </div>

      ${renderAiCardHtml(art.ai_explanation, `${art.workload} · ${art.category} · ${art.hardfork}`)}

      <div class="two-col-grid dl-two-col">
        <div class="panel dl-subpanel">
          <div class="panel-head">
            <div><h4>Why ${esc(diff.engineA.name)} vs ${esc(diff.engineB.name)}?</h4><p class="panel-sub">${esc(diff.headline)}</p></div>
          </div>
          <div class="dl-driver-list">
            ${(diff.drivers || [])
              .map(
                (d) => `
              <div class="dl-driver-item dl-impact-${esc(d.impact)}">
                <div class="dl-driver-head"><strong>${esc(d.factor)}</strong><span class="dl-impact-pill">${esc(d.impact)}</span></div>
                <p>${esc(d.detail)}</p>
              </div>`,
              )
              .join("")}
          </div>
          ${
            factors.length
              ? `<div class="dl-factor-bars"><h5>Bytecode Bottleneck Factor Weights</h5>${factors
                  .map(
                    (f) => `
                <div class="dl-fbar-row">
                  <div class="dl-fbar-meta"><span>${esc(f.label)}</span><strong>${f.weightPct}%</strong></div>
                  <div class="dl-fbar-track"><span style="width:${f.weightPct}%"></span></div>
                </div>`,
                  )
                  .join("")}</div>`
              : ""
          }
        </div>

        <div class="panel dl-subpanel">
          <div class="panel-head">
            <div><h4>All Measured Engines on <code>${esc(art.workload)}</code> (${esc(lab.mode)})</h4><p class="panel-sub">Click any row to swap into Engine A / Engine B</p></div>
          </div>
          <div class="hbar-chart">
            ${allRanked
              .map(([id, r]) => {
                const isSel = id === lab.engineA || id === lab.engineB;
                const canPick = COMPARE_ENGINES.includes(id) && id !== lab.engineA;
                const pct = Math.max(4, (r.median_ns / maxNs) * 100);
                const ratio = allRanked[0] ? r.median_ns / allRanked[0][1].median_ns : 1;
                const color = id.includes("guillotine-jit")
                  ? "#facc15"
                  : id.includes("guillotine")
                    ? "#f97316"
                    : id.includes("kingfisher")
                      ? "#14b8a6"
                      : id.includes("evm2")
                        ? "#a855f7"
                        : id.includes("revm")
                          ? "#38bdf8"
                          : "#64748b";
                return `
                  <div class="hbar-row ${isSel ? "dl-row-highlight" : ""}" ${canPick ? `data-dl-pick-eng="${esc(id)}" role="button" tabindex="0" aria-pressed="${id === lab.engineB}" title="Click to compare as Engine B"` : ""}>
                    <div class="hbar-label"><span class="hbar-label-text">${esc(getEngineProfile(id).name)}${id === lab.engineA ? " [A]" : id === lab.engineB ? " [B]" : ""}</span></div>
                    <div class="hbar-track"><div class="hbar-fill" style="width:${pct.toFixed(1)}%;background:${color};transform:scaleX(1)"></div></div>
                    <div class="hbar-val"><span>${fmtNsShort(r.median_ns)}</span><span class="hbar-subval">${ratio.toFixed(2)}×</span></div>
                  </div>`;
              })
              .join("")}
          </div>
          <div class="dl-action-bar">
            <button type="button" class="btn-subtle" id="dl-open-bc-btn">Inspect Disassembly &rarr;</button>
            <button type="button" class="btn-subtle" id="dl-copy-agent-btn">Copy Agent Debug Prompt</button>
            <button type="button" class="btn-subtle" id="dl-dl-art-btn">Download Artifact JSON</button>
            <a class="btn-subtle" target="_blank" rel="noopener" href="${esc(
              buildGhNewIssueUrl(
                `Benchmark discussion: ${diff.engineA.name} vs ${diff.engineB.name} on ${art.workload}`,
                buildGitHubIssueMarkdown({
                  title: `${diff.engineA.name} vs ${diff.engineB.name} on ${art.workload} (${lab.mode})`,
                  workloadAnalysis: wa,
                  engineDiff: diff,
                }),
              ),
            )}">Report Issue on GitHub &#8599;</a>
          </div>
        </div>
      </div>
    `;

    $("#dl-open-bc-btn").onclick = () => {
      lab.bcSource = "preset";
      lab.bcWorkload = art.workload;
      lab.bcContractIdx = 0;
      switchTab("bytecode");
    };
    $("#dl-copy-agent-btn").onclick = () => {
      const brief = buildAgentDebugPrompt({
        workloadName: art.workload,
        workloadAnalysis: wa,
        engineDiff: diff,
        aiExplanation: art.ai_explanation,
        artifactUrl: art.artifact_url,
      });
      copyText(brief, "Copied agent debug prompt (Markdown)");
    };
    $("#dl-dl-art-btn").onclick = () => downloadJson(`artifact-${art.workload}.json`, art);
  } catch (err) {
    out.innerHTML = `<div class="dl-error" role="alert">Failed to load debug artifact: ${esc(err.message)}</div>`;
  }
}

// ---------------------------------------------------------------------------
// Tab 2: Bytecode Inspector & Annotated Disassembly
// ---------------------------------------------------------------------------

async function renderBytecodeTab() {
  const out = $("#dl-bc-output");
  if (!out) return;

  const presetWrap = $("#dl-bc-preset-controls");
  const customWrap = $("#dl-bc-custom-controls");
  if (presetWrap) presetWrap.classList.toggle("hidden", lab.bcSource !== "preset");
  if (customWrap) customWrap.classList.toggle("hidden", lab.bcSource !== "custom");

  let codeHex = "";
  let contractsList = [];
  let titleLabel = "";
  let workloadMeta = null;

  try {
    if (lab.bcSource === "preset") {
      out.innerHTML = `<div class="dl-loading" role="status">Fetching &amp; disassembling <code>${esc(lab.bcWorkload)}.json</code>&hellip;</div>`;
      const raw = await ensureRawWorkload(lab.bcWorkload);
      const txTo = (raw.tx?.to || "").toLowerCase();
      contractsList = (raw.accounts || [])
        .filter((a) => (a.code || "").length > 2)
        .sort((a, b) => ((b.address || "").toLowerCase() === txTo ? 1 : 0) - ((a.address || "").toLowerCase() === txTo ? 1 : 0) || (b.code || "").length - (a.code || "").length);
      const idx = Math.min(lab.bcContractIdx, Math.max(0, contractsList.length - 1));
      lab.bcContractIdx = idx;
      const chosen = contractsList[idx];
      if (!chosen) {
        const calldataHex = raw.tx?.input || "0x";
        const cdBytes = Math.max(0, (calldataHex.replace(/^0x/i, "").length) / 2);
        out.innerHTML = `
          <div class="dl-ai-card">
            <div class="dl-ai-head"><span class="dl-ai-pill">Direct Native Precompile Call</span><span class="dl-ai-meta"><code>${esc(raw.tx?.to || "")}</code> &middot; ${esc(raw.hardfork)}</span></div>
            <p class="dl-ai-summary"><strong>${esc(raw.name)}</strong> invokes the native precompile at <code>${esc(raw.tx?.to || "")}</code> directly with <strong>0 bytes of EVM bytecode</strong> and <strong>${cdBytes.toLocaleString("en-US")} bytes</strong> of input calldata. Benchmark latency measures host cryptographic library performance (e.g. libsecp256k1, BLST, SHA-NI, ADX/BMI2 big-int, P-256) rather than EVM interpreter/JIT dispatch.</p>
            <div class="dl-iss-repro mono" style="max-height:140px;overflow:auto">tx.input (${cdBytes} B): ${esc(calldataHex.slice(0, 600))}${calldataHex.length > 600 ? "…" : ""}</div>
          </div>
        `;
        return;
      }
      codeHex = chosen.code || "";
      titleLabel = `${raw.name} · ${chosen?.address || "contract"}`;
      workloadMeta = {
        category: raw.category,
        accountCount: (raw.accounts || []).length,
        storageSlots: (chosen?.storage || []).length,
      };
    } else {
      codeHex = $("#dl-bc-custom-hex")?.value || lab.bcCustomHex || "";
      lab.bcCustomHex = codeHex;
      titleLabel = "Custom EVM Bytecode";
      workloadMeta = { category: "custom", accountCount: 1, storageSlots: 0 };
    }

    const analysis = analyzeBytecode(codeHex, workloadMeta);
    const dis = analysis._disassembly;
    const allIns = dis.instructions;

    // Filter disassembly instructions
    const q = lab.bcSearch.trim().toLowerCase();
    const filtered = allIns.filter((ins) => {
      if (lab.bcFilter === "fusions" && !ins.fusion) return false;
      if (lab.bcFilter === "loops" && !ins.isBackEdge && !ins.isJumpdest && ins.staticJumpTarget === null) return false;
      if (lab.bcFilter === "host" && ins.jitKind !== "host_trampoline" && ins.jitKind !== "host_exit" && ins.jitKind !== "gas_segment_break") return false;
      if (lab.bcFilter === "keccak" && ins.category !== "keccak" && !ins.precompileTarget) return false;
      if (q) {
        const pcHex = `0x${ins.pc.toString(16).padStart(4, "0")}`;
        const hay = `${pcHex} ${ins.name} ${ins.immHex} ${ins.fusion?.pattern || ""} ${ins.precompileTarget?.name || ""} ${ins.selectorHint || ""}`.toLowerCase();
        if (!hay.includes(q)) return false;
      }
      return true;
    });

    const maxShow = 350;
    const visibleIns = filtered.slice(0, maxShow);

    const contractSelectHtml =
      contractsList.length > 1
        ? `<div class="dl-contract-picker"><label for="dl-bc-contract-sel">Contract (${contractsList.length} deployed):</label><select id="dl-bc-contract-sel" class="dl-select mono">${contractsList
            .map((c, i) => `<option value="${i}" ${i === lab.bcContractIdx ? "selected" : ""}>${esc(c.address)} (${Math.floor((c.code.length - 2) / 2).toLocaleString("en-US")} B${i === 0 ? " · primary" : ""})</option>`)
            .join("")}</select></div>`
        : "";

    const catBarHtml = analysis.categoryShares
      .map(
        (c) =>
          `<div class="dl-cat-seg" style="width:${Math.max(1.5, c.pct)}%;background:${c.color}" title="${esc(c.label)}: ${c.count} ops (${c.pct}%)"></div>`,
      )
      .join("");
    const catLegendHtml = analysis.categoryShares
      .map(
        (c) =>
          `<span class="dl-cat-leg"><i style="background:${c.color}"></i>${esc(c.category)} <strong>${c.pct}%</strong> (${c.count})</span>`,
      )
      .join("");

    const fusionListHtml = Object.entries(analysis.fusionByPattern || {})
      .sort((a, b) => b[1] - a[1])
      .slice(0, 10)
      .map(([pat, cnt]) => `<span class="dl-fusion-chip"><code>${esc(pat)}</code> &times;${cnt}</span>`)
      .join("");

    const selListHtml = (analysis.selectors || [])
      .slice(0, 12)
      .map((s) => `<span class="dl-sel-chip mono">${esc(s.selector)}${s.signature ? ` <em>${esc(s.signature)}</em>` : ""}</span>`)
      .join("");

    out.innerHTML = `
      ${contractSelectHtml}
      <div class="dl-kpi-grid">
        <div class="dl-kpi"><div class="dl-kpi-lbl">Bytecode Size</div><div class="dl-kpi-val">${analysis.bytesLen.toLocaleString("en-US")} B</div><div class="dl-kpi-sub">${analysis.executableBytesLen.toLocaleString("en-US")} B code${analysis.metadataBytesLen ? ` + ${analysis.metadataBytesLen} B CBOR metadata` : ""}</div></div>
        <div class="dl-kpi"><div class="dl-kpi-lbl">Guillotine Fusion Compression</div><div class="dl-kpi-val speedup-win">-${analysis.dispatchReductionPct}%</div><div class="dl-kpi-sub">${analysis.totalOps.toLocaleString("en-US")} raw ops &rarr; ${analysis.fusedDispatches.toLocaleString("en-US")} dispatches (${analysis.fusionsMatched} spans)</div></div>
        <div class="dl-kpi"><div class="dl-kpi-lbl">CFG &amp; Loops</div><div class="dl-kpi-val">${analysis.basicBlocks.toLocaleString("en-US")} Blocks</div><div class="dl-kpi-sub">${analysis.loopCount} loop back-edges &middot; ${analysis.jumpdestCount} JUMPDESTs &middot; avg ${analysis.avgOpsPerBlock} ops/blk</div></div>
        <div class="dl-kpi"><div class="dl-kpi-lbl">JIT Trampolines &amp; Regime</div><div class="dl-kpi-val">${analysis.jitProfile.hostTrampolinePct}% Host</div><div class="dl-kpi-sub">${esc(analysis.bottleneck.primaryRegimeLabel)} &middot; ${analysis.jitProfile.within24kLimit ? "≤24KB JIT-eligible" : ">24KB Cap"}</div></div>
      </div>

      <div class="panel dl-subpanel">
        <div class="panel-head">
          <div><h4>Opcode Category Distribution &amp; Superinstruction Fusions</h4><p class="panel-sub">${esc(titleLabel)} &middot; Fingerprint <code>${esc(analysis.fingerprint)}</code></p></div>
          <div class="dl-btn-row">
            <button type="button" class="btn-subtle" id="dl-bc-copy-hex">Copy Hex</button>
            <button type="button" class="btn-subtle" id="dl-bc-send-diff">Send to Bytecode Diff &rarr;</button>
            <button type="button" class="btn-subtle" id="dl-bc-send-byob">Race in Live BYOB &darr;</button>
          </div>
        </div>
        <div class="dl-cat-bar">${catBarHtml}</div>
        <div class="dl-cat-legend">${catLegendHtml}</div>
        ${fusionListHtml ? `<div class="dl-chip-group"><span class="dl-chip-lbl">Detected Guillotine T1 Superinstructions:</span> ${fusionListHtml}</div>` : ""}
        ${selListHtml ? `<div class="dl-chip-group"><span class="dl-chip-lbl">Function Selectors:</span> ${selListHtml}</div>` : ""}
      </div>

      <div class="panel dl-subpanel">
        <div class="panel-head dl-disasm-head">
          <div>
            <h4>Annotated EVM Disassembly</h4>
            <p class="panel-sub">Showing ${visibleIns.length} of ${filtered.length} matching instructions (${allIns.length} total)</p>
          </div>
          <div class="dl-disasm-controls">
            <div class="pill-filter pill-filter-compact" id="dl-bc-filter-pills">
              ${[
                ["all", "All"],
                ["fusions", `Fusions (${analysis.fusionsMatched})`],
                ["loops", `Loops/Jumps (${analysis.loopCount})`],
                ["host", `Host/Gas Breaks (${analysis.jitProfile.gasSegmentBreaks})`],
                ["keccak", "Keccak/Precompile"],
              ]
                .map(([v, l]) => `<button type="button" class="filter-pill ${lab.bcFilter === v ? "active" : ""}" aria-pressed="${lab.bcFilter === v}" data-bc-filt="${v}">${esc(l)}</button>`)
                .join("")}
            </div>
            <input type="search" id="dl-bc-search" class="search-input" value="${esc(lab.bcSearch)}" placeholder="Filter opcode, PC, pattern..." aria-label="Filter opcode, PC, pattern" />
          </div>
        </div>
        <div class="dl-disasm-wrap" tabindex="0" role="region" aria-label="Annotated EVM Disassembly">
          <table class="dl-disasm-table mono">
            <thead><tr><th>PC</th><th>Bytes</th><th>Opcode &amp; Immediate</th><th>Gas</th><th>Annotations (Fusion / CFG / JIT)</th></tr></thead>
            <tbody>
              ${visibleIns
                .map((ins) => {
                  const badges = [];
                  if (ins.fusion) {
                    badges.push(`<span class="dl-tag ${ins.fusion.role === "head" ? "dl-tag-fusion" : "dl-tag-fusion-tail"}">${ins.fusion.role === "head" ? `FUSED: ${esc(ins.fusion.pattern)}` : `↳ ${esc(ins.fusion.pattern)}`}</span>`);
                  }
                  if (ins.isJumpdest) badges.push(`<span class="dl-tag dl-tag-jd">JUMPDEST</span>`);
                  if (ins.isBackEdge) badges.push(`<span class="dl-tag dl-tag-loop">LOOP BACK-EDGE &rarr; 0x${ins.staticJumpTarget.toString(16).padStart(4, "0")}</span>`);
                  else if (ins.staticJumpTarget !== null) badges.push(`<span class="dl-tag dl-tag-jump">&rarr; 0x${ins.staticJumpTarget.toString(16).padStart(4, "0")}</span>`);
                  if (ins.jitKind === "host_trampoline" || ins.jitKind === "host_exit") badges.push(`<span class="dl-tag dl-tag-host">JIT HOST TRAMPOLINE</span>`);
                  else if (ins.jitKind === "gas_segment_break") badges.push(`<span class="dl-tag dl-tag-gas">GAS SEGMENT BREAK</span>`);
                  if (ins.precompileTarget) badges.push(`<span class="dl-tag dl-tag-pre">PRECOMPILE: ${esc(ins.precompileTarget.name)}</span>`);
                  if (ins.selectorHint) badges.push(`<span class="dl-tag dl-tag-sel">SELECTOR: ${esc(ins.selectorHint)}</span>`);
                  const immDisplay = ins.immHex ? `<span class="dl-imm">0x${esc(ins.immHex.length > 24 ? ins.immHex.slice(0, 24) + "…" : ins.immHex)}</span>` : "";
                  const rawDisp = ins.rawHex.length > 14 ? ins.rawHex.slice(0, 14) + "…" : ins.rawHex;
                  return `
                    <tr class="${ins.isBackEdge ? "dl-row-loop" : ins.fusion?.role === "head" ? "dl-row-fused" : ""}">
                      <td class="dl-pc">0x${ins.pc.toString(16).padStart(4, "0")}</td>
                      <td class="dl-raw">${esc(rawDisp)}</td>
                      <td><span class="dl-op dl-op-${esc(ins.category)}">${esc(ins.name)}</span> ${immDisplay}</td>
                      <td class="dl-gas">${ins.baseGas}</td>
                      <td>${badges.join(" ")}</td>
                    </tr>`;
                })
                .join("")}
            </tbody>
          </table>
          ${visibleIns.length ? "" : EMPTY_HTML}
        </div>
      </div>
    `;

    const cSel = $("#dl-bc-contract-sel");
    if (cSel) {
      cSel.onchange = () => {
        lab.bcContractIdx = Number(cSel.value);
        keepFocus(renderBytecodeTab);
      };
    }
    $("#dl-bc-copy-hex").onclick = () => copyText(codeHex, `Copied ${analysis.bytesLen} B hex bytecode`);
    $("#dl-bc-send-diff").onclick = () => {
      lab.diffSubTab = "bytecode";
      const hexAEl = $("#dl-diff-hex-a");
      if (hexAEl) hexAEl.value = codeHex;
      switchTab("diff");
    };
    $("#dl-bc-send-byob").onclick = () => {
      const byobBtn = $('#live-source-seg .seg-btn[data-val="byob"]');
      if (byobBtn) byobBtn.click();
      const ta = $("#byob-bytecode");
      if (ta) {
        ta.value = codeHex.startsWith("0x") ? codeHex : `0x${codeHex}`;
        ta.dispatchEvent(new Event("input", { bubbles: true }));
      }
      scrollToSection("#live-runner");
      showToast("Loaded bytecode into Live BYOB Runner");
    };
    const searchEl = $("#dl-bc-search");
    if (searchEl) {
      searchEl.oninput = () => {
        lab.bcSearch = searchEl.value;
        keepFocus(renderBytecodeTab);
      };
    }
    $$("#dl-bc-filter-pills [data-bc-filt]").forEach((btn) => {
      btn.onclick = () => {
        lab.bcFilter = btn.dataset.bcFilt;
        keepFocus(renderBytecodeTab);
      };
    });
  } catch (err) {
    out.innerHTML = `<div class="dl-error" role="alert">Disassembly error: ${esc(err.message)}</div>`;
  }
}

// ---------------------------------------------------------------------------
// Tab 3: Side-by-Side Bytecode Diff & Parity / Return-Data Diff
// ---------------------------------------------------------------------------

async function loadWorkloadHexToInput(workloadName, textareaSel) {
  const raw = await ensureRawWorkload(workloadName);
  const txTo = (raw.tx?.to || "").toLowerCase();
  const target =
    (raw.accounts || []).find((a) => (a.address || "").toLowerCase() === txTo && (a.code || "").length > 2) ||
    (raw.accounts || []).find((a) => (a.code || "").length > 2);
  const el = $(textareaSel);
  if (el && target?.code) el.value = target.code;
}

async function renderDiffTab() {
  const bcPane = $("#dl-diff-bytecode-pane");
  const parPane = $("#dl-diff-parity-pane");
  if (bcPane) bcPane.classList.toggle("hidden", lab.diffSubTab !== "bytecode");
  if (parPane) parPane.classList.toggle("hidden", lab.diffSubTab !== "parity");

  if (lab.diffSubTab === "bytecode") {
    const hexAEl = $("#dl-diff-hex-a");
    const hexBEl = $("#dl-diff-hex-b");
    if (hexAEl && !hexAEl.value.trim()) await loadWorkloadHexToInput(lab.diffWlA, "#dl-diff-hex-a");
    if (hexBEl && !hexBEl.value.trim()) await loadWorkloadHexToInput(lab.diffWlB, "#dl-diff-hex-b");
    runBytecodeDiffRender();
  } else {
    runParityDiffRender();
  }
}

function runBytecodeDiffRender() {
  const out = $("#dl-diff-bc-output");
  if (!out) return;
  const hexA = $("#dl-diff-hex-a")?.value || "";
  const hexB = $("#dl-diff-hex-b")?.value || "";
  const lblA = $("#dl-diff-wl-a")?.value || "Bytecode A";
  const lblB = $("#dl-diff-wl-b")?.value || "Bytecode B";
  const d = diffBytecodes(hexA, hexB, lblA, lblB);
  const s = d.summary;

  const hunks = lab.diffOnlyChanges ? d.hunks.filter((h) => h.type !== "eq") : d.hunks;
  const shown = hunks.slice(0, 260);
  const fmtSigned = (n) => (n > 0 ? `+${n}` : `${n}`);

  out.innerHTML = `
    <div class="dl-kpi-grid">
      <div class="dl-kpi"><div class="dl-kpi-lbl">Match Status</div><div class="dl-kpi-val ${d.identical ? "speedup-win" : ""}">${d.identical ? "Identical" : "Diff Found"}</div><div class="dl-kpi-sub">+${s.added} added &middot; -${s.removed} removed &middot; ~${s.changed} changed</div></div>
      <div class="dl-kpi"><div class="dl-kpi-lbl">Bytecode Size</div><div class="dl-kpi-val">${s.bytesA} &rarr; ${s.bytesB} B</div><div class="dl-kpi-sub">Delta: ${fmtSigned(s.bytesDelta)} B</div></div>
      <div class="dl-kpi"><div class="dl-kpi-lbl">Opcodes &amp; Fusions</div><div class="dl-kpi-val">${s.opsA} &rarr; ${s.opsB} ops</div><div class="dl-kpi-sub">Fusion: -${s.dispatchReductionA}% &rarr; -${s.dispatchReductionB}%</div></div>
      <div class="dl-kpi"><div class="dl-kpi-lbl">Loops &amp; Basic Blocks</div><div class="dl-kpi-val">${s.loopsA} &rarr; ${s.loopsB} loops</div><div class="dl-kpi-sub">Blocks: ${s.blocksA} &rarr; ${s.blocksB}</div></div>
    </div>

    ${
      d.categoryDiff.length
        ? `<div class="panel dl-subpanel"><h4>Opcode Category Delta (${esc(lblA)} &rarr; ${esc(lblB)})</h4><div class="dl-cat-diff-grid">${d.categoryDiff
            .slice(0, 8)
            .map(
              (c) => `<div class="dl-cat-diff-chip"><span>${esc(c.category)}</span><strong>${c.countA} &rarr; ${c.countB}</strong> <em class="${c.delta > 0 ? "dl-add" : c.delta < 0 ? "dl-del" : ""}">(${fmtSigned(c.delta)})</em></div>`,
            )
            .join("")}</div></div>`
        : ""
    }

    <div class="panel dl-subpanel">
      <div class="panel-head">
        <div><h4>Side-by-Side Disassembly Diff</h4><p class="panel-sub">${d.identical ? "Bytecodes are byte-for-byte identical." : `Showing ${shown.length} of ${hunks.length} diff rows`}</p></div>
        <label class="dl-checkbox"><input type="checkbox" id="dl-diff-only-chg" ${lab.diffOnlyChanges ? "checked" : ""} /> Show changes only</label>
      </div>
      <div class="dl-disasm-wrap" tabindex="0" role="region" aria-label="Side-by-Side Disassembly Diff">
        <table class="dl-diff-table mono">
          <thead><tr><th></th><th>PC A</th><th>${esc(lblA)}</th><th>PC B</th><th>${esc(lblB)}</th></tr></thead>
          <tbody>
            ${shown
              .map((h) => {
                if (h.type === "skip") {
                  return `<tr class="dl-diff-skip"><td colspan="5">&hellip; ${esc(h.label)} &hellip;</td></tr>`;
                }
                const sym = h.type === "add" ? "+" : h.type === "del" ? "-" : h.type === "chg" ? "~" : " ";
                const fmtI = (ins) =>
                  ins ? `${esc(ins.name)}${ins.immHex ? ` <span class="dl-imm">0x${esc(ins.immHex.slice(0, 20))}</span>` : ""}` : "";
                return `<tr class="dl-diff-${h.type}">
                  <td class="dl-diff-sym">${sym}</td>
                  <td class="dl-pc">${h.a ? `0x${h.a.pc.toString(16).padStart(4, "0")}` : ""}</td>
                  <td>${fmtI(h.a)}</td>
                  <td class="dl-pc">${h.b ? `0x${h.b.pc.toString(16).padStart(4, "0")}` : ""}</td>
                  <td>${fmtI(h.b)}</td>
                </tr>`;
              })
              .join("")}
          </tbody>
        </table>
      </div>
    </div>
  `;
  const chk = $("#dl-diff-only-chg");
  if (chk) {
    chk.onchange = () => {
      lab.diffOnlyChanges = chk.checked;
      keepFocus(runBytecodeDiffRender);
    };
  }
}

function runParityDiffRender() {
  const out = $("#dl-diff-parity-output");
  if (!out) return;
  const gasA = Number($("#dl-par-gas-a")?.value || 0);
  const gasB = Number($("#dl-par-gas-b")?.value || 0);
  const okA = ($("#dl-par-ok-a")?.value || "true") === "true";
  const okB = ($("#dl-par-ok-b")?.value || "true") === "true";
  const outA = $("#dl-par-out-a")?.value || "0x";
  const outB = $("#dl-par-out-b")?.value || "0x";

  const d = diffExecutionOutputs(
    { success: okA, gas_used: gasA, output_hex: outA },
    { success: okB, gas_used: gasB, output_hex: outB },
  );
  const allMatch = d.statusMatch && d.gasMatch && d.outputMatch;

  out.innerHTML = `
    <div class="dl-kpi-grid">
      <div class="dl-kpi"><div class="dl-kpi-lbl">Consensus Verdict</div><div class="dl-kpi-val ${allMatch ? "speedup-win" : "dl-loss"}">${allMatch ? "0-Diff Match" : "Mismatch Detected"}</div><div class="dl-kpi-sub">Status: ${d.statusMatch ? "match" : "DIVERGED"} &middot; Gas: ${d.gasMatch ? "match" : "DIVERGED"} &middot; Output: ${d.outputMatch ? "match" : "DIVERGED"}</div></div>
      <div class="dl-kpi"><div class="dl-kpi-lbl">Gas Delta (A - B)</div><div class="dl-kpi-val ${d.gasDelta === 0 ? "speedup-win" : "dl-loss"}">${d.gasDelta > 0 ? `+${d.gasDelta}` : d.gasDelta}</div><div class="dl-kpi-sub">${gasA.toLocaleString("en-US")} vs ${gasB.toLocaleString("en-US")}</div></div>
      <div class="dl-kpi"><div class="dl-kpi-lbl">First Diverging Byte</div><div class="dl-kpi-val">${d.firstDiffByte !== null ? `byte ${d.firstDiffByte} (word ${Math.floor(d.firstDiffByte / 32)})` : "None"}</div><div class="dl-kpi-sub">${d.differingBytes} differing byte(s)</div></div>
      <div class="dl-kpi"><div class="dl-kpi-lbl">Decoded Revert</div><div class="dl-kpi-val">${esc(d.revertA?.kind || d.revertB?.kind || "None")}</div><div class="dl-kpi-sub">${esc(d.revertA?.message || d.revertB?.message || "No revert payload")}</div></div>
    </div>
    ${
      d.gasHints.length
        ? `<div class="dl-ai-card"><div class="dl-ai-head"><span class="dl-ai-pill">EVM Gas-Rule Hint</span></div><ul>${d.gasHints.map((h) => `<li>${esc(h)}</li>`).join("")}</ul></div>`
        : ""
    }
    ${
      d.wordDiffs.length
        ? `<div class="panel dl-subpanel"><h4>32-Byte ABI Word Diff</h4><div class="table-wrap"><table class="data-table mono"><thead><tr><th>Word</th><th>Offset</th><th>Engine A</th><th>Engine B</th></tr></thead><tbody>${d.wordDiffs
            .map(
              (w) => `<tr><td>#${w.wordIndex}</td><td>0x${w.byteOffset.toString(16).padStart(4, "0")}</td><td class="dl-del">${esc(w.hexA)}</td><td class="dl-add">${esc(w.hexB)}</td></tr>`,
            )
            .join("")}</tbody></table></div></div>`
        : ""
    }
    <div class="dl-action-bar">
      <button type="button" class="btn-subtle" id="dl-par-copy-issue">Copy Bug Report Markdown</button>
      <a class="btn-subtle" target="_blank" rel="noopener" href="${esc(
        buildGhNewIssueUrl(
          `EVM Parity Mismatch (gas delta ${d.gasDelta})`,
          buildGitHubIssueMarkdown({
            title: `EVM Parity Mismatch (gas delta ${d.gasDelta})`,
            parityDiff: d,
          }),
        ),
      )}">Open GitHub Issue &#8599;</a>
    </div>
  `;
  const btn = $("#dl-par-copy-issue");
  if (btn) {
    btn.onclick = () =>
      copyText(
        buildGitHubIssueMarkdown({ title: `EVM Parity Mismatch (gas delta ${d.gasDelta})`, parityDiff: d }),
        "Copied parity bug report Markdown",
      );
  }
}

// ---------------------------------------------------------------------------
// Tab 4: Automated Issue Radar & Machine-Readable Agent Artifacts
// ---------------------------------------------------------------------------

async function renderIssuesTab() {
  const out = $("#dl-issues-output");
  if (!out) return;
  out.innerHTML = `<div class="dl-loading" role="status">Loading automated issue radar &amp; agent artifacts&hellip;</div>`;
  try {
    const [issData, index] = await Promise.all([ensureIssues(), ensureIndex()]);
    const all = issData.issues || [];
    const q = lab.issueSearch.trim().toLowerCase();
    const filtered = all.filter((i) => {
      if (lab.issueCat !== "all" && i.category !== lab.issueCat) return false;
      if (q && !`${i.id} ${i.title} ${i.workload} ${i.engine} ${i.why}`.toLowerCase().includes(q)) return false;
      return true;
    });
    const sc = issData.severity_counts || {};

    out.innerHTML = `
      <div class="dl-kpi-grid">
        <div class="dl-kpi"><div class="dl-kpi-lbl">Critical / Parity</div><div class="dl-kpi-val ${sc.critical ? "dl-loss" : "speedup-win"}">${sc.critical || 0}</div><div class="dl-kpi-sub">0-diff consensus gate</div></div>
        <div class="dl-kpi"><div class="dl-kpi-lbl">High (Anti-JIT / &ge;2&times; Gap)</div><div class="dl-kpi-val dl-warn">${sc.high || 0}</div><div class="dl-kpi-sub">Actionable perf targets</div></div>
        <div class="dl-kpi"><div class="dl-kpi-lbl">Medium (Speed / Cold Cliffs)</div><div class="dl-kpi-val">${sc.medium || 0}</div><div class="dl-kpi-sub">Compiler &amp; dispatch tuning</div></div>
        <div class="dl-kpi"><div class="dl-kpi-lbl">Fairness / Realism Flags</div><div class="dl-kpi-val">${sc.info || 0}</div><div class="dl-kpi-sub">Transparently disclosed</div></div>
      </div>

      <div class="panel dl-subpanel dl-artifacts-box">
        <div class="panel-head">
          <div>
            <h4>Machine-Readable Agent Artifacts (<code>/artifacts/</code>)</h4>
            <p class="panel-sub">Fetch directly from Claude Code, Codex, Antigravity, or Smithers to diagnose bottlenecks &amp; regressions</p>
          </div>
          <div class="dl-btn-row">
            <a class="btn-subtle" href="/artifacts/llms.txt" target="_blank" rel="noopener">Open llms.txt &#8599;</a>
            <a class="btn-subtle" href="/artifacts/index.json" target="_blank" rel="noopener">index.json &#8599;</a>
            <a class="btn-subtle" href="/artifacts/issues.json" target="_blank" rel="noopener">issues.json &#8599;</a>
          </div>
        </div>
        <div class="dl-curl-grid mono">
          <div class="dl-curl-row"><code>curl -s https://benchmarks.tevm.sh/artifacts/llms.txt</code><button type="button" class="btn-link" data-copy-str="curl -s https://benchmarks.tevm.sh/artifacts/llms.txt">Copy</button></div>
          <div class="dl-curl-row"><code>curl -s https://benchmarks.tevm.sh/artifacts/issues.json | jq '.issues[:5]'</code><button type="button" class="btn-link" data-copy-str="curl -s https://benchmarks.tevm.sh/artifacts/issues.json | jq '.issues[:5]'">Copy</button></div>
          <div class="dl-curl-row"><code>curl -s https://benchmarks.tevm.sh/artifacts/workloads/${esc(lab.workload)}.json</code><button type="button" class="btn-link" data-copy-str="curl -s https://benchmarks.tevm.sh/artifacts/workloads/${esc(lab.workload)}.json">Copy</button></div>
          <div class="dl-curl-row"><code>curl -s https://benchmarks.tevm.sh/artifacts/diffs/guillotine-vs-kingfisher.json</code><button type="button" class="btn-link" data-copy-str="curl -s https://benchmarks.tevm.sh/artifacts/diffs/guillotine-vs-kingfisher.json">Copy</button></div>
        </div>
      </div>

      <div class="dl-issue-controls">
        <div class="pill-filter pill-filter-compact" id="dl-issue-cat-pills">
          ${[
            ["all", `All (${all.length})`],
            ["anti_jit_regression", "Anti-JIT Regressions"],
            ["speed_outlier", "Speed Outliers"],
            ["jit_llvm_gap", "LLVM JIT Gaps"],
            ["cold_compile_cliff", "Cold Cliffs"],
            ["harness_asymmetry", "Fairness Flags"],
          ]
            .map(([v, l]) => `<button type="button" class="filter-pill ${lab.issueCat === v ? "active" : ""}" aria-pressed="${lab.issueCat === v}" data-iss-cat="${v}">${esc(l)}</button>`)
            .join("")}
        </div>
        <input type="search" id="dl-issue-search" class="search-input" value="${esc(lab.issueSearch)}" placeholder="Search issues, workloads, engines..." aria-label="Search issues, workloads, engines" />
      </div>

      <div class="dl-issue-list">
        ${filtered
          .slice(0, 40)
          .map(
            (iss) => `
          <div class="dl-issue-card dl-sev-${esc(iss.severity)}">
            <div class="dl-issue-head">
              <div class="dl-issue-title-row">
                <span class="dl-sev-badge dl-sev-badge-${esc(iss.severity)}">${esc(iss.severity.toUpperCase())}</span>
                <span class="mono dl-iss-id">${esc(iss.id)}</span>
                <span class="dl-cat-tag">${esc(iss.category)}</span>
                <strong>${esc(iss.title)}</strong>
              </div>
              <span class="mono dl-iss-metric">${esc(iss.metric)}</span>
            </div>
            <p class="dl-iss-why">${esc(iss.why)}</p>
            <div class="dl-iss-repro mono">$ ${esc(iss.reproCmd || "")}</div>
            <div class="dl-action-bar">
              ${
                iss.workload && iss.workload !== "blocks_1000" && index.workloads.some((w) => w.name === iss.workload)
                  ? `<button type="button" class="btn-subtle" data-dl-open-iss="${esc(iss.id)}">Inspect Why &amp; Bytecode &rarr;</button>`
                  : ""
              }
              <button type="button" class="btn-subtle" data-copy-str="${esc(iss.reproCmd || "")}">Copy Repro CLI</button>
              <button type="button" class="btn-subtle" data-copy-agent-iss="${esc(iss.id)}">Copy Agent Prompt</button>
              <a class="btn-subtle" target="_blank" rel="noopener" href="${esc(buildGhNewIssueUrl(iss.title, iss.github_issue_md || iss.why))}">Open GitHub Issue &#8599;</a>
            </div>
          </div>`,
          )
          .join("") || EMPTY_HTML}
      </div>
    `;

    $$("#dl-issue-cat-pills [data-iss-cat]").forEach((btn) => {
      btn.onclick = () => {
        lab.issueCat = btn.dataset.issCat;
        keepFocus(renderIssuesTab);
      };
    });
    const sEl = $("#dl-issue-search");
    if (sEl) {
      sEl.oninput = () => {
        lab.issueSearch = sEl.value;
        keepFocus(renderIssuesTab);
      };
    }
    $$("[data-copy-str]").forEach((btn) => {
      btn.onclick = () => copyText(btn.dataset.copyStr, "Copied to clipboard");
    });
    $$("[data-copy-agent-iss]").forEach((btn) => {
      btn.onclick = () => {
        const found = all.find((x) => x.id === btn.dataset.copyAgentIss);
        if (found) copyText(found.agent_prompt_md || found.why, `Copied agent debug brief for ${found.id}`);
      };
    });
    $$("[data-dl-open-iss]").forEach((btn) => {
      btn.onclick = () => {
        const found = all.find((x) => x.id === btn.dataset.dlOpenIss);
        if (!found) return;
        lab.whyScope = "workload";
        lab.workload = found.workload;
        if (COMPARE_ENGINES.includes(found.engine)) lab.engineA = found.engine;
        if (found.compareEngine && COMPARE_ENGINES.includes(found.compareEngine)) lab.engineB = found.compareEngine;
        lab.mode = found.mode === "cold" ? "cold" : "warm";
        syncWhyControls();
        switchTab("why");
      };
    });
  } catch (err) {
    out.innerHTML = `<div class="dl-error" role="alert">Failed to load issues: ${esc(err.message)}</div>`;
  }
}

// ---------------------------------------------------------------------------
// Tab Switching, Global Cross-Links & Live Runner / Drawer Enrichments
// ---------------------------------------------------------------------------

function syncWhyControls() {
  if ($("#dl-wl-select")) $("#dl-wl-select").value = lab.workload;
  if ($("#dl-eng-a")) $("#dl-eng-a").value = lab.engineA;
  if ($("#dl-eng-b")) $("#dl-eng-b").value = lab.engineB;
  setPressed($$("#dl-scope-seg .seg-btn"), (b) => b.dataset.val === lab.whyScope);
  setPressed($$("#dl-mode-seg .seg-btn"), (b) => b.dataset.val === lab.mode);
}

function switchTab(tab) {
  lab.tab = tab;
  $$("#dl-main-tabs .seg-btn").forEach((b) => {
    const active = b.dataset.tab === tab;
    b.classList.toggle("active", active);
    b.setAttribute("aria-selected", String(active));
    b.tabIndex = active ? 0 : -1;
  });
  for (const t of ["why", "bytecode", "diff", "issues"]) {
    const el = $(`#dl-pane-${t}`);
    if (el) el.classList.toggle("hidden", t !== tab);
  }
  if (tab === "why") renderWhyTab();
  else if (tab === "bytecode") renderBytecodeTab();
  else if (tab === "diff") renderDiffTab();
  else if (tab === "issues") renderIssuesTab();
}

function updateByobInstantFingerprint() {
  const box = $("#byob-live-fingerprint");
  const ta = $("#byob-bytecode");
  if (!box || !ta) return;
  const raw = ta.value.trim();
  if (!raw || raw.replace(/^0x/i, "").length < 2) {
    box.innerHTML = "";
    return;
  }
  try {
    const a = analyzeBytecode(raw, { category: "custom" });
    box.innerHTML = `
      <div class="dl-byob-strip">
        <span><strong>${a.totalOps}</strong> ops</span>
        <span>&middot; <strong>-${a.dispatchReductionPct}%</strong> Guillotine fusion (${a.fusionsMatched} spans)</span>
        <span>&middot; <strong>${a.loopCount}</strong> loop(s)</span>
        <span>&middot; <strong>${a.basicBlocks}</strong> blocks</span>
        <span>&middot; Regime: <code>${esc(a.bottleneck.primaryRegimeLabel)}</code></span>
        <button type="button" class="btn-link" id="byob-open-disasm-btn">Disassemble &rarr;</button>
      </div>
    `;
    const btn = $("#byob-open-disasm-btn");
    if (btn) {
      btn.onclick = () => {
        lab.bcSource = "custom";
        lab.bcCustomHex = raw;
        const customTa = $("#dl-bc-custom-hex");
        if (customTa) customTa.value = raw;
        setPressed($$("#dl-bc-source-seg .seg-btn"), (b) => b.dataset.val === "custom");
        switchTab("bytecode");
        scrollToSection("#debug-lab");
      };
    }
  } catch {
    box.innerHTML = "";
  }
}

function handleLiveResultsEvent(detail) {
  const panel = $("#live-debug-panel");
  if (!panel || !detail?.isFinal) return;
  const { engineOrder, results, parity, target, custom, workload } = detail;
  const okRows = engineOrder
    .map((id) => ({ id, r: results[id] }))
    .filter((x) => x.r && x.r.status === "ok" && x.r.success && x.r.median_ns > 0)
    .sort((a, b) => a.r.median_ns - b.r.median_ns);

  const codeHex = custom?.bytecode || "";
  const wa = codeHex ? analyzeBytecode(codeHex, { category: "custom" }) : null;
  const fastest = okRows[0];
  const slowest = okRows[okRows.length - 1];

  let parityHtml = "";
  if (parity && !parity.parity_ok) {
    const allRun = engineOrder.map((id) => ({ id, r: results[id] })).filter((x) => x.r && x.r.status === "ok");
    if (allRun.length >= 2) {
      const pDiff = diffExecutionOutputs(allRun[0].r, allRun[1].r);
      parityHtml = `
        <div class="dl-live-mismatch">
          <strong>Inline Parity Diff (${esc(allRun[0].id)} vs ${esc(allRun[1].id)}):</strong>
          Gas <code>${pDiff.gasA}</code> vs <code>${pDiff.gasB}</code> (delta <code>${pDiff.gasDelta}</code>) &middot;
          First diverging byte: <code>${pDiff.firstDiffByte ?? "n/a"}</code>
          ${pDiff.gasHints.length ? `<div><em>${esc(pDiff.gasHints.join(" | "))}</em></div>` : ""}
          <button type="button" class="btn-subtle" id="live-open-parity-diff">Open Full Parity Diff &amp; Bug Report &rarr;</button>
        </div>
      `;
    }
  }

  const ratioStr = fastest && slowest && slowest.id !== fastest.id ? `${(slowest.r.median_ns / fastest.r.median_ns).toFixed(2)}×` : "1.00×";
  panel.classList.remove("hidden");
  panel.innerHTML = `
    <div class="dl-ai-card">
      <div class="dl-ai-head">
        <span class="dl-ai-pill">Live Run Debug &amp; Why Analysis</span>
        <span class="dl-ai-meta">${esc(target)} &middot; ${esc(custom ? "Custom BYOB Bytecode" : workload)}</span>
      </div>
      <p class="dl-ai-summary">
        ${
          fastest
            ? `<strong>${esc(getEngineProfile(fastest.id).name)}</strong> led this live run at <strong>${fmtNsShort(fastest.r.median_ns)}</strong> (${(fastest.r.mgas_per_sec || 0).toFixed(1)} MGas/s), <strong>${ratioStr}</strong> faster than ${esc(getEngineProfile(slowest.id).name)} (${fmtNsShort(slowest.r.median_ns)}). `
            : ""
        }
        ${
          wa
            ? `Your bytecode (${wa.bytesLen} B, ${wa.totalOps} ops, ${wa.loopCount} loop(s), -${wa.dispatchReductionPct}% Guillotine fusion compression) is primarily <strong>${esc(wa.bottleneck.primaryRegimeLabel)}</strong>.`
            : `Inspect the full bytecode disassembly, fusion map, and telemetry-grounded AI explanation for <code>${esc(workload)}</code> in the Debug Observatory.`
        }
      </p>
      ${parityHtml}
      <div class="dl-action-bar">
        <button type="button" class="btn-subtle" id="live-jump-debug-lab">Inspect Bytecode &amp; Diff in Debug Lab &uarr;</button>
      </div>
    </div>
  `;

  const jumpBtn = $("#live-jump-debug-lab");
  if (jumpBtn) {
    jumpBtn.onclick = () => {
      if (custom?.bytecode) {
        lab.bcSource = "custom";
        lab.bcCustomHex = custom.bytecode;
        const customTa = $("#dl-bc-custom-hex");
        if (customTa) customTa.value = custom.bytecode;
        switchTab("bytecode");
      } else {
        lab.whyScope = "workload";
        lab.workload = workload;
        syncWhyControls();
        switchTab("why");
      }
      scrollToSection("#debug-lab");
    };
  }

  const parBtn = $("#live-open-parity-diff");
  if (parBtn) {
    parBtn.onclick = () => {
      const allRun = engineOrder.map((id) => ({ id, r: results[id] })).filter((x) => x.r && x.r.status === "ok");
      if (allRun.length >= 2) {
        if ($("#dl-par-gas-a")) $("#dl-par-gas-a").value = allRun[0].r.gas_used ?? 0;
        if ($("#dl-par-gas-b")) $("#dl-par-gas-b").value = allRun[1].r.gas_used ?? 0;
        if ($("#dl-par-ok-a")) $("#dl-par-ok-a").value = String(Boolean(allRun[0].r.success));
        if ($("#dl-par-ok-b")) $("#dl-par-ok-b").value = String(Boolean(allRun[1].r.success));
        if ($("#dl-par-out-a")) $("#dl-par-out-a").value = allRun[0].r.output_prefix || "0x";
        if ($("#dl-par-out-b")) $("#dl-par-out-b").value = allRun[1].r.output_prefix || "0x";
      }
      lab.diffSubTab = "parity";
      setPressed($$("#dl-diff-sub-seg .seg-btn"), (b) => b.dataset.val === "parity");
      switchTab("diff");
      scrollToSection("#debug-lab");
    };
  }
}

async function handleDrawerOpenedEvent(detail) {
  if (detail?.kind !== "workload" || !detail?.id) return;
  const body = $("#info-drawer-body");
  if (!body) return;
  try {
    const art = await ensureWorkloadArtifact(detail.id);
    const wa = art.bytecode_analysis || {};
    const agg = wa.aggregate || {};
    const extra = document.createElement("div");
    extra.className = "drawer-field dl-drawer-extra";
    extra.innerHTML = `
      <div class="drawer-label">Bytecode Anatomy &amp; AI "Why" Explanation</div>
      <div class="drawer-val">
        <div class="dl-drawer-pills">
          <span class="dl-mech-tag">${agg.totalOps || 0} ops</span>
          <span class="dl-mech-tag">-${agg.dispatchReductionPct || 0}% fusion</span>
          <span class="dl-mech-tag">${agg.loopCount || 0} loops</span>
          <span class="dl-mech-tag">${esc(wa.primaryContract?.bottleneck?.primaryRegimeLabel || "")}</span>
        </div>
        <p style="margin:8px 0;font-size:13px;line-height:1.5">${esc(art.ai_explanation?.summary || "")}</p>
        <div class="dl-btn-row" style="margin-top:8px">
          <button type="button" class="drawer-copy-btn" id="drawer-open-debug-btn">Open in Debug &amp; Bytecode Lab &rarr;</button>
          <a class="drawer-copy-btn" href="/artifacts/workloads/${esc(detail.id)}.json" target="_blank" rel="noopener">Agent Artifact JSON &#8599;</a>
        </div>
      </div>
    `;
    body.appendChild(extra);
    $("#drawer-open-debug-btn").onclick = () => {
      $("#info-drawer-close")?.click();
      lab.whyScope = "workload";
      lab.workload = detail.id;
      syncWhyControls();
      switchTab("why");
      scrollToSection("#debug-lab");
    };
  } catch {}
}

// ---------------------------------------------------------------------------
// Bind Events & Boot
// ---------------------------------------------------------------------------

const CONTROL_LABELS = {
  "#dl-eng-a": "Engine A",
  "#dl-eng-b": "Engine B",
  "#dl-diff-wl-a": "Bytecode A",
  "#dl-diff-wl-b": "Bytecode B",
  "#dl-diff-load-a": "Load Bytecode A",
  "#dl-diff-load-b": "Load Bytecode B",
  "#dl-diff-hex-a": "Bytecode A (hex)",
  "#dl-diff-hex-b": "Bytecode B (hex)",
  "#dl-par-gas-a": "Gas Used A",
  "#dl-par-gas-b": "Gas Used B",
  "#dl-par-ok-a": "Success A",
  "#dl-par-ok-b": "Success B",
  "#dl-par-out-a": "Return / Revert Data Hex A",
  "#dl-par-out-b": "Return / Revert Data Hex B",
};

/**
 * Name the controls and wire the tab pattern from here, not from the injected markup: the apply script
 * leaves an already injected section alone, so markup changes would not reach an existing page.
 */
function bindAccessibility() {
  for (const [sel, label] of Object.entries(CONTROL_LABELS)) $(sel)?.setAttribute("aria-label", label);
  $$("#debug-lab .dl-ctrl-group > .seg-control").forEach((group) => {
    group.setAttribute("role", "group");
    const label = group.parentElement.querySelector("label");
    if (label) group.setAttribute("aria-label", label.textContent);
    setPressed($$(".seg-btn", group), (b) => b.classList.contains("active"));
  });

  const tabs = $$("#dl-main-tabs .seg-btn");
  tabs.forEach((tab, i) => {
    const pane = $(`#dl-pane-${tab.dataset.tab}`);
    tab.id = `dl-tab-${tab.dataset.tab}`;
    tab.tabIndex = tab.dataset.tab === lab.tab ? 0 : -1;
    if (pane) {
      tab.setAttribute("aria-controls", pane.id);
      pane.setAttribute("role", "tabpanel");
      pane.setAttribute("aria-labelledby", tab.id);
    }
    tab.onkeydown = (ev) => {
      const to = { ArrowRight: i + 1, ArrowLeft: i - 1 + tabs.length, Home: 0, End: tabs.length - 1 }[ev.key];
      if (to === undefined || ev.altKey || ev.ctrlKey || ev.metaKey) return;
      ev.preventDefault();
      const next = tabs[to % tabs.length];
      switchTab(next.dataset.tab);
      next.focus();
    };
  });
}

function bindDebugLabEvents() {
  bindAccessibility();
  $$("#dl-main-tabs .seg-btn").forEach((btn) => {
    btn.onclick = () => switchTab(btn.dataset.tab);
  });

  $$("#dl-scope-seg .seg-btn").forEach((btn) => {
    btn.onclick = () => {
      lab.whyScope = btn.dataset.val;
      syncWhyControls();
      renderWhyTab();
    };
  });

  $$("#dl-mode-seg .seg-btn").forEach((btn) => {
    btn.onclick = () => {
      lab.mode = btn.dataset.val;
      syncWhyControls();
      renderWhyTab();
    };
  });

  const wlSel = $("#dl-wl-select");
  if (wlSel) {
    wlSel.onchange = () => {
      lab.workload = wlSel.value;
      renderWhyTab();
    };
  }
  const engA = $("#dl-eng-a");
  if (engA) {
    engA.onchange = () => {
      lab.engineA = engA.value;
      renderWhyTab();
    };
  }
  const engB = $("#dl-eng-b");
  if (engB) {
    engB.onchange = () => {
      lab.engineB = engB.value;
      renderWhyTab();
    };
  }
  const swapBtn = $("#dl-swap-engines");
  if (swapBtn) {
    swapBtn.onclick = () => {
      [lab.engineA, lab.engineB] = [lab.engineB, lab.engineA];
      syncWhyControls();
      renderWhyTab();
    };
  }

  // Quick rivalry preset buttons
  $$("#dl-rivalry-presets [data-rivalry]").forEach((btn) => {
    btn.onclick = () => {
      const [scope, a, b, mode] = btn.dataset.rivalry.split("|");
      lab.whyScope = scope;
      if (a) lab.engineA = a;
      if (b) lab.engineB = b;
      if (mode) lab.mode = mode;
      syncWhyControls();
      renderWhyTab();
    };
  });

  // Delegated clicks inside #dl-why-output
  $("#dl-why-output")?.addEventListener("click", (ev) => {
    const insp = ev.target.closest("[data-dl-inspect-wl]");
    if (insp) {
      lab.whyScope = "workload";
      lab.workload = insp.dataset.dlInspectWl;
      syncWhyControls();
      renderWhyTab();
      return;
    }
    const pick = ev.target.closest("[data-dl-pick-eng]");
    if (pick) {
      const id = pick.dataset.dlPickEng;
      if (COMPARE_ENGINES.includes(id) && id !== lab.engineA) {
        lab.engineB = id;
        syncWhyControls();
        keepFocus(renderWhyTab);
      }
    }
  });
  $("#dl-why-output")?.addEventListener("keydown", (ev) => {
    const pick = ev.target.closest("[data-dl-pick-eng]");
    if (!pick || (ev.key !== "Enter" && ev.key !== " ")) return;
    ev.preventDefault();
    pick.click();
  });

  // Bytecode tab controls
  $$("#dl-bc-source-seg .seg-btn").forEach((btn) => {
    btn.onclick = () => {
      lab.bcSource = btn.dataset.val;
      setPressed($$("#dl-bc-source-seg .seg-btn"), (b) => b === btn);
      renderBytecodeTab();
    };
  });
  const bcWlSel = $("#dl-bc-wl-select");
  if (bcWlSel) {
    bcWlSel.onchange = () => {
      lab.bcWorkload = bcWlSel.value;
      lab.bcContractIdx = 0;
      renderBytecodeTab();
    };
  }
  const bcCustomBtn = $("#dl-bc-parse-custom");
  if (bcCustomBtn) bcCustomBtn.onclick = () => renderBytecodeTab();

  // Diff tab controls
  $$("#dl-diff-sub-seg .seg-btn").forEach((btn) => {
    btn.onclick = () => {
      lab.diffSubTab = btn.dataset.val;
      setPressed($$("#dl-diff-sub-seg .seg-btn"), (b) => b === btn);
      renderDiffTab();
    };
  });
  const loadABtn = $("#dl-diff-load-a");
  if (loadABtn) {
    loadABtn.onclick = async () => {
      lab.diffWlA = $("#dl-diff-wl-a").value;
      await loadWorkloadHexToInput(lab.diffWlA, "#dl-diff-hex-a");
      runBytecodeDiffRender();
    };
  }
  const loadBBtn = $("#dl-diff-load-b");
  if (loadBBtn) {
    loadBBtn.onclick = async () => {
      lab.diffWlB = $("#dl-diff-wl-b").value;
      await loadWorkloadHexToInput(lab.diffWlB, "#dl-diff-hex-b");
      runBytecodeDiffRender();
    };
  }
  const runDiffBtn = $("#dl-diff-run-bc");
  if (runDiffBtn) runDiffBtn.onclick = () => runBytecodeDiffRender();

  const runParBtn = $("#dl-diff-run-par");
  if (runParBtn) runParBtn.onclick = () => runParityDiffRender();
  const demoParBtn = $("#dl-diff-demo-par");
  if (demoParBtn) {
    demoParBtn.onclick = () => {
      $("#dl-par-gas-a").value = "45100";
      $("#dl-par-gas-b").value = "43100";
      $("#dl-par-ok-a").value = "false";
      $("#dl-par-ok-b").value = "true";
      $("#dl-par-out-a").value =
        "0x08c379a000000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000014696e73756666696369656e742062616c616e6365000000000000000000000000";
      $("#dl-par-out-b").value = "0x0000000000000000000000000000000000000000000000000000000000000001";
      runParityDiffRender();
    };
  }

  // Global delegated click for any "Debug" buttons inside 45-Suite table
  document.addEventListener("click", (ev) => {
    const dbgBtn = ev.target.closest("[data-debug-wl]");
    if (!dbgBtn) return;
    lab.whyScope = "workload";
    lab.workload = dbgBtn.dataset.debugWl;
    syncWhyControls();
    switchTab("why");
    scrollToSection("#debug-lab");
  });

  // BYOB live fingerprint updates
  $("#byob-bytecode")?.addEventListener("input", updateByobInstantFingerprint);
  $$(".snippet-btn").forEach((b) => b.addEventListener("click", () => setTimeout(updateByobInstantFingerprint, 30)));

  // Cross-module hooks from app.js
  window.addEventListener("bench:live-results", (ev) => handleLiveResultsEvent(ev.detail));
  window.addEventListener("bench:drawer-opened", (ev) => handleDrawerOpenedEvent(ev.detail));
}

async function bootDebugLab() {
  if (!$("#debug-lab")) return;
  bindDebugLabEvents();
  updateByobInstantFingerprint();
  try {
    const index = await ensureIndex();
    populateSelects(index);
    syncWhyControls();
    await renderWhyTab();
  } catch (err) {
    const out = $("#dl-why-output");
    if (out) out.innerHTML = `<div class="dl-error" role="alert">Debug Observatory failed to initialize: ${esc(err.message)}</div>`;
  }
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", () => setTimeout(bootDebugLab, 150));
} else {
  setTimeout(bootDebugLab, 150);
}
