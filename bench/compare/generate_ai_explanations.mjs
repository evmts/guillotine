#!/usr/bin/env node
/**
 * Generate Telemetry- & Bytecode-Grounded AI Explanations for EVM Benchmarks.
 *
 * Reads the machine-readable artifacts emitted by `generate_debug_artifacts.mjs`
 * and calls an LLM (Gemini, OpenAI, or Anthropic) with strict grounding rules
 * so every explanation connects exact measured numbers + disassembled bytecode
 * features (fusions, loops, storage/keccak/precompile density, JIT compile vs
 * exec, host trampolines) to concrete EVM microarchitecture.
 *
 * Usage:
 *   node bench/compare/generate_ai_explanations.mjs \
 *     --artifacts-dir /tmp/test-bench-artifacts \
 *     --out bench/compare/ai-explanations.json \
 *     [--provider auto|gemini|openai] [--model ...] [--concurrency 6]
 */
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { ENGINE_PROFILES, fmtNsShort, getEngineProfile } from "./lib/debug_core.mjs";

function parseArgs(argv) {
  const opts = {
    artifactsDir: null,
    outPath: path.resolve(import.meta.dirname, "ai-explanations.json"),
    provider: "auto",
    model: null,
    concurrency: 4,
    batchSize: 5,
    resume: true,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--artifacts-dir") opts.artifactsDir = path.resolve(argv[++i]);
    else if (a === "--out") opts.outPath = path.resolve(argv[++i]);
    else if (a === "--provider") opts.provider = argv[++i];
    else if (a === "--model") opts.model = argv[++i];
    else if (a === "--concurrency") opts.concurrency = Math.max(1, Number(argv[++i]));
    else if (a === "--batch-size") opts.batchSize = Math.max(1, Number(argv[++i]));
    else if (a === "--fresh") opts.resume = false;
  }
  return opts;
}

function resolveProvider(opts) {
  if (opts.provider === "claude-cli") {
    return { provider: "claude-cli", apiKey: null, model: opts.model || "claude-sonnet-4-6" };
  }
  if (opts.provider === "gemini" || (opts.provider === "auto" && process.env.GEMINI_API_KEY)) {
    return {
      provider: "gemini",
      apiKey: process.env.GEMINI_API_KEY,
      model: opts.model || "gemini-2.5-flash-lite",
    };
  }
  if (opts.provider === "openai" || (opts.provider === "auto" && process.env.OPENAI_API_KEY)) {
    return {
      provider: "openai",
      apiKey: process.env.OPENAI_API_KEY,
      model: opts.model || "gpt-4o-mini",
    };
  }
  throw new Error("No supported LLM API key found (set GEMINI_API_KEY, OPENAI_API_KEY, or --provider claude-cli).");
}

const SYSTEM_PROMPT = `You are a principal EVM virtual machine & systems performance engineer writing terse, deeply technical, evidence-grounded explanations for benchmarks.tevm.sh.

STRICT RULES:
1. NEVER invent or hallucinate numbers. Every latency (ns/µs/ms/s), MGas/s, speedup ratio, opcode count, fusion %, loop count, or compile time you cite MUST come verbatim from the input JSON.
2. Explain WHY — connect the contract's bytecode anatomy (loops, ALU vs storage vs Keccak vs precompile vs cold contract size, Guillotine superinstruction fusion compression %, basic blocks, host trampoline %) to each EVM's microarchitecture:
   - Guillotine T1: Zig preserve_none tail-call dispatch schedule + basic-block gas/stack batching + 25+ superinstructions (PUSH+ALU, AND_MASK160, CMP+PUSH+JUMPI, static JUMP). Note warm harness runs simulate() snapshot/revert inside timer.
   - Guillotine JIT: Tier 2 zero-LLVM single-pass native x86-64/AArch64 JIT (10 µs–2 ms compile). Virtual-stack regalloc crushes compute loops, but frequent host trampolines (SLOAD/SSTORE/CALL/KECCAK) can cause anti-JIT overhead vs T1.
   - Kingfisher (needlefish): Zig preserve_none T1 with single-probe HotSlot storage + lazy Tier 0 JUMPDEST scan + native JIT (partial x86-64 coverage); pure-Zig precompiles trail C/ADX on p256verify/kzg.
   - evm2: Rust Nightly --cfg tco (become tail calls) vs Stable match loop; LLVM 23 -O2 JIT excels on long warm synthetic compute loops via loop unrolling/GVN/narrowing but pays 50–1,300 ms compile latency.
   - revm v43: Rust switch-loop interpreter, per-opcode gas/stack checks, tiny RSS & fast cold startup.
   - evmone-advanced / baseline: C++20 basic-block pre-analysis vs switch-loop; libsecp256k1 precompiles.
   - ethrex-levm: Rust match-loop interpreter.
   - gevm / geth: Go interpreters; indirect jump-table calls + GC pressure.
3. Be brutally honest: highlight where peers beat Guillotine and call out anti-JIT regressions ONLY when guillotine_jit_vs_t1.is_anti_jit_regression is true. Always format decimals with periods (e.g. 17.22 µs, never 17,22 µs).
4. Output ONLY valid JSON matching the requested schema (no markdown fences).`;

async function callLlmJson(cfg, userPrompt) {
  if (cfg.provider === "claude-cli") {
    const fullPrompt = `${SYSTEM_PROMPT}\n\n${userPrompt}\n\nRespond ONLY with raw valid JSON (no markdown fences).`;
    const raw = execFileSync("claude", ["-p", "--output-format", "text"], {
      input: fullPrompt,
      encoding: "utf8",
      maxBuffer: 8 * 1024 * 1024,
      timeout: 120_000,
    }).trim();
    const cleaned = raw.replace(/^```(?:json)?\s*/i, "").replace(/\s*```$/, "").trim();
    return JSON.parse(cleaned);
  }
  if (cfg.provider === "gemini") {
    const url = `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(cfg.model)}:generateContent?key=${encodeURIComponent(cfg.apiKey)}`;
    const resp = await fetch(url, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        systemInstruction: { parts: [{ text: SYSTEM_PROMPT }] },
        contents: [{ role: "user", parts: [{ text: userPrompt }] }],
        generationConfig: {
          temperature: 0.2,
          responseMimeType: "application/json",
        },
      }),
    });
    if (!resp.ok) {
      const txt = await resp.text();
      throw new Error(`Gemini HTTP ${resp.status}: ${txt.slice(0, 300)}`);
    }
    const data = await resp.json();
    const text = data?.candidates?.[0]?.content?.parts?.[0]?.text;
    if (!text) throw new Error(`Empty Gemini response: ${JSON.stringify(data).slice(0, 300)}`);
    return JSON.parse(text);
  }

  if (cfg.provider === "openai") {
    const resp = await fetch("https://api.openai.com/v1/chat/completions", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${cfg.apiKey}`,
      },
      body: JSON.stringify({
        model: cfg.model,
        temperature: 0.2,
        response_format: { type: "json_object" },
        messages: [
          { role: "system", content: SYSTEM_PROMPT },
          { role: "user", content: userPrompt },
        ],
      }),
    });
    if (!resp.ok) {
      const txt = await resp.text();
      throw new Error(`OpenAI HTTP ${resp.status}: ${txt.slice(0, 300)}`);
    }
    const data = await resp.json();
    const text = data?.choices?.[0]?.message?.content;
    if (!text) throw new Error("Empty OpenAI response");
    return JSON.parse(text);
  }

  throw new Error(`Unsupported provider: ${cfg.provider}`);
}

async function callWithRetry(cfg, prompt, retries = 3) {
  let lastErr = null;
  for (let attempt = 1; attempt <= retries; attempt++) {
    try {
      return await callLlmJson(cfg, prompt);
    } catch (err) {
      lastErr = err;
      await new Promise((r) => setTimeout(r, 800 * attempt));
    }
  }
  throw lastErr;
}

function buildWorkloadPrompt(art) {
  const warmRanked = Object.entries(art.telemetry?.warm || {})
    .filter(([, r]) => r?.median_ns > 0)
    .sort((a, b) => a[1].median_ns - b[1].median_ns)
    .map(([id, r]) => ({
      engine: id,
      name: getEngineProfile(id).name,
      median: fmtNsShort(r.median_ns),
      median_ns: Math.round(r.median_ns),
      mgas_per_sec: r.mgas_per_sec ? Number(r.mgas_per_sec.toFixed(1)) : null,
    }));

  const coldRanked = Object.entries(art.telemetry?.cold || {})
    .filter(([, r]) => r?.median_ns > 0)
    .sort((a, b) => a[1].median_ns - b[1].median_ns)
    .map(([id, r]) => ({
      engine: id,
      median: fmtNsShort(r.median_ns),
      median_ns: Math.round(r.median_ns),
    }));

  const wa = art.bytecode_analysis || {};
  const pc = wa.primaryContract || {};
  const gT1Ns = art.telemetry?.warm?.guillotine?.median_ns ?? null;
  const gJitNs = art.telemetry?.warm?.["guillotine-jit"]?.median_ns ?? null;
  const compact = {
    workload: art.workload,
    category: art.category,
    hardfork: art.hardfork,
    description: art.description,
    gas_used: art.parity?.ref_gas_used ?? null,
    guillotine_jit_vs_t1:
      gT1Ns > 0 && gJitNs > 0
        ? {
            t1_median: fmtNsShort(gT1Ns),
            jit_median: fmtNsShort(gJitNs),
            jit_speedup_over_t1: Number((gT1Ns / gJitNs).toFixed(2)),
            is_anti_jit_regression: gJitNs > gT1Ns * 1.05,
          }
        : null,
    bytecode: {
      contracts: wa.contractCount,
      total_code_bytes: wa.totalCodeBytes,
      storage_slots: wa.totalStorageSlots,
      total_ops: wa.aggregate?.totalOps,
      fused_dispatches: wa.aggregate?.fusedDispatches,
      dispatch_reduction_pct: wa.aggregate?.dispatchReductionPct,
      basic_blocks: pc.basicBlocks,
      avg_ops_per_block: pc.avgOpsPerBlock,
      loop_count: wa.aggregate?.loopCount,
      loop_kinds: (pc.loopProfiles || []).slice(0, 6).map((l) => `${l.kind}(${l.opCount}ops,${l.fusionsInLoop}fus)`),
      top_opcodes: (pc.topOpcodes || []).slice(0, 8),
      category_shares: (wa.aggregate?.categoryShares || []).slice(0, 6).map((c) => `${c.category}:${c.pct}%`),
      top_fusions: Object.entries(pc.fusionByPattern || {})
        .sort((a, b) => b[1] - a[1])
        .slice(0, 6),
      precompiles: wa.aggregate?.precompiles || [],
      jit_profile: pc.jitProfile,
      primary_bottleneck: pc.bottleneck,
    },
    warm_ranked: warmRanked,
    cold_ranked: coldRanked.slice(0, 8),
    jit_66: art.telemetry?.jit_66
      ? {
          g_warm: fmtNsShort(art.telemetry.jit_66.warm?.g?.median_ns),
          g_compile: fmtNsShort(art.telemetry.jit_66.warm?.g?.compile_ns),
          llvm_warm: fmtNsShort(art.telemetry.jit_66.warm?.e?.median_ns),
          llvm_compile: fmtNsShort(art.telemetry.jit_66.warm?.e?.compile_ns),
        }
      : null,
  };

  return `Analyze this EVM benchmark workload and explain WHY the engines perform at their exact measured speeds.

INPUT DATA:
${JSON.stringify(compact, null, 2)}

Return JSON with this exact schema:
{
  "summary": "2-3 crisp technical sentences explaining what this contract executes and why the warm/cold ranking looks the way it does (cite exact timings & bytecode stats).",
  "why_fastest": "1-2 sentences explaining the exact microarchitectural reason the #1 engine wins here.",
  "why_slowest": "1-2 sentences explaining why the trailing engines (and geth/revm) lag on this workload.",
  "guillotine_vs_peers": "1-2 sentences directly comparing Guillotine T1 & JIT vs Kingfisher, evm2 TCO/LLVM, and revm (explicitly note if Guillotine trails or exhibits an anti-JIT regression!).",
  "optimization_opportunities": ["1-2 concrete, actionable optimization targets for EVM engineers grounded in this bytecode & telemetry"],
  "key_mechanism_tags": ["2-4 short tags like 'Native JIT Loop', 'Superinstruction Fusion', 'HotSlot Storage', 'Anti-JIT Trampoline', 'Precompile Bound', 'Cold Analysis'"]
}`;
}

function buildPairPrompt(diff) {
  const compact = {
    pair_id: diff.id,
    label: diff.label,
    mode: diff.mode,
    count: diff.count,
    geomeanAOverB: diff.geomeanAOverB,
    winsA: diff.winsA,
    winsB: diff.winsB,
    ties: diff.ties,
    engineA: { id: diff.engineA, ...getEngineProfile(diff.engineA) },
    engineB: { id: diff.engineB, ...getEngineProfile(diff.engineB) },
    byCategory: diff.byCategory,
    byRegime: diff.byRegime,
    topWinsA: diff.topWinsA.slice(0, 5),
    topWinsB: diff.topWinsB.slice(0, 5),
  };
  return `Explain WHY ${compact.engineA.name} vs ${compact.engineB.name} behaves the way it does across these ${diff.count} EVM workloads (${diff.mode} mode).

INPUT DATA:
${JSON.stringify(compact, null, 2)}

Return JSON with this exact schema:
{
  "summary": "2-3 crisp technical sentences explaining the overall geomean (${diff.geomeanAOverB}x, ${diff.winsA}W/${diff.winsB}L/${diff.ties}T) and architectural trade-off.",
  "where_a_wins": "1-2 sentences citing the exact categories/regimes/workloads where ${compact.engineA.name} leads and why.",
  "where_b_wins": "1-2 sentences citing where ${compact.engineB.name} leads (or closes the gap) and why.",
  "key_takeaway": "1 sentence summarizing the engineering lesson for EVM builders."
}`;
}

function buildBlocks1000Prompt(b1000) {
  const topConfigs = (b1000.configs || [])
    .filter((c) => c.cold_ms > 0)
    .sort((a, b) => a.cold_ms - b.cold_ms)
    .slice(0, 14)
    .map((c) => ({
      name: c.short_name || c.name,
      family: c.family,
      cores: c.cores,
      kc: c.keccak_cache,
      unrealistic: c.unrealistic,
      cold_s: Number((c.cold_ms / 1000).toFixed(2)),
      cold_mgas: c.cold_mgas,
      realistic_warm_mgas: c.realistic_warm_mgas,
      cached_mgas: c.warm_mgas,
      rss_mib: c.rss_mib,
    }));
  return `Explain WHY the 1,000-block Ethereum Mainnet Osaka replay (298,346 txs, 30.29 GGas, 15,136 unique contracts) produces these exact Cold, Realistic Warm, and Cached rankings across all EVM configurations.

INPUT DATA:
${JSON.stringify({ meta: b1000.meta, topConfigs }, null, 2)}

Return JSON with this exact schema:
{
  "summary": "3 sentences explaining the 1,000-block Cold vs Realistic Warm vs Cached regimes and why sub-ms JIT + Out-of-Sample (OOS) PGO/BOLT + bounded Keccak cache dominate on 1 core.",
  "why_fastest": "1-2 sentences explaining why the fastest 1-core configuration leads Cold & Realistic Warm replay.",
  "why_slowest": "1-2 sentences explaining why Go engines (geth/gevm), unoptimized switch interpreters, and 1-core LLVM JIT lag on cold mainnet blocks.",
  "guillotine_vs_peers": "1-2 sentences comparing Guillotine vs evm2 (TCO, OOS PGO+BOLT, 5-core LLVM JIT), Kingfisher, revm, ethrex, and geth.",
  "optimization_opportunities": ["2-3 actionable mainnet-replay optimization insights (JIT admission thresholds, OOS PGO/BOLT, Keccak cache symmetry, Direct-Tx parity)"]
}`;
}

async function runPool(items, concurrency, fn) {
  const results = new Array(items.length);
  let nextIdx = 0;
  async function worker() {
    while (nextIdx < items.length) {
      const idx = nextIdx++;
      results[idx] = await fn(items[idx], idx);
    }
  }
  await Promise.all(Array.from({ length: Math.min(concurrency, items.length) }, worker));
  return results;
}

function buildCompactWorkloadSummary(art) {
  const warmRanked = Object.entries(art.telemetry?.warm || {})
    .filter(([, r]) => r?.median_ns > 0)
    .sort((a, b) => a[1].median_ns - b[1].median_ns)
    .map(([id, r]) => ({
      engine: id,
      name: getEngineProfile(id).name,
      median: fmtNsShort(r.median_ns),
      mgas_per_sec: r.mgas_per_sec ? Number(r.mgas_per_sec.toFixed(1)) : null,
    }));
  const coldRanked = Object.entries(art.telemetry?.cold || {})
    .filter(([, r]) => r?.median_ns > 0)
    .sort((a, b) => a[1].median_ns - b[1].median_ns)
    .slice(0, 6)
    .map(([id, r]) => ({ engine: id, median: fmtNsShort(r.median_ns) }));
  const gT1Ns = art.telemetry?.warm?.guillotine?.median_ns ?? null;
  const gJitNs = art.telemetry?.warm?.["guillotine-jit"]?.median_ns ?? null;
  const wa = art.bytecode_analysis || {};
  const pc = wa.primaryContract || {};
  return {
    workload: art.workload,
    category: art.category,
    hardfork: art.hardfork,
    description: art.description,
    gas_used: art.parity?.ref_gas_used ?? null,
    guillotine_jit_vs_t1:
      gT1Ns > 0 && gJitNs > 0
        ? {
            t1_median: fmtNsShort(gT1Ns),
            jit_median: fmtNsShort(gJitNs),
            jit_speedup_over_t1: Number((gT1Ns / gJitNs).toFixed(2)),
            is_anti_jit_regression: gJitNs > gT1Ns * 1.05,
          }
        : null,
    bytecode: {
      contracts: wa.contractCount,
      total_code_bytes: wa.totalCodeBytes,
      storage_slots: wa.totalStorageSlots,
      total_ops: wa.aggregate?.totalOps,
      dispatch_reduction_pct: wa.aggregate?.dispatchReductionPct,
      basic_blocks: pc.basicBlocks,
      loop_count: wa.aggregate?.loopCount,
      top_opcodes: (pc.topOpcodes || []).slice(0, 6),
      category_shares: (wa.aggregate?.categoryShares || []).slice(0, 5).map((c) => `${c.category}:${c.pct}%`),
      precompiles: wa.aggregate?.precompiles || [],
      host_trampoline_pct: pc.jitProfile?.hostTrampolinePct ?? 0,
      primary_regime: pc.bottleneck?.primaryRegimeLabel,
    },
    warm_ranked: warmRanked,
    cold_ranked: coldRanked,
    jit_66: art.telemetry?.jit_66
      ? {
          g_warm: fmtNsShort(art.telemetry.jit_66.warm?.g?.median_ns),
          g_compile: fmtNsShort(art.telemetry.jit_66.warm?.g?.compile_ns),
          llvm_warm: fmtNsShort(art.telemetry.jit_66.warm?.e?.median_ns),
          llvm_compile: fmtNsShort(art.telemetry.jit_66.warm?.e?.compile_ns),
        }
      : null,
  };
}

function buildWorkloadBatchPrompt(arts) {
  const items = arts.map(buildCompactWorkloadSummary);
  return `Analyze EACH of these ${items.length} EVM benchmark workloads and explain WHY the engines perform at their exact measured speeds.

INPUT DATA:
${JSON.stringify(items, null, 2)}

Return a JSON object keyed by exact workload name:
{
  "<workload_name>": {
    "summary": "2-3 crisp technical sentences citing exact timings & bytecode stats.",
    "why_fastest": "1-2 sentences on the exact microarchitectural reason the #1 engine wins.",
    "why_slowest": "1-2 sentences on why trailing engines (including geth/revm) lag.",
    "guillotine_vs_peers": "1-2 sentences comparing Guillotine T1 & JIT vs Kingfisher, evm2, and revm (mention anti-JIT regression ONLY if is_anti_jit_regression is true).",
    "optimization_opportunities": ["1-2 concrete engineering targets"],
    "key_mechanism_tags": ["2-4 short tags"]
  }
}`;
}

function buildPairBatchPrompt(diffs) {
  const items = diffs.map((diff) => ({
    pair_id: diff.id,
    label: diff.label,
    mode: diff.mode,
    count: diff.count,
    geomeanAOverB: diff.geomeanAOverB,
    winsA: diff.winsA,
    winsB: diff.winsB,
    ties: diff.ties,
    engineA: { id: diff.engineA, name: getEngineProfile(diff.engineA).name, tier: getEngineProfile(diff.engineA).tier },
    engineB: { id: diff.engineB, name: getEngineProfile(diff.engineB).name, tier: getEngineProfile(diff.engineB).tier },
    byCategory: diff.byCategory,
    topWinsA: diff.topWinsA.slice(0, 4).map((r) => `${r.workload}:${r.speedupAOverB}x`),
    topWinsB: diff.topWinsB.slice(0, 4).map((r) => `${r.workload}:${(1 / r.speedupAOverB).toFixed(2)}x`),
  }));
  return `Explain WHY each of these ${items.length} EVM head-to-head rivalries produces its exact geomean and win/loss split.

INPUT DATA:
${JSON.stringify(items, null, 2)}

Return a JSON object keyed by exact pair_id:
{
  "<pair_id>": {
    "summary": "2-3 crisp technical sentences explaining the overall geomean, win/loss/tie split, and architectural trade-off.",
    "where_a_wins": "1-2 sentences citing exact categories/workloads where Engine A leads and why.",
    "where_b_wins": "1-2 sentences citing where Engine B leads or narrows the gap and why.",
    "key_takeaway": "1 sentence engineering takeaway."
  }
}`;
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (!opts.artifactsDir) {
    console.error("error: --artifacts-dir <dir> is required");
    process.exit(2);
  }
  const cfg = resolveProvider(opts);
  const existing = opts.resume && fs.existsSync(opts.outPath) ? JSON.parse(fs.readFileSync(opts.outPath, "utf8")) : {};

  const out = {
    meta: {
      provider: cfg.provider,
      model: cfg.model,
      generated_at: new Date().toISOString(),
      grounded: true,
    },
    workloads: { ...(existing.workloads || {}) },
    pairs: { ...(existing.pairs || {}) },
    blocks_1000: existing.blocks_1000 || null,
  };

  const index = JSON.parse(fs.readFileSync(path.join(opts.artifactsDir, "index.json"), "utf8"));
  const workloadNames = index.workloads.map((w) => w.name);
  const pairIds = index.diffs.map((d) => d.id);

  const pendingWorkloads = workloadNames.filter((n) => !out.workloads[n] || out.workloads[n].source !== "llm");
  console.log(`[ai-explain] Provider=${cfg.provider} model=${cfg.model} | workloads todo=${pendingWorkloads.length}/${workloadNames.length} (batch=${opts.batchSize})`);

  const batches = [];
  for (let i = 0; i < pendingWorkloads.length; i += opts.batchSize) {
    batches.push(pendingWorkloads.slice(i, i + opts.batchSize));
  }
  await runPool(batches, opts.concurrency, async (batch, bIdx) => {
    const arts = batch.map((wName) =>
      JSON.parse(fs.readFileSync(path.join(opts.artifactsDir, "workloads", `${wName}.json`), "utf8")),
    );
    const resMap = await callWithRetry(cfg, buildWorkloadBatchPrompt(arts));
    for (const art of arts) {
      const res = resMap[art.workload];
      if (!res) continue;
      out.workloads[art.workload] = {
        source: "llm",
        provider: cfg.provider,
        model: cfg.model,
        generated_at: new Date().toISOString(),
        summary: String(res.summary || ""),
        why_fastest: String(res.why_fastest || ""),
        why_slowest: String(res.why_slowest || ""),
        guillotine_vs_peers: String(res.guillotine_vs_peers || ""),
        optimization_opportunities: Array.isArray(res.optimization_opportunities) ? res.optimization_opportunities.map(String) : [],
        key_mechanism_tags: Array.isArray(res.key_mechanism_tags) ? res.key_mechanism_tags.map(String) : [],
        evidence_cited: art.ai_explanation?.evidence_cited || {},
      };
    }
    fs.writeFileSync(opts.outPath, JSON.stringify(out, null, 2) + "\n");
    console.log(`  batch ${bIdx + 1}/${batches.length} done (${Object.keys(out.workloads).length}/${workloadNames.length} workloads)`);
  });

  const pendingPairs = pairIds.filter((id) => !out.pairs[id] || out.pairs[id].source !== "llm");
  console.log(`[ai-explain] Pairwise rivalries todo=${pendingPairs.length}/${pairIds.length}`);
  if (pendingPairs.length > 0) {
    const pairBatches = [];
    for (let i = 0; i < pendingPairs.length; i += 6) pairBatches.push(pendingPairs.slice(i, i + 6));
    await runPool(pairBatches, 2, async (pb) => {
      const diffs = pb.map((id) => JSON.parse(fs.readFileSync(path.join(opts.artifactsDir, "diffs", `${id}.json`), "utf8")));
      const resMap = await callWithRetry(cfg, buildPairBatchPrompt(diffs));
      for (const diff of diffs) {
        const res = resMap[diff.id];
        if (!res) continue;
        out.pairs[diff.id] = {
          source: "llm",
          provider: cfg.provider,
          model: cfg.model,
          generated_at: new Date().toISOString(),
          summary: String(res.summary || ""),
          where_a_wins: String(res.where_a_wins || ""),
          where_b_wins: String(res.where_b_wins || ""),
          key_takeaway: String(res.key_takeaway || ""),
        };
      }
      fs.writeFileSync(opts.outPath, JSON.stringify(out, null, 2) + "\n");
    });
  }

  const b1000Path = path.join(opts.artifactsDir, "blocks-1000-debug.json");
  if (fs.existsSync(b1000Path) && (!out.blocks_1000 || out.blocks_1000.source !== "llm")) {
    console.log(`[ai-explain] Explaining 1,000-block mainnet replay...`);
    const b1000 = JSON.parse(fs.readFileSync(b1000Path, "utf8"));
    const res = await callWithRetry(cfg, buildBlocks1000Prompt(b1000));
    out.blocks_1000 = {
      source: "llm",
      provider: cfg.provider,
      model: cfg.model,
      generated_at: new Date().toISOString(),
      summary: String(res.summary || ""),
      why_fastest: String(res.why_fastest || ""),
      why_slowest: String(res.why_slowest || ""),
      guillotine_vs_peers: String(res.guillotine_vs_peers || ""),
      optimization_opportunities: Array.isArray(res.optimization_opportunities) ? res.optimization_opportunities.map(String) : [],
    };
  }

  fs.writeFileSync(opts.outPath, JSON.stringify(out, null, 2) + "\n");
  console.log(`[ai-explain] Saved grounded AI explanations to ${opts.outPath} (${Object.keys(out.workloads).length} workloads, ${Object.keys(out.pairs).length} pairs, blocks_1000=${Boolean(out.blocks_1000)})`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
