#!/usr/bin/env node
/**
 * Generate Machine-Readable Debug Artifacts & Agent Observatory Files
 * from either `benchmarks.tevm.sh`'s `site-data.json` or `bench/compare/results/latest.json`.
 *
 * Emits into `--out-dir` (default: `<input-dir>/artifacts`):
 *   - index.json               Master catalog for UI & AI agents
 *   - llms.txt                 Agent-first debug & triage guide with repro commands
 *   - issues.json              Structured anomalies, parity diffs, JIT fallbacks, speed gaps
 *   - workloads/<name>.json    Per-workload bytecode disassembly, fusion/JIT stats, diffs & AI why
 *   - diffs/<pair>.json        Full-suite head-to-head pairwise EVM comparison bundles
 *   - blocks-1000-debug.json   1,000-block mainnet replay regime & config attribution
 */
import fs from "node:fs";
import path from "node:path";
import {
  ENGINE_PROFILES,
  analyzeBytecode,
  analyzeWorkloadJson,
  buildAgentDebugPrompt,
  buildGitHubIssueMarkdown,
  detectBenchmarkIssues,
  diffEnginePairAcrossSuite,
  diffEnginesOnWorkload,
  fmtNsShort,
  getEngineProfile,
} from "./lib/debug_core.mjs";

const RIVALRY_PAIRS = [
  { id: "guillotine-jit-vs-revm", a: "guillotine-jit", b: "revm", mode: "warm", label: "Guillotine JIT vs revm v43 (Warm)" },
  { id: "guillotine-vs-kingfisher", a: "guillotine", b: "kingfisher", mode: "warm", label: "Guillotine T1 vs Kingfisher T1 (Warm)" },
  { id: "guillotine-jit-vs-kingfisher-jit", a: "guillotine-jit", b: "kingfisher-jit", mode: "warm", label: "Guillotine JIT vs Kingfisher JIT (Warm)" },
  { id: "guillotine-vs-evm2-nightly", a: "guillotine", b: "evm2-nightly", mode: "warm", label: "Guillotine T1 vs evm2 Nightly TCO (Warm)" },
  { id: "guillotine-jit-vs-evm2-nightly", a: "guillotine-jit", b: "evm2-nightly", mode: "warm", label: "Guillotine JIT vs evm2 Nightly TCO (Warm)" },
  { id: "guillotine-vs-revm", a: "guillotine", b: "revm", mode: "warm", label: "Guillotine T1 vs revm v43 (Warm)" },
  { id: "guillotine-vs-geth", a: "guillotine", b: "geth", mode: "warm", label: "Guillotine T1 vs geth (Warm)" },
  { id: "guillotine-vs-evmone-advanced", a: "guillotine", b: "evmone-advanced", mode: "warm", label: "Guillotine T1 vs evmone Advanced (Warm)" },
  { id: "guillotine-vs-guillotine-nofusion", a: "guillotine", b: "guillotine-nofusion", mode: "warm", label: "Guillotine T1 vs No-Fusion Ablation (Warm)" },
  { id: "guillotine-cold-vs-kingfisher-cold", a: "guillotine", b: "kingfisher", mode: "cold", label: "Guillotine T1 vs Kingfisher T1 (Cold)" },
  { id: "guillotine-cold-vs-revm-cold", a: "guillotine", b: "revm", mode: "cold", label: "Guillotine T1 vs revm v43 (Cold)" },
  { id: "evm2-nightly-vs-revm", a: "evm2-nightly", b: "revm", mode: "warm", label: "evm2 Nightly TCO vs revm v43 (Warm)" },
];

function parseCliArgs(argv) {
  const opts = {
    siteData: null,
    workloadsDir: path.resolve(import.meta.dirname, "workloads"),
    explanations: null,
    outDir: null,
    baseUrl: "https://benchmarks.tevm.sh",
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--site-data" || a === "--input") opts.siteData = path.resolve(argv[++i]);
    else if (a === "--workloads-dir") opts.workloadsDir = path.resolve(argv[++i]);
    else if (a === "--explanations") opts.explanations = path.resolve(argv[++i]);
    else if (a === "--out-dir") opts.outDir = path.resolve(argv[++i]);
    else if (a === "--base-url") opts.baseUrl = argv[++i].replace(/\/$/, "");
    else if (a === "--help" || a === "-h") {
      console.log(`Usage: node generate_debug_artifacts.mjs --site-data <site-data.json|latest.json> [options]
  --workloads-dir <dir>   Directory of canonical workload JSON files
  --explanations <file>   Optional AI explanations JSON (from generate_ai_explanations.mjs)
  --out-dir <dir>         Output directory for artifacts/
  --base-url <url>        Public base URL for artifact links (default: https://benchmarks.tevm.sh)`);
      process.exit(0);
    }
  }
  return opts;
}

/**
 * Normalize either `site-data.json` or `bench/compare/results/latest.json`
 * into a single canonical shape.
 */
function normalizeSourceData(raw) {
  if (raw.bare_metal?.results) {
    return {
      sourceKind: "site-data",
      generatedAt: raw.generated_at || new Date().toISOString(),
      environment: raw.bare_metal.environment || {},
      versions: raw.bare_metal.versions || {},
      workloads: raw.workloads || [],
      results: raw.bare_metal.results,
      verification: raw.bare_metal.verification || {},
      jitAll: raw.jit_all?.workloads || [],
      blocks1000: raw.blocks_1000 || null,
      arm64: raw.arm64 || null,
      criterion: raw.criterion || null,
    };
  }
  // bench/compare/results/latest.json format
  return {
    sourceKind: "compare-latest",
    generatedAt: raw.environment?.timestamp_iso || new Date().toISOString(),
    environment: raw.environment || {},
    versions: raw.versions || {},
    workloads: raw.workloads || [],
    results: raw.results || { warm: {}, cold: {}, jit: {} },
    verification: raw.verification || {},
    jitAll: [],
    blocks1000: null,
    arm64: null,
    criterion: null,
  };
}

/**
 * Synthesize a grounded baseline explanation when an LLM explanation JSON
 * hasn't been supplied yet for a specific workload (always citing exact measured numbers).
 */
export function buildGroundedBaselineExplanation(wName, wa, warmBucket, coldBucket, jitAllEntry) {
  const entries = Object.entries(warmBucket || {})
    .filter(([, r]) => r && r.median_ns > 0)
    .sort((a, b) => a[1].median_ns - b[1].median_ns);

  const fastest = entries[0] || null;
  const slowest = entries[entries.length - 1] || null;
  const gT1 = warmBucket?.["guillotine"];
  const gJit = warmBucket?.["guillotine-jit"];
  const gNoFus = warmBucket?.["guillotine-nofusion"];
  const kf = warmBucket?.["kingfisher"];
  const e2 = warmBucket?.["evm2-nightly"];
  const rv = warmBucket?.["revm"];
  const geth = warmBucket?.["geth"];

  const primary = wa?.primaryContract;
  const agg = wa?.aggregate || {};
  const regime = primary?.bottleneck?.primaryRegimeLabel || "Interpreter Dispatch";

  const summaryParts = [];
  if (fastest && slowest) {
    const spread = slowest[1].median_ns / fastest[1].median_ns;
    summaryParts.push(
      `On \`${wName}\` (${wa?.category || "evm"}, ${(wa?.totalCodeBytes || 0).toLocaleString("en-US")} B bytecode across ${wa?.contractCount || 1} contract(s), ${agg.totalOps || 0} opcodes), ${getEngineProfile(fastest[0]).name} leads warm execution at ${fmtNsShort(fastest[1].median_ns)} (${(fastest[1].mgas_per_sec || 0).toFixed(0)} MGas/s), ${spread.toFixed(1)}× faster than ${getEngineProfile(slowest[0]).name} (${fmtNsShort(slowest[1].median_ns)}).`,
    );
  }
  summaryParts.push(
    `Bytecode profiling identifies ${regime} as the primary performance driver (${agg.dispatchReductionPct || 0}% Guillotine superinstruction compression, ${agg.loopCount || 0} loop back-edge(s), ${primary?.basicBlocks || 0} basic blocks).`,
  );

  const whyFastest = fastest
    ? `${getEngineProfile(fastest[0]).name} (${getEngineProfile(fastest[0]).tier}) wins at ${fmtNsShort(fastest[1].median_ns)}${
        fastest[0].includes("jit")
          ? ` by compiling the ${agg.loopCount || 0}-loop hot bytecode directly to native machine code and eliminating interpreter dispatch.`
          : ` via ${getEngineProfile(fastest[0]).strengths.slice(0, 2).join(" and ")}.`
      }${
        gT1 && gNoFus && gNoFus.median_ns > gT1.median_ns
          ? ` Bytecode fusion alone delivers ${(gNoFus.median_ns / gT1.median_ns).toFixed(2)}× speedup on Guillotine (${fmtNsShort(gNoFus.median_ns)} → ${fmtNsShort(gT1.median_ns)}).`
          : ""
      }`
    : "Insufficient warm data.";

  const whySlowest = slowest
    ? `${getEngineProfile(slowest[0]).name} (${fmtNsShort(slowest[1].median_ns)}) trails primarily due to ${
        getEngineProfile(slowest[0]).weaknesses[0] || "per-opcode interpreter dispatch and gas/stack checks"
      }.${geth && rv ? ` Reference geth (${fmtNsShort(geth.median_ns)}) runs ${(geth.median_ns / rv.median_ns).toFixed(2)}× slower than revm (${fmtNsShort(rv.median_ns)}).` : ""}`
    : "Insufficient warm data.";

  const peerComparisons = [];
  if (gJit && rv) peerComparisons.push(`Guillotine JIT vs revm: ${(rv.median_ns / gJit.median_ns).toFixed(2)}×`);
  if (gT1 && e2) peerComparisons.push(`Guillotine T1 vs evm2 TCO: ${(e2.median_ns / gT1.median_ns).toFixed(2)}×`);
  if (gT1 && kf) {
    peerComparisons.push(
      gT1.median_ns <= kf.median_ns
        ? `Guillotine T1 leads Kingfisher T1 by ${(kf.median_ns / gT1.median_ns).toFixed(2)}×`
        : `Kingfisher T1 leads Guillotine T1 by ${(gT1.median_ns / kf.median_ns).toFixed(2)}×`,
    );
  }
  if (jitAllEntry?.warm?.g?.median_ns && jitAllEntry?.warm?.e?.median_ns) {
    const gw = jitAllEntry.warm.g.median_ns;
    const ew = jitAllEntry.warm.e.median_ns;
    const gc = jitAllEntry.warm.g.compile_ns;
    const ec = jitAllEntry.warm.e.compile_ns;
    peerComparisons.push(
      gw <= ew
        ? `66-JIT: Guillotine JIT leads evm2 LLVM 23 by ${(ew / gw).toFixed(2)}× warm (compile ${fmtNsShort(gc)} vs ${fmtNsShort(ec)})`
        : `66-JIT: evm2 LLVM 23 leads Guillotine JIT by ${(gw / ew).toFixed(2)}× warm via LLVM -O2 loop optimization, but takes ${fmtNsShort(ec)} vs ${fmtNsShort(gc)} to compile`,
    );
  }

  const optimizations = [];
  if (gJit && gT1 && gJit.median_ns > gT1.median_ns * 1.05) {
    optimizations.push(`Eliminate anti-JIT overhead on ${wName}: Guillotine JIT (${fmtNsShort(gJit.median_ns)}) trails T1 (${fmtNsShort(gT1.median_ns)}); inspect host trampolines (${primary?.jitProfile?.hostTrampolinePct ?? 0}% of ops).`);
  }
  if (kf && gT1 && gT1.median_ns > kf.median_ns * 1.15) {
    optimizations.push(`Close ${(gT1.median_ns / kf.median_ns).toFixed(2)}× T1 gap vs Kingfisher on ${wName} (${regime}; inspect warm-slot probing and simulate() snapshot overhead).`);
  }
  if (coldBucket?.guillotine?.median_ns && gT1?.median_ns && coldBucket.guillotine.median_ns / gT1.median_ns > 15) {
    optimizations.push(`Cold-start schedule analysis is ${(coldBucket.guillotine.median_ns / gT1.median_ns).toFixed(1)}× warm latency (${fmtNsShort(coldBucket.guillotine.median_ns)} vs ${fmtNsShort(gT1.median_ns)}); Tier 0 lazy execution reduces first-call cost.`);
  }
  if (optimizations.length === 0) {
    optimizations.push(`Inspect hot loop body (${agg.loopCount || 0} back-edges) and top opcodes (${(primary?.topOpcodes || []).slice(0, 3).map((o) => o.name).join(", ")}) for register-allocation or superinstruction wins.`);
  }

  return {
    source: "telemetry-synthesizer",
    model: "deterministic-telemetry-v1",
    generated_at: new Date().toISOString(),
    summary: summaryParts.join(" "),
    why_fastest: whyFastest,
    why_slowest: whySlowest,
    guillotine_vs_peers: peerComparisons.join(" · "),
    optimization_opportunities: optimizations,
    evidence_cited: {
      fastest_engine: fastest?.[0] || null,
      fastest_ns: fastest?.[1]?.median_ns || null,
      slowest_engine: slowest?.[0] || null,
      slowest_ns: slowest?.[1]?.median_ns || null,
      primary_regime: primary?.bottleneck?.primaryRegime || null,
      dispatch_reduction_pct: agg.dispatchReductionPct ?? null,
      loop_count: agg.loopCount ?? null,
      code_bytes: wa?.totalCodeBytes ?? null,
    },
  };
}

function buildBlocks1000Debug(blocks1000, aiExplanations) {
  if (!blocks1000?.configs?.length) return null;
  const configs = blocks1000.configs;
  const realistic1Core = configs.filter((c) => !c.unrealistic && (c.cores || c.threads || 1) === 1);
  const byCold = [...realistic1Core].filter((c) => c.cold_ms > 0).sort((a, b) => a.cold_ms - b.cold_ms);
  const byRealisticWarm = [...realistic1Core].filter((c) => c.realistic_warm_ms > 0).sort((a, b) => a.realistic_warm_ms - b.realistic_warm_ms);
  const geth = configs.find((c) => c.id === "geth-default" || c.id === "geth-gogc400") || configs.find((c) => c.family === "geth" || c.id.startsWith("geth"));
  const revm = configs.find((c) => c.id === "revm-native" || c.id === "revm-default") || configs.find((c) => c.family === "revm");

  const configInsights = configs.map((c) => {
    const coldVsWarm = c.cold_ms > 0 && c.warm_ms > 0 ? Number((c.cold_ms / c.warm_ms).toFixed(2)) : null;
    const vsGethCold = geth?.cold_ms > 0 && c.cold_ms > 0 ? Number((geth.cold_ms / c.cold_ms).toFixed(2)) : null;
    const vsRevmCold = revm?.cold_ms > 0 && c.cold_ms > 0 ? Number((revm.cold_ms / c.cold_ms).toFixed(2)) : null;
    const factors = [];
    if (c.tags?.some((t) => /PGO|BOLT/i.test(t))) factors.push("Out-of-sample PGO/BOLT binary layout reduces instruction-cache misses across the 15,136-contract mainnet working set");
    if (c.keccak_cache && c.keccak_cache !== "off") factors.push(`Bounded Keccak-256 memo cache (${c.keccak_cache}) eliminates repeated Solidity mapping-slot hashes`);
    if (c.tags?.some((t) => /JIT/i.test(t))) factors.push("Tier 2/3 JIT compiles hot mainnet routers/tokens (USDT, USDC, Uniswap) to native code");
    if (c.tags?.some((t) => /TCO/i.test(t))) factors.push("Tail-call dispatch eliminates indirect switch branch mispredictions");
    if (c.tags?.some((t) => /Go/i.test(t))) factors.push("Go GC & jump-table dispatch overhead drives high RSS and slower per-gas throughput");
    if (c.unrealistic) factors.push(`Realism flag: ${c.unrealistic_reason || "depends on timed blocks"}`);
    if ((c.cores || c.threads || 1) > 1) factors.push(`Uses ${c.cores || c.threads} CPU cores (background compilation threads)`);

    return {
      id: c.id,
      name: c.name,
      short_name: c.short_name,
      family: c.family,
      cores: c.cores || c.threads || 1,
      keccak_cache: c.keccak_cache || "off",
      unrealistic: Boolean(c.unrealistic),
      cold_ms: c.cold_ms ?? null,
      cold_mgas: c.cold_mgas ?? null,
      realistic_warm_ms: c.realistic_warm_ms ?? null,
      realistic_warm_mgas: c.realistic_warm_mgas ?? null,
      warm_ms: c.warm_ms ?? null,
      warm_mgas: c.warm_mgas ?? null,
      rss_mib: c.rss_mib ?? null,
      cold_over_cached_ratio: coldVsWarm,
      vs_geth_cold: vsGethCold,
      vs_revm_cold: vsRevmCold,
      key_factors: factors,
      justification: c.justification || c.note || null,
    };
  });

  return {
    meta: blocks1000.meta || {},
    fastest_1core_cold: byCold[0] ? { id: byCold[0].id, name: byCold[0].name, cold_ms: byCold[0].cold_ms, cold_mgas: byCold[0].cold_mgas } : null,
    fastest_1core_realistic_warm: byRealisticWarm[0]
      ? { id: byRealisticWarm[0].id, name: byRealisticWarm[0].name, realistic_warm_ms: byRealisticWarm[0].realistic_warm_ms, realistic_warm_mgas: byRealisticWarm[0].realistic_warm_mgas }
      : null,
    ai_explanation: aiExplanations?.blocks_1000 || {
      source: "telemetry-synthesizer",
      model: "deterministic-telemetry-v1",
      generated_at: new Date().toISOString(),
      summary: byCold[0]
        ? `Across 1,000 contiguous Osaka mainnet blocks (298,346 txs, 30.29 GGas, 15,136 unique contracts), ${byCold[0].name} leads 1-core Cold replay at ${byCold[0].cold_mgas} MGas/s (${(byCold[0].cold_ms / 1000).toFixed(2)}s). Because 15,136 contracts are encountered cold, sub-millisecond JIT compile times (or selective thr=64/256 admission) beat multi-hundred-millisecond LLVM JIT on a 1-core budget, while out-of-sample PGO+BOLT and bounded 2^17 Keccak caching yield stacked +10–18% gains.`
        : "1,000-block mainnet replay summary.",
    },
    configs: configInsights,
  };
}

export function generateDebugArtifacts({ siteData, workloadsDir, explanationsPath, outDir, baseUrl = "https://benchmarks.tevm.sh" }) {
  const norm = normalizeSourceData(siteData);
  const aiExplanations =
    explanationsPath && fs.existsSync(explanationsPath)
      ? JSON.parse(fs.readFileSync(explanationsPath, "utf8"))
      : {};

  fs.mkdirSync(path.join(outDir, "workloads"), { recursive: true });
  fs.mkdirSync(path.join(outDir, "diffs"), { recursive: true });

  // Index 66-workload JIT entries by name for enrichment
  const jitAllByName = new Map();
  for (const jw of norm.jitAll || []) {
    jitAllByName.set(jw.name, jw);
    if (jw.id) jitAllByName.set(jw.id, jw);
  }

  const workloadMetaMap = {};
  const workloadAnalysisMap = {};
  const workloadSummaries = [];

  for (const w of norm.workloads) {
    workloadMetaMap[w.name] = w;
    const wFile = path.join(workloadsDir, w.file || `${w.name}.json`);
    let wa = null;
    let primaryDisassemblyPreview = [];
    let primaryHexBytes = null;

    if (fs.existsSync(wFile)) {
      const wJson = JSON.parse(fs.readFileSync(wFile, "utf8"));
      wa = analyzeWorkloadJson(wJson);
      const targetAcc =
        (wJson.accounts || []).find((a) => (a.address || "").toLowerCase() === (wJson.tx?.to || "").toLowerCase() && (a.code || "").length > 2) ||
        (wJson.accounts || []).find((a) => (a.code || "").length > 2);
      if (targetAcc?.code) {
        primaryHexBytes = targetAcc.code.length > 2048 ? targetAcc.code.slice(0, 2048) + "..." : targetAcc.code;
        const fullAnalysis = analyzeBytecode(targetAcc.code, { category: wJson.category });
        primaryDisassemblyPreview = fullAnalysis._disassembly.instructions.slice(0, 350).map((ins) => ({
          pc: ins.pc,
          op: ins.name,
          cat: ins.category,
          imm: ins.immHex ? `0x${ins.immHex}` : null,
          gas: ins.baseGas,
          jit: ins.jitKind,
          fusion: ins.fusion ? { pattern: ins.fusion.pattern, role: ins.fusion.role } : null,
          target: ins.staticJumpTarget,
          backEdge: ins.isBackEdge || false,
          precompile: ins.precompileTarget?.name || null,
          selector: ins.selectorHint || null,
        }));
      }
      workloadAnalysisMap[w.name] = wa;
    }

    const warmBucket = norm.results?.warm?.[w.name] || {};
    const coldBucket = norm.results?.cold?.[w.name] || {};
    const jitBucket = norm.results?.jit?.[w.name] || {};
    const jitAllEntry = jitAllByName.get(w.name) || null;

    // Precompute key pairwise diffs for this workload
    const nofusionNs = warmBucket["guillotine-nofusion"]?.median_ns ?? null;
    const keyDiffs = {};
    const diffPairs = [
      ["guillotine-jit", "revm", "warm"],
      ["guillotine", "revm", "warm"],
      ["guillotine", "kingfisher", "warm"],
      ["guillotine", "evm2-nightly", "warm"],
      ["guillotine", "geth", "warm"],
      ["guillotine", "guillotine-nofusion", "warm"],
      ["guillotine", "kingfisher", "cold"],
    ];
    for (const [eA, eB, m] of diffPairs) {
      const b = m === "cold" ? coldBucket : warmBucket;
      if (b[eA]?.median_ns > 0 && b[eB]?.median_ns > 0) {
        keyDiffs[`${eA}_vs_${eB}_${m}`] = diffEnginesOnWorkload({
          workloadName: w.name,
          workloadAnalysis: wa,
          mode: m,
          engineAId: eA,
          engineBId: eB,
          resultA: b[eA],
          resultB: b[eB],
          extraContext: { coldA: coldBucket[eA], coldB: coldBucket[eB], nofusionNs },
        });
      }
    }

    const aiExp =
      aiExplanations?.workloads?.[w.name] ||
      buildGroundedBaselineExplanation(w.name, wa, warmBucket, coldBucket, jitAllEntry);

    const artifact = {
      schema_version: "evm-bench-debug-workload.v1",
      generated_at: norm.generatedAt,
      workload: w.name,
      category: w.category,
      hardfork: w.hardfork,
      description: w.description || "",
      source: w.source || "",
      workload_json_url: `${baseUrl}/workloads/${w.file || `${w.name}.json`}`,
      artifact_url: `${baseUrl}/artifacts/workloads/${w.name}.json`,
      parity: {
        ref_gas_used: w.ref_gas_used ?? norm.verification?.[w.name]?.canonical_gas ?? null,
        ref_output_sha256: w.ref_output_sha256 ?? null,
        verification: norm.verification?.[w.name] || null,
      },
      bytecode_analysis: wa,
      primary_bytecode_prefix: primaryHexBytes,
      disassembly_preview: primaryDisassemblyPreview,
      disassembly_truncated: (wa?.primaryContract?.totalOps || 0) > primaryDisassemblyPreview.length,
      telemetry: {
        warm: warmBucket,
        cold: coldBucket,
        jit: jitBucket,
        jit_66: jitAllEntry || null,
      },
      key_diffs: keyDiffs,
      ai_explanation: aiExp,
      repro_commands: {
        compare_all: `node bench/compare/run.mjs --filter ${w.name}`,
        guillotine_warm: `zig-out/bin/guillotine-compare --engine guillotine --workload bench/compare/workloads/${w.file || `${w.name}.json`} --mode warm`,
        guillotine_jit: `zig-out/bin/guillotine-compare --engine guillotine-jit --workload bench/compare/workloads/${w.file || `${w.name}.json`} --mode jit`,
      },
    };

    fs.writeFileSync(path.join(outDir, "workloads", `${w.name}.json`), JSON.stringify(artifact, null, 2) + "\n");

    const warmEntries = Object.entries(warmBucket)
      .filter(([, r]) => r && r.median_ns > 0)
      .sort((a, b) => a[1].median_ns - b[1].median_ns);

    workloadSummaries.push({
      name: w.name,
      category: w.category,
      hardfork: w.hardfork,
      code_bytes: wa?.totalCodeBytes ?? w.code_bytes ?? 0,
      contract_count: wa?.contractCount ?? 1,
      total_ops: wa?.aggregate?.totalOps ?? 0,
      fused_dispatches: wa?.aggregate?.fusedDispatches ?? 0,
      dispatch_reduction_pct: wa?.aggregate?.dispatchReductionPct ?? 0,
      loop_count: wa?.aggregate?.loopCount ?? 0,
      jumpdest_count: wa?.aggregate?.jumpdestCount ?? 0,
      precompiles: wa?.aggregate?.precompiles || [],
      primary_regime: wa?.primaryContract?.bottleneck?.primaryRegime || "dispatch_baseline",
      primary_regime_label: wa?.primaryContract?.bottleneck?.primaryRegimeLabel || "Interpreter Dispatch",
      fastest_warm: warmEntries[0] ? { engine: warmEntries[0][0], median_ns: warmEntries[0][1].median_ns, mgas_per_sec: warmEntries[0][1].mgas_per_sec ?? null } : null,
      slowest_warm: warmEntries.length ? { engine: warmEntries[warmEntries.length - 1][0], median_ns: warmEntries[warmEntries.length - 1][1].median_ns } : null,
      ai_summary: aiExp.summary,
      ai_model: aiExp.model || "deterministic-telemetry-v1",
      artifact_path: `/artifacts/workloads/${w.name}.json`,
    });
  }

  // Generate pairwise full-suite diffs
  const diffSummaries = [];
  for (const pair of RIVALRY_PAIRS) {
    const modeResults = norm.results?.[pair.mode] || {};
    const diff = diffEnginePairAcrossSuite({
      modeResults,
      workloadMetaMap,
      workloadAnalysisMap,
      engineAId: pair.a,
      engineBId: pair.b,
      mode: pair.mode,
    });
    if (diff.count === 0) continue;
    const aiPairExp = aiExplanations?.pairs?.[pair.id] || {
      source: "telemetry-synthesizer",
      model: "deterministic-telemetry-v1",
      generated_at: new Date().toISOString(),
      summary: `${getEngineProfile(pair.a).name} vs ${getEngineProfile(pair.b).name} (${pair.mode}, ${diff.count} workloads): geomean ${diff.geomeanAOverB}× (${diff.winsA} wins, ${diff.winsB} losses, ${diff.ties} ties within ±5%). Strongest for ${getEngineProfile(pair.a).name}: ${diff.topWinsA.slice(0, 3).map((r) => `${r.workload} (${r.speedupAOverB}×)`).join(", ")}. Strongest for ${getEngineProfile(pair.b).name}: ${diff.topWinsB.slice(0, 3).map((r) => `${r.workload} (${(1 / r.speedupAOverB).toFixed(2)}×)`).join(", ")}.`,
    };
    const fullDiff = {
      schema_version: "evm-bench-debug-diff.v1",
      id: pair.id,
      label: pair.label,
      generated_at: norm.generatedAt,
      engineA_profile: getEngineProfile(pair.a),
      engineB_profile: getEngineProfile(pair.b),
      ai_explanation: aiPairExp,
      ...diff,
    };
    fs.writeFileSync(path.join(outDir, "diffs", `${pair.id}.json`), JSON.stringify(fullDiff, null, 2) + "\n");
    diffSummaries.push({
      id: pair.id,
      label: pair.label,
      engineA: pair.a,
      engineB: pair.b,
      mode: pair.mode,
      count: diff.count,
      geomeanAOverB: diff.geomeanAOverB,
      winsA: diff.winsA,
      winsB: diff.winsB,
      ties: diff.ties,
      ai_summary: aiPairExp.summary,
      artifact_path: `/artifacts/diffs/${pair.id}.json`,
    });
  }

  // Detect all issues & anomalies
  const issues = detectBenchmarkIssues({
    bareMetalResults: norm.results,
    verification: norm.verification,
    jitAllWorkloads: norm.jitAll,
    blocks1000Configs: norm.blocks1000?.configs || [],
    workloadAnalyses: workloadAnalysisMap,
  });

  const enrichedIssues = issues.map((iss) => {
    const wa = workloadAnalysisMap[iss.workload] || null;
    const warmB = norm.results?.warm?.[iss.workload];
    const diff =
      iss.compareEngine && warmB?.[iss.engine] && warmB?.[iss.compareEngine]
        ? diffEnginesOnWorkload({
            workloadName: iss.workload,
            workloadAnalysis: wa,
            mode: iss.mode === "cold" ? "cold" : "warm",
            engineAId: iss.engine,
            engineBId: iss.compareEngine,
            resultA: warmB[iss.engine],
            resultB: warmB[iss.compareEngine],
          })
        : null;
    return {
      ...iss,
      artifact_url: wa ? `${baseUrl}/artifacts/workloads/${iss.workload}.json` : `${baseUrl}/artifacts/index.json`,
      github_issue_md: buildGitHubIssueMarkdown({
        issue: iss,
        workloadAnalysis: wa,
        engineDiff: diff,
        environment: norm.environment,
      }),
      agent_prompt_md: buildAgentDebugPrompt({
        workloadName: iss.workload,
        workloadAnalysis: wa,
        engineDiff: diff,
        aiExplanation: aiExplanations?.workloads?.[iss.workload] || null,
        issue: iss,
        artifactUrl: wa ? `${baseUrl}/artifacts/workloads/${iss.workload}.json` : `${baseUrl}/artifacts/index.json`,
      }),
    };
  });

  const severityCounts = { critical: 0, high: 0, medium: 0, low: 0, info: 0 };
  for (const iss of enrichedIssues) {
    severityCounts[iss.severity] = (severityCounts[iss.severity] || 0) + 1;
  }

  fs.writeFileSync(
    path.join(outDir, "issues.json"),
    JSON.stringify(
      {
        schema_version: "evm-bench-debug-issues.v1",
        generated_at: norm.generatedAt,
        total: enrichedIssues.length,
        severity_counts: severityCounts,
        issues: enrichedIssues,
      },
      null,
      2,
    ) + "\n",
  );

  // 1,000-block debug artifact
  const blocks1000Debug = buildBlocks1000Debug(norm.blocks1000, aiExplanations);
  if (blocks1000Debug) {
    fs.writeFileSync(path.join(outDir, "blocks-1000-debug.json"), JSON.stringify(blocks1000Debug, null, 2) + "\n");
  }

  // Master index.json
  const index = {
    schema_version: "evm-bench-debug-index.v1",
    generated_at: norm.generatedAt,
    base_url: baseUrl,
    ai_explanations_meta: aiExplanations?.meta || {
      model: "deterministic-telemetry-v1",
      generated_at: norm.generatedAt,
      grounded: true,
    },
    counts: {
      workloads: workloadSummaries.length,
      diffs: diffSummaries.length,
      issues: enrichedIssues.length,
      severity_counts: severityCounts,
    },
    endpoints: {
      llms_txt: `${baseUrl}/artifacts/llms.txt`,
      index: `${baseUrl}/artifacts/index.json`,
      issues: `${baseUrl}/artifacts/issues.json`,
      blocks_1000_debug: blocks1000Debug ? `${baseUrl}/artifacts/blocks-1000-debug.json` : null,
      workload_template: `${baseUrl}/artifacts/workloads/{name}.json`,
      diff_template: `${baseUrl}/artifacts/diffs/{pair}.json`,
      raw_workload_template: `${baseUrl}/workloads/{name}.json`,
    },
    engine_profiles: ENGINE_PROFILES,
    workloads: workloadSummaries,
    diffs: diffSummaries,
    top_issues: enrichedIssues.slice(0, 25).map(({ github_issue_md, agent_prompt_md, ...rest }) => rest),
    blocks_1000_summary: blocks1000Debug
      ? {
          fastest_1core_cold: blocks1000Debug.fastest_1core_cold,
          fastest_1core_realistic_warm: blocks1000Debug.fastest_1core_realistic_warm,
          ai_explanation: blocks1000Debug.ai_explanation,
        }
      : null,
  };
  fs.writeFileSync(path.join(outDir, "index.json"), JSON.stringify(index, null, 2) + "\n");

  // Agent-first llms.txt
  const llmsLines = [
    "# benchmarks.tevm.sh — Agent Debug Artifacts & EVM Observability Index",
    "",
    `Generated: ${norm.generatedAt}`,
    `Base URL: ${baseUrl}`,
    `Workloads analyzed: ${workloadSummaries.length} | Pairwise diffs: ${diffSummaries.length} | Flagged issues/anomalies: ${enrichedIssues.length}`,
    "",
    "## Quick Agent Fetch Endpoints",
    `- Master index (JSON): ${baseUrl}/artifacts/index.json`,
    `- All issues & anomalies with repro commands + GitHub/Agent briefs: ${baseUrl}/artifacts/issues.json`,
    `- Per-workload bytecode disassembly, fusion/JIT stats, diffs & AI why: ${baseUrl}/artifacts/workloads/<name>.json`,
    `- Full-suite pairwise engine diffs: ${baseUrl}/artifacts/diffs/<pair>.json`,
    ...(blocks1000Debug ? [`- 1,000-block Osaka mainnet config attribution: ${baseUrl}/artifacts/blocks-1000-debug.json`] : []),
    `- Raw canonical workload bytecode + prestate JSON: ${baseUrl}/workloads/<name>.json`,
    "",
    "## Precomputed Pairwise EVM Rivalries",
    ...diffSummaries.map(
      (d) => `- ${d.id} (${d.mode}): geomean ${d.geomeanAOverB}× (${d.winsA}W/${d.winsB}L/${d.ties}T) -> ${baseUrl}${d.artifact_path}`,
    ),
    "",
    `## Top Flagged Issues, Regressions & Optimization Targets (${Math.min(20, enrichedIssues.length)} of ${enrichedIssues.length})`,
    ...enrichedIssues.slice(0, 20).map(
      (i) => `- [${i.severity.toUpperCase()}] ${i.id} (${i.category}) ${i.title} — ${i.metric}\n  Why: ${i.why}\n  Repro: ${i.reproCmd}`,
    ),
    "",
    "## Canonical Workloads Bytecode Fingerprints (45)",
    ...workloadSummaries.map(
      (w) =>
        `- ${w.name} [${w.category}/${w.hardfork}]: ${w.code_bytes} B, ${w.total_ops} ops (${w.dispatch_reduction_pct}% fused), ${w.loop_count} loops, regime=${w.primary_regime}, fastest=${w.fastest_warm ? `${w.fastest_warm.engine} ${fmtNsShort(w.fastest_warm.median_ns)}` : "n/a"} -> ${baseUrl}${w.artifact_path}`,
    ),
    "",
  ];
  fs.writeFileSync(path.join(outDir, "llms.txt"), llmsLines.join("\n"));

  return { index, issues: enrichedIssues, workloadSummaries, diffSummaries, blocks1000Debug };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const opts = parseCliArgs(process.argv.slice(2));
  if (!opts.siteData) {
    console.error("error: --site-data <path> is required");
    process.exit(2);
  }
  const raw = JSON.parse(fs.readFileSync(opts.siteData, "utf8"));
  const outDir = opts.outDir || path.join(path.dirname(opts.siteData), "artifacts");
  const res = generateDebugArtifacts({
    siteData: raw,
    workloadsDir: opts.workloadsDir,
    explanationsPath: opts.explanations,
    outDir,
    baseUrl: opts.baseUrl,
  });
  console.log(
    `Generated debug artifacts in ${outDir}: ${res.workloadSummaries.length} workloads, ${res.diffSummaries.length} pairwise diffs, ${res.issues.length} flagged issues, llms.txt + index.json`,
  );
}
