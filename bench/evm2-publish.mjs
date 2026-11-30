#!/usr/bin/env node
// Publish the evm2 Linux report from the gzip receipts in docs/public/benchmarks/evm2-evidence/.
//   --pack <dir>  gzip a receipt directory's four plain files into the evidence directory (never overwrites)
//   --write       regenerate evm2-linux.{json,md,html} and the guide from the evidence
//   --check       verify the evidence digests and that every generated file is current
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { gzipSync } from "node:zlib";
import {
  assertPortable, evidenceDir, evidenceFiles, evm2Variants, fileSha256, median, normalizeBlockPair, publicRoot,
  readEvidence, validateProvenance,
} from "./evm2.mjs";
import { importReceipts } from "./evm2-import-receipts.mjs";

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

// Every cited file must exist in the evidence directory under `root` and match both digests.
function validateEvidence(evidence, root) {
  if (!Array.isArray(evidence)) throw new Error("missing evidence list");
  const paths = evidence.map((entry) => entry?.path);
  const missing = evidenceFiles.filter((name) => !paths.includes(`${evidenceDir}/${name}`));
  if (missing.length || new Set(paths).size !== paths.length) {
    throw new Error(`evidence must list each of ${evidenceFiles.join(", ")} once under ${evidenceDir}/`);
  }
  for (const entry of evidence) {
    if (!validDigest(entry.sha256) || !validDigest(entry.uncompressed_sha256)) {
      throw new Error(`evidence ${entry.path} has no valid SHA-256 digests`);
    }
    const file = readEvidence(root, entry.path);
    if (file.sha256 !== entry.sha256 || file.uncompressed_sha256 !== entry.uncompressed_sha256) {
      throw new Error(`evidence digest mismatch: ${entry.path}`);
    }
  }
}

export function validateComparison(data, root = publicRoot) {
  const { host, builds, micro, blocks } = data;
  validateEvidence(data.evidence, root);
  if (data.schema_version !== 1 || !Number.isFinite(Date.parse(data.started_at)) ||
      !Number.isFinite(Date.parse(data.finished_at)) || Date.parse(data.started_at) > Date.parse(data.finished_at) ||
      host?.platform !== "linux" || !host.arch || !host.cpu || !host.hostname ||
      !Number.isSafeInteger(host.affinity_cpu) || host.affinity_cpu < 0 ||
      typeof data.settings?.micro !== "string" || typeof data.settings?.blocks !== "string") {
    throw new Error("missing Linux run or settings provenance");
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

// A `{ raw }` cell is preformatted markup (an evidence link); every other cell is escaped text.
const cellWith = (escape) => (cell) => typeof cell === "object" ? cell.raw : escape(cell);

function markdownTable(headers, rows) {
  const cell = cellWith(escapeMarkdown);
  return [
    `| ${headers.map(escapeMarkdown).join(" | ")} |`,
    `| ${headers.map((_, i) => i ? "---:" : "---").join(" | ")} |`,
    ...rows.map((row) => `| ${row.map(cell).join(" | ")} |`),
  ].join("\n");
}

function htmlTable(headers, rows) {
  const cell = cellWith(escapeHtml);
  const cells = (tag, row) => row.map((value) => `<${tag}>${cell(value)}</${tag}>`).join("");
  return `<table><thead><tr>${cells("th", headers)}</tr></thead><tbody>\n` +
    rows.map((row) => `<tr>${cells("td", row)}</tr>`).join("\n") + "\n</tbody></table>";
}

// Evidence names are restricted to [A-Za-z0-9._-] by readEvidence, so links need no escaping.
// The Markdown and HTML reports sit in benchmarks/ beside the evidence directory; the guide does not.
const siblingEvidence = evidenceDir.slice("benchmarks/".length);
const links = {
  md: (name) => ({ raw: `[${name}](${siblingEvidence}/${name})` }),
  // Vocs routes Markdown links client-side; a plain anchor downloads the file.
  mdx: (name) => ({ raw: `<a href="/${evidenceDir}/${name}">${name}</a>` }),
  html: (name) => ({ raw: `<a href="${siblingEvidence}/${name}">${name}</a>` }),
};

function render(data, blockPair, table, link) {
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
  sections.push({
    heading: "Raw evidence",
    table: table(["File", "SHA-256 (gzip file)", "SHA-256 (decompressed)"],
      evidence.map(({ path, sha256, uncompressed_sha256 }) =>
        [link(path.slice(evidenceDir.length + 1)), sha256, uncompressed_sha256])),
  });
  return {
    sections,
    context: [
      `Measured ${data.started_at} to ${data.finished_at} on Linux ${host.arch}, ${host.cpu}, pinned to logical CPU ${host.affinity_cpu}.`,
      `evm2 revision ${evm2Variants[0].rev}. Native release flags were ${builds.compare.evm2.profile}, ${builds.compare.evm2.rustflags}.`,
      Object.values(builds).every((records) => ids.every((id) => records[id].cargo_profile))
        ? "Cargo's resolved profile reported opt-level 3 without debug assertions or overflow checks for every build."
        : "The build receipts record the requested profile. They predate the check of Cargo's resolved profile.",
      `${workloads.length} workloads passed status, exact gas and return-byte parity in both modes. Both 100-block replay builds checked per-transaction status and gas against the pinned bundle.`,
      settings.micro,
      settings.blocks,
      `The replay columns aggregate ${blockPair[0].runs.length} paired rounds. Each latency column is the median of that build's own accepted runs.`,
      "Stable packed dispatch is confirmed by linked interpreter symbols. Nightly tail-call dispatch is confirmed by the verbose Cargo compiler command for each runner. The JSON includes the evidence excerpts.",
      `Every number comes from the ${evidence.length} gzip receipt files in the raw evidence table. ` +
        "The first digest covers the downloaded file and the second covers its decompressed contents.",
    ],
  };
}

// `root` is the site root (docs/public); the guide is written to ../src/pages beside it.
export function publish(data, root = publicRoot) {
  const blockPair = validateComparison(data, root);
  const markdown = (link) => {
    const report = render(data, blockPair, markdownTable, link);
    const context = report.context.map(escapeMarkdown).join("\n\n");
    const tables = report.sections.map(({ heading, table }) => `## ${heading}\n\n${table}`).join("\n\n");
    return `# evm2 stable and nightly on Linux\n\n${context}\n\n${tables}\n`;
  };
  const page = `---
title: evm2 stable and nightly on Linux
description: Paired compiler and dispatch benchmarks on 25 EVM workloads and 100 mainnet blocks.
---

${markdown(links.mdx)}
<a href="/benchmarks/evm2-linux.json">Machine-readable report</a> · <a href="/benchmarks/evm2-linux.html">Standalone HTML</a> · <a href="/benchmarks/evm2-linux.md">Markdown</a>
`;
  const html = render(data, blockPair, htmlTable, links.html);
  const outputs = {
    [join(root, "benchmarks/evm2-linux.json")]: JSON.stringify(data, null, 2) + "\n",
    [join(root, "../src/pages/guides/evm2-stable-nightly.mdx")]: page,
    [join(root, "benchmarks/evm2-linux.md")]: markdown(links.md),
    [join(root, "benchmarks/evm2-linux.html")]: `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>evm2 stable and nightly on Linux</title>
<style>body{font:1rem system-ui;margin:2rem auto;padding:0 1rem;max-width:66rem}table{border-collapse:collapse}th,td{padding:.5rem .75rem;text-align:right;border-bottom:1px solid #aaa}th:first-child,td:first-child{text-align:left}main{overflow:auto}</style></head>
<body><main><h1>evm2 stable and nightly on Linux</h1>
<p><a href="evm2-linux.json">Machine-readable report</a> · <a href="evm2-linux.md">Markdown</a></p>
${html.context.map((line) => `<p>${escapeHtml(line)}</p>`).join("\n")}
${html.sections.map(({ heading, table }) => `<h2>${escapeHtml(heading)}</h2>\n${table}`).join("\n")}
</main></body></html>\n`,
  };
  for (const [path, contents] of Object.entries(outputs)) assertPortable(contents, `generated ${path}`);
  return outputs;
}

// Gzip a receipt directory's env.json, compare.jsonl, blocks.jsonl and
// provenance.json into the evidence directory. Existing evidence is never replaced.
export function pack(dir, root = publicRoot) {
  const target = join(root, evidenceDir);
  const files = evidenceFiles.map((name) => {
    const bytes = readFileSync(join(dir, name.slice(0, -".gz".length)));
    assertPortable(bytes.toString("utf8"), `receipt ${name.slice(0, -".gz".length)}`);
    return [join(target, name), gzipSync(bytes, { level: 9 })];
  });
  if (files.some(([path]) => existsSync(path))) {
    throw new Error(`${evidenceDir} already holds receipts. Remove them deliberately before packing a new run`);
  }
  mkdirSync(target, { recursive: true });
  for (const [path, bytes] of files) writeFileSync(path, bytes, { flag: "wx" });
  return evidenceFiles.map((name) => readEvidence(root, `${evidenceDir}/${name}`));
}

const usage = "Usage: node bench/evm2-publish.mjs --pack <receipt-dir> | --write | --check";
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [flag, dir, extra] = process.argv.slice(2);
  if (flag === "--pack" && dir && !extra) {
    for (const { path, sha256: digest } of pack(resolve(dir))) console.log(`${path} ${digest}`);
  } else if ((flag === "--write" || flag === "--check") && !dir) {
    if (flag === "--check") {
      // Compare the committed digests with the files first, so tampering is reported as such.
      try {
        validateComparison(readJson(join(publicRoot, "benchmarks/evm2-linux.json")));
      } catch (error) {
        throw new Error(`committed evm2 report does not match ${evidenceDir}/: ${error.message}`);
      }
    }
    for (const [path, contents] of Object.entries(publish(importReceipts()))) {
      if (flag === "--write") {
        mkdirSync(dirname(path), { recursive: true });
        writeFileSync(path, contents);
      } else if (!existsSync(path) || readFileSync(path, "utf8") !== contents) {
        throw new Error(`stale benchmark report: ${path}. Run node bench/evm2-publish.mjs --write`);
      }
    }
  } else {
    throw new Error(usage);
  }
}
