#!/usr/bin/env node
/**
 * 5-Core Async JIT & Best-Effort Block Replay Benchmark (Tier 1 North Star)
 *
 * Compares best-effort Guillotine vs best-effort evm2 (and revm baseline) on
 * full Ethereum Mainnet Osaka block bundles (both the canonical 100-block
 * window and an out-of-sample 100-block window to guard against overfitting):
 *
 *   - 5-Core Async JIT configs (1 execution core + 4 background compile workers,
 *     pinned to 5 dedicated physical cores via `taskset -c 8-12`):
 *       * Guillotine Tier 2 Async JIT (5c, KC OFF & ON)
 *       * Guillotine Tier 2 + Async Tier 3 LLVM 23 JIT (5c, KC OFF & ON)
 *       * evm2 LLVM 23 Async JIT (5c: 1 exec + 4 compile workers, KC ON)
 *   - 1-Core Best-Effort Reference configs (strictly pinned via `taskset -c 8`):
 *       * Guillotine Tier 2 JIT (1c, thr=256, KC OFF & ON)
 *       * evm2 Best Interpreter (1c: Nightly TCO + Fat-LTO + PGO + BOLT + KC ON)
 *       * evm2 Nightly TCO (1c: Fat-LTO, KC OFF)
 *       * revm v43 (1c, native)
 *
 * Every config MUST pass 100% exact receipt & total gas parity against the
 * bundle's ground-truth Ethereum receipts: each row's counters are compared with
 * the bundle's own totals (lib/five-core.mjs checkParity), and a row that differs
 * carries no timing.
 *
 * Cold: `--warmup` defaults to 1, so every runner times a cold first pass before
 * its warm passes. Each row names where its Cold number came from (`cold_source`).
 * With `--warmup 0` a row keeps a Cold number only when the runner itself names a
 * cold pass; otherwise `cold_ms` is null. Before schema 2 this script defaulted to
 * `--warmup 0` and printed a warmed replay as Cold.
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { SCHEMA_VERSION, normalizeRow, parseArgs } from "./lib/five-core.mjs";

const ROOT = import.meta.dirname;
const REPO_ROOT = path.resolve(ROOT, "../..");

const opts = parseArgs(process.argv.slice(2), { outFile: path.join(REPO_ROOT, "bench/diversified/results/five-core.json") });
opts.bundles = opts.bundles.map((bundle) => path.resolve(bundle));
opts.outFile = path.resolve(opts.outFile);
// Receipted binaries often live outside the checkout; these two flags name their directories.
const ZIG_BIN_DIR = opts.zigBinDir ? path.resolve(opts.zigBinDir) : path.join(REPO_ROOT, "zig-out/bin");
const BLOCKS_BIN = opts.blocksBinDir ? path.resolve(opts.blocksBinDir) : path.join(ROOT, "bin");

const isLinux = process.platform === "linux";

if (isLinux && (!opts.core1 || !opts.cores5)) {
  // Auto-select 5 physical cores in 1..23 whose SMT pairs are cleanest, avoiding core 0 IRQs.
  const pick = spawnSync(
    "python3",
    [
      "-c",
      `import time
def read():
    r={}
    for l in open("/proc/stat"):
        if l.startswith("cpu") and l[3].isdigit():
            p=l.split(); c=int(p[0][3:]); v=list(map(int,p[1:])); r[c]=(v[3]+v[4], sum(v))
    return r
a=read(); time.sleep(0.5); b=read()
nc=len(a); half=nc//2 if nc>=8 else nc
idle={c:(b[c][0]-a[c][0])/max(1,b[c][1]-a[c][1]) for c in a}
hi=min(half, 24)
ranked=sorted(range(1, max(2, hi)), key=lambda c: (-min(idle[c], idle.get(c+half, idle[c])), c))
print(" ".join(map(str, ranked[:5])))`,
    ],
    { encoding: "utf8" },
  );
  const picked = (pick.stdout || "").trim().split(/\s+/).filter(Boolean);
  if (picked.length >= 5) {
    if (!opts.core1) opts.core1 = picked[0];
    if (!opts.cores5) opts.cores5 = picked.slice(0, 5).join(",");
  }
}
if (!opts.core1) opts.core1 = "1";
if (!opts.cores5) opts.cores5 = "1-5";

if (opts.bundles.length === 0) {
  const canonical = path.join(REPO_ROOT, ".cache/mainnet-blocks/26498000-26498099.json");
  const oos = "/tmp/fable-evm2/26497900-26497999.json";
  const recent = path.join(REPO_ROOT, ".cache/mainnet-blocks/26575000-26575249.json");
  if (fs.existsSync(canonical)) opts.bundles.push(canonical);
  if (fs.existsSync(oos)) opts.bundles.push(oos);
  if (fs.existsSync(recent)) opts.bundles.push(recent);
}

if (opts.bundles.length === 0) {
  throw new Error("No block bundles found. Pass --bundle <path>");
}

function firstExisting(...paths) {
  for (const p of paths) {
    if (p && fs.existsSync(p)) return p;
  }
  return null;
}

function buildConfigs() {
  const gPlain = firstExisting(
    path.join(ZIG_BIN_DIR, "guillotine-bench-blocks-llvm"),
    path.join(ZIG_BIN_DIR, "guillotine-bench-blocks"),
  );
  const gKc = firstExisting(
    path.join(ZIG_BIN_DIR, "guillotine-bench-blocks-llvm-kc"),
    path.join(ZIG_BIN_DIR, "guillotine-bench-blocks-kc"),
    gPlain,
  );
  const gHasLlvm = Boolean(
    firstExisting(
      path.join(ZIG_BIN_DIR, "guillotine-bench-blocks-llvm"),
      path.join(ZIG_BIN_DIR, "guillotine-bench-blocks-llvm-kc"),
    ),
  );
  const evm2Jit5c = firstExisting(
    path.join(BLOCKS_BIN, "blocks-evm2-fable-BEST-jit"),
    path.join(BLOCKS_BIN, "blocks-evm2-fable-iso-jit-kc21-pgo100"),
    path.join(BLOCKS_BIN, "blocks-evm2-fable-iso-jit-kc21"),
  );
  const evm2Best1c = firstExisting(
    path.join(BLOCKS_BIN, "blocks-evm2-fable-BEST-interp"),
    path.join(BLOCKS_BIN, "blocks-evm2-fable-iso-n-tco-fat-kc21-emptydb-pgo100-bolt"),
  );
  const evm2Tco1c = firstExisting(
    path.join(BLOCKS_BIN, "blocks-evm2-fable-iso-n-tco-fat"),
    path.join(BLOCKS_BIN, "blocks-evm2-tco-native"),
    path.join(BLOCKS_BIN, "blocks-evm2-tco"),
  );
  const revm1c = firstExisting(
    path.join(BLOCKS_BIN, "blocks-revm-native"),
    !opts.blocksBinDir && path.join(ROOT, "runners/revm/target/release/blocks-revm"),
  );

  const list = [];
  if (gPlain) {
    list.push({
      id: "guillotine-t2-async-5c",
      label: "Guillotine Tier 2 Async JIT (5c: 1+4W, KC OFF)",
      family: "guillotine",
      cores: 5,
      keccak_cache: false,
      bin: gPlain,
      args: ["--jit", "--jit-threshold", "64", "--jit-bg-workers", "4"],
      env: {},
    });
    list.push({
      id: "guillotine-t2-jit-1c",
      label: "Guillotine Tier 2 JIT (1c, thr=256, KC OFF)",
      family: "guillotine",
      cores: 1,
      keccak_cache: false,
      bin: gPlain,
      args: ["--jit", "--jit-threshold", "256"],
      env: {},
    });
    list.push({
      id: "guillotine-t1-1c",
      label: "Guillotine Tier 1 Interpreter (1c, KC OFF)",
      family: "guillotine",
      cores: 1,
      keccak_cache: false,
      bin: gPlain,
      args: [],
      env: {},
    });
  }
  if (gKc) {
    list.push({
      id: "guillotine-t2-async-5c-kc",
      label: "Guillotine Tier 2 Async JIT (5c: 1+4W, KC ON)",
      family: "guillotine",
      cores: 5,
      keccak_cache: true,
      bin: gKc,
      args: ["--jit", "--jit-threshold", "64", "--jit-bg-workers", "4", "--keccak-cache"],
      env: {},
    });
    list.push({
      id: "guillotine-t2-jit-1c-kc",
      label: "Guillotine Tier 2 JIT (1c, thr=256, KC ON)",
      family: "guillotine",
      cores: 1,
      keccak_cache: true,
      bin: gKc,
      args: ["--jit", "--jit-threshold", "256", "--keccak-cache"],
      env: {},
    });
    list.push({
      id: "guillotine-t1-1c-kc",
      label: "Guillotine Tier 1 Interpreter (1c, KC ON)",
      family: "guillotine",
      cores: 1,
      keccak_cache: true,
      bin: gKc,
      args: ["--keccak-cache"],
      env: {},
    });
  }
  if (gHasLlvm && gPlain) {
    list.push({
      id: "guillotine-t3-llvm-async-5c",
      label: "Guillotine Tier 2 + Async Tier 3 LLVM 23 (5c: 1+4W, KC OFF)",
      family: "guillotine",
      cores: 5,
      keccak_cache: false,
      bin: gPlain,
      args: ["--jit", "--jit-threshold", "256", "--llvm-jit-threshold", "16384", "--llvm-jit-workers", "4"],
      env: {},
    });
  }
  if (gHasLlvm && gKc) {
    list.push({
      id: "guillotine-t3-llvm-async-5c-kc",
      label: "Guillotine Tier 2 + Async Tier 3 LLVM 23 (5c: 1+4W, KC ON)",
      family: "guillotine",
      cores: 5,
      keccak_cache: true,
      bin: gKc,
      args: ["--jit", "--jit-threshold", "256", "--llvm-jit-threshold", "16384", "--llvm-jit-workers", "4", "--keccak-cache"],
      env: {},
    });
  }
  if (evm2Jit5c) {
    list.push({
      id: "evm2-llvm-jit-5c-kc",
      label: "evm2 LLVM 23 Async JIT (5c: 1+4W, PGO, KC ON)",
      family: "evm2",
      cores: 5,
      keccak_cache: true,
      bin: evm2Jit5c,
      args: [],
      env: { JIT_WORKERS: "4" },
    });
  }
  if (evm2Best1c) {
    list.push({
      id: "evm2-best-interp-1c-kc",
      label: "evm2 Best 1c (Nightly TCO + Fat-LTO + PGO + BOLT + KC ON)",
      family: "evm2",
      cores: 1,
      keccak_cache: true,
      bin: evm2Best1c,
      args: [],
      env: {},
    });
  }
  if (evm2Tco1c) {
    list.push({
      id: "evm2-tco-1c",
      label: "evm2 Nightly TCO (1c, Fat-LTO, KC OFF)",
      family: "evm2",
      cores: 1,
      keccak_cache: false,
      bin: evm2Tco1c,
      args: [],
      env: {},
    });
  }
  if (revm1c) {
    list.push({
      id: "revm-1c",
      label: "revm v43 (1c, native baseline)",
      family: "revm",
      cores: 1,
      keccak_cache: false,
      bin: revm1c,
      args: [],
      env: {},
    });
  }
  return list;
}

function runConfig(cfg, bundlePath, bundleMeta, tmpDir) {
  const outJson = path.join(tmpDir, `${cfg.id}.json`);
  const runnerArgs = [
    "--bundle", bundlePath,
    "--iterations", String(opts.iterations),
    "--warmup", String(opts.warmup),
    "--json", outJson,
    ...cfg.args,
  ];
  const cpus = cfg.cores > 1 ? opts.cores5 : opts.core1;
  const cmd = isLinux ? "taskset" : cfg.bin;
  const fullArgs = isLinux ? ["-c", cpus, cfg.bin, ...runnerArgs] : runnerArgs;

  const t0 = Date.now();
  const proc = spawnSync(cmd, fullArgs, {
    cwd: REPO_ROOT,
    encoding: "utf8",
    timeout: 240_000,
    maxBuffer: 16 * 1024 * 1024,
    env: { ...process.env, ...cfg.env },
  });
  const wallSec = +((Date.now() - t0) / 1000).toFixed(2);
  if (proc.status !== 0 || !fs.existsSync(outJson)) {
    return {
      ...cfg,
      status: "failed",
      wall_sec: wallSec,
      reason: (proc.stderr || proc.stdout || `exit ${proc.status}`).trim().slice(0, 300),
    };
  }
  const raw = JSON.parse(fs.readFileSync(outJson, "utf8"));
  return normalizeRow(cfg, raw, bundleMeta, opts, wallSec);
}

const configs = buildConfigs();
if (!configs.length) throw new Error("No replay binaries found");
console.error(`=== 5-Core Async JIT & Best-Effort Block Replay (${configs.length} configs × ${opts.bundles.length} bundles) ===`);

const bundleResults = [];
for (const bundlePath of opts.bundles) {
  const bMeta = JSON.parse(fs.readFileSync(bundlePath, "utf8"));
  const name = path.basename(bundlePath, ".json");
  const isOos = !name.includes("26498000");
  console.error(`\n--- Bundle: ${name} (${bMeta.block_count} blocks, ${bMeta.total_transactions} txs, ${(bMeta.total_gas_used / 1e9).toFixed(2)} GGas, ${isOos ? "OUT-OF-SAMPLE" : "CANONICAL"}) ---`);
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "guillotine-5core-"));
  const rows = [];
  try {
    for (const cfg of configs) {
      const r = runConfig(cfg, bundlePath, bMeta, tmpDir);
      rows.push(r);
      if (r.status === "ok") {
        const cold = r.cold_ms === null ? `cold=n/a (${r.cold_unavailable_reason || "no measurable timing"})` : `cold=${r.cold_mgas ?? "n/a"} MGas/s (${r.cold_ms}ms, ${r.cold_source})`;
        const warm = r.warm_ms === null ? "warm=n/a" : `warm=${r.warm_mgas ?? "n/a"} MGas/s (${r.warm_ms}ms)`;
        console.error(`  [${cfg.cores}c] ${cfg.id.padEnd(32)} ${warm} ${cold} parity=${r.verified_txs}/${r.expected_txs} gas=${r.total_gas}/${r.expected_gas}`);
      } else {
        console.error(`  [${cfg.cores}c] ${cfg.id.padEnd(32)} FAILED: ${r.reason}`);
      }
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
  const revmRow = rows.find((r) => r.id === "revm-1c" && r.status === "ok");
  const evm2_5c = rows.find((r) => r.id === "evm2-llvm-jit-5c-kc" && r.status === "ok");
  for (const r of rows) {
    if (r.status !== "ok") continue;
    if (revmRow?.warm_mgas && r.warm_mgas) r.vs_revm_warm = +(r.warm_mgas / revmRow.warm_mgas).toFixed(2);
    if (evm2_5c?.warm_mgas && r.warm_mgas) r.vs_evm2_5c_warm = +(r.warm_mgas / evm2_5c.warm_mgas).toFixed(2);
  }
  bundleResults.push({
    bundle_name: name,
    out_of_sample: isOos,
    start_block: bMeta.start_block,
    end_block: bMeta.end_block,
    block_count: bMeta.block_count,
    total_transactions: bMeta.total_transactions,
    total_gas_used: bMeta.total_gas_used,
    configs: rows,
  });
}

const out = {
  schema_version: SCHEMA_VERSION,
  generated_at: new Date().toISOString(),
  host: {
    hostname: os.hostname(),
    cpu: os.cpus()[0]?.model || "unknown",
    cores_total: os.cpus().length,
    pin_1c: opts.core1,
    pin_5c: opts.cores5,
  },
  iterations: opts.iterations,
  warmup: opts.warmup,
  cold_contract: "cold_ms is the time of a replay that started with empty caches, named by cold_source; null when no such replay was timed",
  bundles: bundleResults,
};

fs.mkdirSync(path.dirname(opts.outFile), { recursive: true });
fs.writeFileSync(opts.outFile, JSON.stringify(out, null, 2) + "\n");
console.error(`\nWrote 5-core results -> ${opts.outFile}`);
// A row that failed to run or to match the corpus fails the whole run, after the evidence is written.
const bad = bundleResults.flatMap((bundle) => bundle.configs.filter((row) => row.status !== "ok").map((row) => `${bundle.bundle_name}/${row.id}: ${row.status}`));
if (bad.length > 0) {
  console.error(`5-core: ${bad.length} row(s) not ok: ${bad.join(", ")}`);
  process.exitCode = 1;
}
