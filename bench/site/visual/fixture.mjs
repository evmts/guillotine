#!/usr/bin/env node
/**
 * Build a local, NOT-FOR-DEPLOY page that renders the injected benchmark chapters.
 *
 * The deployed host page (index.html, styles.css, app.js) is not in this repository, so this writes a
 * small labelled stand-in and then runs the real apply scripts against it. Data sources:
 *   - Debug Observatory: the measured results already committed in bench/compare/report.html.
 *   - 1,000-block and diversified chapters: LAYOUT PLACEHOLDERS (repeated digits), never measurements.
 *
 * Usage: node bench/site/visual/fixture.mjs --public-dir <empty-dir> [--repo <root-with-apply-scripts>]
 */
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const arg = (name, fallback) => {
  const at = process.argv.indexOf(name);
  return at > 0 ? path.resolve(process.argv[at + 1]) : fallback;
};
const REPO = arg("--repo", path.resolve(import.meta.dirname, "../../.."));
const PUBLIC = arg("--public-dir", null);
if (!PUBLIC) {
  console.error("usage: node fixture.mjs --public-dir <empty-dir> [--repo <root>]");
  process.exit(2);
}
const RESULTS = path.join(PUBLIC, "placeholder-results");
const readJson = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
const writeJson = (file, value) => fs.writeFileSync(file, JSON.stringify(value));
const readSuite = (name) => {
  const dir = path.join(REPO, "bench/diversified", name);
  return fs.readdirSync(dir).filter((f) => f.endsWith(".json") && f !== "manifest.json").sort().map((f) => readJson(path.join(dir, f)));
};

fs.mkdirSync(path.join(PUBLIC, "workloads"), { recursive: true });
fs.mkdirSync(RESULTS, { recursive: true });

// Measured data, copied verbatim from the committed report.
const report = fs.readFileSync(path.join(REPO, "bench/compare/report.html"), "utf8");
const measured = JSON.parse(report.match(/^const DATA = (\{.*\});?$/m)[1]);

// Placeholders. Every engine gets the same repeated-digit value, so nothing reads as a ranking.
const ENGINES = ["guillotine", "guillotine-jit", "guillotine-t3-llvm", "guillotine-nofusion", "revm", "evm2-tco", "evm2-jit", "evmone-advanced", "ethrex-levm", "gevm", "geth"];
const sample = { status: "ok", median_ns: 111111, median_ms: 1.11 };
const timed = Object.fromEntries(ENGINES.map((id) => [id, sample]));
const ones = Object.fromEntries(ENGINES.map((id) => [id, 1.11]));
const strip = ({ accounts, tx, block, ...rest }) => ({ ...rest, parity: { ref_gas: 11111 } });

writeJson(path.join(RESULTS, "hardforks.json"), {
  engines: ENGINES,
  summary: { geomean_vs_revm: ones, parity_checks: 111 },
  parity_mismatches: [],
  results: readSuite("hardforks").map((w) => ({ ...strip(w), modes: { warm: timed } })),
});
writeJson(path.join(RESULTS, "fusions.json"), {
  engines: ENGINES,
  summary: { parity_mismatches: 0, parity_checks: 111, fusion_analysis: { implemented_geomean_vs_revm: 1.11, candidate_geomean_vs_revm: 1.11, implemented_geomean_vs_nofusion: 1.11, candidate_geomean_vs_nofusion: 1.11 } },
  results: readSuite("fusions").map((w) => ({ ...strip(w), modes: { warm: timed } })),
});
writeJson(path.join(RESULTS, "diagnostics.json"), {
  engines: ENGINES,
  results: readSuite("diagnostics").map((w) => ({
    ...strip(w),
    modes: Object.fromEntries((w.measure_modes || ["warm"]).map((mode) => [mode, timed])),
    process_spawn: w.process_spawn ? timed : null,
  })),
});
writeJson(path.join(RESULTS, "chain-blocks.json"), {
  engines: ENGINES,
  host: { cpu: "PLACEHOLDER HOST" },
  chains: [["tempo", 4217], ["robinhood", 4663], ["arbitrum", 42161], ["base", 8453], ["ethereum", 1]].map(([chain, id]) => ({
    chain, chain_id: id, parity_mismatches: 0, parity_verified: 11, replayed_txs: 11, total_verified_gas: 11111111,
    rpc_host: "placeholder-rpc.example.invalid", sampling: { seed: 1111111111 },
    bundle_stats: { block_count: 11, block_min: 11111111, block_max: 11111121, tx_count: 1111, unique_bytecodes: 111 },
    engine_summary: Object.fromEntries(ENGINES.map((e) => [e, { geomean_vs_revm: 1.11, aggregate_mgas_per_sec: 1111, total_median_ms: 1.11 }])),
  })),
});
writeJson(path.join(RESULTS, "random-blocks.json"), { results: [], summary: { geomean_vs_revm: ones, parity_mismatches: 0 } });
const config = (id, label, family, cores, keccak_cache) => ({
  id, label, family, cores, keccak_cache, status: "ok", warm_mgas: 1111, warm_ms: 111.1, cold_mgas: 1111, cold_ms: 111.1,
  cold_source: "warmup_pass", vs_revm_warm: 1.11, vs_evm2_5c_warm: 1.11, parity_ok: true, verified_txs: 1111, total_txs: 1111,
});
writeJson(path.join(RESULTS, "five-core.json"), {
  schema_version: 2,
  host: { cpu: "PLACEHOLDER HOST", pin_1c: "1", pin_5c: "1-5" },
  bundles: [{
    start_block: 11111111, end_block: 11111210, block_count: 100, total_transactions: 1111, total_gas_used: 1111111111,
    configs: [
      config("guillotine-5c-kc", "Guillotine placeholder config with a long descriptive label", "guillotine", 5, true),
      config("guillotine-5c", "Guillotine placeholder", "guillotine", 5, false),
      config("guillotine-1c", "Guillotine placeholder", "guillotine", 1, false),
      config("evm2-llvm-jit-5c-kc", "evm2 placeholder", "evm2", 5, true),
      config("revm-1c", "revm placeholder", "revm", 1, false),
    ],
  }],
});
const block = (id, name, family) => ({
  id, name, short_name: name, family, cores: 1, keccak_cache: "off", tags: ["TCO", "PGO"], cold_ms: 1111, cold_mgas: 1111,
  realistic_warm_ms: 1111, realistic_warm_mgas: 1111, warm_ms: 1111, warm_mgas: 1111, rss_mib: 111,
});
writeJson(path.join(PUBLIC, "site-data.json"), {
  generated_at: measured.environment.timestamp_iso,
  workloads: measured.workloads,
  bare_metal: measured,
  blocks_1000: { configs: [block("guillotine", "Placeholder A", "guillotine"), block("revm-native", "Placeholder B", "revm"), block("geth-default", "Placeholder C", "geth")] },
  changelog: [],
});
for (const w of measured.workloads) {
  const file = w.file || `${w.name}.json`;
  fs.copyFileSync(path.join(REPO, "bench/compare/workloads", file), path.join(PUBLIC, "workloads", `${w.name}.json`));
}

const chapter = (id, body = "") => `<section id="${id}" class="chapter chapter-anchor">${body}</section>`;
fs.writeFileSync(path.join(PUBLIC, "index.html"), `<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>LOCAL FIXTURE - not benchmark results</title><link rel="icon" href="data:,"><link rel="stylesheet" href="/styles.css"></head>
<body><p class="fixture-note"><strong>Local layout fixture.</strong> Stand-in host page. Values made of repeated ones are placeholders.</p>
<nav><a href="#mini-size" class="nav-link">Size</a>
</nav><main>
${["blocks-1000", "reth", "third-party", "live-runner"].map((id) => chapter(id)).join("\n")}
</main><div id="toast" role="status"></div>
<script src="/app.js"></script>
</body></html>`);
fs.writeFileSync(path.join(PUBLIC, "app.js"), `fetch("/site-data.json").then((r) => r.json()).then((data) => { window.__benchState = { data }; });\n`);
fs.copyFileSync(path.join(import.meta.dirname, "host.css"), path.join(PUBLIC, "styles.css"));

const apply = (script, ...rest) =>
  execFileSync(process.execPath, [path.join(REPO, "bench/site", script), "--public-dir", PUBLIC, "--version", "fixture", ...rest], { stdio: "inherit" });
apply("debug-lab/apply-debug-lab.mjs");
apply("diversified/apply-diversified-benchmarks.mjs", "--results-dir", RESULTS);
