#!/usr/bin/env node
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";
import { evm2Variants, fileSha256, median, normalizeBlockPair, validateProvenance } from "./evm2.mjs";

const readJson = (path) => JSON.parse(readFileSync(path, "utf8"));
const bench = import.meta.dirname;
const workloads = readJson(join(bench, "compare/workloads/manifest.json")).workloads;
const manifest = readJson(join(bench, "blocks/manifest.json"));
const modes = ["warm", "cold"];
const ids = evm2Variants.map(({ id }) => id);
const labels = evm2Variants.map(({ label }) => label);
const validDigest = (value) => /^[a-f0-9]{64}$/.test(value);
const validTime = (value) => Number.isFinite(value) && value > 0;

function verifyMedians(pair, round, fields) {
  const indexes = pair.map((row) => row.runs.map((run) => run[round]).sort((a, b) => a - b));
  if (!indexes[0].length || indexes[0].join(",") !== indexes[1].join(",") ||
      new Set(indexes[0]).size !== indexes[0].length ||
      indexes[0].some((index) => !Number.isSafeInteger(index) || index < 0)) {
    throw new Error("unpaired or duplicate accepted rounds");
  }
  for (const row of pair) {
    for (const [summary, sample] of fields) {
      const times = row.runs.map((run) => run[sample]);
      if (!times.every(validTime) || row[summary] !== median(times)) {
        throw new Error(`${row.engine}: invalid aggregate median for ${summary}`);
      }
    }
  }
}

export function validateComparison(data) {
  const { host, builds, micro, blocks } = data;
  if (data.schema_version !== 1 || !Number.isFinite(Date.parse(data.started_at)) ||
      !Number.isFinite(Date.parse(data.finished_at)) || Date.parse(data.started_at) > Date.parse(data.finished_at) ||
      host?.platform !== "linux" || !host.arch || !host.cpu || !host.hostname ||
      !Number.isSafeInteger(host.affinity_cpu) || host.affinity_cpu < 0 ||
      typeof data.settings?.micro !== "string" || typeof data.settings?.blocks !== "string" || !data.evidence?.length ||
      data.evidence.some((entry) => !entry.path || !validDigest(entry.sha256))) {
    throw new Error("missing Linux run, settings or evidence provenance");
  }
  for (const [suite, crate] of [
    ["compare", "compare/runners/rust-evm2"], ["blocks", "blocks/runners/evm2"],
  ]) {
    const expectedLock = fileSha256(join(bench, crate, "Cargo.lock"));
    const hashes = new Set();
    for (const spec of evm2Variants) {
      const build = builds[suite]?.[spec.id];
      if (!build) throw new Error(`${suite}: missing ${spec.label} build`);
      validateProvenance(build, spec, suite);
      const evidence = build.dispatch_evidence ?? "";
      if (spec.variant === "stable" ? !evidence.includes("evm2::interpreter::dispatch::table::packed::dispatch")
        : !evidence.includes("--crate-name evm2") || !evidence.includes("--cfg tco")) {
        throw new Error(`${suite}: missing dispatch evidence for ${spec.label}`);
      }
      if (expectedLock !== build.cargo_lock_sha256 ||
          ["platform", "arch", "cpu"].some((key) => host[key] !== build.host[key]) ||
          hashes.has(build.binary_sha256)) {
        throw new Error(`${suite}: evm2 build has the wrong lockfile, native target or a duplicate binary`);
      }
      hashes.add(build.binary_sha256);
    }
  }
  for (const mode of modes) {
    if (Object.keys(micro[mode] ?? {}).length !== workloads.length) {
      throw new Error(`${mode}: expected all ${workloads.length} workloads`);
    }
    for (const { name, file } of workloads) {
      const row = micro[mode][name];
      if (!row || row.workload_sha256 !== fileSha256(join(bench, "compare/workloads", file))) {
        throw new Error(`${mode}/${name}: missing or mismatched workload fixture`);
      }
      const pair = ids.map((id) => row.results[id]);
      for (const [index, result] of pair.entries()) {
        if (!result || result.engine !== ids[index] || result.status !== "ok" || result.success !== true ||
            !validTime(result.median_ns) || !validDigest(result.output_sha256) ||
            !Number.isSafeInteger(result.output_bytes) || result.output_bytes < 0 ||
            !Number.isSafeInteger(result.gas_used) || result.gas_used <= 0 ||
            result.jit_compiled !== false || result.binary_sha256 !== builds.compare[ids[index]].binary_sha256) {
          throw new Error(`${mode}/${name}: missing or invalid verified timing for ${labels[index]}`);
        }
      }
      verifyMedians(pair, "rep", [["median_ns", "median_ns"]]);
      for (const key of ["gas_used", "output_bytes", "output_sha256"]) {
        if (pair[0][key] !== pair[1][key]) throw new Error(`${mode}/${name}: ${key} parity mismatch`);
      }
    }
  }
  if (blocks.bundle_sha256 !== manifest.bundle_sha256) throw new Error("missing or invalid block fixture digest");
  const pair = normalizeBlockPair(Object.entries(blocks.results).map(([id, row]) => {
    if (id !== row.engine) throw new Error(`block result misattributed: ${id}`);
    return row;
  }));
  for (const row of pair) {
    if (row.status !== "ok" || !validTime(row.warm) || !validTime(row.cold) ||
        row.verified !== manifest.total_transactions || row.gas !== manifest.total_gas_used ||
        row.binary_sha256 !== builds.blocks[row.engine].binary_sha256) {
      throw new Error(`blocks: missing or invalid verified timing for ${row.engine}`);
    }
  }
  verifyMedians(pair, "round", [["cold", "cold_ms"], ["warm", "warm_median_ms"]]);
  return pair;
}

const escapeHtml = (value) => String(value).replace(/[&<>]/g, (char) =>
  ({ "&": "&amp;", "<": "&lt;", ">": "&gt;" })[char]);
const escapeMarkdown = (value) => String(value).replaceAll("|", "\\|").replace(/[<>{}]/g, (char) =>
  ({"<": "&lt;", ">": "&gt;", "{": "&#123;", "}": "&#125;"})[char]);
const ms = (value) => value.toFixed(2);
const ns = (value) => value < 1_000 ? `${value.toFixed(0)} ns`
  : value < 1_000_000 ? `${(value / 1_000).toFixed(2)} µs` : `${ms(value / 1_000_000)} ms`;

function markdownTable(headers, rows) {
  return [
    `| ${headers.map(escapeMarkdown).join(" | ")} |`,
    `| ${headers.map((_, i) => i ? "---:" : "---").join(" | ")} |`,
    ...rows.map((row) => `| ${row.map(escapeMarkdown).join(" | ")} |`),
  ].join("\n");
}

function htmlTable(headers, rows) {
  const cells = (tag, row) => row.map((cell) => `<${tag}>${escapeHtml(cell)}</${tag}>`).join("");
  return `<table><thead><tr>${cells("th", headers)}</tr></thead><tbody>\n` +
    rows.map((row) => `<tr>${cells("td", row)}</tr>`).join("\n") + "\n</tbody></table>";
}

function render(data, table) {
  const blockPair = validateComparison(data);
  const { builds, host, settings, evidence } = data;
  const sections = [{
    heading: "100-block mainnet replay",
    table: table(["Metric", ...labels], [
      ["Cold total (ms)", ...blockPair.map(({ cold }) => ms(cold))],
      ["Warm median (ms)", ...blockPair.map(({ warm }) => ms(warm))],
      ["Warm ms/block", ...blockPair.map(({ warm }) => ms(warm / manifest.block_count))],
      ["Warm MGas/s", ...blockPair.map(({ warm, gas }) => ms(gas / warm / 1000))],
      ["Warm tx/s", ...blockPair.map(({ warm, total }) => (total * 1000 / warm).toFixed(0))],
      ["Exact receipts", ...blockPair.map(({ verified, total }) => `${verified}/${total}`)],
    ]),
  }];
  for (const mode of modes) {
    sections.push({
      heading: mode === "warm" ? "Warm per-transaction median" : "Cold per-transaction median",
      table: table(["Workload", ...labels], workloads.map(({ name }) => [
        name, ...ids.map((id) => ns(data.micro[mode][name].results[id].median_ns)),
      ])),
    });
  }
  sections.push({
    heading: "Build provenance",
    table: table(["Suite", "Interpreter", "Toolchain", "Compiler", "Dispatch cfg", "Binary SHA-256"],
      Object.entries(builds).flatMap(([suite, records]) => evm2Variants.map(({ id, label }) => {
        const info = records[id];
        return [suite, label, info.toolchain, info.rustc.split("\n")[0], info.cargo_cfgs.join(", "), info.binary_sha256];
      }))),
  });
  return {
    sections,
    context: [
      `Measured ${data.started_at} to ${data.finished_at} on Linux ${host.arch}, ${host.cpu}, pinned to logical CPU ${host.affinity_cpu}.`,
      `evm2 revision ${evm2Variants[0].rev}. Native release flags were ${builds.compare.evm2.profile}, ${builds.compare.evm2.rustflags}.`,
      `${workloads.length} workloads passed status, exact gas and return-byte parity in both modes. Both 100-block replay builds checked per-transaction status and gas against the pinned bundle.`,
      settings.micro,
      settings.blocks,
      `The replay columns aggregate ${blockPair[0].runs.length} paired rounds. Each latency column is the median of that build's own accepted runs.`,
      "Stable packed dispatch is confirmed by linked interpreter symbols. Nightly tail-call dispatch is confirmed by the verbose Cargo compiler command for each runner. The JSON includes the evidence excerpts.",
      ...evidence.map(({ path, sha256 }) => `Evidence ${path} (SHA-256 ${sha256}).`),
    ],
  };
}

export function publish(data) {
  const root = join(bench, "../docs");
  const report = render(data, markdownTable);
  const context = report.context.map(escapeMarkdown).join("\n\n");
  const tables = report.sections.map(({ heading, table }) => `## ${heading}\n\n${table}`).join("\n\n");
  const md = `# evm2 stable and nightly on Linux\n\n${context}\n\n${tables}\n`;
  const page = `---
title: evm2 stable and nightly on Linux
description: Paired compiler and dispatch benchmarks on 25 EVM workloads and 100 mainnet blocks.
---

${md}
<a href="/benchmarks/evm2-linux.json">Machine-readable report</a> · <a href="/benchmarks/evm2-linux.html">Standalone HTML</a> · <a href="/benchmarks/evm2-linux.md">Markdown</a>
`;
  const html = render(data, htmlTable);
  return {
    [join(root, "src/pages/guides/evm2-stable-nightly.mdx")]: page,
    [join(root, "public/benchmarks/evm2-linux.md")]: md,
    [join(root, "public/benchmarks/evm2-linux.html")]: `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>evm2 stable and nightly on Linux</title>
<style>body{font:1rem system-ui;margin:2rem auto;padding:0 1rem;max-width:66rem}table{border-collapse:collapse}th,td{padding:.5rem .75rem;text-align:right;border-bottom:1px solid #aaa}th:first-child,td:first-child{text-align:left}main{overflow:auto}</style></head>
<body><main><h1>evm2 stable and nightly on Linux</h1>
<p><a href="evm2-linux.json">Machine-readable report</a> · <a href="evm2-linux.md">Markdown</a></p>
${html.context.map((line) => `<p>${escapeHtml(line)}</p>`).join("\n")}
${html.sections.map(({ heading, table }) => `<h2>${escapeHtml(heading)}</h2>\n${table}`).join("\n")}
</main></body></html>\n`,
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [flag] = process.argv.slice(2);
  if (!["--write", "--check"].includes(flag)) throw new Error("Usage: node bench/evm2-publish.mjs --write|--check");
  const input = join(bench, "../docs/public/benchmarks/evm2-linux.json");
  for (const [path, contents] of Object.entries(publish(readJson(input)))) {
    if (flag === "--write") {
      mkdirSync(dirname(path), { recursive: true });
      writeFileSync(path, contents);
    } else if (readFileSync(path, "utf8") !== contents) {
      throw new Error(`stale benchmark report: ${path}. Run node bench/evm2-publish.mjs --write`);
    }
  }
}
