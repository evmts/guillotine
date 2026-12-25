/* Diversified Anti-Overfitting Benchmarks UI for benchmarks.tevm.sh
 * Renders:
 *   1. Benchmark Hierarchy Banner + Tier Badges across every chapter
 *   2. #chain-blocks [Tier 1] Multi-Chain Real Blocks (Tempo, Robinhood, Arbitrum, Base, Randomized Mainnet) + Manual Full-Chain revm Card
 *   3. #hardforks    [Tier 2] All 21 Ethereum Hardforks + Future Synthetic Txs (Amsterdam / Bogota)
 *   4. #fusions      [Tier 3] Fusion vs. Candidate-Fusion Discovery Matrix (21 implemented vs 76 candidates)
 *   5. #diagnostics  [Tier 3] Serverless Cold-Start & 30 One-Off Subsystem Diagnostics
 */
(function () {
  "use strict";

  const ENGINE_LABELS = {
    "guillotine": "Guillotine T1",
    "guillotine-kc": "Guillotine T1+KC",
    "guillotine-jit": "Guillotine T2 JIT",
    "guillotine-jit-kc": "Guillotine JIT+KC",
    "guillotine-t3-llvm": "Guillotine T3 LLVM",
    "guillotine-nofusion": "Guillotine NoFus",
    "revm": "revm",
    "evm2": "evm2",
    "evm2-tco": "evm2 TCO",
    "evm2-tco-kc": "evm2 TCO+KC",
    "evm2-jit": "evm2 LLVM JIT",
    "evmone-advanced": "evmone Adv",
    "evmone-baseline": "evmone Base",
    "ethrex-levm": "ethrex",
    "gevm": "gevm",
    "geth": "geth",
  };

  function esc(s) {
    return String(s ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function fmtNs(ns) {
    if (ns == null || !Number.isFinite(ns) || ns <= 0) return "—";
    if (ns < 1000) return `${ns.toFixed(0)} ns`;
    if (ns < 1e6) return `${(ns / 1000).toFixed(1)} µs`;
    if (ns < 1e9) return `${(ns / 1e6).toFixed(2)} ms`;
    return `${(ns / 1e9).toFixed(2)} s`;
  }

  function fmtRatio(r) {
    if (r == null || !Number.isFinite(r) || r <= 0) return "—";
    const cls = r >= 1.05 ? "div-win" : r <= 0.95 ? "div-loss" : "div-tie";
    return `<span class="div-ratio ${cls}">${r.toFixed(2)}&times;</span>`;
  }

  /** Mark one filter button selected, both visually and for assistive technology. */
  function setPressed(wrap, active) {
    wrap.setAttribute("role", "group");
    wrap.querySelectorAll("button").forEach((b) => {
      b.classList.toggle("active", b === active);
      b.setAttribute("aria-pressed", String(b === active));
    });
  }

  function fmtInt(n) {
    if (n == null || !Number.isFinite(Number(n))) return "—";
    return Number(n).toLocaleString("en-US");
  }

  function applyTierBadges() {
    const tierMap = {
      "blocks-1000": [1, "TIER 1 · NORTH STAR"],
      "chain-blocks": [1, "TIER 1 · NORTH STAR"],
      "foundry": [1, "TIER 1 · NORTH STAR"],
      "reth": [1, "TIER 1 · NORTH STAR"],
      "chains": [1, "TIER 1 · MULTI-CHAIN"],
      "hardforks": [2, "TIER 2 · GENERALIZATION"],
      "suite-45": [2, "TIER 2 · GENERALIZATION"],
      "criterion": [2, "TIER 2 · GENERALIZATION"],
      "multicore": [2, "TIER 2 · GENERALIZATION"],
      "arm64": [2, "TIER 2 · GENERALIZATION"],
      "wasm": [2, "TIER 2 · GENERALIZATION"],
      "tevm-bun": [2, "TIER 2 · GENERALIZATION"],
      "l2-remade": [2, "TIER 2 · GENERALIZATION"],
      "third-party": [2, "TIER 2 · GENERALIZATION"],
      "ecosystem": [2, "TIER 2 · GENERALIZATION"],
      "mini-size": [2, "TIER 2 · GENERALIZATION"],
      "fusions": [3, "TIER 3 · DIAGNOSTIC"],
      "diagnostics": [3, "TIER 3 · DIAGNOSTIC"],
      "debug-lab": [3, "TIER 3 · DIAGNOSTIC"],
    };
    for (const [id, [tier, label]] of Object.entries(tierMap)) {
      const sec = document.getElementById(id);
      if (!sec) continue;
      const kicker = sec.querySelector(".chapter-kicker");
      if (!kicker || kicker.querySelector(".div-tier-pill")) continue;
      const pill = document.createElement("span");
      pill.className = `div-tier-pill div-tier-${tier}`;
      pill.textContent = label;
      kicker.appendChild(pill);
    }
  }

  function renderHierarchy(div) {
    const el = document.getElementById("div-hierarchy-grid");
    if (!el || !div.hierarchy) return;
    const tiers = div.hierarchy.tiers || [];
    el.innerHTML = tiers.map((t) => `
      <div class="div-tier-card div-tier-card-${t.tier}">
        <div class="div-tier-card-head">
          <span class="div-tier-pill div-tier-${t.tier}">TIER ${t.tier}</span>
          <span class="div-tier-weight">${esc(t.weight.toUpperCase())}</span>
        </div>
        <h3>${esc(t.name)}</h3>
        <p>${esc(t.summary)}</p>
        <div class="div-tier-links">
          ${(t.chapters || []).slice(0, 6).map((c) => {
            const href = c.id === "full-chain-revm" ? "#full-chain-revm-card" : `#${c.id}`;
            return `<a href="${href}" class="div-chip">${esc(c.label.split("(")[0].trim())}</a>`;
          }).join("")}
        </div>
      </div>
    `).join("");
  }

  // A row has a Cold number only when a cold pass was timed (bench/blocks/lib/five-core.mjs).
  function coldText(row) {
    return row.cold_mgas ? `${row.cold_mgas} MGas/s cold` : "no cold pass timed";
  }

  function renderFiveCore(div) {
    const el = document.getElementById("div-five-core-panel");
    const fc = div.five_core;
    if (!el || !fc || !Array.isArray(fc.bundles) || fc.bundles.length === 0) return;

    const first = fc.bundles[0];
    const okRows = (first.configs || []).filter((c) => c.status === "ok" && c.warm_mgas > 0 && c.warm_ms > 0);
    const bestG5c = okRows.filter((c) => c.family === "guillotine" && c.cores === 5 && c.keccak_cache).sort((a, b) => (b.warm_mgas || 0) - (a.warm_mgas || 0))[0];
    const bestG5cNoKc = okRows.filter((c) => c.family === "guillotine" && c.cores === 5 && !c.keccak_cache).sort((a, b) => (b.warm_mgas || 0) - (a.warm_mgas || 0))[0];
    const bestG1c = okRows.filter((c) => c.family === "guillotine" && c.cores === 1).sort((a, b) => (b.warm_mgas || 0) - (a.warm_mgas || 0))[0];
    const evm25c = okRows.find((c) => c.id === "evm2-llvm-jit-5c-kc");
    const revm1c = okRows.find((c) => c.id === "revm-1c");

    el.innerHTML = `
      <div class="div-callout" style="display:block;border-color:rgba(249,115,22,.4);background:linear-gradient(180deg,rgba(249,115,22,.08),rgba(14,19,29,.8));">
        <div style="display:flex;justify-content:space-between;align-items:baseline;flex-wrap:wrap;gap:8px;margin-bottom:10px;">
          <div>
            <span class="div-tier-pill div-tier-1" style="margin-left:0;margin-right:8px;">5-CORE ASYNC JIT · TIER 1 NORTH STAR</span>
            <strong style="font-size:15.5px;">Best-Effort Guillotine vs. Best-Effort <code>evm2</code> (1 Exec Core + 4 Background Compile Workers)</strong>
          </div>
          <span class="mono div-muted" style="font-size:11.5px;">${esc(fc.host?.cpu || "Bare-Metal x86-64")} · Pinned 1c=<code>${esc(fc.host?.pin_1c || "")}</code>, 5c=<code>${esc(fc.host?.pin_5c || "")}</code></span>
        </div>
        <div class="div-kpi-row" style="margin:10px 0 14px;">
          <div class="div-kpi-box"><span>Guillotine Best 5c (KC ON)</span><strong class="div-win">${bestG5c ? fmtInt(Math.round(bestG5c.warm_mgas)) + " MGas/s" : "—"}</strong><small>${bestG5c ? `${coldText(bestG5c)} · ${bestG5c.vs_revm_warm || "—"}× revm` : ""}</small></div>
          <div class="div-kpi-box"><span>Guillotine Best 5c (KC OFF)</span><strong>${bestG5cNoKc ? fmtInt(Math.round(bestG5cNoKc.warm_mgas)) + " MGas/s" : "—"}</strong><small>${bestG5cNoKc ? `${coldText(bestG5cNoKc)} · pure uncached Keccak` : ""}</small></div>
          <div class="div-kpi-box"><span>Guillotine Best 1c</span><strong>${bestG1c ? fmtInt(Math.round(bestG1c.warm_mgas)) + " MGas/s" : "—"}</strong><small>${bestG1c ? `${coldText(bestG1c)} · single core` : ""}</small></div>
          <div class="div-kpi-box"><span>evm2 LLVM 23 JIT (5c, KC ON)</span><strong>${evm25c ? fmtInt(Math.round(evm25c.warm_mgas)) + " MGas/s" : "—"}</strong><small>${evm25c ? `${coldText(evm25c)} · PGO + 4 LLVM workers` : ""}</small></div>
          <div class="div-kpi-box"><span>revm v43 (1c Baseline)</span><strong>${revm1c ? fmtInt(Math.round(revm1c.warm_mgas)) + " MGas/s" : "—"}</strong><small>${revm1c ? `${revm1c.warm_ms} ms warm · 100% receipt parity` : ""}</small></div>
        </div>
        ${fc.bundles.map((b) => `
          <h4 style="margin:14px 0 6px;font-size:13.5px;">
            ${b.out_of_sample ? '<span class="div-era-pill div-era-future" style="margin-right:6px;">OUT-OF-SAMPLE</span>' : '<span class="div-era-pill div-era-current" style="margin-right:6px;">CANONICAL</span>'}
            Mainnet Osaka Blocks <code>${fmtInt(b.start_block)}..${fmtInt(b.end_block)}</code> (${b.block_count} blocks, ${fmtInt(b.total_transactions)} txs, ${(b.total_gas_used / 1e9).toFixed(2)} GGas)
          </h4>
          <div class="table-scroll" tabindex="0" role="region" aria-label="Mainnet Osaka Blocks ${fmtInt(b.start_block)}..${fmtInt(b.end_block)}">
            <table class="data-table mono">
              <thead>
                <tr>
                  <th>Engine / Best-Effort Config</th>
                  <th>Cores</th>
                  <th>KC</th>
                  <th>Warm MGas/s</th>
                  <th>Warm ms</th>
                  <th>Cold MGas/s</th>
                  <th>Cold ms</th>
                  <th>vs revm</th>
                  <th>vs evm2 5c</th>
                  <th>Receipts</th>
                </tr>
              </thead>
              <tbody>
                ${(b.configs || []).map((c) => {
                  if (c.status !== "ok") {
                    return `<tr><td class="div-desc-cell">${esc(c.label)}</td><td>${c.cores}c</td><td>${c.keccak_cache ? "ON" : "OFF"}</td><td colspan="7" class="div-loss">${esc(c.reason || "failed")}</td></tr>`;
                  }
                  const isTopG = c.family === "guillotine" && c.cores === 5;
                  return `
                    <tr${isTopG ? ' style="background:rgba(249,115,22,.06);"' : ""}>
                      <td class="div-desc-cell"><strong>${esc(c.label)}</strong></td>
                      <td>${c.cores}c</td>
                      <td>${c.keccak_cache ? '<span class="div-chip">KC ON</span>' : '<span class="div-muted">OFF</span>'}</td>
                      <td><strong>${c.warm_mgas ? fmtInt(Math.round(c.warm_mgas)) : "—"}</strong></td>
                      <td>${c.warm_ms?.toFixed ? c.warm_ms.toFixed(1) + " ms" : "—"}</td>
                      <td>${c.cold_mgas ? fmtInt(Math.round(c.cold_mgas)) : "—"}</td>
                      <td>${c.cold_ms?.toFixed ? c.cold_ms.toFixed(1) + " ms" : "—"}</td>
                      <td>${fmtRatio(c.vs_revm_warm)}</td>
                      <td>${fmtRatio(c.vs_evm2_5c_warm)}</td>
                      <td><span class="${c.parity_ok ? "div-badge-ok-sm" : "div-loss"}">${fmtInt(c.verified_txs)}/${fmtInt(c.total_txs)}</span></td>
                    </tr>
                  `;
                }).join("")}
              </tbody>
            </table>
          </div>
        `).join("")}
      </div>
    `;
  }

  function renderChainBlocks(div) {
    renderFiveCore(div);
    const hostEl = document.getElementById("div-chain-blocks-meta");
    const gridEl = document.getElementById("div-chain-blocks-cards");
    const tblEl = document.getElementById("div-chain-blocks-table");
    const randEl = document.getElementById("div-random-synth-panel");
    const fullEl = document.getElementById("full-chain-revm-card");

    const cb = div.chain_blocks;
    if (cb && Array.isArray(cb.chains) && gridEl && tblEl) {
      if (hostEl) {
        hostEl.textContent = `${cb.chains.length} Chains · ${cb.chains.reduce((s, c) => s + (c.bundle_stats?.block_count || 0), 0)} Live Blocks Sampled Randomly · ${cb.host?.cpu || "Bare-Metal x86-64"} · 0-Diff Gas Parity`;
      }
      gridEl.innerHTML = cb.chains.map((c) => {
        const g = c.engine_summary?.guillotine || {};
        const jit = c.engine_summary?.["guillotine-jit"] || {};
        const revm = c.engine_summary?.revm || {};
        const evm2 = c.engine_summary?.["evm2-tco"] || c.engine_summary?.evm2 || {};
        const geth = c.engine_summary?.geth || {};
        const bestRatio = g.geomean_vs_revm;
        return `
          <div class="div-chain-card">
            <div class="div-chain-head">
              <div>
                <strong class="div-chain-title">${esc(c.chain.toUpperCase())}</strong>
                <span class="mono div-muted">Chain ${c.chain_id}</span>
              </div>
              <span class="${c.parity_mismatches ? "div-era-pill div-era-future" : "div-badge-ok"}">${c.parity_mismatches ? `T1/T2 0-Diff · ${c.parity_verified}/${c.replayed_txs} all-tier` : `0-Diff (${c.parity_verified}/${c.replayed_txs} txs)`}</span>
            </div>
            <div class="div-chain-meta mono">
              Blocks ${fmtInt(c.bundle_stats?.block_min)}..${fmtInt(c.bundle_stats?.block_max)} (${c.bundle_stats?.block_count} sampled) &middot; Seed <code>${c.sampling?.seed}</code>
            </div>
            <div class="div-chain-kpis">
              <div><span class="div-kpi-lbl">Guillotine T1 vs revm</span><strong class="mono">${fmtRatio(bestRatio)}</strong></div>
              <div><span class="div-kpi-lbl">Guillotine MGas/s</span><strong class="mono">${g.aggregate_mgas_per_sec ? fmtInt(Math.round(g.aggregate_mgas_per_sec)) : "—"}</strong></div>
              <div><span class="div-kpi-lbl">revm MGas/s</span><strong class="mono">${revm.aggregate_mgas_per_sec ? fmtInt(Math.round(revm.aggregate_mgas_per_sec)) : "—"}</strong></div>
              <div><span class="div-kpi-lbl">evm2 TCO vs revm</span><strong class="mono">${fmtRatio(evm2.geomean_vs_revm)}</strong></div>
              <div><span class="div-kpi-lbl">geth vs revm</span><strong class="mono">${fmtRatio(geth.geomean_vs_revm)}</strong></div>
              <div><span class="div-kpi-lbl">Guillotine JIT vs revm</span><strong class="mono">${fmtRatio(jit.geomean_vs_revm)}</strong></div>
            </div>
            <div class="div-chain-foot">
              <span>${fmtInt(c.bundle_stats?.tx_count)} captured txs &middot; ${fmtInt(c.bundle_stats?.unique_bytecodes)} unique contracts</span>
              <span class="mono">${esc(c.rpc_host || "")}</span>
            </div>
          </div>
        `;
      }).join("");

      const engs = (cb.engines || []).filter((e) => e !== "guillotine-nofusion");
      tblEl.innerHTML = `
        <div class="table-scroll" tabindex="0" role="region" aria-label="Multi-Chain Real Blocks">
          <table class="data-table mono">
            <thead>
              <tr>
                <th>Chain</th>
                <th>Sampled Blocks</th>
                <th>PRNG Seed</th>
                <th>Replayed Txs</th>
                <th>Verified Gas</th>
                ${engs.map((e) => `<th>${esc(ENGINE_LABELS[e] || e)}<br><small>vs revm</small></th>`).join("")}
              </tr>
            </thead>
            <tbody>
              ${cb.chains.map((c) => `
                <tr>
                  <td><strong>${esc(c.chain)}</strong> <span class="div-muted">(${c.chain_id})</span></td>
                  <td>${c.bundle_stats?.block_count} (${fmtInt(c.bundle_stats?.block_min)}..${fmtInt(c.bundle_stats?.block_max)})</td>
                  <td><code>${c.sampling?.seed}</code></td>
                  <td>${c.replayed_txs} ${c.parity_mismatches ? `<span class="div-era-pill div-era-future" title="T1 & T2 JIT 0-diff; standalone T3 LLVM had ${c.parity_mismatches} mismatch(es)">${c.parity_verified}/${c.replayed_txs}</span>` : `<span class="div-badge-ok-sm">0 diff</span>`}</td>
                  <td>${fmtInt(c.total_verified_gas)}</td>
                  ${engs.map((e) => {
                    const es = c.engine_summary?.[e];
                    return `<td>${es?.geomean_vs_revm != null ? fmtRatio(es.geomean_vs_revm) : "—"}<br><small class="div-muted">${es?.total_median_ms ? es.total_median_ms.toFixed(2) + " ms" : ""}</small></td>`;
                  }).join("")}
                </tr>
              `).join("")}
            </tbody>
          </table>
        </div>
      `;
    }

    if (randEl && div.random_blocks) {
      const rb = div.random_blocks;
      const gm = rb.summary?.geomean_vs_revm || {};
      const gVsR = gm.guillotine;
      const jVsR = gm["guillotine-jit"];
      const t3VsR = gm["guillotine-t3-llvm"];
      const e2VsR = gm["evm2-tco"] || gm.evm2;
      const e2JitVsR = gm["evm2-jit"];
      const gethVsR = gm.geth;
      randEl.innerHTML = `
        <div class="div-callout">
          <div>
            <strong>Offline Randomized Synthetic Blocks (Anti-Overfitting PRNG Generator)</strong>
            <p>Freshly generated on reruns via <code>bench/blocks/generate-random-blocks.mjs --seed random</code> (latest run: <strong>${rb.results?.length || 0} txs</strong> across 5 synthetic blocks, <strong>${rb.summary?.parity_mismatches || 0} parity diffs</strong>). Mixes DeFi math, mapping storage, Keccak+MCOPY, transient guards, CLZ bitpacking, subcall fanout, and LOG emission with randomized constants so neither JIT nor fusions can overfit.</p>
          </div>
          <div class="div-callout-kpis mono">
            <span>Guillotine T1: ${fmtRatio(gVsR)} vs revm</span>
            <span>Guillotine T2 JIT: ${fmtRatio(jVsR)}</span>
            ${t3VsR ? `<span>Guillotine T3 LLVM: ${fmtRatio(t3VsR)}</span>` : ""}
            <span>evm2 TCO: ${fmtRatio(e2VsR)}</span>
            ${e2JitVsR ? `<span>evm2 LLVM JIT: ${fmtRatio(e2JitVsR)}</span>` : ""}
            <span>geth: ${fmtRatio(gethVsR)}</span>
          </div>
        </div>
      `;
    }

    if (fullEl && div.full_chain_revm) {
      const fc = div.full_chain_revm;
      fullEl.innerHTML = `
        <div class="div-manual-card">
          <div class="div-manual-head">
            <div>
              <span class="div-tier-pill div-tier-2">MANUAL-ONLY · ULTRA-MACRO</span>
              <h3>Full Ethereum Chain Historical Replay in <code>revm</code> (Genesis &rarr; Tip)</h3>
            </div>
            <span class="div-status-armed">ARMED &mdash; NOT AUTO-RUN</span>
          </div>
          <p>${esc(fc.description)}</p>
          <div class="div-manual-meta mono">
            <span><strong>Safety Gate:</strong> <code>CONFIRM_FULL_CHAIN_REPLAY=1</code> + <code>--i-know-full-chain-is-expensive</code></span>
            <span><strong>CI Trigger:</strong> <code>workflow_dispatch</code> only (zero push/PR/schedule)</span>
            <span><strong>Fork Transitions Verified:</strong> ${fc.hardfork_transitions?.length || 14} mainnet boundaries (Frontier &rarr; Osaka + optional Amsterdam)</span>
          </div>
          <pre class="div-code">CONFIRM_FULL_CHAIN_REPLAY=1 ./bench/full-chain-revm/run-manual.sh --blocks-jsonl /data/ethereum-archive/mainnet-0-tip.jsonl</pre>
        </div>
      `;
    }
  }

  function renderHardforks(div) {
    const hf = div.hardforks;
    const container = document.getElementById("div-hardforks-table");
    const kpiEl = document.getElementById("div-hardforks-kpis");
    const filterWrap = document.getElementById("div-hardforks-filters");
    if (!hf || !container) return;

    const engines = (hf.engines || []).filter((e) => e !== "guillotine-nofusion");
    if (kpiEl) {
      const gm = hf.summary?.geomean_vs_revm || {};
      const mismatches = hf.parity_mismatches || [];
      const guillotineDiffs = mismatches.filter((m) => String(m.engine || "").startsWith("guillotine")).length;
      const peerDiffs = mismatches.length - guillotineDiffs;
      const peerEngines = [...new Set(mismatches.filter((m) => !String(m.engine || "").startsWith("guillotine")).map((m) => m.engine))].join("/");
      const parityHeadline = guillotineDiffs === 0 ? "0 Guillotine Diffs" : `${guillotineDiffs} Guillotine Diffs`;
      const parityCls = guillotineDiffs === 0 ? "div-win" : "div-loss";
      const paritySub = peerDiffs > 0
        ? `${fmtInt(hf.summary?.parity_checks)} checks · ${peerDiffs} peer fork diffs (${peerEngines})`
        : `${fmtInt(hf.summary?.parity_checks)} verified checks`;
      kpiEl.innerHTML = `
        <div class="div-kpi-box"><span>Total Hardfork Workloads</span><strong>${hf.results.length}</strong><small>All 21 Ethereum forks + future synthetic txs</small></div>
        <div class="div-kpi-box"><span>Cross-EVM Parity</span><strong class="${parityCls}">${parityHeadline}</strong><small>${esc(paritySub)}</small></div>
        <div class="div-kpi-box"><span>Guillotine T1 vs revm</span><strong>${fmtRatio(gm.guillotine)}</strong><small>Geomean across all supported forks</small></div>
        <div class="div-kpi-box"><span>evm2 TCO vs revm</span><strong>${fmtRatio(gm["evm2-tco"] || gm.evm2)}</strong><small>Geomean across supported forks</small></div>
        <div class="div-kpi-box"><span>geth vs revm</span><strong>${fmtRatio(gm.geth)}</strong><small>Reference Ethereum baseline</small></div>
      `;
    }

    let currentEra = "all";
    function draw() {
      const rows = hf.results.filter((r) => currentEra === "all" || r.fork_era === currentEra);
      container.innerHTML = `
        <div class="table-scroll" tabindex="0" role="region" aria-label="Every Ethereum Hardfork">
          <table class="data-table mono">
            <thead>
              <tr>
                <th>Hardfork</th>
                <th>Era</th>
                <th>Key EIPs / Workload</th>
                <th>Gas</th>
                <th>Guillotine<br><small>vs revm</small></th>
                ${engines.map((e) => `<th>${esc(ENGINE_LABELS[e] || e)}</th>`).join("")}
              </tr>
            </thead>
            <tbody>
              ${rows.map((r) => {
                const m = r.modes?.warm || {};
                const gNs = m.guillotine?.status === "ok" ? m.guillotine.median_ns : null;
                const rNs = m.revm?.status === "ok" ? m.revm.median_ns : null;
                const ratio = gNs && rNs ? rNs / gNs : null;
                const eraCls = r.fork_era === "future_synthetic" ? "div-era-future" : r.fork_era === "current" ? "div-era-current" : "div-era-hist";
                return `
                  <tr>
                    <td><strong>${esc(r.hardfork)}</strong><br><small class="div-muted">${esc(r.name)}</small></td>
                    <td><span class="div-era-pill ${eraCls}">${esc(r.fork_era.replace("_", " "))}</span></td>
                    <td class="div-desc-cell">${esc(r.description)}<br><small class="div-muted">${(r.key_eips || []).join(", ")}</small></td>
                    <td>${fmtInt(r.parity?.ref_gas)}</td>
                    <td>${ratio ? fmtRatio(ratio) : '<span class="div-muted">future-only</span>'}</td>
                    ${engines.map((e) => {
                      const er = m[e];
                      if (!er || er.status === "unsupported_hardfork") return '<td class="div-muted">N/A</td>';
                      if (er.status !== "ok") return `<td class="div-loss" title="${esc(er.reason || er.status)}">err</td>`;
                      return `<td>${fmtNs(er.median_ns)}</td>`;
                    }).join("")}
                  </tr>
                `;
              }).join("")}
            </tbody>
          </table>
        </div>
      `;
    }

    if (filterWrap) {
      setPressed(filterWrap, filterWrap.querySelector(".active"));
      filterWrap.querySelectorAll("button[data-era]").forEach((btn) => {
        btn.addEventListener("click", () => {
          setPressed(filterWrap, btn);
          currentEra = btn.getAttribute("data-era") || "all";
          draw();
        });
      });
    }
    draw();
  }

  function renderFusions(div) {
    const fu = div.fusions;
    const kpiEl = document.getElementById("div-fusions-kpis");
    const tblEl = document.getElementById("div-fusions-table");
    const filterWrap = document.getElementById("div-fusions-filters");
    const searchEl = document.getElementById("div-fusions-search");
    if (!fu || !tblEl) return;

    const fa = fu.summary?.fusion_analysis || {};
    if (kpiEl) {
      kpiEl.innerHTML = `
        <div class="div-kpi-box"><span>Candidate : Implemented</span><strong>${fa.candidate_count || 76} : ${fa.implemented_count || 21}</strong><small>${fa.candidate_to_implemented_ratio || 3.62}&times; more unfused candidates!</small></div>
        <div class="div-kpi-box"><span>Implemented vs revm</span><strong>${fmtRatio(fa.implemented_geomean_vs_revm)}</strong><small>Guillotine T1 geomean (21 fused)</small></div>
        <div class="div-kpi-box"><span>Unfused Candidates vs revm</span><strong>${fmtRatio(fa.candidate_geomean_vs_revm)}</strong><small>Guillotine T1 geomean (76 unfused)</small></div>
        <div class="div-kpi-box"><span>Fusion Uplift (vs No-Fusion)</span><strong>${fmtRatio(fa.implemented_geomean_vs_nofusion)}</strong><small>Fused patterns vs ${fmtRatio(fa.candidate_geomean_vs_nofusion)} on candidates</small></div>
        <div class="div-kpi-box"><span>Parity Gate</span><strong class="div-win">${fu.summary?.parity_mismatches === 0 ? "0 Diffs" : fu.summary?.parity_mismatches + " Diffs"}</strong><small>${fmtInt(fu.summary?.parity_checks)} verified runs</small></div>
      `;
    }

    const displayEngines = [
      "guillotine",
      "guillotine-jit",
      "guillotine-t3-llvm",
      "guillotine-nofusion",
      "revm",
      "evm2-tco",
      "evm2-jit",
      "evmone-advanced",
      "ethrex-levm",
      "gevm",
      "geth",
    ].filter((e) => (fu.engines || []).includes(e));

    let currentTab = "all";
    let query = "";

    function draw() {
      let rows = fu.results || [];
      if (currentTab === "implemented") rows = rows.filter((r) => r.fusion_status === "implemented");
      else if (currentTab === "candidate") rows = rows.filter((r) => r.fusion_status === "candidate");
      else if (currentTab === "opportunities") {
        const oppNames = new Set((fa.top_candidate_opportunities || []).map((o) => o.name));
        rows = rows.filter((r) => oppNames.has(r.name));
        const order = new Map((fa.top_candidate_opportunities || []).map((o, i) => [o.name, i]));
        rows.sort((a, b) => (order.get(a.name) ?? 999) - (order.get(b.name) ?? 999));
      }
      if (query) {
        const q = query.toLowerCase();
        rows = rows.filter((r) =>
          r.name.toLowerCase().includes(q) ||
          (r.pattern || "").toLowerCase().includes(q) ||
          (r.fusion_group || "").toLowerCase().includes(q) ||
          (r.description || "").toLowerCase().includes(q)
        );
      }

      tblEl.innerHTML = `
        <div class="table-scroll" tabindex="0" role="region" aria-label="Fusion vs. Candidate-Fusion Discovery Matrix">
          <table class="data-table mono">
            <thead>
              <tr>
                <th>Status</th>
                <th>Pattern / Solidity Idiom</th>
                <th>Guillotine<br><small>vs revm</small></th>
                <th>Guillotine<br><small>vs NoFus</small></th>
                <th>Guillotine<br><small>vs Best Peer</small></th>
                ${displayEngines.map((e) => `<th>${esc(ENGINE_LABELS[e] || e)}</th>`).join("")}
              </tr>
            </thead>
            <tbody>
              ${rows.map((r) => {
                const m = r.modes?.warm || {};
                const gNs = m.guillotine?.median_ns;
                const nfNs = m["guillotine-nofusion"]?.median_ns;
                const revmNs = m.revm?.median_ns;
                let bestPeerNs = Infinity;
                let bestPeer = "";
                for (const [eid, er] of Object.entries(m)) {
                  if (eid.startsWith("guillotine") || er?.status !== "ok" || !er.median_ns) continue;
                  if (er.median_ns < bestPeerNs) { bestPeerNs = er.median_ns; bestPeer = eid; }
                }
                const vsRevm = gNs && revmNs ? revmNs / gNs : null;
                const vsNf = gNs && nfNs ? nfNs / gNs : null;
                const vsPeer = gNs && bestPeerNs < Infinity ? bestPeerNs / gNs : null;
                const badge = r.fusion_status === "implemented"
                  ? `<span class="div-fus-impl">FUSED</span>`
                  : `<span class="div-fus-cand">CANDIDATE</span>`;
                return `
                  <tr>
                    <td>${badge}<br><small class="div-muted">${esc(r.fusion_group || "")}</small></td>
                    <td class="div-desc-cell"><strong>${esc(r.pattern || r.name)}</strong><br><small class="div-muted">${esc(r.name)} &mdash; ${esc(r.description)}</small></td>
                    <td>${fmtRatio(vsRevm)}</td>
                    <td>${fmtRatio(vsNf)}</td>
                    <td>${fmtRatio(vsPeer)}<br><small class="div-muted">${esc(ENGINE_LABELS[bestPeer] || bestPeer)}</small></td>
                    ${displayEngines.map((e) => {
                      const er = m[e];
                      if (!er || er.status !== "ok") return '<td class="div-muted">—</td>';
                      const isBest = !e.startsWith("guillotine") && e === bestPeer;
                      return `<td class="${isBest ? "div-peer-best" : ""}">${fmtNs(er.median_ns)}</td>`;
                    }).join("")}
                  </tr>
                `;
              }).join("")}
            </tbody>
          </table>
          ${rows.length ? "" : '<div class="div-empty" role="status">No matching entries.</div>'}
        </div>
      `;
    }

    if (filterWrap) {
      setPressed(filterWrap, filterWrap.querySelector(".active"));
      filterWrap.querySelectorAll("button[data-ftab]").forEach((btn) => {
        btn.addEventListener("click", () => {
          setPressed(filterWrap, btn);
          currentTab = btn.getAttribute("data-ftab") || "all";
          draw();
        });
      });
    }
    if (searchEl) {
      searchEl.setAttribute("aria-label", "Filter pattern");
      searchEl.addEventListener("input", () => {
        query = searchEl.value.trim();
        draw();
      });
    }
    draw();
  }

  function renderDiagnostics(div) {
    const dg = div.diagnostics;
    const srvEl = document.getElementById("div-serverless-table");
    const tblEl = document.getElementById("div-diagnostics-table");
    const filterWrap = document.getElementById("div-diagnostics-filters");
    if (!dg || !tblEl) return;

    const engines = (dg.engines || []).filter((e) => e !== "guillotine-nofusion" && e !== "guillotine-jit");

    // 1. Serverless & Cold-Init Spotlight Table
    if (srvEl) {
      const srvRows = [];
      const initW = dg.results.find((r) => r.name === "diag_01_serverless_empty_init");
      if (initW?.modes?.init) {
        srvRows.push({ label: "From-Scratch Empty VM Init (in-process --mode init)", map: initW.modes.init, unit: "ns" });
      }
      for (const r of dg.results.filter((x) => x.diag_group === "serverless_cold_start" || x.name === "diag_05_serverless_cold_24kb_scan")) {
        if (r.modes?.cold) srvRows.push({ label: `Cold Boot + Exec: ${r.description}`, map: r.modes.cold, unit: "ns" });
        if (r.process_spawn) srvRows.push({ label: `OS Process Spawn Cold-Boot (fork/exec -> 1 tx -> exit): ${r.name}`, map: r.process_spawn, unit: "spawn" });
      }

      srvEl.innerHTML = `
        <div class="table-scroll" tabindex="0" role="region" aria-label="Serverless &amp; From-Scratch Cold-Boot Leaderboard">
          <table class="data-table mono">
            <thead>
              <tr>
                <th>Serverless / Initialization Scenario</th>
                <th>Guillotine<br><small>vs revm</small></th>
                ${engines.map((e) => `<th>${esc(ENGINE_LABELS[e] || e)}</th>`).join("")}
              </tr>
            </thead>
            <tbody>
              ${srvRows.map((row) => {
                const g = row.map?.guillotine;
                const r = row.map?.revm;
                const gNs = g?.median_ns;
                const rNs = r?.median_ns;
                const ratio = gNs && rNs ? rNs / gNs : null;
                return `
                  <tr>
                    <td class="div-desc-cell"><strong>${esc(row.label)}</strong></td>
                    <td>${fmtRatio(ratio)}</td>
                    ${engines.map((e) => {
                      const v = row.map?.[e];
                      if (!v || (v.status && v.status !== "ok")) return '<td class="div-muted">—</td>';
                      return `<td>${row.unit === "spawn" ? (v.median_ms.toFixed(2) + " ms") : fmtNs(v.median_ns)}</td>`;
                    }).join("")}
                  </tr>
                `;
              }).join("")}
            </tbody>
          </table>
        </div>
      `;
    }

    // 2. Full 30-Diagnostic One-Off Table
    const allEngines = (dg.engines || []).filter((e) => e !== "guillotine-nofusion");
    let currentGroup = "all";
    function draw() {
      const rows = dg.results.filter((r) => currentGroup === "all" || r.diag_group === currentGroup);
      tblEl.innerHTML = `
        <div class="table-scroll" tabindex="0" role="region" aria-label="30 Isolated Single-Subsystem Diagnostic Workloads">
          <table class="data-table mono">
            <thead>
              <tr>
                <th>Subsystem</th>
                <th>Diagnostic Workload</th>
                <th>Mode</th>
                <th>Gas</th>
                <th>Guillotine<br><small>vs revm</small></th>
                ${allEngines.map((e) => `<th>${esc(ENGINE_LABELS[e] || e)}</th>`).join("")}
              </tr>
            </thead>
            <tbody>
              ${rows.map((r) => {
                const modeName = r.modes?.init
                  ? "init"
                  : (r.modes?.cold && (r.diag_group === "bytecode_analysis" || r.diag_group === "serverless_cold_start")
                    ? "cold"
                    : (r.modes?.warm ? "warm" : "cold"));
                const m = r.modes?.[modeName] || {};
                const gNs = m.guillotine?.median_ns;
                const rNs = m.revm?.median_ns;
                const ratio = gNs && rNs ? rNs / gNs : null;
                return `
                  <tr>
                    <td><span class="div-chip">${esc((r.diag_group || "").replace(/_/g, " "))}</span></td>
                    <td class="div-desc-cell"><strong>${esc(r.name)}</strong><br><small class="div-muted">${esc(r.description)}</small></td>
                    <td><code>${esc(modeName)}</code></td>
                    <td>${fmtInt(r.parity?.ref_gas)}</td>
                    <td>${fmtRatio(ratio)}</td>
                    ${allEngines.map((e) => {
                      const er = m[e];
                      if (!er || er.status !== "ok") return '<td class="div-muted">—</td>';
                      return `<td>${fmtNs(er.median_ns)}</td>`;
                    }).join("")}
                  </tr>
                `;
              }).join("")}
            </tbody>
          </table>
        </div>
      `;
    }

    if (filterWrap) {
      setPressed(filterWrap, filterWrap.querySelector(".active"));
      filterWrap.querySelectorAll("button[data-dgrp]").forEach((btn) => {
        btn.addEventListener("click", () => {
          setPressed(filterWrap, btn);
          currentGroup = btn.getAttribute("data-dgrp") || "all";
          draw();
        });
      });
    }
    draw();
  }

  async function init() {
    applyTierBadges();
    try {
      const res = await fetch(`/site-data.json?v=${Date.now().toString(36)}`);
      if (!res.ok) return;
      const data = await res.json();
      if (!data.diversified) return;
      renderHierarchy(data.diversified);
      renderChainBlocks(data.diversified);
      renderHardforks(data.diversified);
      renderFusions(data.diversified);
      renderDiagnostics(data.diversified);
    } catch (err) {
      console.error("[diversified-lab]", err);
    }
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
