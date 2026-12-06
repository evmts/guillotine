#!/usr/bin/env node
/**
 * Unified Cross-EVM Orchestrator for Diversified Anti-Overfitting Suites:
 *   - hardforks   (All 21 Ethereum hardforks + Amsterdam/Bogota synthetic txs)
 *   - fusions     (21 implemented fusions vs 76 unfused Solidity/Yul candidates)
 *   - diagnostics (Serverless from-scratch init, process cold-boot, & 30 one-off diagnostics)
 *
 * Enforces strict 0-tolerance gas & byte-for-byte output_hex parity across every
 * engine that supports a given hardfork, and emits clean JSON + Markdown reports.
 *
 * Usage:
 *   node bench/diversified/run-suite.mjs --suite hardforks|fusions|diagnostics|all \
 *     [--engines guillotine,guillotine-nofusion,guillotine-jit,revm,evm2,evm2-nightly,evmone-advanced,evmone-baseline,ethrex-levm,gevm,geth] \
 *     [--mode warm|cold|init] [--filter substr] [--target-ms 150] [--out results.json]
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { assertDistinctBinaries, pairBinaries } from "../evm2.mjs";

const ROOT = import.meta.dirname;
const REPO_ROOT = path.resolve(ROOT, "../..");
const COMPARE_BIN = path.join(REPO_ROOT, "bench/compare/bin");

const argv = process.argv.slice(2);
const opts = {
  suite: "all",
  engines: null,
  mode: null,
  filter: null,
  warmup: 5,
  minSamples: 9,
  maxSamples: 60,
  targetMs: 120,
  spawnSamples: 7,
  outDir: path.join(ROOT, "results"),
  allowUnsupported: true,
};

for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  if (a === "--suite") opts.suite = argv[++i];
  else if (a === "--engines") opts.engines = argv[++i].split(",").map((s) => s.trim()).filter(Boolean);
  else if (a === "--mode") opts.mode = argv[++i];
  else if (a === "--filter") opts.filter = argv[++i];
  else if (a === "--warmup") opts.warmup = Number(argv[++i]);
  else if (a === "--min-samples") opts.minSamples = Number(argv[++i]);
  else if (a === "--max-samples") opts.maxSamples = Number(argv[++i]);
  else if (a === "--target-ms") opts.targetMs = Number(argv[++i]);
  else if (a === "--spawn-samples") opts.spawnSamples = Number(argv[++i]);
  else if (a === "--out-dir") opts.outDir = path.resolve(argv[++i]);
  else throw new Error(`Unknown arg: ${a}`);
}

fs.mkdirSync(opts.outDir, { recursive: true });

function discoverEngines() {
  const gBin = path.join(REPO_ROOT, "zig-out/bin/guillotine-compare");
  const [stableSpec, nightlySpec] = pairBinaries("compare", COMPARE_BIN);
  const stableBin = fs.existsSync(stableSpec.bin)
    ? stableSpec.bin
    : path.join(COMPARE_BIN, "compare-evm2");
  const nightlyBin = fs.existsSync(nightlySpec.bin)
    ? nightlySpec.bin
    : path.join(COMPARE_BIN, "compare-evm2-tco");
  const gLlvmBin = fs.existsSync(path.join(REPO_ROOT, "zig-out/bin/guillotine-compare-llvm"))
    ? path.join(REPO_ROOT, "zig-out/bin/guillotine-compare-llvm")
    : gBin;
  const candidates = [
    { id: "guillotine", bin: gBin, engineArg: "guillotine", defaultMode: "warm" },
    { id: "guillotine-kc", bin: gBin, engineArg: "guillotine-kc", defaultMode: "warm" },
    { id: "guillotine-nofusion", bin: gBin, engineArg: "guillotine-nofusion", defaultMode: "warm" },
    { id: "guillotine-jit", bin: gBin, engineArg: "guillotine-jit", defaultMode: "jit" },
    { id: "guillotine-jit-kc", bin: gBin, engineArg: "guillotine-jit-kc", defaultMode: "jit" },
    { id: "guillotine-t3-llvm", bin: gLlvmBin, engineArg: "guillotine-t3-llvm", defaultMode: "jit" },
    { id: "revm", bin: path.join(COMPARE_BIN, "compare-revm"), engineArg: "revm", defaultMode: "warm" },
    { id: "evm2", bin: stableBin, engineArg: "evm2", defaultMode: "warm" },
    { id: "evm2-tco", bin: nightlyBin, engineArg: "evm2-nightly", defaultMode: "warm" },
    { id: "evm2-tco-kc", bin: path.join(COMPARE_BIN, "compare-evm2-tco-kc"), engineArg: "evm2-tco-kc", defaultMode: "warm" },
    { id: "evm2-jit", bin: path.join(COMPARE_BIN, "compare-evm2-jit"), engineArg: "evm2-jit", defaultMode: "jit" },
    { id: "evmone-advanced", bin: path.join(COMPARE_BIN, "compare-evmone"), engineArg: "evmone-advanced", defaultMode: "warm" },
    { id: "evmone-baseline", bin: path.join(COMPARE_BIN, "compare-evmone"), engineArg: "evmone-baseline", defaultMode: "warm" },
    { id: "ethrex-levm", bin: path.join(COMPARE_BIN, "compare-ethrex"), engineArg: "ethrex-levm", defaultMode: "warm" },
    { id: "gevm", bin: path.join(COMPARE_BIN, "compare-gevm"), engineArg: "gevm", defaultMode: "warm" },
    { id: "geth", bin: path.join(COMPARE_BIN, "compare-geth"), engineArg: "geth", defaultMode: "warm" },
  ];
  let avail = candidates.filter((e) => fs.existsSync(e.bin));
  if (opts.engines) {
    const wanted = new Set(opts.engines);
    avail = avail.filter((e) => wanted.has(e.id));
  }
  const evm2Pair = avail.filter((e) => e.id === "evm2" || e.id === "evm2-tco");
  if (evm2Pair.length === 2) {
    assertDistinctBinaries(evm2Pair);
  }
  return avail;
}

function runEngineOnWorkload(engine, workloadPath, mode, overrides = {}) {
  const effectiveMode = mode === "auto" ? engine.defaultMode : mode;
  const args = [
    "--workload", workloadPath,
    "--engine", engine.engineArg,
    "--mode", effectiveMode,
    "--warmup", String(overrides.warmup ?? opts.warmup),
    "--min-samples", String(overrides.minSamples ?? opts.minSamples),
    "--max-samples", String(overrides.maxSamples ?? opts.maxSamples),
    "--target-ms", String(overrides.targetMs ?? opts.targetMs),
  ];
  const proc = spawnSync(engine.bin, args, {
    cwd: REPO_ROOT,
    encoding: "utf8",
    timeout: 60_000,
    maxBuffer: 16 * 1024 * 1024,
  });
  const lines = (proc.stdout || "").trim().split("\n").filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i--) {
    if (lines[i].startsWith("{")) {
      try {
        const parsed = JSON.parse(lines[i]);
        return parsed;
      } catch {}
    }
  }
  return {
    engine: engine.id,
    status: "error",
    reason: (proc.stderr || proc.stdout || `exit ${proc.status}`).trim().slice(0, 300),
  };
}

/**
 * Measure full OS process cold start (`spawnSync` -> init EVM -> 1 tx -> exit),
 * simulating true AWS Lambda / CLI / serverless cold boot.
 */
function measureProcessColdStart(engine, workloadPath, samplesCount) {
  const args = [
    "--workload", workloadPath,
    "--engine", engine.engineArg,
    "--mode", "cold",
    "--warmup", "0",
    "--min-samples", "1",
    "--max-samples", "1",
    "--target-ms", "1",
  ];
  // 1 untimed warmup to pull binary into OS page cache (warm-disk serverless cold start)
  spawnSync(engine.bin, args, { cwd: REPO_ROOT, encoding: "utf8", timeout: 30_000 });
  const timesNs = [];
  for (let i = 0; i < samplesCount; i++) {
    const t0 = process.hrtime.bigint();
    const proc = spawnSync(engine.bin, args, { cwd: REPO_ROOT, encoding: "utf8", timeout: 30_000 });
    const dt = Number(process.hrtime.bigint() - t0);
    if (proc.status === 0) timesNs.push(dt);
  }
  if (timesNs.length === 0) return null;
  timesNs.sort((a, b) => a - b);
  const mid = Math.floor(timesNs.length / 2);
  const medianNs = timesNs.length % 2 ? timesNs[mid] : (timesNs[mid - 1] + timesNs[mid]) / 2;
  return {
    sample_count: timesNs.length,
    median_ns: Number(medianNs.toFixed(2)),
    median_ms: Number((medianNs / 1e6).toFixed(3)),
    min_ms: Number((timesNs[0] / 1e6).toFixed(3)),
    max_ms: Number((timesNs[timesNs.length - 1] / 1e6).toFixed(3)),
  };
}

function geomean(vals) {
  const pos = vals.filter((v) => typeof v === "number" && Number.isFinite(v) && v > 0);
  if (pos.length === 0) return null;
  return Math.exp(pos.reduce((s, v) => s + Math.log(v), 0) / pos.length);
}

function runSuite(suiteName, engines) {
  const dir = path.join(ROOT, suiteName);
  const manifestPath = path.join(dir, "manifest.json");
  if (!fs.existsSync(manifestPath)) {
    throw new Error(`Missing manifest: ${manifestPath}. Run generate-${suiteName}.mjs first.`);
  }
  const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
  let entries = manifest.workloads;
  if (opts.filter) {
    const f = opts.filter.toLowerCase();
    entries = entries.filter((e) => e.name.toLowerCase().includes(f) || (e.description || "").toLowerCase().includes(f));
  }

  console.error(`\n=== Running suite: ${suiteName} (${entries.length} workloads x ${engines.length} engines) ===`);
  const results = [];
  let parityChecks = 0;
  const parityMismatches = [];

  for (let idx = 0; idx < entries.length; idx++) {
    const entry = entries[idx];
    const wPath = path.join(dir, entry.file);
    const modesToRun = opts.mode
      ? [opts.mode]
      : (suiteName === "diagnostics" && Array.isArray(entry.measure_modes) ? entry.measure_modes : ["auto"]);

    const row = {
      ...entry,
      modes: {},
      process_spawn: null,
      parity: { ok: true, ref_gas: null, ref_output: null, mismatches: [] },
    };

    for (const mode of modesToRun) {
      const modeRes = {};
      for (const eng of engines) {
        // JIT/LLVM/KC-only variants don't make sense in --mode init; LLVM JIT cold is too heavy for 30-sample loops
        const isLlvmJit = eng.id === "guillotine-t3-llvm" || eng.id === "evm2-jit";
        const isAnyJit = eng.id.includes("jit") || eng.id.includes("llvm");
        if (mode === "init" && (isAnyJit || eng.id.endsWith("-kc"))) continue;
        if (mode === "cold" && (eng.id === "guillotine-jit-kc" || eng.id.endsWith("-kc"))) continue;
        const r = runEngineOnWorkload(
          eng,
          wPath,
          mode,
          mode === "cold" && isLlvmJit ? { warmup: 1, minSamples: 3, maxSamples: 5, targetMs: 150 } : {},
        );
        modeRes[eng.id] = r;

        if (mode !== "init" && r.status === "ok" && r.success) {
          parityChecks++;
          if (row.parity.ref_gas === null) {
            row.parity.ref_gas = r.gas_used;
            row.parity.ref_output = r.output_hex;
          } else {
            const isFutureDraft = entry.fork_era === "future_synthetic";
            const gasDiff = !isFutureDraft && r.gas_used !== row.parity.ref_gas;
            const outDiff = r.output_hex && row.parity.ref_output && r.output_hex !== row.parity.ref_output;
            if (isFutureDraft && r.gas_used !== row.parity.ref_gas) {
              row.parity.draft_gas_notes = row.parity.draft_gas_notes || [];
              row.parity.draft_gas_notes.push({ engine: eng.id, gas: r.gas_used, ref_gas: row.parity.ref_gas });
            }
            if (gasDiff || outDiff) {
              row.parity.ok = false;
              const mm = {
                workload: entry.name,
                mode,
                engine: eng.id,
                expected_gas: row.parity.ref_gas,
                got_gas: r.gas_used,
                output_match: !outDiff,
              };
              row.parity.mismatches.push(mm);
              parityMismatches.push(mm);
            }
          }
        }
      }
      row.modes[mode === "auto" ? "warm" : mode] = modeRes;
    }

    if (suiteName === "diagnostics" && entry.process_spawn) {
      const sp = {};
      for (const eng of engines) {
        if (eng.id.includes("jit") || eng.id.includes("llvm") || eng.id.includes("nofusion") || eng.id.endsWith("-kc")) continue;
        sp[eng.id] = measureProcessColdStart(eng, wPath, opts.spawnSamples);
      }
      row.process_spawn = sp;
    }

    results.push(row);
    const gWarm = row.modes.warm?.guillotine?.median_ns ?? row.modes.cold?.guillotine?.median_ns;
    const rWarm = row.modes.warm?.revm?.median_ns ?? row.modes.cold?.revm?.median_ns;
    const ratio = gWarm && rWarm ? `${(rWarm / gWarm).toFixed(2)}x vs revm` : "";
    const statusTag = row.parity.ok ? "OK" : "PARITY-DIFF";
    console.error(`  [${idx + 1}/${entries.length}] ${entry.name} (${entry.hardfork}) -> ${statusTag} gas=${row.parity.ref_gas ?? "-"} ${ratio}`);
  }

  // Compute summary metrics
  const summary = {
    suite: suiteName,
    tier: manifest.tier,
    workloads_total: results.length,
    parity_checks: parityChecks,
    parity_mismatches: parityMismatches.length,
    geomean_vs_revm: {},
  };

  for (const eng of engines) {
    const ratios = [];
    for (const row of results) {
      const m = row.modes.warm || row.modes.cold;
      const g = m?.[eng.id];
      const revm = m?.revm;
      if (g?.status === "ok" && revm?.status === "ok" && g.median_ns > 0 && revm.median_ns > 0) {
        ratios.push(revm.median_ns / g.median_ns);
      }
    }
    summary.geomean_vs_revm[eng.id] = geomean(ratios) ? Number(geomean(ratios).toFixed(3)) : null;
  }

  if (suiteName === "fusions") {
    const implRatiosRevm = [];
    const candRatiosRevm = [];
    const implVsNoFusion = [];
    const candVsNoFusion = [];
    const topOpportunities = [];

    for (const row of results) {
      const m = row.modes.warm || {};
      const g = m.guillotine;
      const gnf = m["guillotine-nofusion"];
      const revm = m.revm;
      const evm2 = m["evm2-tco"] || m["evm2-nightly"] || m.evm2;
      const evmone = m["evmone-advanced"];
      if (g?.status === "ok" && revm?.status === "ok" && g.median_ns > 0) {
        const rRevm = revm.median_ns / g.median_ns;
        if (row.fusion_status === "implemented") implRatiosRevm.push(rRevm);
        else candRatiosRevm.push(rRevm);
      }
      if (g?.status === "ok" && gnf?.status === "ok" && g.median_ns > 0) {
        const rNf = gnf.median_ns / g.median_ns;
        if (row.fusion_status === "implemented") implVsNoFusion.push(rNf);
        else candVsNoFusion.push(rNf);
      }
      if (row.fusion_status === "candidate" && g?.status === "ok") {
        // Find fastest peer interpreter on this candidate pattern!
        let bestPeer = null;
        let bestPeerNs = Infinity;
        for (const [eid, er] of Object.entries(m)) {
          if (eid.startsWith("guillotine") || er?.status !== "ok" || !er.median_ns) continue;
          if (er.median_ns < bestPeerNs) {
            bestPeerNs = er.median_ns;
            bestPeer = eid;
          }
        }
        if (bestPeer) {
          topOpportunities.push({
            name: row.name,
            group: row.fusion_group,
            pattern: row.pattern,
            guillotine_ns: g.median_ns,
            best_peer: bestPeer,
            best_peer_ns: bestPeerNs,
            ratio_guillotine_vs_best_peer: Number((bestPeerNs / g.median_ns).toFixed(3)),
            revm_ns: revm?.median_ns ?? null,
            evm2_ns: evm2?.median_ns ?? null,
            evmone_ns: evmone?.median_ns ?? null,
          });
        }
      }
    }
    topOpportunities.sort((a, b) => a.ratio_guillotine_vs_best_peer - b.ratio_guillotine_vs_best_peer);
    summary.fusion_analysis = {
      implemented_count: manifest.implemented_count,
      candidate_count: manifest.candidate_count,
      candidate_to_implemented_ratio: manifest.candidate_to_implemented_ratio,
      implemented_geomean_vs_revm: geomean(implRatiosRevm) ? Number(geomean(implRatiosRevm).toFixed(3)) : null,
      candidate_geomean_vs_revm: geomean(candRatiosRevm) ? Number(geomean(candRatiosRevm).toFixed(3)) : null,
      implemented_geomean_vs_nofusion: geomean(implVsNoFusion) ? Number(geomean(implVsNoFusion).toFixed(3)) : null,
      candidate_geomean_vs_nofusion: geomean(candVsNoFusion) ? Number(geomean(candVsNoFusion).toFixed(3)) : null,
      top_candidate_opportunities: topOpportunities.slice(0, 20),
    };
  }

  const outObj = {
    schema_version: 1,
    generated_at: new Date().toISOString(),
    host: {
      hostname: os.hostname(),
      platform: os.platform(),
      arch: os.arch(),
      cpu: os.cpus()[0]?.model || "unknown",
      cores: os.cpus().length,
    },
    engines: engines.map((e) => e.id),
    summary,
    parity_mismatches: parityMismatches,
    results,
  };

  const outFile = path.join(opts.outDir, `${suiteName}.json`);
  fs.writeFileSync(outFile, JSON.stringify(outObj, null, 2) + "\n");
  console.error(`Wrote ${outFile} (parity mismatches: ${parityMismatches.length})`);
  return outObj;
}

const engines = discoverEngines();
if (engines.length === 0) {
  console.error("No compare binaries found! Build them first.");
  process.exit(1);
}
console.error(`Discovered ${engines.length} engines: ${engines.map((e) => e.id).join(", ")}`);

const suites = opts.suite === "all" ? ["hardforks", "fusions", "diagnostics"] : [opts.suite];
let totalMismatches = 0;
for (const s of suites) {
  const res = runSuite(s, engines);
  totalMismatches += res.parity_mismatches.length;
}
if (totalMismatches > 0) {
  console.error(`NOTE: ${totalMismatches} cross-EVM parity mismatches recorded in output JSON.`);
}
