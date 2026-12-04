#!/usr/bin/env node
/**
 * Fetches pinned public Ethereum StateTest fixtures from alloy-rs/evm2
 * and generates targeted EVM hot-loop workloads into bench/compare/workloads/.
 *
 * All workloads are normalized into a single flat canonical JSON schema so
 * every EVM runner (Zig, Rust, C++, Go) parses the exact same inputs.
 */

import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";

const ROOT = path.resolve(import.meta.dirname);
const WORKLOADS_DIR = path.join(ROOT, "workloads");
const CACHE_DIR = path.join(ROOT, ".cache", "evm2-data");
const EVM2_REV = "3f3238d4ec87";

fs.mkdirSync(WORKLOADS_DIR, { recursive: true });
fs.mkdirSync(CACHE_DIR, { recursive: true });

function fetchEvm2Fixture(filename) {
  const localDir = process.env.EVM2_DATA_DIR;
  if (localDir) {
    const localPath = path.join(localDir, filename);
    if (fs.existsSync(localPath)) {
      return JSON.parse(fs.readFileSync(localPath, "utf8"));
    }
  }
  const cached = path.join(CACHE_DIR, `${EVM2_REV}-${filename}`);
  if (fs.existsSync(cached)) {
    return JSON.parse(fs.readFileSync(cached, "utf8"));
  }
  const url = `https://raw.githubusercontent.com/alloy-rs/evm2/${EVM2_REV}/data/${filename}`;
  const content = execFileSync("curl", ["-fsSL", url], {
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  fs.writeFileSync(cached, content);
  return JSON.parse(content);
}

function normHex(v, fallback = "0x0") {
  if (v === undefined || v === null || v === "") return fallback;
  const s = String(v).trim();
  if (s === "0x" || s === "0X") return "0x";
  return s.startsWith("0x") || s.startsWith("0X") ? "0x" + s.slice(2).toLowerCase() : "0x" + BigInt(s).toString(16);
}

function normHexQuantity(v, fallback = "0x0") {
  const h = normHex(v, fallback);
  if (h === "0x") return "0x0";
  return "0x" + BigInt(h).toString(16);
}

function normAddress(v) {
  const h = normHex(v, "0x0").slice(2);
  return "0x" + h.padStart(40, "0");
}

function normBytes32(v) {
  const h = normHex(v, "0x0").slice(2);
  return "0x" + h.padStart(64, "0");
}

function normBytes(v) {
  if (!v || v === "0x" || v === "0X") return "0x";
  let h = String(v).trim();
  if (h.startsWith("0x") || h.startsWith("0X")) h = h.slice(2);
  if (h.length % 2 !== 0) h = "0" + h;
  return "0x" + h.toLowerCase();
}

function normalizeStateTest({ name, category, description, filename, caseKey, hardforkOverride, jitEligible = true }) {
  const raw = fetchEvm2Fixture(filename);
  const keys = Object.keys(raw);
  const selectedKey = caseKey && raw[caseKey] ? caseKey : keys[0];
  const unit = raw[selectedKey];
  if (!unit) throw new Error(`Missing case ${selectedKey} in ${filename}`);

  const postKeys = Object.keys(unit.post || {});
  const specName = hardforkOverride || (postKeys[0] ? postKeys[0].toUpperCase() : "OSAKA");
  const postEntry = unit.post?.[postKeys[0]]?.[0];
  const indexes = postEntry?.indexes || { data: 0, gas: 0, value: 0 };

  const env = unit.env || {};
  const tx = unit.transaction || {};
  const dataList = Array.isArray(tx.data) ? tx.data : [tx.data ?? "0x"];
  const gasList = Array.isArray(tx.gasLimit) ? tx.gasLimit : [tx.gasLimit ?? "0x1000000"];
  const valueList = Array.isArray(tx.value) ? tx.value : [tx.value ?? "0x0"];

  const txGasLimitBig = BigInt(normHexQuantity(gasList[indexes.gas] ?? gasList[0]));
  // Cap absurd i64::MAX gas limits to 1_000_000_000 (1B) on pre-Osaka forks if needed
  // while preserving exact gas limit for Osaka (<= 16,777,216).
  const maxGas = specName === "OSAKA" ? 16_777_216n : 1_000_000_000n;
  const effectiveGasLimit = txGasLimitBig > maxGas ? maxGas : txGasLimitBig;

  const accounts = Object.entries(unit.pre || {})
    .sort(([a], [b]) => normAddress(a).localeCompare(normAddress(b)))
    .map(([addr, acc]) => ({
      address: normAddress(addr),
      balance: normHexQuantity(acc.balance, "0x0"),
      nonce: Number(BigInt(normHexQuantity(acc.nonce, "0x0"))),
      code: normBytes(acc.code),
      storage: Object.entries(acc.storage || {})
        .sort(([a], [b]) => normBytes32(a).localeCompare(normBytes32(b)))
        .map(([k, v]) => [normBytes32(k), normBytes32(v)]),
    }));

  // Access list support (if present in transaction.accessLists)
  const accessListRaw = Array.isArray(tx.accessLists) ? tx.accessLists[indexes.data] || [] : [];
  const access_list = (accessListRaw || []).map((entry) => ({
    address: normAddress(entry.address),
    storage_keys: (entry.storageKeys || []).map(normBytes32),
  }));

  return {
    name,
    category,
    source: `alloy-rs/evm2@${EVM2_REV}:data/${filename}#${selectedKey}`,
    description,
    hardfork: specName,
    jit_eligible: jitEligible,
    block: {
      number: normHexQuantity(env.currentNumber, "0x1"),
      timestamp: normHexQuantity(env.currentTimestamp, "0x1"),
      coinbase: normAddress(env.currentCoinbase || "0x0"),
      basefee: normHexQuantity(env.currentBaseFee, "0x0"),
      prevrandao: normBytes32(env.currentRandom || env.currentDifficulty || "0x0"),
      gas_limit: normHexQuantity(env.currentGasLimit, "0x7fffffffffffffff"),
      chain_id: normHexQuantity(env.currentChainId, "0x1"),
    },
    accounts,
    tx: {
      caller: normAddress(tx.sender),
      to: normAddress(tx.to),
      value: normHexQuantity(valueList[indexes.value] ?? valueList[0], "0x0"),
      input: normBytes(dataList[indexes.data] ?? dataList[0]),
      gas_limit: "0x" + effectiveGasLimit.toString(16),
      gas_price: normHexQuantity(tx.gasPrice || tx.maxFeePerGas, "0x0"),
      nonce: Number(BigInt(normHexQuantity(tx.nonce, "0x0"))),
      access_list,
    },
  };
}

// --- Tiny deterministic EVM assembler for targeted hot-loop workloads ---
class Asm {
  constructor() {
    this.bytes = [];
  }
  op(b) {
    this.bytes.push(b & 0xff);
  }
  raw(arr) {
    for (const b of arr) this.bytes.push(b & 0xff);
  }
  push(val) {
    let v = BigInt(val);
    if (v === 0n) {
      this.op(0x5f); // PUSH0 (Shanghai+)
      return;
    }
    const hex = v.toString(16);
    const padded = hex.length % 2 === 0 ? hex : "0" + hex;
    const n = padded.length / 2;
    this.op(0x5f + n);
    for (let i = 0; i < n; i++) {
      this.bytes.push(parseInt(padded.slice(i * 2, i * 2 + 2), 16));
    }
  }
  label() {
    const pc = this.bytes.length;
    this.op(0x5b); // JUMPDEST
    return pc;
  }
  toHex() {
    return "0x" + Buffer.from(this.bytes).toString("hex");
  }
}

function makeLoopWorkload({ name, category = "opcode", source = "guillotine/bench/compare (synthetic hot-loop)", description, codeHex, extraAccounts = [], storage = [], jitEligible = false }) {
  const caller = "0x1111111111111111111111111111111111111111";
  const target = "0xcccccccccccccccccccccccccccccccccccccccc";
  return {
    name,
    category,
    source,
    description,
    hardfork: "OSAKA",
    jit_eligible: jitEligible,
    block: {
      number: "0x1",
      timestamp: "0x1",
      coinbase: "0x0000000000000000000000000000000000000000",
      basefee: "0x0",
      prevrandao: "0x0000000000000000000000000000000000000000000000000000000000000000",
      gas_limit: "0x7fffffffffffffff",
      chain_id: "0x1",
    },
    accounts: [
      {
        address: caller,
        balance: "0x7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
        nonce: 0,
        code: "0x",
        storage: [],
      },
      {
        address: target,
        balance: "0x0",
        nonce: 1,
        code: codeHex,
        storage,
      },
      ...extraAccounts,
    ],
    tx: {
      caller,
      to: target,
      value: "0x0",
      input: "0x",
      gas_limit: "0x1000000",
      gas_price: "0x0",
      nonce: 0,
      access_list: [],
    },
  };
}

function buildArithmeticLoop() {
  // 2048 iterations of ADD + MUL + DIV + MOD + XOR (pure compute, JIT-eligible)
  const a = new Asm();
  a.push(0x123456789abcdef0123456789abcdef0n); // acc
  a.push(2048); // i
  const loop = a.label();
  // stack: [acc, i]
  a.op(0x81); // DUP2 (acc)
  a.push(0x9e3779b97f4a7c15n);
  a.op(0x02); // MUL
  a.push(0x10000000000000001n);
  a.op(0x01); // ADD
  a.op(0x80); // DUP1
  a.push(97);
  a.op(0x90); // SWAP1
  a.op(0x04); // DIV (acc / 97)
  a.op(0x18); // XOR
  a.op(0x91); // SWAP2 -> [new_acc, i, old_acc]
  a.op(0x50); // POP old_acc -> [new_acc, i]
  a.push(1);
  a.op(0x90); // SWAP1 -> [new_acc, 1, i]
  a.op(0x03); // SUB -> [new_acc, i-1]
  a.op(0x80); // DUP1
  a.push(loop);
  a.op(0x57); // JUMPI
  a.op(0x50); // POP 0
  a.push(0);
  a.op(0x52); // MSTORE
  a.push(32);
  a.push(0);
  a.op(0xf3); // RETURN
  return makeLoopWorkload({
    name: "loop_arithmetic",
    description: "2,048-iteration tight arithmetic loop (MUL, ADD, DIV, XOR, JUMPI)",
    codeHex: a.toHex(),
    jitEligible: true,
  });
}

function buildMemoryLoop() {
  // 2048 iterations of MSTORE, MLOAD, MCOPY across 1 KiB working set (JIT-eligible)
  const a = new Asm();
  a.push(0xdeadbeefcafebabe1234567890abcdef0123456789abcdef0123456789abcdefn);
  a.push(0);
  a.op(0x52); // MSTORE(0, seed)
  a.push(2048); // i
  const loop = a.label();
  // MCOPY 64 bytes from 0 -> 64, then MLOAD 64, XOR with i, MSTORE 0
  a.push(64); // size
  a.push(0); // src
  a.push(64); // dst
  a.op(0x5e); // MCOPY
  a.push(64);
  a.op(0x51); // MLOAD(64)
  a.op(0x81); // DUP2 (i)
  a.op(0x18); // XOR
  a.push(0);
  a.op(0x52); // MSTORE(0, val)
  a.push(1);
  a.op(0x90);
  a.op(0x03); // i - 1
  a.op(0x80);
  a.push(loop);
  a.op(0x57);
  a.op(0x50);
  a.push(32);
  a.push(0);
  a.op(0xf3);
  return makeLoopWorkload({
    name: "loop_memory",
    description: "2,048-iteration memory hot loop (MCOPY, MLOAD, MSTORE)",
    codeHex: a.toHex(),
    jitEligible: true,
  });
}

function buildStorageLoop() {
  // 128 cold SLOADs + 512 warm SLOAD/SSTORE cycles (tests state DB & EIP-2929 access list)
  const a = new Asm();
  a.push(0); // acc
  a.push(128); // i = 128..1
  const coldLoop = a.label();
  a.op(0x80); // DUP1 (i)
  a.op(0x54); // SLOAD(i)
  a.op(0x91); // SWAP2 -> [val, i, acc]
  a.op(0x01); // ADD? wait: [val, i, acc] -> SWAP1 -> [val, acc, i] -> wait
  // Let's keep stack super clean: [acc, i]
  const clean = new Asm();
  clean.push(0); // acc
  clean.push(128); // i
  const l1 = clean.label();
  // [acc, i]
  clean.op(0x80); // [acc, i, i]
  clean.op(0x54); // [acc, i, val]
  clean.op(0x90); // [acc, val, i]
  clean.op(0x91); // [i, val, acc]
  clean.op(0x01); // [i, acc']
  clean.op(0x90); // [acc', i]
  clean.push(1);
  clean.op(0x90);
  clean.op(0x03); // [acc', i-1]
  clean.op(0x80);
  clean.push(l1);
  clean.op(0x57);
  clean.op(0x50); // [acc']
  // Now 512 warm SLOAD + SSTORE on slot 1
  clean.push(512);
  const l2 = clean.label();
  // [acc, j]
  clean.push(1);
  clean.op(0x54); // [acc, j, s1]
  clean.push(1);
  clean.op(0x01); // [acc, j, s1+1]
  clean.op(0x80); // [acc, j, s1+1, s1+1]
  clean.push(1);
  clean.op(0x55); // SSTORE(1, s1+1) -> [acc, j, s1+1]
  clean.op(0x90); // [acc, s1+1, j]
  clean.op(0x91); // [j, s1+1, acc]
  clean.op(0x01); // [j, acc']
  clean.op(0x90); // [acc', j]
  clean.push(1);
  clean.op(0x90);
  clean.op(0x03);
  clean.op(0x80);
  clean.push(l2);
  clean.op(0x57);
  clean.op(0x50); // [acc']
  clean.push(0);
  clean.op(0x52);
  clean.push(32);
  clean.push(0);
  clean.op(0xf3);

  const storage = [];
  for (let i = 1; i <= 128; i++) {
    storage.push([normBytes32("0x" + i.toString(16)), normBytes32("0x" + (i * 7).toString(16))]);
  }
  return makeLoopWorkload({
    name: "loop_storage",
    description: "128 cold SLOADs + 512 warm SLOAD/SSTORE mutations",
    codeHex: clean.toHex(),
    storage,
    jitEligible: false,
  });
}

function buildStaticcallLoop() {
  // 256 nested STATICCALLs to a child contract returning 42
  const childAddr = "0x2222222222222222222222222222222222222222";
  // Child: PUSH1 42, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN
  const child = new Asm();
  child.push(42);
  child.push(0);
  child.op(0x52);
  child.push(32);
  child.push(0);
  child.op(0xf3);

  const a = new Asm();
  a.push(0); // acc
  a.push(256); // i
  const loop = a.label();
  // [acc, i]
  // STATICCALL(gas=50000, addr=childAddr, argsOffset=0, argsSize=0, retOffset=0, retSize=32)
  a.push(32);
  a.push(0);
  a.push(0);
  a.push(0);
  a.push(BigInt(childAddr));
  a.push(50000);
  a.op(0xfa); // STATICCALL -> [acc, i, ok]
  a.op(0x50); // POP ok
  a.push(0);
  a.op(0x51); // MLOAD(0) -> 42
  a.op(0x90); // [acc, 42, i]
  a.op(0x91); // [i, 42, acc]
  a.op(0x01); // [i, acc+42]
  a.op(0x90); // [acc+42, i]
  a.push(1);
  a.op(0x90);
  a.op(0x03); // i - 1
  a.op(0x80);
  a.push(loop);
  a.op(0x57);
  a.op(0x50);
  a.push(0);
  a.op(0x52);
  a.push(32);
  a.push(0);
  a.op(0xf3);

  return makeLoopWorkload({
    name: "loop_staticcall",
    description: "256 nested STATICCALL frames to child contract returning 42",
    codeHex: a.toHex(),
    extraAccounts: [
      {
        address: childAddr,
        balance: "0x0",
        nonce: 1,
        code: child.toHex(),
        storage: [],
      },
    ],
    jitEligible: false,
  });
}


function buildColdLargeContract() {
  // ~24 KB EIP-170 jump-table contract with 180 distinct basic blocks.
  // Entry jumps directly to block #179 and returns a computed word — tests cold 1-shot
  // bytecode analysis / preprocessing overhead on near-max-size mainnet contracts.
  const a = new Asm();
  a.op(0x61); // PUSH2 <target_pc> (patched below)
  a.op(0x00);
  a.op(0x00);
  a.op(0x56); // JUMP

  for (let b = 0; b < 179; b++) {
    a.label();
    // Realistic unexecuted EVM block (~128 bytes each): PUSH32 + MSTORE + KECCAK256 + PUSH32 + XOR + RETURN
    const seed1 = (0x1000000000000000000000000000000000000000000000000000000000000001n + BigInt(b) * 0x9e3779b97f4a7c15n);
    const seed2 = (0x2000000000000000000000000000000000000000000000000000000000000007n + BigInt(b) * 0xbf58476d1ce4e5b9n);
    a.push(seed1);
    a.push(0);
    a.op(0x52); // MSTORE
    a.push(32);
    a.push(0);
    a.op(0x20); // KECCAK256
    a.push(seed2);
    a.op(0x18); // XOR
    a.push(seed1 ^ seed2);
    a.op(0x01); // ADD
    a.push(0);
    a.op(0x52); // MSTORE
    a.push(32);
    a.push(0);
    a.op(0xf3); // RETURN
  }

  const targetPc = a.label();
  if (targetPc > 24500) throw new Error(`cold_large_contract exceeds EIP-170: ${targetPc}`);
  a.bytes[1] = (targetPc >> 8) & 0xff;
  a.bytes[2] = targetPc & 0xff;
  a.push(0xdeadbeefn);
  a.push(42n);
  a.op(0x02); // MUL
  a.push(0);
  a.op(0x52); // MSTORE
  a.push(32);
  a.push(0);
  a.op(0xf3); // RETURN

  return makeLoopWorkload({
    name: "cold_large_contract",
    category: "stress",
    source: "guillotine/bench/compare (critique: 24KB cold 1-shot preprocessing)",
    description: `~${(a.bytes.length / 1024).toFixed(1)} KB EIP-170 contract (180 basic blocks), single jump to tail block (cold analysis test)`,
    codeHex: a.toHex(),
    jitEligible: true,
  });
}

function buildUniqueKeccakLoop() {
  // 2,048 chained non-memoizable KECCAK256(h || i) over 64 bytes.
  // Every input is cryptographically unique (0% hit rate on static Keccak memo tables).
  const a = new Asm();
  a.push(0x1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdefn);
  a.push(0);
  a.op(0x52); // MSTORE(0, seed)
  a.push(2048); // i
  const loop = a.label();
  a.op(0x80); // DUP1 (i)
  a.push(32);
  a.op(0x52); // MSTORE(32, i)
  a.push(64);
  a.push(0);
  a.op(0x20); // KECCAK256(0, 64) -> [i, h']
  a.push(0);
  a.op(0x52); // MSTORE(0, h') -> [i]
  a.push(1);
  a.op(0x90);
  a.op(0x03); // i - 1
  a.op(0x80);
  a.push(loop);
  a.op(0x57); // JUMPI
  a.op(0x50); // POP 0
  a.push(32);
  a.push(0);
  a.op(0xf3); // RETURN

  return makeLoopWorkload({
    name: "loop_keccak_unique",
    category: "stress",
    source: "guillotine/bench/compare (critique: non-memoizable chained Keccak)",
    description: "2,048 chained unique KECCAK256(h || i) hashes (0% static-cache hit rate)",
    codeHex: a.toHex(),
    jitEligible: true,
  });
}

function buildTransientStorageLoop() {
  // 2,048 EIP-1153 TLOAD/TSTORE flash-accounting cycles across 8 rotating slots (Uniswap V4 pattern).
  const a = new Asm();
  a.push(1);
  a.push(0);
  a.op(0x5d); // TSTORE(0, 1)
  a.push(2048); // i
  const loop = a.label();
  // [i]
  a.op(0x80); // [i, i]
  a.push(7);
  a.op(0x16); // [i, slot = i & 7]
  a.op(0x80); // [i, slot, slot]
  a.op(0x5c); // [i, slot, val = TLOAD(slot)]
  a.op(0x82); // [i, slot, val, i]
  a.op(0x01); // [i, slot, val + i]
  a.push(1);
  a.op(0x01); // [i, slot, val + i + 1]
  a.op(0x90); // [i, val + i + 1, slot]
  a.op(0x5d); // TSTORE(slot, val + i + 1) -> [i]
  a.push(1);
  a.op(0x90);
  a.op(0x03); // i - 1
  a.op(0x80);
  a.push(loop);
  a.op(0x57);
  a.op(0x50); // POP 0
  // Sum transient slots 0..7
  a.push(0);
  for (let s = 0; s < 8; s++) {
    a.push(s);
    a.op(0x5c); // TLOAD(s)
    a.op(0x01); // ADD
  }
  a.push(0);
  a.op(0x52);
  a.push(32);
  a.push(0);
  a.op(0xf3);

  return makeLoopWorkload({
    name: "loop_transient_storage",
    category: "stress",
    source: "guillotine/bench/compare (EIP-1153 flash-accounting loop)",
    description: "2,048 EIP-1153 TLOAD/TSTORE cycles across 8 rotating slots (Uniswap V4 pattern)",
    codeHex: a.toHex(),
    jitEligible: false,
  });
}

function buildDeepCallRevert() {
  // 32-deep recursive CALL chain: each child performs 2 SSTOREs and recurses;
  // leaf frame REVERTs, unwinding 64 storage writes across 32 nested snapshots.
  // Root verifies slot[0] rolled back to 0xaaaa and returns 0xaaaa.
  const a = new Asm();
  a.op(0x36); // CALLDATASIZE
  a.op(0x61); // PUSH2 <child_pc> (patched below)
  const childPatchIdx = a.bytes.length;
  a.op(0x00);
  a.op(0x00);
  a.op(0x57); // JUMPI(child_pc, calldatasize != 0)

  // Root path: call self with calldata = 32
  a.push(32);
  a.push(0);
  a.op(0x52); // MSTORE(0, 32)
  a.push(0); // retSize
  a.push(0); // retOffset
  a.push(32); // argsSize
  a.push(0); // argsOffset
  a.push(0); // value
  a.op(0x30); // ADDRESS
  a.op(0x5a); // GAS
  a.op(0xf1); // CALL -> [ok (must be 0)]
  a.push(0);
  a.op(0x54); // SLOAD(0) -> must be 0xaaaa after rollback
  a.op(0x01); // ok + 0xaaaa
  a.push(0);
  a.op(0x52);
  a.push(32);
  a.push(0);
  a.op(0xf3); // RETURN

  // Child path: d = CALLDATALOAD(0)
  const childPc = a.label();
  a.bytes[childPatchIdx] = (childPc >> 8) & 0xff;
  a.bytes[childPatchIdx + 1] = childPc & 0xff;

  a.push(0);
  a.op(0x35); // CALLDATALOAD(0) -> [d]
  a.op(0x80); // [d, d]
  a.op(0x15); // ISZERO -> [d, d==0]
  a.op(0x61); // PUSH2 <revert_pc>
  const revPatch1 = a.bytes.length;
  a.op(0x00);
  a.op(0x00);
  a.op(0x57); // JUMPI(revert_pc, d==0)

  // SSTORE(0, d + 100) and SSTORE(d, d + 1)
  a.op(0x80); // [d, d]
  a.push(100);
  a.op(0x01); // [d, d+100]
  a.push(0);
  a.op(0x55); // SSTORE(0, d+100) -> [d]
  a.op(0x80); // [d, d]
  a.push(1);
  a.op(0x01); // [d, d+1]
  a.op(0x81); // [d, d+1, d]
  a.op(0x55); // SSTORE(d, d+1) -> [d]

  // Recurse with d - 1
  a.push(1);
  a.op(0x90);
  a.op(0x03); // [d-1]
  a.push(0);
  a.op(0x52); // MSTORE(0, d-1)
  a.push(0);
  a.push(0);
  a.push(32);
  a.push(0);
  a.push(0);
  a.op(0x30); // ADDRESS
  a.op(0x5a); // GAS
  a.op(0xf1); // CALL -> [ok]
  a.op(0x15); // ISZERO(ok)
  a.op(0x61); // PUSH2 <revert_pc>
  const revPatch2 = a.bytes.length;
  a.op(0x00);
  a.op(0x00);
  a.op(0x57); // propagate revert
  a.op(0x00); // STOP

  const revertPc = a.label();
  a.bytes[revPatch1] = (revertPc >> 8) & 0xff;
  a.bytes[revPatch1 + 1] = revertPc & 0xff;
  a.bytes[revPatch2] = (revertPc >> 8) & 0xff;
  a.bytes[revPatch2 + 1] = revertPc & 0xff;
  a.push(0);
  a.push(0);
  a.op(0xfd); // REVERT(0, 0)

  return makeLoopWorkload({
    name: "deep_call_revert",
    category: "stress",
    source: "guillotine/bench/compare (critique: nested CALL + journal rollback)",
    description: "32-deep recursive CALL chain with 64 SSTOREs unwound by leaf REVERT",
    codeHex: a.toHex(),
    storage: [[normBytes32("0x0"), normBytes32("0xaaaa")]],
    jitEligible: false,
  });
}

function buildCreate2DeployLoop() {
  // 32 iterations of CREATE2 deploying unique runtime bytecode per salt (unique code_hash!),
  // immediately STATICCALLing the newly deployed contract and summing return values (528).
  // Impossible to pre-analyze or pre-JIT before execution.
  const a = new Asm();
  const baseInit = 0x6760005f5260205ff35f5260086018f300000000000000000000000000000000n;
  a.push(0); // acc
  a.push(32); // i = 32..1
  const loop = a.label();
  // [acc, i]
  // Build initcode word = baseInit | (i << 232)
  a.op(0x80); // [acc, i, i]
  a.push(232);
  a.op(0x1b); // SHL(232, i) -> [acc, i, i<<232]
  a.push(baseInit);
  a.op(0x17); // OR -> [acc, i, word]
  a.push(0);
  a.op(0x52); // MSTORE(0, word) -> [acc, i]
  // CREATE2(value=0, offset=0, size=16, salt=i)
  a.op(0x80); // [acc, i, salt=i]
  a.push(16); // size
  a.push(0); // offset
  a.push(0); // value
  a.op(0xf5); // CREATE2 -> [acc, i, deployed_addr]
  // STATICCALL(gas=50000, addr=deployed_addr, argsOff=0, argsSize=0, retOff=32, retSize=32)
  a.push(32); // retSize
  a.push(32); // retOffset
  a.push(0); // argsSize
  a.push(0); // argsOffset
  a.op(0x94); // SWAP5? wait: stack is [acc, i, addr, 32, 32, 0, 0] -> addr is DUP5!
  // Let's pop cleanly instead of SWAP5!
  // Reset cleanly: write exact stack ops below
  const clean = new Asm();
  clean.push(0); // acc
  clean.push(32); // i = 32..1
  const l = clean.label();
  // [acc, i]
  clean.op(0x80); // [acc, i, i]
  clean.push(232);
  clean.op(0x1b); // SHL(232, i)
  clean.push(baseInit);
  clean.op(0x17); // OR
  clean.push(0);
  clean.op(0x52); // MSTORE(0, word) -> [acc, i]
  clean.op(0x80); // salt = i
  clean.push(16); // size = 16
  clean.push(0); // offset = 0
  clean.push(0); // value = 0
  clean.op(0xf5); // CREATE2 -> [acc, i, addr]
  clean.push(32); // retSize -> [acc, i, addr, 32]
  clean.push(32); // retOffset -> [acc, i, addr, 32, 32]
  clean.push(0);  // argsSize -> [acc, i, addr, 32, 32, 0]
  clean.push(0);  // argsOffset -> [acc, i, addr, 32, 32, 0, 0]
  clean.op(0x84); // DUP5 (addr) -> [acc, i, addr, 32, 32, 0, 0, addr]
  clean.push(50000); // gas
  clean.op(0xfa); // STATICCALL -> [acc, i, addr, ok]
  clean.op(0x50); // POP ok -> [acc, i, addr]
  clean.op(0x50); // POP addr -> [acc, i]
  clean.push(32);
  clean.op(0x51); // MLOAD(32) -> [acc, i, ret_val]
  clean.op(0x90); // [acc, ret_val, i]
  clean.op(0x91); // [i, ret_val, acc]
  clean.op(0x01); // [i, acc']
  clean.op(0x90); // [acc', i]
  clean.push(1);
  clean.op(0x90);
  clean.op(0x03); // [acc', i-1]
  clean.op(0x80);
  clean.push(l);
  clean.op(0x57); // JUMPI
  clean.op(0x50); // POP 0 -> [acc]
  clean.push(0);
  clean.op(0x52); // MSTORE(0, acc)
  clean.push(32);
  clean.push(0);
  clean.op(0xf3); // RETURN

  return makeLoopWorkload({
    name: "loop_create2_deploy",
    category: "stress",
    source: "guillotine/bench/compare (critique: dynamic CREATE2 unique bytecode)",
    description: "32 CREATE2 deployments with unique runtime code_hash + immediate STATICCALL",
    codeHex: clean.toHex(),
    jitEligible: false,
  });
}

const SPECS = [
  // Category 1: Classic Compute & Token Benchmarks (from alloy-rs/evm2)
  { name: "snailtracer", category: "classic", filename: "snailtracer.json", description: "Snailtracer ray-tracing compute benchmark (~235M gas, Cancun)", hardforkOverride: "CANCUN", jitEligible: true },
  { name: "erc20_transfer", category: "classic", filename: "erc20_transfer.json", description: "5,000 sequential ERC20 transfers (storage + logs)", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "hash_10k", category: "classic", filename: "hash_10k.json", description: "10,000 sequential Keccak256 hashes", hardforkOverride: "OSAKA", jitEligible: true },
  { name: "fibonacci", category: "classic", filename: "fibonacci-calldata.json", description: "Fibonacci computation via calldata", hardforkOverride: "OSAKA", jitEligible: true },
  { name: "factorial", category: "classic", filename: "factorial.json", description: "Iterative factorial loop", hardforkOverride: "OSAKA", jitEligible: true },
  { name: "bswap64", category: "classic", filename: "bswap64.json", description: "64-bit byte-swap bitwise stress test", hardforkOverride: "OSAKA", jitEligible: true },
  { name: "counter", category: "classic", filename: "counter.json", description: "Minimal counter increment (measures baseline per-tx overhead)", hardforkOverride: "OSAKA", jitEligible: false },

  // Category 2: Real Mainnet DeFi & Production Contracts (from alloy-rs/evm2)
  { name: "weth", category: "mainnet", filename: "weth.json", description: "Mainnet WETH9 contract call", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "usdc_proxy", category: "mainnet", filename: "usdc_proxy.json", description: "Mainnet USDC proxy (DELEGATECALL + storage)", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "fiat_token", category: "mainnet", filename: "fiat_token.json", description: "Mainnet USDC FiatTokenV2 execution", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "uniswap_v2_pair", category: "mainnet", filename: "uniswap_v2_pair.json", description: "Mainnet Uniswap V2 pair execution", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "uniswap_v3_pool", category: "mainnet", filename: "uniswap_v3_pool.json", description: "Mainnet Uniswap V3 pool execution", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "seaport", category: "mainnet", filename: "seaport.json", description: "Mainnet OpenSea Seaport large-bytecode call (cold vs warm test)", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "curve_stableswap", category: "mainnet", filename: "curve-stableswap-2pool.json", description: "Curve StableSwap 2pool math (Cancun)", hardforkOverride: "CANCUN", jitEligible: false },
  { name: "burntpix", category: "mainnet", filename: "burntpix.json", description: "BurntPix heavy on-chain pixel/SVG generation (Cancun)", hardforkOverride: "CANCUN", jitEligible: true },
  { name: "push0_proxy", category: "mainnet", filename: "push0_proxy.json", description: "Minimal PUSH0 proxy delegatecall", hardforkOverride: "OSAKA", jitEligible: false },

  // Category 3: Precompiles (from alloy-rs/evm2)
  { name: "precompile_ecrecover", category: "precompile", filename: "precompile-ecrecover.json", caseKey: "precompile/ecrecover", description: "ECRECOVER (0x01) secp256k1 signature recovery", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "precompile_sha256", category: "precompile", filename: "precompile-sha256.json", caseKey: "precompile/sha256/size_1024", description: "SHA256 (0x02) 1 KiB cryptographic hash precompile", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "precompile_modexp", category: "precompile", filename: "precompile-modexp.json", caseKey: "precompile/modexp/mod_odd_256b_exp_1024", description: "MODEXP (0x05) 256-byte odd modulus, 1024-bit exponent", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "precompile_bn254_pairing", category: "precompile", filename: "precompile-bn254.json", caseKey: "precompile/bn254/pairing", description: "BN254 (0x08) elliptic curve pairing check", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "precompile_bls12_381", category: "precompile", filename: "precompile-bls12-381.json", caseKey: "precompile/bls12_381/g1_add", description: "BLS12-381 (0x0b) G1 point addition (EIP-2537)", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "precompile_kzg", category: "precompile", filename: "precompile-kzg-point-evaluation.json", caseKey: "precompile/kzg_point_evaluation", description: "KZG point evaluation (0x0a, EIP-4844)", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "precompile_p256verify", category: "precompile", filename: "precompile-p256verify.json", caseKey: "precompile/p256verify", description: "P256VERIFY (0x0100, EIP-7951 Osaka secp256r1)", hardforkOverride: "OSAKA", jitEligible: false },

  // Category 4: Extended Real Mainnet Contracts (alloy-rs/evm2 v1.0.0)
  { name: "onchain_lm_v2", category: "mainnet", filename: "onchain-lm-v2.json", description: "On-chain LLM v2 inference (34 accounts, EXTCODECOPY + signed math, Cancun)", hardforkOverride: "CANCUN", jitEligible: true },
  { name: "aggregation_router_v6", category: "mainnet", filename: "aggregation_router_v6.json", description: "1inch AggregationRouterV6 (24 KB bytecode, 48 call frames)", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "universal_router", category: "mainnet", filename: "universal_router.json", description: "Uniswap Universal Router multi-call DeFi execution", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "entry_point_v0_7", category: "mainnet", filename: "entry_point_v0_7.json", description: "ERC-4337 Account Abstraction EntryPoint v0.7", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "curve_tricrypto2", category: "mainnet", filename: "curve_tricrypto2.json", description: "Curve TriCrypto2 Newton math (13 call frames)", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "balancer_vault", category: "mainnet", filename: "balancer_vault.json", description: "Balancer V2 Vault swap execution", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "succinct_staking", category: "mainnet", filename: "succinct_staking.json", description: "Succinct Staking mainnet contract execution", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "uniswap_v4_pool_manager", category: "mainnet", filename: "uniswap_v4_pool_manager.json", description: "Uniswap V4 PoolManager singleton (EIP-1153 transient storage)", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "curve_3pool", category: "mainnet", filename: "curve_3pool.json", description: "Curve 3pool swap math", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "usdt", category: "mainnet", filename: "usdt.json", description: "Mainnet Tether USDT transfer", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "univ2_router", category: "mainnet", filename: "univ2_router.json", description: "Uniswap V2 Router execution", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "airdrop", category: "mainnet", filename: "airdrop.json", description: "Mainnet batch airdrop claim", hardforkOverride: "OSAKA", jitEligible: false },
  { name: "bswap64_opt", category: "classic", filename: "bswap64_opt.json", description: "Optimized 64-bit byte-swap compute benchmark", hardforkOverride: "OSAKA", jitEligible: true },
];

const manifest = {
  schema_version: 1,
  evm2_fixture_rev: EVM2_REV,
  workloads: [],
};

for (const spec of SPECS) {
  const w = normalizeStateTest(spec);
  const outPath = path.join(WORKLOADS_DIR, `${w.name}.json`);
  fs.writeFileSync(outPath, JSON.stringify(w, null, 2) + "\n");
  manifest.workloads.push({
    name: w.name,
    category: w.category,
    hardfork: w.hardfork,
    jit_eligible: w.jit_eligible,
    source: w.source,
    description: w.description,
    file: `${w.name}.json`,
  });
  console.log(`  [ok] ${w.category.padEnd(10)} ${w.name.padEnd(22)} (${w.hardfork}, ${w.accounts.length} accts, gas=${BigInt(w.tx.gas_limit)})`);
}

for (const w of [buildArithmeticLoop(), buildMemoryLoop(), buildStorageLoop(), buildStaticcallLoop(), buildColdLargeContract(), buildUniqueKeccakLoop(), buildTransientStorageLoop(), buildDeepCallRevert(), buildCreate2DeployLoop()]) {
  const outPath = path.join(WORKLOADS_DIR, `${w.name}.json`);
  fs.writeFileSync(outPath, JSON.stringify(w, null, 2) + "\n");
  manifest.workloads.push({
    name: w.name,
    category: w.category,
    hardfork: w.hardfork,
    jit_eligible: w.jit_eligible,
    source: w.source,
    description: w.description,
    file: `${w.name}.json`,
  });
  console.log(`  [ok] ${w.category.padEnd(10)} ${w.name.padEnd(22)} (${w.hardfork}, ${w.accounts.length} accts, gas=${BigInt(w.tx.gas_limit)})`);
}

fs.writeFileSync(path.join(WORKLOADS_DIR, "manifest.json"), JSON.stringify(manifest, null, 2) + "\n");
console.log(`\nWrote ${manifest.workloads.length} canonical workloads to ${WORKLOADS_DIR}`);
