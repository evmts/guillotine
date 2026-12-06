#!/usr/bin/env node
/**
 * Generates the Creative Diagnostic, One-Off & Serverless Cold-Start Suite
 * (`bench/diversified/diagnostics/`).
 *
 * Designed for breadth and single-subsystem isolation (Tier 3):
 *   - Serverless / From-Scratch Cold Initialization (empty init, 1-tx ETH transfer,
 *     1-tx cold minimal call, 1-tx cold ERC-20 style call, cold 24KB EIP-170 scan)
 *   - Bytecode Analysis Pathologies (24KB JUMPDEST-dense vs 24KB PUSH32 fake-0x5B sled)
 *   - Memory & Copy Pathologies (linear 64KB, quadratic 512KB, sparse offset, overlapping MCOPY, 16KB CALLDATACOPY)
 *   - State Journal / Snapshot / Revert Rollback (64-deep nested dirty SSTORE revert,
 *     100-slot flat dirty SSTORE revert, 64-deep TSTORE revert, caught subcall OOG)
 *   - Call Frame & Creation Stress (512-deep recursion, 200x Multicall3 fanout,
 *     8-hop DELEGATECALL diamond proxy, 32x CREATE2 EIP-1167 minimal proxies)
 *   - Storage / Hashing / Logs / Precompiles / Stack / Dispatcher (cold vs warm SLOAD,
 *     unique vs repeated 64B Keccak, 4KB Keccak, unaligned Keccak, SSTORE refund cycle,
 *     LOG0..LOG4 bloom burst, 64-selector binary search, DUP16/SWAP16 churn,
 *     16KB IDENTITY precompile, cold account metadata sweep, CODECOPY introspection)
 */
import fs from "node:fs";
import path from "node:path";
import { Asm, OP, HELPER, HELPER2, makeWorkload, pad32 } from "./lib/evm-asm.mjs";

const OUT_DIR = path.resolve(import.meta.dirname, "diagnostics");
fs.mkdirSync(OUT_DIR, { recursive: true });

// Minimal runtime returning 42 (10 bytes: PUSH1 42 PUSH0 MSTORE PUSH1 32 PUSH0 RETURN)
const RET_42_HEX = "0x602a5f5260205ff3";

// Initcode deploying RET_42 (18 bytes: 10-byte deployer + 8-byte runtime)
// PUSH1 8 PUSH1 10 PUSH0 CODECOPY PUSH1 8 PUSH0 RETURN + 602a5f5260205ff3
const DEPLOY_RET42_INIT = 0x6008600a5f3960085ff3602a5f5260205ff3n; // 18 bytes

function buildDiagnostics() {
  const list = [];
  const add = (w) => list.push(w);

  // =========================================================================
  // 1. SERVERLESS / FROM-SCRATCH INITIALIZATION & COLD-START DIAGNOSTICS
  // =========================================================================

  // 1a. Empty VM Cold Initialization (timed with --mode init AND --mode cold)
  add(makeWorkload({
    name: "diag_01_serverless_empty_init",
    category: "diagnostic_serverless",
    description: "Serverless cold-boot: from-scratch EVM initialization & teardown (zero contract work)",
    code: "0x60015f5260205ff3",
    meta: { diag_group: "serverless_cold_start", measure_modes: ["init", "cold", "warm"], process_spawn: true },
  }));

  // 1b. Serverless Cold-Boot + Single Plain ETH Transfer (EOA -> EOA, 21,000 gas)
  add(makeWorkload({
    name: "diag_02_serverless_eth_transfer",
    category: "diagnostic_serverless",
    description: "Serverless cold-boot + single plain 21,000-gas ETH transfer (empty target code)",
    code: "0x",
    value: "0x1",
    meta: { diag_group: "serverless_cold_start", measure_modes: ["cold", "warm"], process_spawn: true },
  }));

  // 1c. Serverless Cold-Boot + Single Minimal Contract Call (PUSH1 42 RETURN)
  add(makeWorkload({
    name: "diag_03_serverless_tiny_contract",
    category: "diagnostic_serverless",
    description: "Serverless cold-boot + single 8-byte contract execution (startup + dispatch floor)",
    code: RET_42_HEX,
    meta: { diag_group: "serverless_cold_start", measure_modes: ["cold", "warm"], process_spawn: true },
  }));

  // 1d. Serverless Cold-Boot + Single Cold ERC-20 Transfer Simulation (mapping hash + SLOAD + 2x SSTORE + LOG3)
  {
    const a = new Asm();
    // Simulate realistic 1-shot ERC-20 transfer(to, amount) on a cold EVM instance
    a.op(OP.CALLER, OP.PUSH0, OP.MSTORE).push(1).push(0x20).op(OP.MSTORE);
    a.push(0x40).op(OP.PUSH0, OP.KECCAK256); // [fromSlot]
    a.op(OP.DUP1, OP.SLOAD); // [fromSlot, bal]
    a.push(1000).op(OP.ADD).push(50).op(OP.SWAP1, OP.SUB); // [fromSlot, newBal]
    a.op(OP.SWAP1, OP.SSTORE);
    a.push(BigInt(HELPER)).op(OP.PUSH0, OP.MSTORE).push(1).push(0x20).op(OP.MSTORE);
    a.push(0x40).op(OP.PUSH0, OP.KECCAK256); // [toSlot]
    a.op(OP.DUP1, OP.SLOAD).push(50).op(OP.ADD, OP.SWAP1, OP.SSTORE);
    // Emit Transfer(from, to, 50) LOG3
    a.push(50).op(OP.PUSH0, OP.MSTORE);
    a.push(BigInt(HELPER)).op(OP.CALLER);
    a.pushN(32, 0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3efn);
    a.push(32).op(OP.PUSH0, OP.LOG3);
    a.push(1).returnTop(true);
    add(makeWorkload({
      name: "diag_04_serverless_cold_erc20_tx",
      category: "diagnostic_serverless",
      description: "Serverless cold-boot + 1 cold ERC-20 transfer (2x mapping keccak, 2x SLOAD/SSTORE, LOG3)",
      code: a.toHex(),
      meta: { diag_group: "serverless_cold_start", measure_modes: ["cold", "warm"], process_spawn: true },
    }));
  }

  // 1e. Serverless Cold-Boot + 24KB EIP-170 Max-Size Contract Analysis (1 op executed after full scan!)
  {
    // Prefix executes immediately and returns 0x24000; trailing ~24,550 bytes are realistic mixed opcodes
    const a = new Asm();
    a.push(0x6000).returnTop(true); // 9 bytes!
    // Fill to 24,576 bytes with realistic Solidity-like mix (JUMPDESTs, PUSH1..PUSH4, ADD, MLOAD, etc.)
    const pattern = [
      OP.JUMPDEST, OP.PUSH1, 0x40, OP.MLOAD, OP.DUP1, OP.PUSH1, 0x20, OP.ADD,
      OP.PUSH1, 0x40, OP.MSTORE, OP.PUSH4, 0xde, 0xad, 0xbe, 0xef, OP.EQ, OP.PUSH2, 0x00, 0x10, OP.JUMPI,
    ];
    while (a.pc + pattern.length < 24576) {
      a.op(...pattern);
    }
    while (a.pc < 24576) a.op(OP.STOP);
    add(makeWorkload({
      name: "diag_05_serverless_cold_24kb_scan",
      category: "diagnostic_analysis",
      description: "Cold bytecode analysis latency: 24KB EIP-170 max-size contract that returns on instruction 1",
      code: a.toHex(),
      meta: { diag_group: "bytecode_analysis", measure_modes: ["cold", "warm"] },
    }));
  }

  // =========================================================================
  // 2. BYTECODE ANALYSIS & JUMPDEST TABLE PATHOLOGIES
  // =========================================================================

  // 2a. 24KB JUMPDEST-Dense Contract (every byte after header is 0x5B JUMPDEST)
  {
    const a = new Asm();
    a.push(0x5b5b).returnTop(true);
    while (a.pc < 24576) a.op(OP.JUMPDEST);
    add(makeWorkload({
      name: "diag_06_jumpdest_dense_24kb",
      category: "diagnostic_analysis",
      description: "Bytecode analyzer stress: 24KB wall of 0x5B JUMPDESTs (worst-case jump-table insertion)",
      code: a.toHex(),
      meta: { diag_group: "bytecode_analysis", measure_modes: ["cold", "warm"] },
    }));
  }

  // 2b. 24KB PUSH32 Fake-JUMPDEST Sled (744x PUSH32 filled with 0x5B bytes — tests scanner immediate skip)
  {
    const a = new Asm();
    a.push(0x7f5b).returnTop(true);
    while (a.pc + 33 <= 24576) {
      a.op(OP.PUSH32);
      for (let k = 0; k < 32; k++) a.op(0x5b);
    }
    while (a.pc < 24576) a.op(OP.STOP);
    add(makeWorkload({
      name: "diag_07_push32_fake_jumpdest_24kb",
      category: "diagnostic_analysis",
      description: "Bytecode analyzer stress: 24KB of PUSH32 immediates filled with fake 0x5B JUMPDEST bytes",
      code: a.toHex(),
      meta: { diag_group: "bytecode_analysis", measure_modes: ["cold", "warm"] },
    }));
  }

  // =========================================================================
  // 3. MEMORY EXPANSION & COPY DIAGNOSTICS
  // =========================================================================

  // 3a. Linear Memory Expansion 0 -> 64KB (2048 words)
  {
    const a = new Asm();
    a.push(0).push(0); // [acc, off]
    a.label("loop");
    a.op(OP.DUP1, OP.DUP1, OP.MSTORE);
    a.op(OP.DUP1, OP.MLOAD, OP.SWAP2, OP.XOR, OP.SWAP1);
    a.push(32).op(OP.ADD);
    a.op(OP.DUP1).push(65536).op(OP.LT).jumpiTo("loop");
    a.op(OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_08_memory_linear_64kb",
      category: "diagnostic_memory",
      description: "Memory expansion diagnostic: linear word-by-word MSTORE/MLOAD growth from 0 to 64 KiB",
      code: a.toHex(),
      meta: { diag_group: "memory", measure_modes: ["cold", "warm"] },
    }));
  }

  // 3b. Quadratic Memory Expansion Jump (0 -> 512KB in one shot)
  {
    const a = new Asm();
    a.push(0x12345678n).push(524256).op(OP.MSTORE);
    a.push(524256).op(OP.MLOAD, OP.MSIZE, OP.ADD).returnTop(true);
    add(makeWorkload({
      name: "diag_09_memory_quadratic_512kb",
      category: "diagnostic_memory",
      description: "Memory expansion diagnostic: single cold jump to 512 KiB (quadratic gas + zero-page alloc)",
      code: a.toHex(),
      meta: { diag_group: "memory", measure_modes: ["cold", "warm"] },
    }));
  }

  // 3c. Large & Overlapping MCOPY (32KB forward + overlapping backward shifts)
  {
    const a = new Asm();
    a.push(0xdeadbeefcafebaben).push(0).op(OP.MSTORE);
    a.push(0x1122334455667788n).push(16352).op(OP.MSTORE);
    a.push(64); // 64 iterations
    a.label("loop");
    // Forward 16KB copy 0 -> 16384, then overlapping shift 16384 -> 16385 (memmove semantics!)
    a.push(16384).op(OP.PUSH0).push(16384).op(OP.MCOPY);
    a.push(16384).push(16384).push(16385).op(OP.MCOPY);
    a.push(16384).push(16385).op(OP.PUSH0).op(OP.MCOPY);
    a.push(1).op(OP.SWAP1, OP.SUB, OP.DUP1).jumpiTo("loop");
    a.op(OP.POP);
    a.push(16352).op(OP.MLOAD).push(0).op(OP.MLOAD, OP.XOR).returnTop(true);
    add(makeWorkload({
      name: "diag_10_mcopy_overlapping_16kb",
      category: "diagnostic_memory",
      description: "Memory copy diagnostic: 64x 16 KiB MCOPY including overlapping memmove offsets",
      code: a.toHex(),
      meta: { diag_group: "memory", measure_modes: ["warm"] },
    }));
  }

  // 3d. 16KB CALLDATACOPY + Keccak Sweep
  {
    const a = new Asm();
    a.push(32).push(1); // [i, acc]
    a.label("loop");
    a.op(OP.CALLDATASIZE, OP.PUSH0, OP.PUSH0, OP.CALLDATACOPY);
    a.op(OP.CALLDATASIZE, OP.PUSH0, OP.KECCAK256, OP.XOR);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_11_calldatacopy_16kb",
      category: "diagnostic_memory",
      description: "Calldata diagnostic: 32x 16 KiB CALLDATACOPY + full-buffer Keccak256",
      code: a.toHex(),
      calldata: "0x" + "7e".repeat(16384),
      meta: { diag_group: "memory", measure_modes: ["warm"] },
    }));
  }

  // =========================================================================
  // 4. STATE JOURNAL, SNAPSHOT & REVERT ROLLBACK DIAGNOSTICS
  // =========================================================================

  // 4a. 100 Dirty SSTOREs + Subcall REVERT Rollback (flat journal unwind stress!)
  {
    const child = new Asm();
    child.push(100);
    child.label("sloop");
    child.op(OP.DUP1).push(0xabcdefn).op(OP.ADD, OP.DUP2, OP.SSTORE);
    child.push(1).op(OP.SWAP1, OP.SUB, OP.DUP1).jumpiTo("sloop");
    child.op(OP.POP);
    child.push(0xbad1n).op(OP.PUSH0, OP.MSTORE).push(32).op(OP.PUSH0, OP.REVERT);

    const a = new Asm();
    a.push(6).push(0); // [i, acc]
    a.label("loop");
    a.push(32).op(OP.PUSH0, OP.PUSH0, OP.PUSH0, OP.PUSH0).push(BigInt(HELPER)).op(OP.GAS).op(OP.CALL);
    a.op(OP.ISZERO, OP.ADD);
    a.op(OP.PUSH0, OP.MLOAD, OP.ADD);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_12_revert_100_dirty_sstores",
      category: "diagnostic_state_journal",
      description: "State journal rollback: 6x subcalls each dirtying 100 storage slots then REVERTing",
      code: a.toHex(),
      extraAccounts: [{ address: HELPER, balance: "0x0", nonce: 1, code: child.toHex(), storage: [] }],
      meta: { diag_group: "state_journal", measure_modes: ["warm"] },
    }));
  }

  // 4b. 64-Deep Nested CALL Dirty SSTORE + REVERT Cascade
  {
    // Recursive contract: calldata[0..32] = depth. Writes slot[depth]=depth+1, recurses depth-1, reverts at depth==1!
    const rec = new Asm();
    rec.op(OP.PUSH0, OP.CALLDATALOAD); // [d]
    rec.op(OP.DUP1).push(1).op(OP.ADD, OP.DUP2, OP.SSTORE); // SSTORE(d, d+1)
    rec.op(OP.DUP1).push(1).op(OP.EQ).jumpiTo("base_revert");
    rec.push(1).op(OP.SWAP1, OP.SUB).op(OP.PUSH0, OP.MSTORE);
    rec.push(32).push(32).push(32).op(OP.PUSH0, OP.PUSH0).op(OP.ADDRESS).op(OP.GAS).op(OP.CALL);
    rec.push(32).op(OP.MLOAD, OP.ADD).op(OP.PUSH0, OP.MSTORE);
    rec.push(32).op(OP.PUSH0, OP.REVERT);
    rec.label("base_revert");
    rec.op(OP.PUSH0, OP.MSTORE).push(32).op(OP.PUSH0, OP.REVERT);

    const a = new Asm();
    a.push(64).op(OP.PUSH0, OP.MSTORE);
    a.push(32).push(32).push(32).op(OP.PUSH0, OP.PUSH0).push(BigInt(HELPER)).op(OP.GAS).op(OP.CALL, OP.ISZERO);
    a.push(32).op(OP.MLOAD, OP.ADD).returnTop(true);
    add(makeWorkload({
      name: "diag_13_revert_64_nested_frames",
      category: "diagnostic_state_journal",
      description: "State journal rollback: 64-deep nested CALL chain each dirtying storage then unwinding via REVERT",
      code: a.toHex(),
      extraAccounts: [{ address: HELPER, balance: "0x0", nonce: 1, code: rec.toHex(), storage: [] }],
      meta: { diag_group: "state_journal", measure_modes: ["warm"] },
    }));
  }

  // 4c. 64-Deep Nested Transient Storage (TSTORE) Revert Rollback
  {
    const rec = new Asm();
    rec.op(OP.PUSH0, OP.CALLDATALOAD);
    rec.op(OP.DUP1).push(0x99).op(OP.ADD, OP.DUP2, OP.TSTORE);
    rec.op(OP.DUP1).push(1).op(OP.EQ).jumpiTo("base_rev");
    rec.push(1).op(OP.SWAP1, OP.SUB).op(OP.PUSH0, OP.MSTORE);
    rec.push(32).push(32).push(32).op(OP.PUSH0, OP.PUSH0).op(OP.ADDRESS).op(OP.GAS).op(OP.CALL);
    rec.op(OP.PUSH0, OP.TLOAD, OP.ADD).op(OP.PUSH0, OP.MSTORE);
    rec.push(32).op(OP.PUSH0, OP.REVERT);
    rec.label("base_rev");
    rec.op(OP.PUSH0, OP.MSTORE).push(32).op(OP.PUSH0, OP.REVERT);

    const a = new Asm();
    a.push(4);
    a.label("loop");
    a.push(64).op(OP.PUSH0, OP.MSTORE);
    a.push(32).push(32).push(32).op(OP.PUSH0, OP.PUSH0).push(BigInt(HELPER)).op(OP.GAS).op(OP.CALL, OP.POP);
    a.push(1).op(OP.SWAP1, OP.SUB, OP.DUP1).jumpiTo("loop");
    a.op(OP.POP).push(32).op(OP.MLOAD).push(1).op(OP.ADD).returnTop(true);
    add(makeWorkload({
      name: "diag_14_tstore_revert_64_deep",
      category: "diagnostic_state_journal",
      description: "Transient journal rollback: 4x 64-deep nested TSTORE frames reverting cleanly",
      code: a.toHex(),
      extraAccounts: [{ address: HELPER, balance: "0x0", nonce: 1, code: rec.toHex(), storage: [] }],
      meta: { diag_group: "state_journal", measure_modes: ["warm"] },
    }));
  }

  // 4d. Caught Subcall Out-of-Gas (OOG) Rollback
  {
    const oogChild = new Asm();
    oogChild.push(1).op(OP.PUSH0, OP.SSTORE);
    oogChild.label("burn");
    oogChild.push(1).op(OP.DUP1, OP.ADD, OP.POP).jumpTo("burn");

    const a = new Asm();
    a.push(0).push(32); // 32 subcalls each given 30,000 gas -> burn to OOG -> caught!
    a.label("loop");
    a.op(OP.PUSH0, OP.PUSH0, OP.PUSH0, OP.PUSH0, OP.PUSH0).push(BigInt(HELPER)).push(30000).op(OP.CALL, OP.ISZERO);
    a.op(OP.SWAP2, OP.ADD, OP.SWAP1);
    a.push(1).op(OP.SWAP1, OP.SUB, OP.DUP1).jumpiTo("loop");
    a.op(OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_15_oog_subcall_catch",
      category: "diagnostic_state_journal",
      description: "OOG rollback diagnostic: 32x subcalls dirtying storage then hitting Out-Of-Gas and unwinding",
      code: a.toHex(),
      extraAccounts: [{ address: HELPER, balance: "0x0", nonce: 1, code: oogChild.toHex(), storage: [] }],
      meta: { diag_group: "state_journal", measure_modes: ["warm"] },
    }));
  }

  // =========================================================================
  // 5. CALL-FRAME STACK, FANOUT, PROXY & DEPLOYMENT DIAGNOSTICS
  // =========================================================================

  // 5a. 512-Deep Recursive STATICCALL Chain
  {
    const rec = new Asm();
    rec.op(OP.PUSH0, OP.CALLDATALOAD);
    rec.op(OP.DUP1, OP.ISZERO).jumpiTo("done");
    rec.push(1).op(OP.SWAP1, OP.SUB, OP.PUSH0, OP.MSTORE);
    rec.push(32).push(32).push(32).op(OP.PUSH0).op(OP.ADDRESS).op(OP.GAS).op(OP.STATICCALL, OP.POP);
    rec.push(32).op(OP.MLOAD).push(1).op(OP.ADD).returnTop(true);
    rec.label("done");
    rec.op(OP.POP).push(1).returnTop(true);

    const a = new Asm();
    a.push(512).op(OP.PUSH0, OP.MSTORE);
    a.push(32).push(32).push(32).op(OP.PUSH0).push(BigInt(HELPER)).op(OP.GAS).op(OP.STATICCALL, OP.POP);
    a.push(32).op(OP.MLOAD).returnTop(true);
    add(makeWorkload({
      name: "diag_16_call_depth_512",
      category: "diagnostic_calls",
      description: "Call-frame stack stress: 512-deep recursive STATICCALL chain",
      code: a.toHex(),
      extraAccounts: [{ address: HELPER, balance: "0x0", nonce: 1, code: rec.toHex(), storage: [] }],
      meta: { diag_group: "call_frames", measure_modes: ["warm"] },
    }));
  }

  // 5b. 200x Shallow High-Fanout Subcalls (Multicall3 pattern!)
  {
    const a = new Asm();
    a.push(200).push(0); // [i, acc]
    a.label("loop");
    a.push(32).op(OP.PUSH0, OP.PUSH0, OP.PUSH0).push(BigInt(HELPER)).op(OP.GAS).op(OP.STATICCALL, OP.POP);
    a.op(OP.PUSH0, OP.MLOAD, OP.ADD);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_17_multicall_fanout_200",
      category: "diagnostic_calls",
      description: "High-fanout dispatch: 200x sequential shallow STATICCALLs (Multicall3 frame overhead)",
      code: a.toHex(),
      extraAccounts: [{ address: HELPER, balance: "0x0", nonce: 1, code: RET_42_HEX, storage: [] }],
      meta: { diag_group: "call_frames", measure_modes: ["warm"] },
    }));
  }

  // 5c. 8-Hop Nested DELEGATECALL Diamond Proxy Chain
  {
    const hops = [];
    const baseAddr = 0x4444444444444444444444444444444444440000n;
    for (let h = 0; h < 8; h++) {
      const addr = "0x" + (baseAddr + BigInt(h)).toString(16).padStart(40, "0");
      if (h === 7) {
        const leaf = new Asm();
        leaf.op(OP.PUSH0, OP.SLOAD).push(1).op(OP.ADD, OP.DUP1, OP.PUSH0, OP.SSTORE).returnTop(true);
        hops.push({ address: addr, balance: "0x0", nonce: 1, code: leaf.toHex(), storage: [] });
      } else {
        const next = baseAddr + BigInt(h + 1);
        const hop = new Asm();
        hop.push(32).op(OP.PUSH0, OP.PUSH0, OP.PUSH0).push(next).op(OP.GAS).op(OP.DELEGATECALL, OP.POP);
        hop.push(32).op(OP.PUSH0, OP.RETURN);
        hops.push({ address: addr, balance: "0x0", nonce: 1, code: hop.toHex(), storage: [] });
      }
    }
    const a = new Asm();
    a.push(32).push(0); // [i, acc]
    a.label("loop");
    a.push(32).op(OP.PUSH0, OP.PUSH0, OP.PUSH0).push(baseAddr).op(OP.GAS).op(OP.DELEGATECALL, OP.POP);
    a.op(OP.PUSH0, OP.MLOAD, OP.ADD);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_18_delegatecall_8hop_diamond",
      category: "diagnostic_calls",
      description: "Proxy dispatch diagnostic: 32x invocations through an 8-hop DELEGATECALL diamond chain",
      code: a.toHex(),
      extraAccounts: hops,
      meta: { diag_group: "call_frames", measure_modes: ["warm"] },
    }));
  }

  // 5d. 32x CREATE2 Minimal-Contract Deployments + Immediate STATICCALL
  {
    const a = new Asm();
    a.pushN(18, DEPLOY_RET42_INIT).push(112).op(OP.SHL).op(OP.PUSH0, OP.MSTORE);
    a.push(32).push(0); // [i, acc]
    a.label("loop");
    a.op(OP.DUP2).push(18).op(OP.PUSH0, OP.PUSH0, OP.CREATE2); // [i, acc, deployed]
    a.push(32).push(64).op(OP.PUSH0, OP.PUSH0, OP.DUP5).op(OP.GAS).op(OP.STATICCALL, OP.POP);
    a.op(OP.POP); // drop deployed addr
    a.push(64).op(OP.MLOAD, OP.ADD);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_19_create2_deploy_and_call_32",
      category: "diagnostic_calls",
      description: "Contract creation diagnostic: 32x CREATE2 deployments + immediate cold STATICCALL",
      code: a.toHex(),
      meta: { diag_group: "creation", measure_modes: ["warm"] },
    }));
  }

  // =========================================================================
  // 6. KECCAK, LOGS, STORAGE, PRECOMPILES, STACK & DISPATCHER DIAGNOSTICS
  // =========================================================================

  // 6a. 2,000 Unique 64-Byte Keccak Hashes (Cache-Defeating!)
  {
    const a = new Asm();
    a.push(2000).push(0x123456789abcdef1n); // [i, acc]
    a.label("loop");
    a.op(OP.DUP1, OP.PUSH0, OP.MSTORE, OP.DUP2).push(32).op(OP.MSTORE);
    a.push(64).op(OP.PUSH0, OP.KECCAK256, OP.XOR);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_20_keccak_64b_unique_2000",
      category: "diagnostic_crypto",
      description: "Keccak cache-defeating diagnostic: 2,000 strictly unique 64-byte preimages (0% cache hits)",
      code: a.toHex(),
      meta: { diag_group: "crypto", measure_modes: ["warm"] },
    }));
  }

  // 6b. 2,000 Repeated 64-Byte Keccak Hashes (Cache-Hit Upper Bound vs diag_20!)
  {
    const a = new Asm();
    a.push(0xdeadbeefn).op(OP.PUSH0, OP.MSTORE).push(0x1337n).push(32).op(OP.MSTORE);
    a.push(2000).push(0); // [i, acc]
    a.label("loop");
    a.push(64).op(OP.PUSH0, OP.KECCAK256, OP.XOR);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_21_keccak_64b_repeated_2000",
      category: "diagnostic_crypto",
      description: "Keccak cache-hit diagnostic: 2,000 identical 64-byte preimages (isolates Keccak cache impact)",
      code: a.toHex(),
      meta: { diag_group: "crypto", measure_modes: ["warm"] },
    }));
  }

  // 6c. 64x Large 4 KiB Keccak Hashes (Multi-Permutation Sponge Throughput)
  {
    const a = new Asm();
    a.push(0xfeedfacecafebaben).push(4064).op(OP.MSTORE);
    a.push(64).push(1); // [i, acc]
    a.label("loop");
    a.op(OP.DUP1, OP.PUSH0, OP.MSTORE);
    a.push(4096).op(OP.PUSH0, OP.KECCAK256, OP.XOR);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_22_keccak_4kb_large_64",
      category: "diagnostic_crypto",
      description: "Keccak sponge diagnostic: 64x 4 KiB multi-block Keccak256 hashes (bypasses small-input caches)",
      code: a.toHex(),
      meta: { diag_group: "crypto", measure_modes: ["warm"] },
    }));
  }

  // 6d. 200x LOG0..LOG4 Event & Bloom Emission Burst
  {
    const a = new Asm();
    a.push(0x11223344n).op(OP.PUSH0, OP.MSTORE).push(0x55667788n).push(32).op(OP.MSTORE);
    a.push(50); // 50 * 4 = 200 logs (LOG0, LOG1, LOG2, LOG4)
    a.label("loop");
    a.push(64).op(OP.PUSH0, OP.LOG0);
    a.op(OP.DUP1).push(64).op(OP.PUSH0, OP.LOG1);
    a.op(OP.DUP1).push(0xaa).push(64).op(OP.PUSH0, OP.LOG2);
    a.op(OP.DUP1).push(0xbb).push(0xcc).push(0xdd).push(64).op(OP.PUSH0, OP.LOG4);
    a.push(1).op(OP.SWAP1, OP.SUB, OP.DUP1).jumpiTo("loop");
    a.op(OP.POP).push(200).returnTop(true);
    add(makeWorkload({
      name: "diag_23_logs_bloom_burst_200",
      category: "diagnostic_logs",
      description: "Log emission diagnostic: 200x mixed LOG0/LOG1/LOG2/LOG4 with 64-byte payloads",
      code: a.toHex(),
      meta: { diag_group: "logs", measure_modes: ["warm"] },
    }));
  }

  // 6e. 256 Distinct Cold SLOADs (EIP-2929 Access-List Insertion + DB Lookup)
  {
    const a = new Asm();
    a.push(256).push(0); // [i, acc]
    a.label("loop");
    a.op(OP.DUP2, OP.SLOAD, OP.ADD);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_24_sload_cold_256",
      category: "diagnostic_storage",
      description: "Storage access-list diagnostic: 256 distinct cold SLOADs (EIP-2929 cold table + DB lookup)",
      code: a.toHex(),
      storage: Array.from({ length: 257 }, (_, i) => [pad32(i), pad32(i * 19 + 3)]),
      meta: { diag_group: "storage", measure_modes: ["cold", "warm"] },
    }));
  }

  // 6f. 2,048 Warm Repeated SLOADs (Warm Access-List Fast Path)
  {
    const a = new Asm();
    a.push(2048).push(0); // [i, acc]
    a.label("loop");
    a.op(OP.DUP2).push(7).op(OP.AND, OP.SLOAD, OP.ADD);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_25_sload_warm_2048",
      category: "diagnostic_storage",
      description: "Storage fast-path diagnostic: 2,048 warm SLOAD hits across 8 hot slots",
      code: a.toHex(),
      storage: Array.from({ length: 8 }, (_, i) => [pad32(i), pad32(i * 101 + 7)]),
      meta: { diag_group: "storage", measure_modes: ["warm"] },
    }));
  }

  // 6g. SSTORE 0 -> X -> 0 Refund Accounting & EIP-3529 Cap
  {
    const a = new Asm();
    a.push(64);
    a.label("loop");
    a.op(OP.DUP1).push(1000).op(OP.ADD); // slot = 1000 + i
    a.op(OP.DUP1).push(0x123456n).op(OP.SWAP1, OP.SSTORE);
    a.push(0).op(OP.SWAP1, OP.SSTORE);
    a.push(1).op(OP.SWAP1, OP.SUB, OP.DUP1).jumpiTo("loop");
    a.op(OP.POP).push(64).returnTop(true);
    add(makeWorkload({
      name: "diag_26_sstore_refund_cycle_64",
      category: "diagnostic_storage",
      description: "Gas refund diagnostic: 64x SSTORE (0 -> X -> 0) dirty refund + EIP-3529 cap accounting",
      code: a.toHex(),
      meta: { diag_group: "storage", measure_modes: ["warm"] },
    }));
  }

  // 6h. Deep DUP16 / SWAP16 Register-Pressure Stack Churn
  {
    const b = new Asm();
    b.push(512);
    for (let k = 1; k <= 15; k++) b.push(k * 13 + 1); // [cnt, v1..v15] (16 items total; cnt is at DUP16 / SWAP15!)
    b.label("loop");
    for (let u = 0; u < 8; u++) {
      // DUP15 (+1) -> SWAP14 -> DUP13 (+1) -> SWAP12 -> ADD (-1) -> XOR (-1) -> back to 16 items!
      b.op(OP.DUP15, OP.SWAP14, OP.DUP13, OP.SWAP12, OP.ADD, OP.XOR);
    }
    b.op(OP.SWAP15).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP15, OP.DUP16).jumpiTo("loop");
    for (let k = 0; k < 14; k++) b.op(OP.ADD);
    b.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_27_stack_churn_dup16_swap16",
      category: "diagnostic_stack",
      description: "Stack-window stress: deep DUP13..DUP16 / SWAP12..SWAP15 register pressure loop",
      code: b.toHex(),
      meta: { diag_group: "stack", measure_modes: ["warm"] },
    }));
  }

  // 6i. 0x04 IDENTITY Precompile Dispatch & 16 KiB Copy Overhead
  {
    const a = new Asm();
    a.push(0x1122334455667788n).op(OP.PUSH0, OP.MSTORE);
    a.push(0x99aabbccddeeff00n).push(16352).op(OP.MSTORE);
    a.push(64);
    a.label("loop");
    a.push(16384).push(16384).push(16384).op(OP.PUSH0).push(4).op(OP.GAS).op(OP.STATICCALL, OP.POP);
    a.push(1).op(OP.SWAP1, OP.SUB, OP.DUP1).jumpiTo("loop");
    a.op(OP.POP).push(16384).op(OP.MLOAD).push(32736).op(OP.MLOAD, OP.XOR).returnTop(true);
    add(makeWorkload({
      name: "diag_28_precompile_identity_16kb",
      category: "diagnostic_precompile",
      description: "Precompile dispatch diagnostic: 64x 0x04 IDENTITY precompile copying 16 KiB buffers",
      code: a.toHex(),
      meta: { diag_group: "precompile", measure_modes: ["warm"] },
    }));
  }

  // 6j. Cold Account Metadata Sweep (BALANCE + EXTCODESIZE + EXTCODEHASH across 64 distinct cold addresses)
  {
    const extra = [];
    const base = 0x5555000000000000000000000000000000000000n;
    for (let i = 0; i < 64; i++) {
      extra.push({
        address: "0x" + (base + BigInt(i)).toString(16).padStart(40, "0"),
        balance: "0x" + ((i + 1) * 1000).toString(16),
        nonce: 1,
        code: RET_42_HEX,
        storage: [],
      });
    }
    const a = new Asm();
    a.push(64).push(0); // [i, acc]
    a.label("loop");
    a.op(OP.DUP2).push(base - 1n).op(OP.ADD); // [i, acc, addr]
    a.op(OP.DUP1, OP.BALANCE); // [i, acc, addr, bal]
    a.op(OP.DUP2, OP.EXTCODESIZE, OP.ADD); // [i, acc, addr, bal+sz]
    a.op(OP.SWAP1, OP.EXTCODEHASH, OP.XOR, OP.XOR); // [i, acc']
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    add(makeWorkload({
      name: "diag_29_cold_account_metadata_64",
      category: "diagnostic_state",
      description: "Cold account lookup diagnostic: BALANCE + EXTCODESIZE + EXTCODEHASH across 64 distinct cold contracts",
      code: a.toHex(),
      extraAccounts: extra,
      meta: { diag_group: "state_access", measure_modes: ["cold", "warm"] },
    }));
  }

  // 6k. CODECOPY Self-Introspection + Keccak (4 KiB bytecode copy loop)
  {
    const a = new Asm();
    a.push(64).push(0); // [i, acc]
    a.label("loop");
    a.op(OP.CODESIZE, OP.PUSH0, OP.PUSH0, OP.CODECOPY);
    a.op(OP.CODESIZE, OP.PUSH0, OP.KECCAK256, OP.XOR);
    a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
    a.op(OP.SWAP1, OP.POP).returnTop(true);
    while (a.pc < 4096) a.op(OP.STOP);
    add(makeWorkload({
      name: "diag_30_codecopy_4kb_self_hash",
      category: "diagnostic_memory",
      description: "Code-copy diagnostic: 64x 4 KiB CODECOPY self-introspection + Keccak256",
      code: a.toHex(),
      meta: { diag_group: "memory", measure_modes: ["warm"] },
    }));
  }

  return list;
}

const workloads = buildDiagnostics();
const manifest = {
  schema_version: 1,
  suite: "diagnostics",
  tier: 3,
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
    diag_group: w.diag_group,
    measure_modes: w.measure_modes,
    process_spawn: Boolean(w.process_spawn),
    description: w.description,
    hardfork: w.hardfork,
    file,
  });
}

fs.writeFileSync(path.join(OUT_DIR, "manifest.json"), JSON.stringify(manifest, null, 2) + "\n");
console.log(`Generated ${workloads.length} diagnostic workloads in ${OUT_DIR}`);
