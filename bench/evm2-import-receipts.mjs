// Import an interleaved evm2 Linux run from the public gzip receipts in
// docs/public/benchmarks/evm2-evidence/. `node bench/evm2-publish.mjs --write` runs it.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { evidenceDir, evidenceFiles, evm2Variants, fileSha256, median, publicRoot, readEvidence } from "./evm2.mjs";
import { validateComparison } from "./evm2-publish.mjs";

const keys = ["stable-packed", "nightly-tco"];
const [stable, nightly] = evm2Variants;
const bench = import.meta.dirname;
const manifestPath = join(bench, "compare/workloads/manifest.json");
const readJson = (file) => JSON.parse(readFileSync(file, "utf8"));
const hashOutput = (hex) => createHash("sha256").update(hex).digest("hex");

function parse(file, lines) {
  try {
    const text = file.text.trim();
    return lines ? text.split(/\r?\n/).map((line) => JSON.parse(line)) : JSON.parse(text);
  } catch (error) {
    throw new Error(`${file.path}: invalid ${lines ? "JSON Lines" : "JSON"}: ${error.message}`);
  }
}

export function pairedRounds(rows, roundKey, count, cpu, label) {
  const rounds = new Map();
  for (const row of rows) {
    if (!keys.includes(row.build)) continue;
    const index = row[roundKey];
    if (!Number.isSafeInteger(index) || index < 0 || index >= count) throw new Error(`${label}: invalid round ${index}`);
    if (!rounds.has(index)) rounds.set(index, new Map());
    const runs = rounds.get(index);
    if (runs.has(row.build)) throw new Error(`${label}: duplicate ${row.build} in round ${index}`);
    if (row.rc !== 0) throw new Error(`${label}: ${row.build} failed in round ${index}`);
    runs.set(row.build, row);
  }
  const included = [];
  const excluded = [];
  for (let index = 0; index < count; index++) {
    const pair = keys.map((key) => rounds.get(index)?.get(key));
    if (pair.some((row) => !row)) throw new Error(`${label}: missing variant in round ${index}`);
    if (pair.every((row) => row.affinity_ok === true && row.affinity.length === 1 && row.affinity[0] === String(cpu))) {
      included.push(pair);
    } else {
      excluded.push(index);
    }
  }
  if (included.length === 0) throw new Error(`${label}: no paired rounds with verified CPU affinity`);
  return { included, excluded };
}

// `root` is the directory served as the site root (docs/public). Tests pass a
// temporary root holding their own benchmarks/evm2-evidence/ files.
export function importReceipts(root = publicRoot) {
  const [envFile, microFile, blockFile, provenanceFile] = evidenceFiles.map((name) => readEvidence(root, `${evidenceDir}/${name}`));
  const env = parse(envFile);
  const { finished_at, host, builds, settings, workload_sha256, counts, evidence = [] } = parse(provenanceFile);
  if (!Array.isArray(evidence)) throw new Error(`${provenanceFile.path}: evidence must be an array`);
  // Extra files named by provenance.json must also be published in the evidence directory.
  const extra = evidence.map((entry) => {
    const file = readEvidence(root, entry?.path);
    if (file.sha256 !== entry.sha256) throw new Error(`evidence digest mismatch: ${file.path}`);
    return file;
  });
  if (env.manifest_sha256 !== fileSha256(manifestPath) || env.host !== host.hostname ||
      env.cpu !== String(host.affinity_cpu) ||
      ![counts.micro, counts.blocks].every((n) => Number.isSafeInteger(n) && n > 0)) {
    throw new Error("receipt manifest, run counts or host does not match the supplied provenance");
  }
  for (const [suite, binaries] of [["compare", env.compare_binaries], ["blocks", env.binaries]]) {
    for (const [index, { id }] of evm2Variants.entries()) {
      if (binaries[keys[index]]?.sha256 !== builds[suite][id]?.binary_sha256) {
        throw new Error(`${suite}: measured ${id} binary does not match its compiler receipt`);
      }
    }
  }
  const micro = { cold: {}, warm: {} };
  const recorded = parse(microFile, true).filter((row) => keys.includes(row.build));
  const workloads = readJson(manifestPath).workloads;
  if (recorded.length !== workloads.length * 2 * keys.length * counts.micro) {
    throw new Error("unexpected number of micro benchmark receipts");
  }
  for (const { name, file, hardfork } of workloads) {
    let canonical;
    for (const mode of ["warm", "cold"]) {
      const label = `${mode}/${name}`;
      const rows = recorded.filter((row) => row.workload === name && row.mode === mode);
      // Check consensus for every execution before filtering rounds by measurement conditions.
      for (const row of rows) {
        if (row.status !== "ok" || row.success !== true || !Number.isSafeInteger(row.gas_used) || row.gas_used <= 0 ||
            !/^0x(?:[0-9a-fA-F]{2})*$/.test(row.output_hex) ||
            row.runner?.engine !== "evm2" || row.runner.workload !== name || row.runner.mode !== mode ||
            row.runner.hardfork !== hardfork || row.runner.jit_compiled !== false ||
            !Number.isFinite(row.median_ns) || row.median_ns <= 0 || !Number.isSafeInteger(row.sample_count) || row.sample_count <= 0) {
          throw new Error(`${label}: failed or incomplete ${row.build} receipt`);
        }
        canonical ??= { gas: row.gas_used, output: row.output_hex };
        if (row.gas_used !== canonical.gas || row.output_hex !== canonical.output) {
          throw new Error(`${label}: ${row.build} gas or byte-for-byte output mismatch`);
        }
      }
      const { included, excluded } = pairedRounds(rows, "rep", counts.micro, host.affinity_cpu, label);
      micro[mode][name] = {
        workload_sha256: workload_sha256[file],
        excluded_affinity_rounds: excluded,
        results: Object.fromEntries(evm2Variants.map(({ id }, index) => {
          const samples = included.map((pair) => pair[index]);
          return [id, {
            engine: id, status: "ok", success: true, jit_compiled: false,
            gas_used: canonical.gas, output_sha256: hashOutput(canonical.output),
            output_bytes: (canonical.output.length - 2) / 2,
            binary_sha256: builds.compare[id].binary_sha256,
            median_ns: median(samples.map(({ median_ns }) => median_ns)),
            runs: samples.map(({ rep, median_ns, iqr_ns, min_ns, max_ns, sample_count }) =>
              ({ rep, median_ns, iqr_ns, min_ns, max_ns, sample_count })),
          }];
        })),
      };
    }
  }
  const blockManifest = readJson(join(bench, "blocks/manifest.json"));
  const blockRows = parse(blockFile, true).filter((row) => keys.includes(row.build));
  for (const row of blockRows) {
    if (row.raw?.engine !== "evm2" || row.raw.verified_txs !== blockManifest.total_transactions ||
        row.raw.total_txs !== row.raw.verified_txs || row.txs !== row.raw.verified_txs ||
        row.raw.total_gas_used !== blockManifest.total_gas_used || row.gas !== row.raw.total_gas_used ||
        row.cold_ms !== row.raw.cold_total_ms || row.warm_median_ms !== row.raw.warm_median_ms ||
        [row.cold_ms, row.warm_median_ms].some((time) => !Number.isFinite(time) || time <= 0)) {
      throw new Error(`blocks: invalid receipt parity or timing in ${row.build} round ${row.round}`);
    }
  }
  const rounds = pairedRounds(blockRows, "round", counts.blocks, host.affinity_cpu, "blocks");
  const blocks = {
    bundle_sha256: env.bundle_sha256,
    excluded_affinity_rounds: rounds.excluded,
    results: Object.fromEntries([stable, nightly].map(({ id }, index) => {
      const samples = rounds.included.map((pair) => pair[index]);
      const { total_transactions: total, total_gas_used: gas } = blockManifest;
      return [id, {
        engine: id, status: "ok", gas, total, verified: total,
        binary_sha256: builds.blocks[id].binary_sha256,
        cold: median(samples.map(({ cold_ms }) => cold_ms)),
        warm: median(samples.map(({ warm_median_ms }) => warm_median_ms)),
        runs: samples.map(({ round, cold_ms, warm_median_ms }) => ({ round, cold_ms, warm_median_ms })),
      }];
    })),
  };
  const data = {
    schema_version: 1, started_at: env.started, finished_at, host, settings, builds, micro, blocks,
    evidence: [envFile, microFile, blockFile, provenanceFile, ...extra].map(({ path, sha256, uncompressed_sha256 }) =>
      ({ path, sha256, uncompressed_sha256 })),
  };
  validateComparison(data, root);
  return data;
}
