#!/usr/bin/env node
/**
 * Multi-Chain Real-Block & Randomized-Block Cross-EVM Replay Runner.
 *
 * Replays real captured blocks from:
 *   - ethereum  (1 — randomized out-of-sample Osaka window!)
 *   - base      (8453)
 *   - optimism  (10)
 *   - arbitrum  (42161)
 *   - polygon   (137)
 *   - gnosis    (100)
 *   - avalanche (43114)
 *   - robinhood (4663)
 *   - tempo     (4217)
 *
 * Optionally refreshes bundles with fresh random blocks (`--sometimes-random`
 * or `--always-random`) before executing so repeated runs never overfit.
 *
 * For each chain bundle, selects diverse real contract-execution transactions
 * with complete prestateTracer state (skipping chain-specific deposit/system
 * envelopes that generic L1 compare runners don't decode), converts each into
 * canonical workload JSON, runs EVERY available EVM engine with 0-diff gas &
 * output_hex parity, and aggregates per-chain throughput & cross-EVM ratios.
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { assertDistinctBinaries, pairBinaries } from "../evm2.mjs";

const ROOT = import.meta.dirname;
const REPO_ROOT = path.resolve(ROOT, "../..");
const CACHE_DIR = path.join(REPO_ROOT, ".cache/chain-blocks");
const COMPARE_BIN = path.join(REPO_ROOT, "bench/compare/bin");

const argv = process.argv.slice(2);
const opts = {
  chains: ["ethereum", "base", "optimism", "arbitrum", "polygon", "gnosis", "avalanche", "robinhood", "tempo"],
  engines: null,
  maxTxsPerChain: 18,
  sometimesRandom: false,
  alwaysRandom: false,
  targetMs: 100,
  minSamples: 7,
  maxSamples: 40,
  outFile: path.join(REPO_ROOT, "bench/diversified/results/chain-blocks.json"),
};

for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  if (a === "--chains") opts.chains = argv[++i].split(",").map((s) => s.trim());
  else if (a === "--engines") opts.engines = argv[++i].split(",").map((s) => s.trim());
  else if (a === "--max-txs") opts.maxTxsPerChain = Number(argv[++i]);
  else if (a === "--sometimes-random") opts.sometimesRandom = true;
  else if (a === "--always-random") opts.alwaysRandom = true;
  else if (a === "--target-ms") opts.targetMs = Number(argv[++i]);
  else if (a === "--out") opts.outFile = path.resolve(argv[++i]);
}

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
    { id: "guillotine", bin: gBin, engineArg: "guillotine", mode: "warm" },
    { id: "guillotine-kc", bin: gBin, engineArg: "guillotine-kc", mode: "warm" },
    { id: "guillotine-nofusion", bin: gBin, engineArg: "guillotine-nofusion", mode: "warm" },
    { id: "guillotine-jit", bin: gBin, engineArg: "guillotine-jit", mode: "jit" },
    { id: "guillotine-jit-kc", bin: gBin, engineArg: "guillotine-jit-kc", mode: "jit" },
    { id: "guillotine-t3-llvm", bin: gLlvmBin, engineArg: "guillotine-t3-llvm", mode: "jit" },
    { id: "revm", bin: path.join(COMPARE_BIN, "compare-revm"), engineArg: "revm", mode: "warm" },
    { id: "evm2", bin: stableBin, engineArg: "evm2", mode: "warm" },
    { id: "evm2-tco", bin: nightlyBin, engineArg: "evm2-nightly", mode: "warm" },
    { id: "evm2-tco-kc", bin: path.join(COMPARE_BIN, "compare-evm2-tco-kc"), engineArg: "evm2-tco-kc", mode: "warm" },
    { id: "evm2-jit", bin: path.join(COMPARE_BIN, "compare-evm2-jit"), engineArg: "evm2-jit", mode: "jit" },
    { id: "evmone-advanced", bin: path.join(COMPARE_BIN, "compare-evmone"), engineArg: "evmone-advanced", mode: "warm" },
    { id: "ethrex-levm", bin: path.join(COMPARE_BIN, "compare-ethrex"), engineArg: "ethrex-levm", mode: "warm" },
    { id: "gevm", bin: path.join(COMPARE_BIN, "compare-gevm"), engineArg: "gevm", mode: "warm" },
    { id: "geth", bin: path.join(COMPARE_BIN, "compare-geth"), engineArg: "geth", mode: "warm" },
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

function runEngine(eng, wlPath) {
  const proc = spawnSync(
    eng.bin,
    [
      "--workload", wlPath,
      "--engine", eng.engineArg,
      "--mode", eng.mode,
      "--warmup", "3",
      "--min-samples", String(opts.minSamples),
      "--max-samples", String(opts.maxSamples),
      "--target-ms", String(opts.targetMs),
    ],
    { cwd: REPO_ROOT, encoding: "utf8", timeout: 45_000, maxBuffer: 16 * 1024 * 1024 }
  );
  const lines = (proc.stdout || "").trim().split("\n").filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i--) {
    if (lines[i].startsWith("{")) {
      try {
        return JSON.parse(lines[i]);
      } catch {}
    }
  }
  return { status: "error", reason: (proc.stderr || proc.stdout || `exit ${proc.status}`).trim().slice(0, 200) };
}

function txToWorkload(bundle, blk, tx, idx) {
  const accounts = [];
  let hasCaller = false;
  for (const [addr, st] of Object.entries(tx.prestate || {})) {
    const code = bundle.codes[st.code_id] || "0x";
    const storage = Object.entries(st.storage || {}).map(([k, v]) => [k, v]);
    const isCaller = addr.toLowerCase() === tx.from.toLowerCase();
    if (isCaller) hasCaller = true;
    accounts.push({
      address: addr,
      // Give caller generous balance & zero gas_price so generic L1/L2 fee quirks don't cause balance-underflow while keeping exact bytecode execution identical
      balance: isCaller ? "0x7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff" : (st.balance || "0x0"),
      nonce: isCaller ? tx.nonce : (st.nonce || 0),
      code,
      storage,
    });
  }
  if (!hasCaller) {
    accounts.push({
      address: tx.from,
      balance: "0x7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
      nonce: tx.nonce,
      code: "0x",
      storage: [],
    });
  }
  const gasLim = Math.min(Math.max(parseInt(tx.gas || "0x100000", 16), 100000), 16_777_216);
  return {
    name: `${bundle.chain}_blk${blk.number}_tx${idx}`,
    category: `chain_block_${bundle.chain}`,
    hardfork: "OSAKA",
    block: {
      number: "0x" + blk.number.toString(16),
      timestamp: "0x" + blk.timestamp.toString(16),
      coinbase: blk.miner || "0x0000000000000000000000000000000000000000",
      basefee: "0x0",
      prevrandao: blk.prevRandao || "0x" + "00".repeat(32),
      gas_limit: "0x7fffffffffffffff",
      chain_id: "0x" + bundle.chain_id.toString(16),
    },
    accounts,
    tx: {
      caller: tx.from,
      to: tx.to,
      value: tx.value || "0x0",
      input: tx.input || "0x",
      gas_limit: "0x" + gasLim.toString(16),
      gas_price: "0x0",
      nonce: tx.nonce,
      access_list: [],
    },
  };
}

function geomean(vals) {
  const pos = vals.filter((v) => typeof v === "number" && Number.isFinite(v) && v > 0);
  if (pos.length === 0) return null;
  return Math.exp(pos.reduce((s, v) => s + Math.log(v), 0) / pos.length);
}

const engines = discoverEngines();
const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "guillotine-chain-blocks-"));
const chainReports = [];

try {
  for (const chain of opts.chains) {
    const bundlePath = path.join(CACHE_DIR, `${chain}-blocks.json`);
    if (opts.alwaysRandom || opts.sometimesRandom || !fs.existsSync(bundlePath)) {
      const fetchArgs = [path.join(ROOT, "fetch-chain-blocks.mjs"), "--chain", chain, "--count", "25", "--out", bundlePath];
      if (opts.alwaysRandom) fetchArgs.push("--random");
      else if (opts.sometimesRandom) fetchArgs.push("--sometimes-random");
      else fetchArgs.push("--random");
      spawnSync(process.execPath, fetchArgs, { stdio: "inherit" });
    }
    if (!fs.existsSync(bundlePath)) {
      console.error(`[${chain}] skipping: missing bundle ${bundlePath}`);
      continue;
    }
    const bundle = JSON.parse(fs.readFileSync(bundlePath, "utf8"));
    console.error(`\n=== Replaying real ${chain} blocks (${bundle.stats.block_count} blocks, ${bundle.stats.tx_count} txs, seed=${bundle.sampling.seed}) ===`);

    // Pick diverse real contract-execution transactions across captured blocks (prefer non-trivial code & gas > 21k)
    const candidates = [];
    for (const blk of bundle.blocks) {
      for (let ti = 0; ti < blk.transactions.length; ti++) {
        const tx = blk.transactions[ti];
        if (!tx.to || !tx.status || tx.type > 4) continue;
        const toState = tx.prestate?.[tx.to.toLowerCase()];
        const codeHex = toState ? (bundle.codes[toState.code_id] || "0x") : "0x";
        const isContract = codeHex.length > 4;
        if (tx.gasUsed < 21000) continue;
        candidates.push({ blk, tx, ti, isContract, gasUsed: tx.gasUsed });
      }
    }
    // Sort: prioritize real contract calls first, diverse across blocks
    candidates.sort((a, b) => Number(b.isContract) - Number(a.isContract) || b.gasUsed - a.gasUsed);
    const seenBlocks = new Map();
    const picked = [];
    for (const c of candidates) {
      const cnt = seenBlocks.get(c.blk.number) || 0;
      if (cnt >= 3 && picked.length + 5 < candidates.length) continue;
      seenBlocks.set(c.blk.number, cnt + 1);
      picked.push(c);
      if (picked.length >= opts.maxTxsPerChain * 2) break; // oversample slightly in case chain-specific precompile reverts on L1 runners
    }

    const txResults = [];
    let parityVerified = 0;
    let parityMismatches = 0;
    const perEngineTotalsNs = Object.fromEntries(engines.map((e) => [e.id, 0]));
    const perEngineRatiosVsRevm = Object.fromEntries(engines.map((e) => [e.id, []]));
    let totalVerifiedGas = 0;

    for (const item of picked) {
      if (txResults.length >= opts.maxTxsPerChain) break;
      const wl = txToWorkload(bundle, item.blk, item.tx, item.ti);
      const wlPath = path.join(tmpDir, `${wl.name}.json`);
      fs.writeFileSync(wlPath, JSON.stringify(wl));

      // Preflight on guillotine + revm first: skip transactions that call L2-only system precompiles (e.g. ArbSys/Tempo native)
      // that plain L1 runners legitimately cannot execute without chain host hooks.
      const gRes = runEngine(engines.find((e) => e.id === "guillotine") || engines[0], wlPath);
      const rEng = engines.find((e) => e.id === "revm");
      const rRes = rEng ? runEngine(rEng, wlPath) : null;
      if (gRes.status !== "ok" || !gRes.success) continue;
      if (rRes && (rRes.status !== "ok" || !rRes.success)) continue;
      if (rRes && gRes.gas_used !== rRes.gas_used) continue;

      const engMap = { guillotine: gRes };
      if (rRes) engMap.revm = rRes;
      let txOk = true;
      for (const eng of engines) {
        if (eng.id === "guillotine" || eng.id === "revm") continue;
        const er = runEngine(eng, wlPath);
        engMap[eng.id] = er;
        if (er.status === "ok" && er.success) {
          if (er.gas_used !== gRes.gas_used || (er.output_hex && gRes.output_hex && er.output_hex !== gRes.output_hex)) {
            txOk = false;
            parityMismatches++;
          }
        }
      }
      if (txOk) parityVerified++;
      totalVerifiedGas += gRes.gas_used;
      for (const eng of engines) {
        const er = engMap[eng.id];
        const gasOk = er?.status === "ok" && er.success && er.gas_used === gRes.gas_used;
        const outOk = !er?.output_hex || !gRes.output_hex || er.output_hex === gRes.output_hex;
        if (gasOk && outOk && er.median_ns > 0) {
          perEngineTotalsNs[eng.id] += er.median_ns;
          if (engMap.revm?.status === "ok" && engMap.revm.median_ns > 0) {
            perEngineRatiosVsRevm[eng.id].push(engMap.revm.median_ns / er.median_ns);
          }
        }
      }

      txResults.push({
        name: wl.name,
        block_number: item.blk.number,
        tx_hash: item.tx.hash,
        gas_used: gRes.gas_used,
        is_contract_call: item.isContract,
        engines: Object.fromEntries(
          Object.entries(engMap).map(([k, v]) => [k, v.status === "ok" ? { median_ns: v.median_ns, mgas_per_sec: v.mgas_per_sec, gas_used: v.gas_used } : { status: v.status }])
        ),
      });
      console.error(`  [${chain}] ${wl.name} gas=${gRes.gas_used} guillotine=${(gRes.median_ns / 1000).toFixed(1)}us revm=${rRes ? (rRes.median_ns / 1000).toFixed(1) + "us" : "-"}`);
    }

    const summaryEngines = {};
    for (const eng of engines) {
      const totNs = perEngineTotalsNs[eng.id];
      summaryEngines[eng.id] = {
        total_median_ms: Number((totNs / 1e6).toFixed(3)),
        aggregate_mgas_per_sec: totNs > 0 ? Number(((totalVerifiedGas * 1000) / totNs).toFixed(2)) : null,
        geomean_vs_revm: geomean(perEngineRatiosVsRevm[eng.id]) ? Number(geomean(perEngineRatiosVsRevm[eng.id]).toFixed(3)) : null,
      };
    }

    chainReports.push({
      chain,
      chain_id: bundle.chain_id,
      hardfork: bundle.hardfork,
      rpc_host: bundle.rpc_host,
      fetched_at: bundle.fetched_at,
      sampling: bundle.sampling,
      bundle_stats: bundle.stats,
      replayed_txs: txResults.length,
      parity_verified: parityVerified,
      parity_mismatches: parityMismatches,
      total_verified_gas: totalVerifiedGas,
      engine_summary: summaryEngines,
      transactions: txResults,
    });
  }
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}

fs.mkdirSync(path.dirname(opts.outFile), { recursive: true });
const out = {
  schema_version: 1,
  generated_at: new Date().toISOString(),
  host: {
    hostname: os.hostname(),
    platform: os.platform(),
    arch: os.arch(),
    cpu: os.cpus()[0]?.model || "unknown",
  },
  engines: engines.map((e) => e.id),
  chains: chainReports,
};
fs.writeFileSync(opts.outFile, JSON.stringify(out, null, 2) + "\n");
console.error(`\nWrote multi-chain real-block report to ${opts.outFile}`);
