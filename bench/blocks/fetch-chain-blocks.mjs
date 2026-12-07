#!/usr/bin/env node
/**
 * Multi-Chain Real Block Fetcher & Anti-Overfitting Randomized Block Sampler.
 *
 * Fetches real live blocks with exact prestate (`debug_traceBlockByNumber`
 * prestateTracer) + receipts for:
 *   - ethereum  (Chain ID 1, Osaka)
 *   - base      (Chain ID 8453, OP Stack Jovian/Isthmus)
 *   - arbitrum  (Chain ID 42161, Nitro/ArbOS)
 *   - robinhood (Chain ID 4663, Nitro/ArbOS)
 *   - tempo     (Chain ID 4217, Tempo T0/T1)
 *
 * Anti-overfitting features:
 *   - `--random`: samples fresh random non-empty blocks (or a random contiguous
 *     window with `--contiguous`) using a recorded PRNG seed, excluding pinned
 *     windows like Ethereum 26,498,000..26,498,999.
 *   - `--probabilistic-refresh <0..1>`: on reruns, probabilistically refreshes
 *     with fresh random blocks (default 0.35 when `--sometimes-random` is passed)
 *     so repeated benchmark runs cannot overfit to static fixtures.
 *
 * Usage:
 *   node bench/blocks/fetch-chain-blocks.mjs --chain tempo --count 25 --random
 *   node bench/blocks/fetch-chain-blocks.mjs --chain robinhood --count 25 --random
 *   node bench/blocks/fetch-chain-blocks.mjs --chain arbitrum --count 25 --random
 *   node bench/blocks/fetch-chain-blocks.mjs --chain base --count 25 --random
 *   node bench/blocks/fetch-chain-blocks.mjs --chain ethereum --count 20 --random --contiguous
 */
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";

const CHAIN_CONFIGS = {
  ethereum: {
    chainId: 1,
    hardfork: "OSAKA",
    envVars: ["ETHEREUM_RPC_URL", "TEVM_TEST_MAINNET_URL"],
    fallbackRpcs: [],
    lookbackRange: 25000,
    excludeRanges: [[26498000, 26498999]],
    minTxsPerBlock: 5,
    maxTxSamplePerBlock: 12,
  },
  base: {
    chainId: 8453,
    hardfork: "OSAKA",
    envVars: ["BASE_ARCHIVE_RPC", "BASE_RPC_URL"],
    fallbackRpcs: ["https://base.drpc.org", "https://base.rpc.pinax.network", "https://base.merkle.io"],
    lookbackRange: 10000,
    excludeRanges: [],
    minTxsPerBlock: 2,
    maxTxSamplePerBlock: 12,
  },
  arbitrum: {
    chainId: 42161,
    hardfork: "OSAKA",
    envVars: ["ARBITRUM_ARCHIVE_RPC", "ARBITRUM_RPC_URL"],
    fallbackRpcs: ["https://arbitrum.drpc.org"],
    lookbackRange: 96,
    excludeRanges: [],
    minTxsPerBlock: 1,
    maxTxSamplePerBlock: 10,
  },
  optimism: {
    chainId: 10,
    hardfork: "OSAKA",
    envVars: ["OPTIMISM_ARCHIVE_RPC", "TEVM_RPC_URLS_OPTIMISM", "OPTIMISM_RPC_URL"],
    fallbackRpcs: ["https://optimism.drpc.org"],
    lookbackRange: 2000,
    excludeRanges: [],
    minTxsPerBlock: 2,
    maxTxSamplePerBlock: 12,
  },
  polygon: {
    chainId: 137,
    hardfork: "OSAKA",
    envVars: ["POLYGON_ARCHIVE_RPC"],
    fallbackRpcs: ["https://polygon.drpc.org"],
    lookbackRange: 96,
    excludeRanges: [],
    minTxsPerBlock: 2,
    maxTxSamplePerBlock: 12,
  },
  gnosis: {
    chainId: 100,
    hardfork: "OSAKA",
    envVars: ["GNOSIS_ARCHIVE_RPC", "GNOSIS_RPC_URL"],
    fallbackRpcs: ["https://gnosis.drpc.org"],
    lookbackRange: 96,
    excludeRanges: [],
    minTxsPerBlock: 1,
    maxTxSamplePerBlock: 12,
  },
  avalanche: {
    chainId: 43114,
    hardfork: "OSAKA",
    envVars: ["AVALANCHE_ARCHIVE_RPC", "AVALANCHE_RPC_URL"],
    fallbackRpcs: ["https://avalanche.drpc.org"],
    lookbackRange: 96,
    excludeRanges: [],
    minTxsPerBlock: 1,
    maxTxSamplePerBlock: 10,
  },
  robinhood: {
    chainId: 4663,
    hardfork: "OSAKA",
    envVars: ["ROBINHOOD_ARCHIVE_RPC", "ROBINHOOD_RPC_URL"],
    fallbackRpcs: ["https://robinhood.rpc.pinax.network"],
    lookbackRange: 50000,
    excludeRanges: [],
    minTxsPerBlock: 1,
    maxTxSamplePerBlock: 10,
  },
  tempo: {
    chainId: 4217,
    hardfork: "OSAKA",
    envVars: ["TEMPO_ARCHIVE_RPC", "TEMPO_RPC_URL"],
    fallbackRpcs: ["https://rpc.tempo.xyz"],
    lookbackRange: 50000,
    excludeRanges: [],
    minTxsPerBlock: 1,
    maxTxSamplePerBlock: 10,
  },
};

function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a |= 0;
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function parseArgs(argv) {
  const opts = {
    chain: "tempo",
    count: 25,
    start: null,
    random: false,
    contiguous: false,
    sometimesRandom: false,
    probabilisticRefresh: 0.35,
    seed: null,
    out: null,
    rpc: null,
    timeoutMs: 12000,
  };
  for (let i = 2; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--chain") opts.chain = argv[++i];
    else if (a === "--count") opts.count = Number(argv[++i]);
    else if (a === "--start") opts.start = Number(argv[++i]);
    else if (a === "--random") opts.random = true;
    else if (a === "--contiguous") opts.contiguous = true;
    else if (a === "--sometimes-random") opts.sometimesRandom = true;
    else if (a === "--probabilistic-refresh") opts.probabilisticRefresh = Number(argv[++i]);
    else if (a === "--seed") opts.seed = Number(argv[++i]);
    else if (a === "--out") opts.out = path.resolve(argv[++i]);
    else if (a === "--rpc") opts.rpc = argv[++i];
    else throw new Error(`Unknown arg: ${a}`);
  }
  if (!CHAIN_CONFIGS[opts.chain]) {
    throw new Error(`Unsupported chain: ${opts.chain}. Expected one of: ${Object.keys(CHAIN_CONFIGS).join(", ")}`);
  }
  if (!opts.out) {
    opts.out = path.resolve(import.meta.dirname, `../../.cache/chain-blocks/${opts.chain}-blocks.json`);
  }
  return opts;
}

function resolveRpcUrls(chainCfg, explicitRpc) {
  const urls = [];
  if (explicitRpc) urls.push(explicitRpc);
  for (const k of chainCfg.envVars) {
    const v = (process.env[k] || "").trim();
    if (v && v.startsWith("http")) urls.push(v);
  }
  for (const u of chainCfg.fallbackRpcs) urls.push(u);
  return urls;
}

let rpcId = 1;
async function rpcCall(url, method, params, timeoutMs = 12000, retries = 3) {
  for (let attempt = 0; attempt <= retries; attempt++) {
    try {
      const res = await fetch(url, {
        method: "POST",
        headers: { "content-type": "application/json", "user-agent": "guillotine-chain-block-sampler" },
        body: JSON.stringify({ jsonrpc: "2.0", id: rpcId++, method, params }),
        signal: AbortSignal.timeout(timeoutMs),
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const json = await res.json();
      if (json.error) throw new Error(`RPC ${method}: ${json.error.message || JSON.stringify(json.error)}`);
      return json.result;
    } catch (err) {
      if (attempt === retries) throw err;
      await new Promise((r) => setTimeout(r, 350 * (attempt + 1)));
    }
  }
}

async function pickWorkingRpc(urls, timeoutMs) {
  for (const url of urls) {
    try {
      const bnHex = await rpcCall(url, "eth_blockNumber", [], timeoutMs, 1);
      if (bnHex) return { url, tip: parseInt(bnHex, 16) };
    } catch {}
  }
  throw new Error("No working archive RPC available for this chain");
}

function inExcluded(blockNum, excludeRanges) {
  return excludeRanges.some(([lo, hi]) => blockNum >= lo && blockNum <= hi);
}

function toHex(n) {
  return "0x" + n.toString(16);
}

function sanitizeRpcHost(url) {
  try {
    return new URL(url).host;
  } catch {
    return "custom-rpc";
  }
}

async function fetchOneBlock(url, blockNum, timeoutMs) {
  const tag = toHex(blockNum);
  const [blk, receipts, traces] = await Promise.all([
    rpcCall(url, "eth_getBlockByNumber", [tag, true], timeoutMs, 2),
    rpcCall(url, "eth_getBlockReceipts", [tag], timeoutMs, 2).catch(() => null),
    rpcCall(url, "debug_traceBlockByNumber", [tag, { tracer: "prestateTracer" }], timeoutMs, 2),
  ]);
  if (!blk || !Array.isArray(blk.transactions) || !Array.isArray(traces)) return null;
  let finalReceipts = receipts;
  if (!Array.isArray(finalReceipts)) {
    finalReceipts = [];
    for (const tx of blk.transactions) {
      const r = await rpcCall(url, "eth_getTransactionReceipt", [tx.hash], timeoutMs, 1);
      finalReceipts.push(r);
    }
  }
  return { blockNum, blk, receipts: finalReceipts, traces };
}

async function main() {
  const opts = parseArgs(process.argv);
  const cfg = CHAIN_CONFIGS[opts.chain];

  if (opts.sometimesRandom && fs.existsSync(opts.out)) {
    const roll = Math.random();
    if (roll >= opts.probabilisticRefresh) {
      console.error(`[${opts.chain}] probabilistic-refresh roll=${roll.toFixed(2)} >= ${opts.probabilisticRefresh}: keeping cached ${opts.out}`);
      return;
    }
    opts.random = true;
    console.error(`[${opts.chain}] probabilistic-refresh roll=${roll.toFixed(2)} < ${opts.probabilisticRefresh}: sampling fresh random blocks!`);
  }

  const urls = resolveRpcUrls(cfg, opts.rpc);
  const { url, tip } = await pickWorkingRpc(urls, opts.timeoutMs);
  const rpcHost = sanitizeRpcHost(url);
  const seed = opts.seed ?? (crypto.randomBytes(4).readUInt32BE(0));
  const rng = mulberry32(seed);

  console.error(`[${opts.chain}] RPC=${rpcHost} tip=${tip} target=${opts.count} blocks random=${opts.random} contiguous=${opts.contiguous} seed=${seed}`);

  const collected = [];
  const seen = new Set();
  const safeTip = Math.max(100, tip - 15);

  if (opts.contiguous) {
    let startBlock = opts.start;
    if (startBlock === null) {
      for (let tries = 0; tries < 50; tries++) {
        const cand = safeTip - Math.floor(rng() * Math.min(cfg.lookbackRange, safeTip - 100)) - opts.count;
        if (!inExcluded(cand, cfg.excludeRanges) && !inExcluded(cand + opts.count, cfg.excludeRanges)) {
          startBlock = cand;
          break;
        }
      }
    }
    for (let i = 0; i < opts.count; i++) {
      const bnum = startBlock + i;
      const rec = await fetchOneBlock(url, bnum, opts.timeoutMs);
      if (rec) collected.push(rec);
    }
  } else {
    // Sample non-empty blocks (either random across lookback window or walking backwards from start/tip)
    let attempts = 0;
    const maxAttempts = opts.count * 12;
    let cursor = opts.start ?? safeTip;
    while (collected.length < opts.count && attempts < maxAttempts) {
      attempts++;
      const bnum = opts.random
        ? safeTip - Math.floor(rng() * Math.min(cfg.lookbackRange, safeTip - 100))
        : cursor--;
      if (bnum <= 1 || seen.has(bnum) || inExcluded(bnum, cfg.excludeRanges)) continue;
      seen.add(bnum);
      try {
        // Quick header check first to avoid tracing 0-tx blocks
        const hdr = await rpcCall(url, "eth_getBlockByNumber", [toHex(bnum), false], opts.timeoutMs, 1);
        const txCount = hdr?.transactions?.length ?? 0;
        if (txCount < cfg.minTxsPerBlock) continue;
        const rec = await fetchOneBlock(url, bnum, opts.timeoutMs);
        if (rec && rec.blk.transactions.length >= cfg.minTxsPerBlock && rec.traces.length === rec.blk.transactions.length) {
          collected.push(rec);
          if (collected.length % 5 === 0 || collected.length === opts.count) {
            console.error(`  [${opts.chain}] captured ${collected.length}/${opts.count} blocks (latest #${bnum}, ${rec.blk.transactions.length} txs)`);
          }
        }
      } catch (err) {
        // Skip rate-limited or untraceable blocks cleanly
      }
    }
  }

  collected.sort((a, b) => a.blockNum - b.blockNum);

  // Normalize into compact self-contained block + prestate bundle (code interned!)
  const codeToId = new Map([["0x", 0]]);
  const codes = ["0x"];
  function internCode(hex) {
    const norm = !hex || hex === "0x" ? "0x" : hex.toLowerCase();
    let id = codeToId.get(norm);
    if (id === undefined) {
      id = codes.length;
      codeToId.set(norm, id);
      codes.push(norm);
    }
    return id;
  }

  let totalTxs = 0;
  let totalGas = 0n;
  let standardEvmReplayableTxs = 0;
  const blocks = collected.map(({ blockNum, blk, receipts, traces }) => {
    const txs = [];
    for (let ti = 0; ti < blk.transactions.length; ti++) {
      const tx = blk.transactions[ti];
      const rc = receipts[ti];
      const tr = traces[ti]?.result || traces[ti] || {};
      const gasUsed = rc?.gasUsed ? BigInt(rc.gasUsed) : 0n;
      totalTxs++;
      totalGas += gasUsed;
      const txType = tx.type ? parseInt(tx.type, 16) : 0;
      const isCall = Boolean(tx.to);
      if (isCall && txType <= 4 && rc?.status === "0x1") standardEvmReplayableTxs++;

      const prestate = {};
      for (const [addr, st] of Object.entries(tr)) {
        if (!st || typeof st !== "object") continue;
        prestate[addr.toLowerCase()] = {
          balance: st.balance || "0x0",
          nonce: typeof st.nonce === "number" ? st.nonce : (st.nonce ? parseInt(st.nonce, 16) : 0),
          code_id: internCode(st.code),
          storage: st.storage || {},
        };
      }
      txs.push({
        hash: tx.hash,
        type: txType,
        from: (tx.from || "0x0000000000000000000000000000000000000000").toLowerCase(),
        to: tx.to ? tx.to.toLowerCase() : null,
        value: tx.value || "0x0",
        input: tx.input || "0x",
        gas: tx.gas || "0x0",
        gasPrice: tx.gasPrice || tx.maxFeePerGas || "0x0",
        nonce: parseInt(tx.nonce || "0x0", 16),
        status: rc?.status === "0x1",
        gasUsed: Number(gasUsed),
        prestate,
      });
    }
    return {
      number: blockNum,
      hash: blk.hash,
      timestamp: parseInt(blk.timestamp, 16),
      miner: (blk.miner || "0x0000000000000000000000000000000000000000").toLowerCase(),
      baseFeePerGas: blk.baseFeePerGas || "0x0",
      gasLimit: blk.gasLimit || "0x1c9c380",
      gasUsed: parseInt(blk.gasUsed || "0x0", 16),
      prevRandao: blk.mixHash || "0x" + "00".repeat(32),
      tx_count: txs.length,
      transactions: txs,
    };
  });

  const bundle = {
    schema_version: 1,
    chain: opts.chain,
    chain_id: cfg.chainId,
    hardfork: cfg.hardfork,
    fetched_at: new Date().toISOString(),
    rpc_host: rpcHost,
    sampling: {
      mode: opts.random ? (opts.contiguous ? "random_contiguous_window" : "random_non_empty_blocks") : "sequential",
      seed,
      tip_at_fetch: tip,
      excluded_ranges: cfg.excludeRanges,
    },
    stats: {
      block_count: blocks.length,
      block_min: blocks[0]?.number ?? null,
      block_max: blocks[blocks.length - 1]?.number ?? null,
      tx_count: totalTxs,
      standard_evm_replayable_txs: standardEvmReplayableTxs,
      total_gas: Number(totalGas),
      unique_bytecodes: codes.length - 1,
    },
    codes,
    blocks,
  };

  fs.mkdirSync(path.dirname(opts.out), { recursive: true });
  fs.writeFileSync(opts.out, JSON.stringify(bundle));
  console.log(JSON.stringify({
    out: opts.out,
    chain: opts.chain,
    chain_id: cfg.chainId,
    seed,
    ...bundle.stats,
  }, null, 2));
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
