#!/usr/bin/env node
// Run from the repository root; see bench/blocks/README.md for runner builds.

import { spawnSync } from "node:child_process";
import { accessSync, constants, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { parseArgs } from "node:util";
import { fileURLToPath } from "node:url";
import { currentHost, evm2Variants, fileSha256, inspectPair, normalizeBlockPair } from "../evm2.mjs";

const root = fileURLToPath(new URL("../../", import.meta.url));
const manifest = JSON.parse(readFileSync(new URL("manifest.json", import.meta.url), "utf8"));
const defaultBundle = resolve(root, ".cache/mainnet-blocks/26498000-26498099.json");

function normalize(spec, row) {
  const stats = {
    engine: spec.id,
    status: "ok",
    cold: row.cold_total_ms ?? row.cold_ms,
    warm: row.warm_median_ms,
    perBlock: row.warm_per_block_ms ?? row.ms_per_block,
    mgas: row.warm_mgas_per_sec ?? row.mgas_per_sec,
    txPerSec: row.warm_tx_per_sec ?? row.txs_per_sec,
    verified: row.verified_txs ?? row.exact_matches,
    total: row.total_txs ?? row.transactions,
    gas: row.total_gas_used ?? row.actual_gas_total,
  };
  if (stats.verified !== manifest.total_transactions || stats.verified !== stats.total || stats.gas !== manifest.total_gas_used) {
    throw new Error(`expected ${manifest.total_transactions} exact receipts and ${manifest.total_gas_used} gas, got ${stats.verified}/${stats.total} and ${stats.gas} gas`);
  }
  if ((spec.variant ? row.engine !== "evm2" : row.engine !== undefined && row.engine !== spec.id) ||
      [stats.cold, stats.warm, stats.perBlock, stats.mgas, stats.txPerSec].some(
        (value) => !Number.isFinite(value) || value <= 0,
      )) {
    throw new Error("invalid runner identity or timings");
  }
  return stats;
}

const number = new Intl.NumberFormat("en-US", { maximumFractionDigits: 0 });
const formatTime = (ms) => ms.toFixed(2);
const formatCount = (value) => number.format(value);

function table(headers, rows) {
  return [
    `| ${headers.join(" | ")} |`,
    `| ${headers.map((_, i) => i === 0 ? "---" : "---:").join(" | ")} |`,
    ...rows.map((cells) => `| ${cells.join(" | ")} |`),
  ].join("\n");
}

function leaderboard() {
  const { values } = parseArgs({
    options: {
      bundle: { type: "string", default: defaultBundle },
      iterations: { type: "string", default: "5" },
      warmup: { type: "string", default: "1" },
      engines: { type: "string" },
      "output-dir": { type: "string", default: join(import.meta.dirname, "results") },
      "evm2-bin-dir": { type: "string", default: join(import.meta.dirname, "bin") },
    },
  });
  for (const name of ["iterations", "warmup"]) {
    const value = values[name];
    if (!/^\d+$/.test(value) || !Number.isSafeInteger(Number(value)) ||
        (name === "iterations" && Number(value) === 0)) {
      throw new Error(`invalid --${name}: ${value}`);
    }
  }

  const bundle = resolve(values.bundle);
  const selected = values.engines?.split(",").map((id) => id.trim());
  const includes = (id) => !selected || selected.includes(id);
  const showPair = evm2Variants.some(({ id }) => includes(id));
  const requirePair = evm2Variants.every(({ id }) => includes(id));
  const evm2Pair = showPair ? inspectPair("blocks", resolve(values["evm2-bin-dir"]), selected) : [];
  const bins = [
    { id: "guillotine", bin: resolve(root, "zig-out/bin/guillotine-bench-blocks") },
    { id: "revm", bin: resolve(root, "bench/blocks/runners/revm/target/release/blocks-revm") },
    ...evm2Pair,
    { id: "ethrex", bin: resolve(root, "bench/blocks/runners/ethrex/target/release/blocks-ethrex") },
    { id: "geth", bin: resolve(root, "bench/blocks/runners/geth/target/blocks-geth") },
    { id: "gevm", bin: resolve(root, "bench/blocks/runners/geth/target/blocks-gevm") },
  ];
  if (selected?.some((id) => !bins.some((spec) => spec.id === id))) throw new Error("unknown engine in --engines");
  const bundleHash = fileSha256(bundle);
  if (showPair && bundleHash !== manifest.bundle_sha256) throw new Error("bundle digest differs from the pinned manifest");

  const measuredAt = new Date().toISOString();
  const dir = mkdtempSync(join(tmpdir(), "guillotine-blocks-"));
  const entries = [];
  try {
    for (const spec of bins) {
      if (!includes(spec.id)) {
        if (spec.variant) entries.push({ engine: spec.id, status: "unavailable", reason: spec.reason });
        continue;
      }
      const out = join(dir, `${spec.id}.json`);
      try {
        if (spec.reason) {
          entries.push({ engine: spec.id, status: "unavailable", reason: spec.reason });
          continue;
        }
        try {
          accessSync(spec.bin, constants.X_OK);
        } catch (error) {
          if (error.code !== "ENOENT") throw error;
          entries.push({ engine: spec.id, status: "unavailable", reason: `binary missing: ${spec.bin}` });
          continue;
        }
        const result = spawnSync(
          spec.bin,
          ["--bundle", bundle, "--iterations", values.iterations, "--warmup", values.warmup, "--json", out],
          { cwd: root, encoding: "utf8", stdio: ["ignore", "pipe", "inherit"] },
        );
        if (result.error) throw result.error;
        if (result.status !== 0) {
          if (result.stdout) process.stderr.write(result.stdout);
          throw new Error(`runner exited with ${result.signal ?? result.status}`);
        }
        entries.push(normalize(spec, JSON.parse(readFileSync(out, "utf8"))));
      } catch (error) {
        console.error(`${spec.id}: ${error.message}`);
        entries.push({ engine: spec.id, status: "failed", reason: error.message });
        process.exitCode = 1;
      }
    }
  } finally {
    rmSync(dir, { recursive: true });
  }

  const pair = showPair ? normalizeBlockPair(entries) : [];
  const rows = entries.filter(({ status }) => status === "ok").sort((a, b) => a.warm - b.warm);
  const headers = ["Engine", "Exact receipts", "Cold (ms)", "Warm median (ms)", "Warm ms/block", "Warm MGas/s", "Warm tx/s"];
  const ranked = rows.map((row) => [
    evm2Variants.find(({ id }) => id === row.engine)?.label ?? row.engine,
    `${formatCount(row.verified)}/${formatCount(row.total)}`,
    formatTime(row.cold), formatTime(row.warm), formatTime(row.perBlock), formatTime(row.mgas), formatCount(row.txPerSec),
  ]);
  const metricHeaders = ["100-block replay", ...evm2Variants.map(({ label }) => label)];
  const cell = (row, format) => row.status === "ok" ? format(row) : row.status === "failed" ? "Failed" : "Unavailable";
  const metrics = pair.length ? [
    ["Cold total (ms)", ...pair.map((row) => cell(row, (r) => formatTime(r.cold)))],
    ["Warm median (ms)", ...pair.map((row) => cell(row, (r) => formatTime(r.warm)))],
    ["Exact receipts", ...pair.map((row) => cell(row, (r) => `${formatCount(r.verified)}/${formatCount(r.total)}`))],
  ] : [];
  const notes = pair.map((row, i) => {
    const build = evm2Pair[i].receipt;
    return `${evm2Variants[i].label} — ${row.reason ?? `${build.toolchain}, ${build.rustc.split("\n")[0]}, Cargo cfg ${build.cargo_cfgs.join(", ")}, SHA-256 ${build.binary_sha256}`}`;
  });
  const host = currentHost();
  const context = `${measuredAt} · ${host.cpu} · ${host.platform} ${host.arch} · ${values.iterations} measured replays, ${values.warmup} warmups · bundle SHA-256 ${bundleHash}`;
  const md = [
    "# Mainnet replay benchmarks", context,
    ...(metrics.length ? [table(metricHeaders, metrics), notes.map((note) => `- ${note}`).join("\n")] : []),
    table(headers, ranked),
  ].join("\n\n") + "\n";
  console.log(md.trimEnd());
  const escape = (value) => value.replace(/[&<>]/g, (char) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;" })[char]);
  const htmlTable = (h, r) => "<table><thead><tr>" + h.map((value) => `<th>${escape(value)}</th>`).join("") +
    "</tr></thead><tbody>" + r.map((line) => `<tr>${line.map((value) => `<td>${escape(value)}</td>`).join("")}</tr>`).join("\n") +
    "</tbody></table>";
  const html = `<!doctype html><html lang="en"><meta charset="utf-8"><title>Mainnet replay benchmarks</title>
<style>body{font:1rem system-ui;margin:2rem}th,td{padding:.5rem;text-align:right;border-bottom:1px solid #aaa}th:first-child,td:first-child{text-align:left}</style>
<h1>Mainnet replay benchmarks</h1><p>${escape(context)}</p>
${metrics.length ? htmlTable(metricHeaders, metrics) : ""}
<ul>${notes.map((note) => `<li>${escape(note)}</li>`).join("")}</ul>
${htmlTable(headers, ranked)}</html>\n`;

  const output = resolve(values["output-dir"]);
  mkdirSync(output, { recursive: true });
  writeFileSync(join(output, "latest.json"), JSON.stringify({
    schema_version: 1, measured_at: measuredAt, finished_at: new Date().toISOString(), host, bundle_sha256: bundleHash,
    iterations: Number(values.iterations), warmup: Number(values.warmup),
    evm2_builds: Object.fromEntries(evm2Pair.map(({ id, receipt, reason }) => [
      id, receipt ?? { status: "unavailable", reason },
    ])),
    evm2_pair_verified: pair.length === evm2Variants.length && pair.every(({ status }) => status === "ok"),
    results: Object.fromEntries([...entries, ...pair].map((row) => [row.engine, row])),
  }, null, 2) + "\n");
  writeFileSync(join(output, "RESULTS.md"), md);
  writeFileSync(join(output, "report.html"), html);
  if (!rows.length || (requirePair && pair.some(({ status }) => status !== "ok"))) process.exitCode = 1;
}

try {
  leaderboard();
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
