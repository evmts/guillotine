#!/usr/bin/env node
/**
 * Generates the All-Hardfork & Future-Hardfork Synthetic Benchmark Suite
 * (`bench/diversified/hardforks/`).
 *
 * Covers ALL 21 Ethereum hardforks from FRONTIER (2015) -> OSAKA (2025/2026)
 * PLUS synthetic transactions designed for future hardforks:
 *   - AMSTERDAM (Glamsterdam): EIP-2780/7843/7928 BAL-style multi-account state
 *     fanout & EIP-8037 state-creation repricing stress
 *   - BOGOTA (Hegotá): synthetic PQ/frame-tx-style verification workloads
 *
 * Every loop maintains stack invariant `[counter, acc]` (with `acc` on top)
 * and terminates with `RETURN(0, 32)` for 0-diff cross-EVM parity.
 */
import fs from "node:fs";
import path from "node:path";
import { Asm, OP, HELPER, HELPER2, makeWorkload, pad32 } from "./lib/evm-asm.mjs";

const OUT_DIR = path.resolve(import.meta.dirname, "hardforks");
fs.mkdirSync(OUT_DIR, { recursive: true });

function makeChildAdder() {
  const a = new Asm();
  a.push(0).op(OP.CALLDATALOAD).push(7).op(OP.ADD);
  a.push(0).op(OP.MSTORE);
  a.push(32).push(0).op(OP.RETURN);
  return a.toHex();
}

function makeDelegateChild() {
  const a = new Asm();
  a.push(0).op(OP.SLOAD).push(13).op(OP.ADD).op(OP.DUP1);
  a.push(0).op(OP.SSTORE);
  a.push(0).op(OP.MSTORE);
  a.push(32).push(0).op(OP.RETURN);
  return a.toHex();
}

function makeRevertingChild() {
  const a = new Asm();
  a.push(0xdeadbeefn).push(0).op(OP.MSTORE);
  a.push(32).push(0).op(OP.REVERT);
  return a.toHex();
}

// 22-byte Frontier-compatible initcode deploying a 10-byte runtime returning 42
const TINY_INITCODE_10B = 0x600a600c600039600a6000f3602a60005260206000f3n;

/** Helper emitting a clean [counter, acc] loop (no PUSH0 if usePush0=false). */
function makeLoop({ iters, seed = 1n, usePush0 = false, prologue = null, body }) {
  const a = new Asm();
  if (prologue) prologue(a);
  a.push(iters).push(seed); // stack: [counter, acc]
  a.label("loop");
  body(a); // preserves stack [counter, acc'] (DUP2 reads counter, DUP1 reads acc)
  a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
  a.op(OP.SWAP1, OP.POP).returnTop(usePush0);
  return a.toHex();
}

function buildWorkloads() {
  const childAdder = makeChildAdder();
  const delegateChild = makeDelegateChild();
  const revertChild = makeRevertingChild();
  const list = [];

  // 1. FRONTIER (Block 0)
  list.push(makeWorkload({
    name: "hf_01_frontier",
    category: "hardfork",
    hardfork: "FRONTIER",
    description: "Frontier (2015, block 0): pre-EIP-150 arithmetic, Keccak256, and SLOAD loop",
    storage: Array.from({ length: 8 }, (_, i) => [pad32(i), pad32(i * 17 + 3)]),
    code: makeLoop({
      iters: 256,
      body: (a) => {
        // [i, acc]
        a.op(OP.DUP1, OP.DUP3, OP.ADD).push(0).op(OP.MSTORE);
        a.push(32).push(0).op(OP.KECCAK256); // [i, acc, h]
        a.op(OP.SWAP1).push(3).op(OP.MUL).push(5).op(OP.ADD, OP.XOR); // [i, acc']
        a.op(OP.DUP2).push(7).op(OP.AND, OP.SLOAD, OP.ADD); // [i, acc'']
      },
    }),
    meta: { fork_era: "historical", activation_block: 0, key_eips: ["Frontier launch"] },
  }));

  // 2. HOMESTEAD (Block 1,150,000) — EIP-7 DELEGATECALL
  list.push(makeWorkload({
    name: "hf_02_homestead",
    category: "hardfork",
    hardfork: "HOMESTEAD",
    description: "Homestead (EIP-7): repeated DELEGATECALL into library mutating caller storage",
    storage: [[pad32(0), pad32(100)]],
    extraAccounts: [{ address: HELPER, balance: "0x0", nonce: 1, code: delegateChild, storage: [] }],
    code: makeLoop({
      iters: 24,
      body: (a) => {
        a.push(32).push(0).push(0).push(0).push(BigInt(HELPER)).push(100000).op(OP.DELEGATECALL, OP.POP);
        a.push(0).op(OP.MLOAD, OP.ADD);
      },
    }),
    meta: { fork_era: "historical", activation_block: 1150000, key_eips: ["EIP-2", "EIP-7", "EIP-8"] },
  }));

  // 3. DAO (Block 1,920,000)
  list.push(makeWorkload({
    name: "hf_03_dao",
    category: "hardfork",
    hardfork: "DAO",
    description: "DAO Fork (block 1,920,000): CALL + BALANCE accounting loop under Homestead/DAO rules",
    extraAccounts: [{ address: HELPER, balance: "0x12345678", nonce: 1, code: childAdder, storage: [] }],
    code: makeLoop({
      iters: 24,
      body: (a) => {
        a.push(BigInt(HELPER)).op(OP.BALANCE, OP.ADD);
        a.op(OP.DUP2).push(0).op(OP.MSTORE);
        a.push(32).push(0).push(32).push(0).push(0).push(BigInt(HELPER)).push(50000).op(OP.CALL, OP.POP);
        a.push(0).op(OP.MLOAD, OP.ADD);
      },
    }),
    meta: { fork_era: "historical", activation_block: 1920000, key_eips: ["EIP-779"] },
  }));

  // 4. TANGERINE_WHISTLE (Block 2,463,000) — EIP-150 63/64 CALL forwarding + repriced EXTCODESIZE/BALANCE
  list.push(makeWorkload({
    name: "hf_04_tangerine_whistle",
    category: "hardfork",
    hardfork: "TANGERINE_WHISTLE",
    description: "Tangerine Whistle (EIP-150): 63/64 CALL forwarding + repriced EXTCODESIZE & BALANCE",
    extraAccounts: [{ address: HELPER, balance: "0x1000", nonce: 1, code: childAdder, storage: [] }],
    code: makeLoop({
      iters: 32,
      body: (a) => {
        a.push(BigInt(HELPER)).op(OP.EXTCODESIZE, OP.ADD);
        a.push(BigInt(HELPER)).op(OP.BALANCE, OP.ADD);
        a.op(OP.DUP2).push(0).op(OP.MSTORE);
        a.push(32).push(0).push(32).push(0).push(0).push(BigInt(HELPER)).op(OP.GAS).op(OP.CALL, OP.POP);
        a.push(0).op(OP.MLOAD, OP.ADD);
      },
    }),
    meta: { fork_era: "historical", activation_block: 2463000, key_eips: ["EIP-150"] },
  }));

  // 5. SPURIOUS_DRAGON (Block 2,675,000) — EIP-160 EXP byte repricing
  list.push(makeWorkload({
    name: "hf_05_spurious_dragon",
    category: "hardfork",
    hardfork: "SPURIOUS_DRAGON",
    description: "Spurious Dragon (EIP-160/161/170): repriced multi-byte EXP loop",
    code: makeLoop({
      iters: 64,
      body: (a) => {
        a.op(OP.DUP2).push(0x10001n).op(OP.ADD).push(3).op(OP.EXP, OP.XOR);
      },
    }),
    meta: { fork_era: "historical", activation_block: 2675000, key_eips: ["EIP-155", "EIP-160", "EIP-161", "EIP-170"] },
  }));

  // 6. BYZANTIUM (Block 4,370,000) — STATICCALL, RETURNDATASIZE/COPY, REVERT
  list.push(makeWorkload({
    name: "hf_06_byzantium",
    category: "hardfork",
    hardfork: "BYZANTIUM",
    description: "Byzantium (EIP-140/211/214): STATICCALL + REVERT catch + RETURNDATASIZE/RETURNDATACOPY",
    extraAccounts: [
      { address: HELPER, balance: "0x0", nonce: 1, code: childAdder, storage: [] },
      { address: HELPER2, balance: "0x0", nonce: 1, code: revertChild, storage: [] },
    ],
    code: makeLoop({
      iters: 32,
      body: (a) => {
        a.op(OP.DUP2).push(0).op(OP.MSTORE);
        a.push(32).push(0).push(32).push(0).push(BigInt(HELPER)).op(OP.GAS).op(OP.STATICCALL, OP.POP);
        a.op(OP.RETURNDATASIZE).push(0).push(64).op(OP.RETURNDATACOPY);
        a.push(64).op(OP.MLOAD, OP.ADD);
        a.push(0).push(0).push(0).push(0).push(BigInt(HELPER2)).op(OP.GAS).op(OP.STATICCALL, OP.ISZERO, OP.ADD);
        a.op(OP.RETURNDATASIZE).push(0).push(96).op(OP.RETURNDATACOPY);
        a.push(96).op(OP.MLOAD, OP.ADD);
      },
    }),
    meta: { fork_era: "historical", activation_block: 4370000, key_eips: ["EIP-140", "EIP-196", "EIP-197", "EIP-198", "EIP-211", "EIP-214"] },
  }));

  // 7 & 8. CONSTANTINOPLE & PETERSBURG
  const constPetersburgCode = makeLoop({
    iters: 12,
    seed: 0x123456789abcdef0n,
    prologue: (a) => a.pushN(22, TINY_INITCODE_10B).push(80).op(OP.SHL).push(0).op(OP.MSTORE),
    body: (a) => {
      // Bitwise shifts (EIP-145)
      a.op(OP.DUP1).push(3).op(OP.SHL).op(OP.DUP2).push(5).op(OP.SHR, OP.XOR);
      a.op(OP.DUP2).push(2).op(OP.SAR, OP.XOR, OP.XOR);
      // CREATE2 + EXTCODEHASH
      a.op(OP.DUP2).push(22).push(0).push(0).op(OP.CREATE2);
      a.op(OP.EXTCODEHASH, OP.XOR);
      // SSTORE dirty write cycle
      a.op(OP.DUP1).push(1).op(OP.SSTORE);
      a.push(1).op(OP.SLOAD, OP.XOR);
    },
  });

  list.push(makeWorkload({
    name: "hf_07_constantinople",
    category: "hardfork",
    hardfork: "CONSTANTINOPLE",
    description: "Constantinople (EIP-145/1014/1052/1283): SHL/SHR/SAR, CREATE2, EXTCODEHASH & EIP-1283 SSTORE",
    code: constPetersburgCode,
    storage: [[pad32(1), pad32(42)]],
    meta: { fork_era: "historical", activation_block: 7280000, key_eips: ["EIP-145", "EIP-1014", "EIP-1052", "EIP-1283"] },
  }));

  list.push(makeWorkload({
    name: "hf_08_petersburg",
    category: "hardfork",
    hardfork: "PETERSBURG",
    description: "Petersburg (EIP-145/1014/1052/1716): SHL/SHR/SAR, CREATE2, EXTCODEHASH without EIP-1283",
    code: constPetersburgCode,
    storage: [[pad32(1), pad32(42)]],
    meta: { fork_era: "historical", activation_block: 7280000, key_eips: ["EIP-145", "EIP-1014", "EIP-1052", "EIP-1716"] },
  }));

  // 9 & 10. ISTANBUL & MUIR_GLACIER
  const istanbulCode = makeLoop({
    iters: 128,
    body: (a) => {
      a.op(OP.CHAINID, OP.SELFBALANCE, OP.ADD, OP.ADD);
      a.op(OP.DUP1).push(1).op(OP.SSTORE);
      a.push(1).op(OP.SLOAD, OP.XOR);
    },
  });
  list.push(makeWorkload({
    name: "hf_09_istanbul",
    category: "hardfork",
    hardfork: "ISTANBUL",
    description: "Istanbul (EIP-1344/1884/2200): CHAINID, SELFBALANCE, and EIP-2200 SSTORE net metering",
    code: istanbulCode,
    storage: [[pad32(1), pad32(99)]],
    meta: { fork_era: "historical", activation_block: 9069000, key_eips: ["EIP-152", "EIP-1108", "EIP-1344", "EIP-1884", "EIP-2028", "EIP-2200"] },
  }));
  list.push(makeWorkload({
    name: "hf_10_muir_glacier",
    category: "hardfork",
    hardfork: "MUIR_GLACIER",
    description: "Muir Glacier (EIP-2384): CHAINID, SELFBALANCE, and SSTORE workload at Muir Glacier",
    code: istanbulCode,
    storage: [[pad32(1), pad32(99)]],
    meta: { fork_era: "historical", activation_block: 9200000, key_eips: ["EIP-2384"] },
  }));

  // 11. BERLIN — EIP-2929 cold/warm SLOAD access list
  list.push(makeWorkload({
    name: "hf_11_berlin",
    category: "hardfork",
    hardfork: "BERLIN",
    description: "Berlin (EIP-2929/2930): cold vs warm SLOAD access-list state accounting",
    storage: Array.from({ length: 65 }, (_, i) => [pad32(i), pad32(i * 31 + 7)]),
    code: makeLoop({
      iters: 64,
      body: (a) => {
        a.op(OP.DUP2, OP.SLOAD, OP.ADD);
        a.push(0).op(OP.SLOAD, OP.ADD);
      },
    }),
    meta: { fork_era: "historical", activation_block: 12244000, key_eips: ["EIP-2565", "EIP-2718", "EIP-2929", "EIP-2930"] },
  }));

  // 12, 13, 14. LONDON, ARROW_GLACIER, GRAY_GLACIER
  const londonCode = makeLoop({
    iters: 32,
    body: (a) => {
      a.op(OP.BASEFEE).push(7).op(OP.ADD, OP.ADD);
      // SSTORE slot(100+i) = 0xabcdef then 0 (EIP-3529 refund cap!)
      a.push(0xabcdefn).op(OP.DUP3).push(100).op(OP.ADD, OP.SSTORE);
      a.push(0).op(OP.DUP3).push(100).op(OP.ADD, OP.SSTORE);
    },
  });
  list.push(makeWorkload({
    name: "hf_12_london",
    category: "hardfork",
    hardfork: "LONDON",
    description: "London (EIP-1559/3198/3529): BASEFEE opcode + 0->X->0 SSTORE refund-cap accounting",
    code: londonCode,
    meta: { fork_era: "historical", activation_block: 12965000, key_eips: ["EIP-1559", "EIP-3198", "EIP-3529", "EIP-3541"] },
  }));
  list.push(makeWorkload({
    name: "hf_13_arrow_glacier",
    category: "hardfork",
    hardfork: "ARROW_GLACIER",
    description: "Arrow Glacier (EIP-4345): BASEFEE + EIP-3529 refund workload",
    code: londonCode,
    meta: { fork_era: "historical", activation_block: 13773000, key_eips: ["EIP-4345"] },
  }));
  list.push(makeWorkload({
    name: "hf_14_gray_glacier",
    category: "hardfork",
    hardfork: "GRAY_GLACIER",
    description: "Gray Glacier (EIP-5133): BASEFEE + EIP-3529 refund workload",
    code: londonCode,
    meta: { fork_era: "historical", activation_block: 15050000, key_eips: ["EIP-5133"] },
  }));

  // 15. MERGE / PARIS — PREVRANDAO
  list.push(makeWorkload({
    name: "hf_15_merge",
    category: "hardfork",
    hardfork: "MERGE",
    description: "The Merge / Paris (EIP-3675/4399): PREVRANDAO entropy mixing loop",
    code: makeLoop({
      iters: 256,
      body: (a) => {
        a.op(OP.PREVRANDAO, OP.DUP3, OP.XOR).push(0).op(OP.MSTORE);
        a.push(32).push(0).op(OP.KECCAK256, OP.XOR);
      },
    }),
    meta: { fork_era: "historical", activation_block: 15537394, key_eips: ["EIP-3675", "EIP-4399"] },
  }));

  // 16. SHANGHAI — PUSH0 + Warm COINBASE
  list.push(makeWorkload({
    name: "hf_16_shanghai",
    category: "hardfork",
    hardfork: "SHANGHAI",
    description: "Shanghai (EIP-3651/3855/3860): PUSH0-dense loop + warm COINBASE balance queries",
    code: makeLoop({
      iters: 512,
      usePush0: true,
      body: (a) => {
        a.op(OP.COINBASE, OP.BALANCE, OP.PUSH0, OP.MLOAD, OP.ADD, OP.DUP3, OP.ADD, OP.DUP1, OP.PUSH0, OP.MSTORE, OP.XOR);
      },
    }),
    meta: { fork_era: "historical", activation_block: 17034870, key_eips: ["EIP-3651", "EIP-3855", "EIP-3860", "EIP-4895"] },
  }));

  // 17. CANCUN — TSTORE/TLOAD, MCOPY, BLOBBASEFEE
  list.push(makeWorkload({
    name: "hf_17_cancun",
    category: "hardfork",
    hardfork: "CANCUN",
    description: "Cancun (EIP-1153/5656/7516): TSTORE/TLOAD transient storage + MCOPY + BLOBBASEFEE",
    code: makeLoop({
      iters: 512,
      usePush0: true,
      prologue: (a) => a.push(0x1337n).op(OP.PUSH0, OP.MSTORE),
      body: (a) => {
        a.op(OP.DUP1, OP.DUP3).push(15).op(OP.AND, OP.TSTORE);
        a.op(OP.DUP2).push(15).op(OP.AND, OP.TLOAD, OP.ADD);
        a.push(32).op(OP.PUSH0).push(32).op(OP.MCOPY);
        a.op(OP.BLOBBASEFEE, OP.POP);
        a.push(32).op(OP.MLOAD, OP.XOR);
      },
    }),
    meta: { fork_era: "historical", activation_block: 19426587, key_eips: ["EIP-1153", "EIP-4788", "EIP-4844", "EIP-5656", "EIP-6780", "EIP-7516"] },
  }));

  // 18. PRAGUE — BLS12-381 G1ADD + EIP-7623 calldata floor
  list.push(makeWorkload({
    name: "hf_18_prague",
    category: "hardfork",
    hardfork: "PRAGUE",
    description: "Prague / Pectra (EIP-2537/7623/7702): BLS12-381 G1ADD precompile + 512B calldata floor",
    calldata: "0x" + "ab".repeat(512),
    code: makeLoop({
      iters: 32,
      usePush0: true,
      body: (a) => {
        a.push(128).push(256).push(256).op(OP.PUSH0).push(0x0b).op(OP.GAS).op(OP.STATICCALL, OP.ADD, OP.DUP2, OP.ADD);
      },
    }),
    meta: { fork_era: "historical", activation_block: 22431084, key_eips: ["EIP-2537", "EIP-2935", "EIP-7002", "EIP-7251", "EIP-7623", "EIP-7702"] },
  }));

  // 19. OSAKA (Current Mainnet) — CLZ (EIP-7939)
  list.push(makeWorkload({
    name: "hf_19_osaka",
    category: "hardfork",
    hardfork: "OSAKA",
    description: "Osaka / Fusaka (Current Mainnet, EIP-7939/7825/7883/7951): CLZ opcode bit-scan stress",
    code: makeLoop({
      iters: 1024,
      seed: 0x123456789abcdef1n,
      usePush0: true,
      body: (a) => {
        a.op(OP.DUP1, OP.CLZ, OP.SWAP1).push(1).op(OP.SHL, OP.XOR, OP.DUP2, OP.ADD).push(1).op(OP.OR);
      },
    }),
    meta: { fork_era: "current", activation_block: 23935694, key_eips: ["EIP-7823", "EIP-7825", "EIP-7883", "EIP-7939", "EIP-7951"] },
  }));

  // 20a. AMSTERDAM / GLAMSTERDAM (FUTURE SYNTHETIC #1)
  list.push(makeWorkload({
    name: "hf_20_amsterdam_bal_synthetic",
    category: "hardfork",
    hardfork: "AMSTERDAM",
    description: "Amsterdam / Glamsterdam (FUTURE, synthetic tx): BAL-style multi-slot state fanout + CLZ + TSTORE + MCOPY + Keccak",
    storage: Array.from({ length: 65 }, (_, i) => [pad32(i), pad32(BigInt(i) * 0x9e3779b97f4a7c15n + 1n)]),
    code: makeLoop({
      iters: 64,
      usePush0: true,
      body: (a) => {
        a.op(OP.DUP2, OP.SLOAD); // [i, acc, val]
        a.op(OP.DUP1, OP.CLZ, OP.ADD); // [i, acc, val']
        a.op(OP.DUP1, OP.DUP4, OP.TSTORE); // TSTORE(i, val')
        a.op(OP.DUP3, OP.TLOAD, OP.XOR); // [i, acc, val' ^ val']
        a.op(OP.PUSH0, OP.MSTORE);
        a.push(32).op(OP.PUSH0).push(32).op(OP.MCOPY);
        a.push(64).op(OP.PUSH0, OP.KECCAK256, OP.XOR);
      },
    }),
    meta: { fork_era: "future_synthetic", activation_block: null, key_eips: ["EIP-2780", "EIP-7843", "EIP-7928", "EIP-8037"] },
  }));

  // 20b. AMSTERDAM / GLAMSTERDAM (FUTURE SYNTHETIC #2)
  list.push(makeWorkload({
    name: "hf_20b_amsterdam_state_creation",
    category: "hardfork",
    hardfork: "AMSTERDAM",
    description: "Amsterdam / Glamsterdam (FUTURE, synthetic tx): EIP-8037 state-creation repricing stress (CREATE2 + STATICCALL + fresh SSTORE)",
    code: makeLoop({
      iters: 8,
      usePush0: true,
      prologue: (a) => a.pushN(22, TINY_INITCODE_10B).push(80).op(OP.SHL, OP.PUSH0, OP.MSTORE),
      body: (a) => {
        // [i, acc]
        a.op(OP.DUP2).push(22).op(OP.PUSH0, OP.PUSH0, OP.CREATE2); // [i, acc, addr]
        a.op(OP.DUP1, OP.EXTCODEHASH); // [i, acc, addr, codehash]
        a.push(32).push(64).op(OP.PUSH0, OP.PUSH0, OP.DUP6).op(OP.GAS).op(OP.STATICCALL, OP.POP);
        a.push(64).op(OP.MLOAD, OP.ADD); // [i, acc, addr, codehash+42]
        a.op(OP.SWAP1, OP.POP); // [i, acc, codehash+42]
        a.op(OP.DUP1, OP.DUP4).push(200).op(OP.ADD, OP.SSTORE); // SSTORE(200+i, val)
        a.op(OP.XOR); // [i, acc']
      },
    }),
    meta: { fork_era: "future_synthetic", activation_block: null, key_eips: ["EIP-2780", "EIP-7928", "EIP-8037"] },
  }));

  // 21. BOGOTA / HEGOTA (FUTURE SYNTHETIC #3)
  list.push(makeWorkload({
    name: "hf_21_bogota_pq_frame_synthetic",
    category: "hardfork",
    hardfork: "BOGOTA",
    description: "Bogotá / Hegotá (FUTURE, synthetic tx): PQ modular verify loop + transient approval + multi-frame execution",
    extraAccounts: [{ address: HELPER, balance: "0x0", nonce: 1, code: childAdder, storage: [] }],
    code: (() => {
      const PRIME = 0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47n;
      const a = new Asm();
      // Phase 1: 64-iteration PQ lattice modular verify loop [i, acc]
      a.push(64).push(0x1234567n);
      a.label("verify_loop");
      a.pushN(32, PRIME).op(OP.SWAP1).push(0xabcdef01n).op(OP.MULMOD);
      a.pushN(32, PRIME).op(OP.SWAP1).op(OP.DUP3).op(OP.ADDMOD);
      a.op(OP.DUP1, OP.CLZ, OP.XOR);
      a.op(OP.DUP1, OP.PUSH0, OP.MSTORE);
      a.push(32).op(OP.PUSH0, OP.KECCAK256, OP.XOR);
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("verify_loop");
      a.op(OP.SWAP1, OP.POP); // [acc]
      // Phase 2: transient approval + 8-frame execution loop [j, acc]
      a.push(1).op(OP.PUSH0, OP.TSTORE);
      a.push(8).op(OP.SWAP1); // [j=8, acc]
      a.label("exec_loop");
      a.op(OP.PUSH0, OP.TLOAD, OP.ISZERO).jumpiTo("done");
      a.op(OP.DUP1, OP.PUSH0, OP.MSTORE);
      a.push(32).push(32).push(32).op(OP.PUSH0).push(BigInt(HELPER)).op(OP.GAS).op(OP.STATICCALL, OP.POP);
      a.push(32).op(OP.MLOAD, OP.ADD);
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("exec_loop");
      a.label("done");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
    meta: { fork_era: "future_synthetic", activation_block: null, key_eips: ["EIP-8141", "EIP-8250", "EIP-8288"] },
  }));

  return list;
}

const workloads = buildWorkloads();
const manifest = {
  schema_version: 1,
  suite: "hardforks",
  tier: 2,
  generated_at: new Date().toISOString(),
  count: workloads.length,
  workloads: [],
};

for (const w of workloads) {
  const file = `${w.name}.json`;
  fs.writeFileSync(path.join(OUT_DIR, file), JSON.stringify(w, null, 2) + "\n");
  manifest.workloads.push({
    name: w.name,
    category: w.category,
    hardfork: w.hardfork,
    fork_era: w.fork_era,
    activation_block: w.activation_block,
    key_eips: w.key_eips,
    description: w.description,
    file,
  });
}

fs.writeFileSync(path.join(OUT_DIR, "manifest.json"), JSON.stringify(manifest, null, 2) + "\n");
console.log(`Generated ${workloads.length} hardfork workloads in ${OUT_DIR}`);
