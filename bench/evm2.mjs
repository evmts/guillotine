import { createHash } from "node:crypto";
import { accessSync, closeSync, constants, lstatSync, openSync, readFileSync, readSync, realpathSync } from "node:fs";
import { cpus, hostname } from "node:os";
import { join } from "node:path";
import { gunzipSync } from "node:zlib";

const rev = "1f79389deb300aa8b3257ade03c7e773ee865fc3";
const shortRev = rev.slice(0, 12);
export const evm2Variants = [
  { id: "evm2", label: "evm2 stable", variant: "stable", toolchain: "1.100.1", selection: "auto", cfg: "dispatch_match", rev },
  { id: "evm2-nightly", label: "evm2 nightly", variant: "nightly", toolchain: "nightly-2026-12-03", selection: "tco", cfg: "tco", rev },
];
export const evm2Rustflags = "-C target-cpu=native";
export const evm2Profile = "opt-level=3, lto=fat, codegen-units=1, panic=abort";
const acceptedProfiles = new Set([evm2Profile, "opt-level=3, lto=thin, codegen-units=1, panic=abort"]);
export const currentHost = () => ({
  hostname: hostname(),
  cpu: cpus()[0]?.model ?? "unknown",
  platform: process.platform,
  arch: process.arch,
});

// Raw receipts are published as gzip files under docs/public/<evidenceDir>/ and
// served at /<evidenceDir>/<name>. Report digests cover the compressed bytes.
export const publicRoot = join(import.meta.dirname, "../docs/public");
export const evidenceDir = "benchmarks/evm2-evidence";
export const evidenceFiles = ["env.json.gz", "compare.jsonl.gz", "blocks.jsonl.gz", "provenance.json.gz"];
const evidenceName = /^[A-Za-z0-9][A-Za-z0-9._-]*\.gz$/;
const maxEvidenceBytes = 256 * 1024 * 1024;
// Absolute home, temp and cgroup paths identify the benchmark host and must not be published.
export const hostSpecificPath = /\/(?:home|Users|root|private|proc)\/|\/var\/folders\/|\/sys\/fs\/cgroup|[A-Za-z]:\\\\Users\\\\|\.slice\//;
export const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");

export function assertPortable(text, label) {
  if (hostSpecificPath.test(text)) throw new Error(`${label} contains a host-specific absolute path or cgroup`);
}

// Read one evidence file. `path` is relative to `root` and must name a regular
// .gz file directly inside evidenceDir; links, subdirectories and traversal are refused.
export function readEvidence(root, path) {
  const prefix = `${evidenceDir}/`;
  const name = typeof path === "string" && path.startsWith(prefix) ? path.slice(prefix.length) : "";
  if (!evidenceName.test(name)) throw new Error(`evidence must be a .gz file directly in ${prefix}: ${String(path)}`);
  let dir = root;
  for (const part of evidenceDir.split("/")) {
    dir = join(dir, part);
    let stat;
    try {
      stat = lstatSync(dir);
    } catch (error) {
      if (error.code === "ENOENT") throw new Error(`missing evidence directory ${evidenceDir}`);
      throw error;
    }
    if (!stat.isDirectory()) throw new Error(`${evidenceDir} must be a real directory, not a link`);
  }
  const file = join(dir, name);
  let stat;
  try {
    stat = lstatSync(file);
  } catch (error) {
    if (error.code === "ENOENT") throw new Error(`missing evidence file ${path}`);
    throw error;
  }
  if (!stat.isFile()) throw new Error(`evidence ${path} must be a regular file, not a link or directory`);
  if (stat.size > maxEvidenceBytes) throw new Error(`evidence ${path} is larger than ${maxEvidenceBytes} bytes`);
  const bytes = readFileSync(file);
  if (bytes.length < 18 || bytes[0] !== 0x1f || bytes[1] !== 0x8b) throw new Error(`evidence ${path} is not gzip data`);
  let raw;
  let text;
  try {
    raw = gunzipSync(bytes, { maxOutputLength: maxEvidenceBytes });
    text = new TextDecoder("utf-8", { fatal: true }).decode(raw);
  } catch (error) {
    throw new Error(`evidence ${path} is not valid gzip UTF-8 text: ${error.message}`);
  }
  assertPortable(text, `evidence ${path}`);
  return { path, sha256: sha256(bytes), uncompressed_sha256: sha256(raw), text };
}

export function fileSha256(path) {
  const digest = createHash("sha256");
  const fd = openSync(path, "r");
  try {
    const buffer = Buffer.allocUnsafe(1024 * 1024);
    for (let size; (size = readSync(fd, buffer)) !== 0;) digest.update(buffer.subarray(0, size));
  } finally {
    closeSync(fd);
  }
  return digest.digest("hex");
}

export function pairBinaries(suite, dir) {
  const prefix = suite === "compare" ? "compare" : "blocks";
  return evm2Variants.map((spec) => ({ ...spec, bin: join(dir, `${prefix}-evm2-${spec.variant}`) }));
}

export function assertDistinctBinaries(specs) {
  const paths = new Set();
  const hashes = new Set();
  for (const { bin } of specs) {
    let path;
    try {
      path = realpathSync(bin);
    } catch (error) {
      if (error.code === "ENOENT") continue;
      throw error;
    }
    const hash = fileSha256(path);
    if (paths.has(path) || hashes.has(hash)) throw new Error("evm2 variants refer to the same binary");
    paths.add(path);
    hashes.add(hash);
  }
}

const dispatchCfgs = (cfgs) => cfgs.filter((cfg) => ["tco", "dispatch_match", "dispatch_packed", "dispatch_unpacked", "cranelift"].includes(cfg));

export function verifyCargoDispatch(metadata, messages, spec) {
  const evm2 = metadata.packages.filter((pkg) => pkg.name === "evm2");
  if (evm2.length !== 1 || evm2[0].source !== `git+https://github.com/alloy-rs/evm2?rev=${shortRev}#${spec.rev}`) {
    throw new Error(`${spec.label}: Cargo did not resolve the pinned evm2 revision`);
  }
  const builds = messages.filter((msg) => msg.reason === "build-script-executed" && msg.package_id === evm2[0].id);
  if (builds.length !== 1 || dispatchCfgs(builds[0].cfgs).join(",") !== spec.cfg) {
    throw new Error(`${spec.label}: expected Cargo dispatch cfg ${spec.cfg}, got ${builds.map((msg) => msg.cfgs.join(",")).join("; ") || "no compiler evidence"}`);
  }
  return builds[0].cfgs;
}

// Cargo reports the resolved profile on every compiler-artifact message, after
// config files, [profile.release.package.*] overrides and --config are merged.
export const evm2CargoProfile = { opt_level: "3", debug_assertions: false, overflow_checks: false };
const profileMatches = (profile) => Object.entries(evm2CargoProfile).every(([key, value]) => profile?.[key] === value);

export function verifyReleaseProfile(metadata, messages, runnerName, spec) {
  const id = metadata.packages.find((pkg) => pkg.name === "evm2")?.id;
  const artifacts = [
    ["evm2", messages.filter((msg) => msg.reason === "compiler-artifact" && msg.package_id === id &&
      !msg.target?.kind?.includes("custom-build"))],
    [runnerName, messages.filter((msg) => msg.reason === "compiler-artifact" && msg.target?.name === runnerName && msg.executable)],
  ];
  for (const [name, found] of artifacts) {
    if (found.length !== 1 || !profileMatches(found[0].profile)) {
      const seen = found.map(({ profile }) => JSON.stringify(profile ?? null)).join("; ") || "no compiler artifact";
      throw new Error(`${spec.label}: ${name} must build with opt-level 3 and no debug assertions or overflow checks, got ${seen}`);
    }
  }
  return { ...evm2CargoProfile };
}

// Only an explicit --engines list naming both variants makes the pair mandatory.
// A default run reports a missing variant as unavailable, like any other engine.
export const pairRequired = (engines) => Array.isArray(engines) && evm2Variants.every(({ id }) => engines.includes(id));

export function verifyRustc(rustc, spec) {
  const release = rustc.match(/^release: (.+)$/m)?.[1];
  const commit = rustc.match(/^commit-hash: ([a-f0-9]{40})$/m)?.[1];
  const date = rustc.match(/^commit-date: (\d{4}-\d{2}-\d{2})$/m)?.[1];
  const matches = spec.variant === "stable"
    ? release === spec.toolchain && commit === "20ddd01716a87c0fcf06ae4752d85a4abc15bcdf" && date === "2026-11-25"
    : release === "1.102.0-nightly" && commit === "064405c5f7fbc7d41aa30b45da1e45a85777bd58" && date === "2026-12-02";
  if (!commit || !date || !matches) {
    throw new Error(`${spec.label}: invalid compiler receipt for ${spec.toolchain}`);
  }
}

export function validateProvenance(receipt, spec, suite) {
  if (receipt.suite !== suite || receipt.variant !== spec.variant || receipt.toolchain !== spec.toolchain ||
      receipt.evm2_rev !== spec.rev || receipt.rustflags !== evm2Rustflags || !acceptedProfiles.has(receipt.profile) ||
      receipt.dispatch_selection !== spec.selection || !Array.isArray(receipt.cargo_cfgs) ||
      dispatchCfgs(receipt.cargo_cfgs).join(",") !== spec.cfg ||
      !/^[a-f0-9]{64}$/.test(receipt.binary_sha256) || !/^[a-f0-9]{64}$/.test(receipt.cargo_lock_sha256) ||
      !receipt.host || !receipt.host.cpu || !receipt.host.arch || !receipt.host.platform ||
      !receipt.host.hostname || !receipt.built_at || !Number.isFinite(Date.parse(receipt.built_at)) ||
      // Receipts written before build-evm2.mjs checked Cargo's profile have no cargo_profile.
      (receipt.cargo_profile !== undefined && !profileMatches(receipt.cargo_profile))) {
    throw new Error(`${spec.label}: invalid build provenance`);
  }
  verifyRustc(receipt.rustc, spec);
}

export function inspectPair(suite, dir, selected = evm2Variants.map(({ id }) => id)) {
  const specs = pairBinaries(suite, dir);
  assertDistinctBinaries(specs.filter(({ id }) => selected.includes(id)));
  const host = currentHost();
  const crate = suite === "compare" ? "compare/runners/rust-evm2" : "blocks/runners/evm2";
  const lock = fileSha256(join(import.meta.dirname, crate, "Cargo.lock"));
  return specs.map((spec) => {
    if (!selected.includes(spec.id)) return { ...spec, reason: "engine not selected" };
    let receipt;
    try {
      accessSync(spec.bin, constants.X_OK);
      receipt = JSON.parse(readFileSync(`${spec.bin}.json`, "utf8"));
    } catch (error) {
      if (error.code !== "ENOENT") throw error;
      return { ...spec, reason: `missing binary or build receipt: ${spec.bin}. Run node bench/build-evm2.mjs ${suite}` };
    }
    validateProvenance(receipt, spec, suite);
    if (receipt.cargo_lock_sha256 !== lock) throw new Error(`${spec.label}: Cargo.lock digest mismatch`);
    if (receipt.binary_sha256 !== fileSha256(spec.bin)) throw new Error(`${spec.label}: binary digest mismatch`);
    if (["cpu", "arch", "platform"].some((key) => host[key] !== receipt.host[key])) {
      throw new Error(`${spec.label}: native build target does not match the benchmark host`);
    }
    return { ...spec, receipt };
  });
}

export function microPairError(bucket) {
  for (const { id, label } of evm2Variants) {
    const row = bucket[id];
    if (!row) return `${label} result missing`;
    if (row.status !== "ok") return `${label}: ${row.reason ?? row.status}`;
    if (row.success !== true || !Number.isSafeInteger(row.gas_used) || row.gas_used <= 0 ||
        !/^0x(?:[0-9a-fA-F]{2})*$/.test(row.output_hex) || !Number.isFinite(row.median_ns) || row.median_ns <= 0) {
      return `${label} has incomplete or failed status, gas, output or timings`;
    }
  }
  if (bucket.evm2.gas_used !== bucket["evm2-nightly"].gas_used ||
      bucket.evm2.output_hex !== bucket["evm2-nightly"].output_hex) {
    return "stable/nightly gas or output parity mismatch";
  }
  return null;
}

export function normalizeBlockPair(rows) {
  const indexed = new Map();
  for (const row of rows) {
    if (!evm2Variants.some(({ id }) => id === row.engine)) continue;
    if (indexed.has(row.engine)) throw new Error(`duplicate block result for ${row.engine}`);
    if (row.status !== "unavailable" && row.status !== "failed" &&
        (!Number.isSafeInteger(row.gas) || row.gas <= 0 || row.verified !== row.total || row.total <= 0 ||
         [row.cold, row.warm].some((value) => !Number.isFinite(value) || value <= 0))) {
      throw new Error(`invalid receipt parity or timings for ${row.engine}`);
    }
    indexed.set(row.engine, row);
  }
  const pair = evm2Variants.map(({ id, label }) => indexed.get(id) ?? {
    engine: id, status: "unavailable", reason: `${label} result missing`,
  });
  const [stable, nightly] = pair;
  if (stable.verified && nightly.verified && (stable.total !== nightly.total || stable.gas !== nightly.gas)) {
    throw new Error("stable/nightly block receipt parity mismatch");
  }
  return pair;
}

export function median(values) {
  const sorted = [...values].sort((a, b) => a - b);
  const index = Math.floor(sorted.length / 2);
  return sorted.length % 2 === 1 ? sorted[index] : (sorted[index - 1] + sorted[index]) / 2;
}
