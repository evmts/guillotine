import { createHash } from "node:crypto";
import { accessSync, closeSync, constants, openSync, readFileSync, readSync, realpathSync } from "node:fs";
import { cpus, hostname } from "node:os";
import { join } from "node:path";

const rev = "e80df9c46a8240b056a076ab930b1c5ecf7f1e47";
export const evm2Variants = [
  { id: "evm2", label: "evm2 stable", variant: "stable", toolchain: "1.100.1", selection: "auto", cfg: "dispatch_packed", rev },
  { id: "evm2-nightly", label: "evm2 nightly", variant: "nightly", toolchain: "nightly-2026-11-28", selection: "tco", cfg: "tco", rev },
];
export const evm2Rustflags = "-C target-cpu=native";
export const evm2Profile = "opt-level=3, lto=thin, codegen-units=1, panic=abort";
export const currentHost = () => ({
  hostname: hostname(),
  cpu: cpus()[0]?.model ?? "unknown",
  platform: process.platform,
  arch: process.arch,
});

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

const dispatchCfgs = (cfgs) => cfgs.filter((cfg) => ["tco", "dispatch_packed", "dispatch_unpacked", "cranelift"].includes(cfg));

export function verifyCargoDispatch(metadata, messages, spec) {
  const evm2 = metadata.packages.filter((pkg) => pkg.name === "evm2");
  if (evm2.length !== 1 || evm2[0].source !== `git+https://github.com/alloy-rs/evm2?rev=e80df9c46a82#${spec.rev}`) {
    throw new Error(`${spec.label}: Cargo did not resolve the pinned evm2 revision`);
  }
  const builds = messages.filter((msg) => msg.reason === "build-script-executed" && msg.package_id === evm2[0].id);
  if (builds.length !== 1 || dispatchCfgs(builds[0].cfgs).join(",") !== spec.cfg) {
    throw new Error(`${spec.label}: expected Cargo dispatch cfg ${spec.cfg}, got ${builds.map((msg) => msg.cfgs.join(",")).join("; ") || "no compiler evidence"}`);
  }
  return builds[0].cfgs;
}

export function verifyRustc(rustc, spec) {
  const release = rustc.match(/^release: (.+)$/m)?.[1];
  const commit = rustc.match(/^commit-hash: ([a-f0-9]{40})$/m)?.[1];
  const date = rustc.match(/^commit-date: (\d{4}-\d{2}-\d{2})$/m)?.[1];
  const matches = spec.variant === "stable"
    ? release === spec.toolchain && commit === "20ddd01716a87c0fcf06ae4752d85a4abc15bcdf" && date === "2026-11-25"
    : release === "1.102.0-nightly" && commit === "c82ce15637153c025d29abbaff6035a177361788" && date === "2026-11-27";
  if (!commit || !date || !matches) {
    throw new Error(`${spec.label}: invalid compiler receipt for ${spec.toolchain}`);
  }
}

export function validateProvenance(receipt, spec, suite) {
  if (receipt.suite !== suite || receipt.variant !== spec.variant || receipt.toolchain !== spec.toolchain ||
      receipt.evm2_rev !== spec.rev || receipt.rustflags !== evm2Rustflags || receipt.profile !== evm2Profile ||
      receipt.dispatch_selection !== spec.selection || !Array.isArray(receipt.cargo_cfgs) ||
      dispatchCfgs(receipt.cargo_cfgs).join(",") !== spec.cfg ||
      !/^[a-f0-9]{64}$/.test(receipt.binary_sha256) || !/^[a-f0-9]{64}$/.test(receipt.cargo_lock_sha256) ||
      !receipt.host || !receipt.host.cpu || !receipt.host.arch || !receipt.host.platform ||
      !receipt.host.hostname || !receipt.built_at || !Number.isFinite(Date.parse(receipt.built_at))) {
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
