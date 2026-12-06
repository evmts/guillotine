#!/usr/bin/env node
/**
 * Seeded PRNG Randomized Synthetic Block Generator (Anti-Overfitting).
 *
 * Generates fresh, deterministic-for-a-given-seed synthetic blocks mixing diverse
 * EVM transaction archetypes (arithmetic/DeFi math, mapping Keccak+SLOAD/SSTORE,
 * memory/MCOPY bursts, nested CALL/STATICCALL, CREATE2 deploys, transient storage,
 * LOG emission, checked math, reverts caught in subcalls, CLZ/bit-packing).
 *
 * Every rerun with `--seed random` (or `--sometimes-random`) emits brand-new
 * bytecodes, parameters, storage layouts, and block mixes so neither JIT heuristics
 * nor fusion sets can overfit to static fixtures — even completely offline!
 */
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { Asm, OP, HELPER, makeWorkload, pad32 } from "../diversified/lib/evm-asm.mjs";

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

function randInt(rng, lo, hi) {
  return lo + Math.floor(rng() * (hi - lo + 1));
}

const argv = process.argv.slice(2);
const opts = {
  seed: null,
  blocks: 5,
  txsPerBlock: 4,
  outDir: path.resolve(import.meta.dirname, "../diversified/random-blocks"),
};
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === "--seed") opts.seed = argv[++i] === "random" ? null : Number(argv[++i]);
  else if (argv[i] === "--blocks") opts.blocks = Number(argv[++i]);
  else if (argv[i] === "--txs-per-block") opts.txsPerBlock = Number(argv[++i]);
  else if (argv[i] === "--out-dir") opts.outDir = path.resolve(argv[++i]);
}

const seed = opts.seed ?? crypto.randomBytes(4).readUInt32BE(0);
const rng = mulberry32(seed);
fs.mkdirSync(opts.outDir, { recursive: true });

// Clean previous generated json files so every random run is fresh
for (const f of fs.readdirSync(opts.outDir)) {
  if (f.endsWith(".json")) fs.unlinkSync(path.join(opts.outDir, f));
}

const ARCHETYPES = ["defi_math", "mapping_storage", "keccak_memory", "transient_guard", "bitpack_clz", "subcall_fanout", "log_emitter"];

function generateTxWorkload(blockIdx, txIdx) {
  const arch = ARCHETYPES[randInt(rng, 0, ARCHETYPES.length - 1)];
  const iters = randInt(rng, 64, 256);
  const k1 = BigInt(randInt(rng, 3, 65535));
  const k2 = BigInt(randInt(rng, 17, 1000000));
  const name = `rand_b${String(blockIdx).padStart(2, "0")}_tx${String(txIdx).padStart(2, "0")}_${arch}`;
  const a = new Asm();
  let extraAccounts = [];
  let storage = [];

  if (arch === "defi_math") {
    a.push(iters).push(k2 | 1n);
    a.label("loop");
    a.push(k1).op(OP.MUL).push(k2).op(OP.ADD).push(randInt(rng, 3, 19)).op(OP.SWAP1, OP.DIV);
    a.push(k1 | 1n).op(OP.XOR).push(randInt(rng, 1, 7)).op(OP.SHL).push(1).op(OP.OR);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
  } else if (arch === "mapping_storage") {
    const slots = randInt(rng, 4, 12);
    storage = Array.from({ length: slots }, (_, s) => [pad32(s), pad32(BigInt(randInt(rng, 1, 999999)))]);
    a.push(Math.min(iters, 96)).push(k1);
    a.label("loop");
    a.op(OP.DUP1).push(slots - 1).op(OP.AND, OP.SLOAD, OP.ADD);
    a.op(OP.DUP1, OP.DUP1).push(slots - 1).op(OP.AND, OP.SSTORE);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
  } else if (arch === "keccak_memory") {
    const copyBytes = randInt(rng, 1, 8) * 32;
    a.push(Math.min(iters, 128)).push(k2);
    a.label("loop");
    a.op(OP.DUP1, OP.PUSH0, OP.MSTORE).push(k1).push(32).op(OP.MSTORE);
    a.push(copyBytes).op(OP.PUSH0).push(copyBytes).op(OP.MCOPY);
    a.push(copyBytes).push(copyBytes).op(OP.KECCAK256, OP.XOR);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
  } else if (arch === "transient_guard") {
    a.push(iters).push(k1);
    a.label("loop");
    a.op(OP.DUP1, OP.DUP2).push(7).op(OP.AND, OP.TSTORE);
    a.op(OP.DUP2).push(7).op(OP.AND, OP.TLOAD, OP.ADD);
    a.push(k2).op(OP.XOR);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
  } else if (arch === "bitpack_clz") {
    const sh = randInt(rng, 4, 64);
    a.push(iters).push(k2);
    a.label("loop");
    a.op(OP.DUP1, OP.CLZ, OP.ADD).push(sh).op(OP.SHR).push(k1).op(OP.MUL).push(k2).op(OP.XOR);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
  } else if (arch === "subcall_fanout") {
    const child = new Asm();
    child.op(OP.PUSH0, OP.CALLDATALOAD).push(k1).op(OP.ADD).returnTop(true);
    extraAccounts = [{ address: HELPER, balance: "0x0", nonce: 1, code: child.toHex(), storage: [] }];
    a.push(Math.min(iters, 48)).push(k2);
    a.label("loop");
    a.op(OP.DUP1, OP.PUSH0, OP.MSTORE);
    a.push(32).push(32).push(32).op(OP.PUSH0).push(BigInt(HELPER)).op(OP.GAS).op(OP.STATICCALL, OP.POP);
    a.push(32).op(OP.MLOAD, OP.XOR);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
  } else {
    // log_emitter
    a.push(Math.min(iters, 64)).push(k1);
    a.label("loop");
    a.op(OP.DUP1, OP.PUSH0, OP.MSTORE, OP.DUP1).push(k2).push(32).op(OP.PUSH0, OP.LOG2);
    a.push(k1).op(OP.ADD);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
  }

  return makeWorkload({
    name,
    category: "random_synthetic_block",
    hardfork: "OSAKA",
    description: `Randomized synthetic block #${blockIdx} tx #${txIdx} (seed=${seed}, archetype=${arch}, iters=${iters})`,
    code: a.toHex(),
    extraAccounts,
    storage,
    meta: { random_seed: seed, block_index: blockIdx, tx_index: txIdx, archetype: arch },
  });
}

const manifest = {
  schema_version: 1,
  suite: "random-blocks",
  tier: 2,
  seed,
  generated_at: new Date().toISOString(),
  blocks: opts.blocks,
  txs_per_block: opts.txsPerBlock,
  workloads: [],
};

for (let b = 0; b < opts.blocks; b++) {
  for (let t = 0; t < opts.txsPerBlock; t++) {
    const w = generateTxWorkload(b, t);
    const file = `${w.name}.json`;
    fs.writeFileSync(path.join(opts.outDir, file), JSON.stringify(w, null, 2) + "\n");
    manifest.workloads.push({
      name: w.name,
      hardfork: w.hardfork,
      block_index: b,
      tx_index: t,
      archetype: w.archetype,
      description: w.description,
      file,
    });
  }
}

fs.writeFileSync(path.join(opts.outDir, "manifest.json"), JSON.stringify(manifest, null, 2) + "\n");
console.log(`Generated ${manifest.workloads.length} randomized synthetic block txs (${opts.blocks} blocks x ${opts.txsPerBlock} txs, seed=${seed}) in ${opts.outDir}`);
