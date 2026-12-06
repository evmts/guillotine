#!/usr/bin/env node
/**
 * Generates the Fusion vs. Candidate-Fusion & Solidity Idiom Isolation Suite
 * (`bench/diversified/fusions/`).
 *
 * Anti-overfitting design:
 *   - 21 Implemented Guillotine Fusions (1-to-1 coverage of src/opcodes/opcode_synthetic.zig)
 *   - 76 Unfused Candidate Fusions & Common Solidity / Vyper / Yul / Solady Idioms
 *     (~3.6x MORE candidates than implemented fusions!)
 *
 * Every pattern is unrolled inside a tight deterministic loop so we measure the
 * exact opcode sequence rather than loop scaffolding, and returns a 32-byte
 * checksum for strict 0-diff cross-EVM parity across ALL peer EVMs.
 */
import fs from "node:fs";
import path from "node:path";
import { Asm, OP, makeWorkload, pad32 } from "./lib/evm-asm.mjs";

const OUT_DIR = path.resolve(import.meta.dirname, "fusions");
fs.mkdirSync(OUT_DIR, { recursive: true });

const MASK160 = (1n << 160n) - 1n;
const MASK128 = (1n << 128n) - 1n;
const MASK64 = (1n << 64n) - 1n;
const MASK32 = (1n << 32n) - 1n;
const WIDE_A = 0x123456789abcdef0fedcba9876543210123456789abcdef0fedcba9876543211n;
const WIDE_B = 0x0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f1n;
const BN254_P = 0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47n;

/**
 * Emits a standard unrolled pattern loop:
 *   stack at loop body: [counter, acc] (acc on top of stack!)
 *   body(a, stepIndex) must preserve stack depth (transforms TOS acc -> acc').
 */
function buildUnrolledPattern({
  iters = 256,
  unroll = 16,
  seed = 0x123456789abcdef1n,
  prologue = null,
  body,
}) {
  const a = new Asm();
  if (prologue) prologue(a);
  a.push(iters);
  a.push(seed);
  a.label("loop");
  for (let u = 0; u < unroll; u++) {
    body(a, u);
  }
  a.op(OP.SWAP1);
  a.push(1).op(OP.SWAP1, OP.SUB);
  a.op(OP.SWAP1, OP.DUP2).jumpiTo("loop");
  a.op(OP.SWAP1, OP.POP);
  a.returnTop(true);
  return a.toHex();
}

function buildAll() {
  const specs = [];
  const add = (cfg) => specs.push(cfg);

  // =========================================================================
  // PART A: 21 IMPLEMENTED GUILLOTINE FUSIONS (src/opcodes/opcode_synthetic.zig)
  // =========================================================================

  add({
    name: "fus_01_push_add_inline",
    fusion_status: "implemented",
    group: "arithmetic",
    pattern: "PUSH1 imm + ADD",
    synthetic_op: "PUSH_ADD_INLINE",
    description: "Implemented fusion: inline 64-bit PUSH + ADD chain",
    code: buildUnrolledPattern({ iters: 512, unroll: 16, body: (a, u) => a.push(0x1357 + u).op(OP.ADD) }),
  });

  add({
    name: "fus_02_push_add_wide256",
    fusion_status: "implemented",
    group: "arithmetic",
    pattern: "PUSH32 imm + ADD",
    synthetic_op: "PUSH_ADD_LIMBS4",
    description: "Implemented fusion: 4-limb 256-bit PUSH32 + ADD chain",
    code: buildUnrolledPattern({ iters: 512, unroll: 16, body: (a, u) => a.pushN(32, WIDE_A + BigInt(u * 17)).op(OP.ADD) }),
  });

  add({
    name: "fus_03_push_sub_inline",
    fusion_status: "implemented",
    group: "arithmetic",
    pattern: "PUSH1 imm + SUB",
    synthetic_op: "PUSH_SUB_INLINE",
    description: "Implemented fusion: inline PUSH + SUB chain",
    code: buildUnrolledPattern({ iters: 512, unroll: 16, body: (a, u) => a.push(0x9e3779b9 + u).op(OP.SUB) }),
  });

  add({
    name: "fus_04_push_mul_inline",
    fusion_status: "implemented",
    group: "arithmetic",
    pattern: "PUSH1 imm + MUL",
    synthetic_op: "PUSH_MUL_INLINE",
    description: "Implemented fusion: inline PUSH + MUL chain",
    code: buildUnrolledPattern({ iters: 512, unroll: 16, body: (a, u) => a.push(3 + (u & 7) * 2).op(OP.MUL) }),
  });

  add({
    name: "fus_05_push_div_inline",
    fusion_status: "implemented",
    group: "arithmetic",
    pattern: "PUSH1 imm + DIV",
    synthetic_op: "PUSH_DIV_INLINE",
    description: "Implemented fusion: inline PUSH + DIV (with re-seeding)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 8,
      body: (a, u) => {
        a.push(0x1000001n + BigInt(u)).op(OP.OR);
        a.push(0x7fffffffffffffffn).op(OP.DIV);
      },
    }),
  });

  add({
    name: "fus_06_push_and_inline",
    fusion_status: "implemented",
    group: "bitwise",
    pattern: "PUSH8 imm + AND",
    synthetic_op: "PUSH_AND_INLINE",
    description: "Implemented fusion: inline PUSH + AND masking",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      body: (a, u) => a.push(0x00ff00ff00ff00ffn | BigInt(u)).op(OP.AND).push(0x10001n).op(OP.ADD),
    }),
  });

  add({
    name: "fus_07_push_or_inline",
    fusion_status: "implemented",
    group: "bitwise",
    pattern: "PUSH4 imm + OR",
    synthetic_op: "PUSH_OR_INLINE",
    description: "Implemented fusion: inline PUSH + OR flag setting",
    code: buildUnrolledPattern({ iters: 512, unroll: 16, body: (a, u) => a.push(0x01020304 + u * 7).op(OP.OR) }),
  });

  add({
    name: "fus_08_push_xor_inline",
    fusion_status: "implemented",
    group: "bitwise",
    pattern: "PUSH8 imm + XOR",
    synthetic_op: "PUSH_XOR_INLINE",
    description: "Implemented fusion: inline PUSH + XOR mixing",
    code: buildUnrolledPattern({ iters: 512, unroll: 16, body: (a, u) => a.push(0x9e3779b97f4a7c15n + BigInt(u)).op(OP.XOR) }),
  });

  add({
    name: "fus_09_and_mask160",
    fusion_status: "implemented",
    group: "solidity_address",
    pattern: "PUSH20 (2^160-1) + AND",
    synthetic_op: "AND_MASK160",
    description: "Implemented fusion: Solidity address masking PUSH20(0xff..ff) + AND",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      body: (a) => a.pushN(20, MASK160).op(OP.AND).push(0x10000000000000001n).op(OP.ADD),
    }),
  });

  add({
    name: "fus_10_push_shl_inline",
    fusion_status: "implemented",
    group: "bitwise",
    pattern: "PUSH1 shift + SHL",
    synthetic_op: "PUSH_SHL_INLINE",
    description: "Implemented fusion: constant shift left PUSH1 + SHL",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      body: (a, u) => a.push(1 + (u & 3)).op(OP.SHL).push(1).op(OP.OR),
    }),
  });

  add({
    name: "fus_11_push_shr_inline",
    fusion_status: "implemented",
    group: "bitwise",
    pattern: "PUSH1 shift + SHR",
    synthetic_op: "PUSH_SHR_INLINE",
    description: "Implemented fusion: constant shift right PUSH1 + SHR",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      body: (a, u) => a.pushN(32, WIDE_B).op(OP.XOR).push(1 + (u & 7)).op(OP.SHR),
    }),
  });

  add({
    name: "fus_12_push_mload_inline",
    fusion_status: "implemented",
    group: "memory",
    pattern: "PUSH1 off + MLOAD",
    synthetic_op: "PUSH_MLOAD_INLINE",
    description: "Implemented fusion: constant offset PUSH + MLOAD",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      prologue: (a) => {
        for (let k = 0; k < 16; k++) a.push(0x100 + k * 37).push(k * 32).op(OP.MSTORE);
      },
      body: (a, u) => a.push((u & 15) * 32).op(OP.MLOAD, OP.ADD),
    }),
  });

  add({
    name: "fus_13_push_mstore_inline",
    fusion_status: "implemented",
    group: "memory",
    pattern: "PUSH1 off + MSTORE",
    synthetic_op: "PUSH_MSTORE_INLINE",
    description: "Implemented fusion: constant offset PUSH + MSTORE",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      body: (a, u) => a.op(OP.DUP1).push((u & 7) * 32).op(OP.MSTORE).push(3).op(OP.ADD),
    }),
  });

  add({
    name: "fus_14_push_mstore8_inline",
    fusion_status: "implemented",
    group: "memory",
    pattern: "PUSH1 off + MSTORE8",
    synthetic_op: "PUSH_MSTORE8_INLINE",
    description: "Implemented fusion: constant offset PUSH + MSTORE8",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      body: (a, u) => a.op(OP.DUP1).push(u).op(OP.MSTORE8).push(5).op(OP.ADD),
    }),
  });

  add({
    name: "fus_15_static_jump",
    fusion_status: "implemented",
    group: "control_flow",
    pattern: "PUSH2 target + JUMP",
    synthetic_op: "JUMP_TO_STATIC_LOCATION",
    description: "Implemented fusion: direct static JUMP chain",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.jumpTo(`j${u}`);
        a.label(`j${u}`);
        a.push(u + 1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "fus_16_static_jumpi",
    fusion_status: "implemented",
    group: "control_flow",
    pattern: "cond + PUSH2 target + JUMPI",
    synthetic_op: "JUMPI_TO_STATIC_LOCATION",
    description: "Implemented fusion: direct static JUMPI alternating taken/not-taken",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.op(OP.DUP1).push(1).op(OP.AND).jumpiTo(`t${u}`);
        a.push(3).op(OP.ADD);
        a.label(`t${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "fus_17_iszero_jumpi",
    fusion_status: "implemented",
    group: "control_flow",
    pattern: "ISZERO + PUSH2 target + JUMPI",
    synthetic_op: "ISZERO_JUMPI",
    description: "Implemented fusion: ISZERO + PUSH + JUMPI branch pattern",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.op(OP.DUP1).push(1).op(OP.AND, OP.ISZERO).jumpiTo(`z${u}`);
        a.push(5).op(OP.ADD);
        a.label(`z${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "fus_18_eq_jumpi",
    fusion_status: "implemented",
    group: "control_flow",
    pattern: "EQ + PUSH2 target + JUMPI",
    synthetic_op: "EQ_JUMPI",
    description: "Implemented fusion: EQ + PUSH + JUMPI selector-style branch",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.op(OP.DUP1).push(7).op(OP.AND).push(u & 3).op(OP.EQ).jumpiTo(`e${u}`);
        a.push(3).op(OP.ADD);
        a.label(`e${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "fus_19_lt_jumpi",
    fusion_status: "implemented",
    group: "control_flow",
    pattern: "LT + PUSH2 target + JUMPI",
    synthetic_op: "LT_JUMPI",
    description: "Implemented fusion: LT + PUSH + JUMPI bounds check",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(4).op(OP.DUP2).push(7).op(OP.AND, OP.LT).jumpiTo(`l${u}`);
        a.push(5).op(OP.ADD);
        a.label(`l${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "fus_20_gt_jumpi",
    fusion_status: "implemented",
    group: "control_flow",
    pattern: "GT + PUSH2 target + JUMPI",
    synthetic_op: "GT_JUMPI",
    description: "Implemented fusion: GT + PUSH + JUMPI bounds check",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(3).op(OP.DUP2).push(7).op(OP.AND, OP.GT).jumpiTo(`g${u}`);
        a.push(7).op(OP.ADD);
        a.label(`g${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "fus_21_push_add_dup1",
    fusion_status: "implemented",
    group: "arithmetic",
    pattern: "PUSH1 imm + ADD + DUP1",
    synthetic_op: "PUSH_ADD_DUP1_INLINE",
    description: "Implemented fusion: PUSH + ADD + DUP1 increment-and-use",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a, u) => a.push(1 + u).op(OP.ADD, OP.DUP1, OP.XOR).push(0x55 + u).op(OP.ADD),
    }),
  });

  // =========================================================================
  // PART B: 76 UNFUSED CANDIDATE FUSIONS & SOLIDITY / VYPER / YUL IDIOMS
  // (3.6x more unfused candidates than implemented fusions!)
  // =========================================================================

  // --- B1. Solidity Function Dispatcher & Calldata Extraction ---
  add({
    name: "cand_01_selector_extract",
    fusion_status: "candidate",
    group: "solidity_dispatch",
    pattern: "PUSH0 CALLDATALOAD PUSH1 0xE0 SHR",
    description: "Candidate fusion: Solidity 4-byte function selector extraction",
    calldata: "0xa9059cbb00000000000000000000000011111111111111111111111111111111111111110000000000000000000000000000000000000000000000000000000000000064",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.op(OP.PUSH0, OP.CALLDATALOAD).push(0xe0).op(OP.SHR, OP.XOR),
    }),
  });

  add({
    name: "cand_02_selector_match_branch",
    fusion_status: "candidate",
    group: "solidity_dispatch",
    pattern: "DUP1 PUSH4 sel EQ PUSH2 dst JUMPI",
    description: "Candidate fusion: Solidity dispatcher DUP1 + PUSH4 + EQ + PUSH2 + JUMPI",
    code: (() => {
      const a = new Asm();
      a.push(512).push(0xa9059cbbn);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.op(OP.DUP1).pushN(4, 0x10000000n + BigInt(u)).op(OP.EQ).jumpiTo(`m${u}`);
        a.label(`m${u}`);
      }
      a.push(1).op(OP.ADD);
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_03_calldatasize_lt_guard",
    fusion_status: "candidate",
    group: "solidity_dispatch",
    pattern: "PUSH1 4 CALLDATASIZE LT PUSH2 dst JUMPI",
    description: "Candidate fusion: Solidity short-calldata length check",
    calldata: "0xa9059cbb00112233",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(4).op(OP.CALLDATASIZE, OP.LT).jumpiTo(`c${u}`);
        a.label(`c${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_04_nonpayable_guard",
    fusion_status: "candidate",
    group: "solidity_dispatch",
    pattern: "CALLVALUE DUP1 ISZERO PUSH2 ok JUMPI",
    description: "Candidate fusion: Solidity non-payable guard CALLVALUE + DUP1 + ISZERO + JUMPI",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.op(OP.CALLVALUE, OP.DUP1, OP.ISZERO).jumpiTo(`np${u}`);
        a.op(OP.INVALID);
        a.label(`np${u}`);
        a.op(OP.POP).push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_05_push_calldataload",
    fusion_status: "candidate",
    group: "solidity_dispatch",
    pattern: "PUSH1 off + CALLDATALOAD",
    description: "Candidate fusion: ABI argument fetch PUSH1 + CALLDATALOAD",
    calldata: "0x" + "11".repeat(128),
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a, u) => a.push(4 + (u & 3) * 32).op(OP.CALLDATALOAD, OP.XOR),
    }),
  });

  add({
    name: "cand_06_abi_decode_address",
    fusion_status: "candidate",
    group: "solidity_abi",
    pattern: "PUSH1 off CALLDATALOAD DUP1 PUSH20 mask AND EQ",
    description: "Candidate fusion: Solidity ABI address dirty-bits validation",
    calldata: "0x0000000000000000000000001111111111111111111111111111111111111111",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 8,
      body: (a) => a.op(OP.PUSH0, OP.CALLDATALOAD, OP.DUP1).pushN(20, MASK160).op(OP.AND, OP.EQ, OP.ADD),
    }),
  });

  add({
    name: "cand_07_abi_word_roundup",
    fusion_status: "candidate",
    group: "solidity_abi",
    pattern: "PUSH1 0x1F ADD PUSH1 0x1F NOT AND",
    description: "Candidate fusion: Solidity 32-byte word alignment round-up",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.push(0x1f).op(OP.ADD).push(0x1f).op(OP.NOT, OP.AND).push(7).op(OP.ADD),
    }),
  });

  // --- B2. Solidity Free-Memory Pointer & Scratch Space ---
  add({
    name: "cand_08_mptr_alloc_32",
    fusion_status: "candidate",
    group: "solidity_memory",
    pattern: "PUSH1 0x40 MLOAD DUP1 PUSH1 0x20 ADD PUSH1 0x40 MSTORE",
    description: "Candidate fusion: Solidity free-memory pointer bump allocation (reset per loop)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 8,
      prologue: (a) => a.push(0x80).push(0x40).op(OP.MSTORE),
      body: (a, u) => {
        if (u === 0) a.push(0x80).push(0x40).op(OP.MSTORE);
        a.push(0x40).op(OP.MLOAD, OP.DUP1).push(0x20).op(OP.ADD).push(0x40).op(OP.MSTORE, OP.ADD);
      },
    }),
  });

  add({
    name: "cand_09_scratch_keccak_64",
    fusion_status: "candidate",
    group: "solidity_mapping",
    pattern: "PUSH0 MSTORE PUSH1 0x20 MSTORE PUSH1 0x40 PUSH0 KECCAK256",
    description: "Candidate fusion: Solidity mapping(k => v) slot derivation keccak256(k || slot)",
    code: buildUnrolledPattern({
      iters: 256,
      unroll: 8,
      body: (a, u) => a.op(OP.PUSH0, OP.MSTORE).push(u + 1).push(0x20).op(OP.MSTORE).push(0x40).op(OP.PUSH0, OP.KECCAK256),
    }),
  });

  add({
    name: "cand_10_mapping_keccak_sload",
    fusion_status: "candidate",
    group: "solidity_mapping",
    pattern: "MSTORE + MSTORE + KECCAK256 + SLOAD",
    description: "Candidate fusion: Solidity balanceOf[user] mapping slot hash + SLOAD",
    code: buildUnrolledPattern({
      iters: 128,
      unroll: 4,
      body: (a, u) => {
        a.op(OP.DUP1).push(7).op(OP.AND, OP.PUSH0, OP.MSTORE);
        a.push(u & 1).push(0x20).op(OP.MSTORE);
        a.push(0x40).op(OP.PUSH0, OP.KECCAK256, OP.SLOAD, OP.ADD).push(1).op(OP.ADD);
      },
    }),
  });

  add({
    name: "cand_11_nested_mapping_keccak",
    fusion_status: "candidate",
    group: "solidity_mapping",
    pattern: "2x (MSTORE + MSTORE + KECCAK256)",
    description: "Candidate fusion: ERC-20 nested mapping allowance[owner][spender] double Keccak",
    code: buildUnrolledPattern({
      iters: 128,
      unroll: 4,
      body: (a) => {
        a.op(OP.DUP1, OP.PUSH0, OP.MSTORE).push(1).push(0x20).op(OP.MSTORE).push(0x40).op(OP.PUSH0, OP.KECCAK256);
        a.push(0x20).op(OP.MSTORE).op(OP.DUP1, OP.PUSH0, OP.MSTORE).push(0x40).op(OP.PUSH0, OP.KECCAK256, OP.XOR);
      },
    }),
  });

  add({
    name: "cand_12_abi_return_pack",
    fusion_status: "candidate",
    group: "solidity_abi",
    pattern: "PUSH1 0x40 MLOAD SWAP1 DUP2 MSTORE PUSH1 0x20 ADD",
    description: "Candidate fusion: Solidity ABI return buffer packing epilogue",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      prologue: (a) => a.push(0x80).push(0x40).op(OP.MSTORE),
      body: (a) => a.push(0x40).op(OP.MLOAD, OP.SWAP1, OP.DUP2, OP.MSTORE).push(0x20).op(OP.ADD),
    }),
  });

  add({
    name: "cand_13_dup1_mstore",
    fusion_status: "candidate",
    group: "memory",
    pattern: "DUP1 + MSTORE",
    description: "Candidate fusion: store-value-at-offset DUP1 + MSTORE",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.op(OP.DUP1).push(0xe0).op(OP.AND, OP.DUP1, OP.MSTORE).push(19).op(OP.ADD),
    }),
  });

  add({
    name: "cand_14_swap1_mstore",
    fusion_status: "candidate",
    group: "memory",
    pattern: "SWAP1 + MSTORE",
    description: "Candidate fusion: Solidity memory write SWAP1 + MSTORE",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a, u) => a.op(OP.DUP1).push((u & 7) * 32).op(OP.SWAP1, OP.SWAP1, OP.MSTORE).push(7).op(OP.ADD),
    }),
  });

  add({
    name: "cand_15_array_stride32_mload",
    fusion_status: "candidate",
    group: "solidity_memory",
    pattern: "PUSH1 5 SHL + ADD + MLOAD",
    description: "Candidate fusion: Solidity dynamic array indexing arr[i] = mload(base + (i << 5))",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      prologue: (a) => {
        for (let k = 0; k < 16; k++) a.push(0x1111 + k * 97).push(0x80 + k * 32).op(OP.MSTORE);
      },
      body: (a) => a.op(OP.DUP1).push(15).op(OP.AND).push(5).op(OP.SHL).push(0x80).op(OP.ADD, OP.MLOAD, OP.ADD),
    }),
  });

  add({
    name: "cand_16_mcopy_then_keccak",
    fusion_status: "candidate",
    group: "memory",
    pattern: "MCOPY + KECCAK256",
    description: "Candidate fusion: Cancun MCOPY into scratch buffer + KECCAK256",
    code: buildUnrolledPattern({
      iters: 256,
      unroll: 8,
      body: (a) => {
        a.op(OP.PUSH0, OP.MSTORE);
        a.push(32).op(OP.PUSH0).push(32).op(OP.MCOPY);
        a.push(32).push(32).op(OP.KECCAK256);
      },
    }),
  });

  // --- B3. Solidity 0.8+ Checked Arithmetic & Comparison Idioms ---
  add({
    name: "cand_17_checked_add_u256",
    fusion_status: "candidate",
    group: "solidity_checked_math",
    pattern: "DUP2 DUP2 ADD DUP2 LT ISZERO",
    description: "Candidate fusion: Solidity 0.8+ checked uint256 addition overflow test",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 10,
      body: (a, u) => {
        // stack: [acc] -> push b -> [acc, b] -> DUP2 DUP2 ADD -> [acc, b, acc+b]
        // DUP2 LT ISZERO -> [acc, b, (acc+b >= b)] -> ADD -> [acc, b+ok] -> ADD -> [acc+b+ok]
        a.push(0x1000 + u).op(OP.DUP2, OP.DUP2, OP.ADD, OP.DUP2, OP.LT, OP.ISZERO, OP.ADD, OP.ADD);
      },
    }),
  });

  add({
    name: "cand_18_checked_sub_u256",
    fusion_status: "candidate",
    group: "solidity_checked_math",
    pattern: "DUP2 DUP2 GT JUMPI + SUB",
    description: "Candidate fusion: Solidity 0.8+ checked subtraction underflow guard",
    code: (() => {
      const a = new Asm();
      a.push(512).push(0xffffffffffffn);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(u + 1).op(OP.DUP2, OP.DUP2, OP.GT).jumpiTo(`ov${u}`);
        a.op(OP.SWAP1, OP.SUB);
        a.jumpTo(`ok${u}`);
        a.label(`ov${u}`);
        a.op(OP.POP);
        a.label(`ok${u}`);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_19_checked_mul_u256",
    fusion_status: "candidate",
    group: "solidity_checked_math",
    pattern: "DUP2 DUP2 MUL SWAP1 DUP3 DUP3 DIV EQ",
    description: "Candidate fusion: Solidity 0.8+ checked multiplication overflow verification",
    code: buildUnrolledPattern({
      iters: 256,
      unroll: 8,
      body: (a) => {
        a.push(0xffffffn).op(OP.AND).push(1).op(OP.OR);
        a.push(7); // [a, b]
        a.op(OP.DUP2, OP.DUP2, OP.MUL); // [a, b, a*b]
        a.op(OP.DUP3, OP.DUP2, OP.DIV, OP.DUP3, OP.EQ, OP.ADD); // [a, b, prod+eq]
        a.op(OP.SWAP2, OP.POP, OP.POP);
      },
    }),
  });

  add({
    name: "cand_20_checked_div_nonzero",
    fusion_status: "candidate",
    group: "solidity_checked_math",
    pattern: "DUP1 ISZERO PUSH2 rev JUMPI + DIV",
    description: "Candidate fusion: Solidity 0.8+ division-by-zero guard + DIV",
    code: (() => {
      const a = new Asm();
      a.push(512).push(0x123456789abcdef0n);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(u + 3).op(OP.DUP1, OP.ISZERO).jumpiTo(`dz${u}`);
        a.op(OP.SWAP1, OP.DIV).push(0x10000001n).op(OP.ADD);
        a.jumpTo(`dn${u}`);
        a.label(`dz${u}`);
        a.op(OP.POP);
        a.label(`dn${u}`);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_21_not_eq_jumpi",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "EQ + ISZERO + PUSH2 dst + JUMPI",
    description: "Candidate fusion: inequality branch EQ + ISZERO + JUMPI (!=)",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.op(OP.DUP1).push(7).op(OP.AND).push(u & 7).op(OP.EQ, OP.ISZERO).jumpiTo(`ne${u}`);
        a.push(11).op(OP.ADD);
        a.label(`ne${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_22_lt_iszero_jumpi",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "LT + ISZERO + PUSH2 dst + JUMPI",
    description: "Candidate fusion: Solidity >= branch (LT + ISZERO + JUMPI)",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(4).op(OP.DUP2).push(7).op(OP.AND, OP.LT, OP.ISZERO).jumpiTo(`ge${u}`);
        a.push(5).op(OP.ADD);
        a.label(`ge${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_23_gt_iszero_jumpi",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "GT + ISZERO + PUSH2 dst + JUMPI",
    description: "Candidate fusion: Solidity <= branch (GT + ISZERO + JUMPI)",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(3).op(OP.DUP2).push(7).op(OP.AND, OP.GT, OP.ISZERO).jumpiTo(`le${u}`);
        a.push(5).op(OP.ADD);
        a.label(`le${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_24_slt_jumpi",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "SLT + PUSH2 dst + JUMPI",
    description: "Candidate fusion: signed less-than branch SLT + JUMPI (int256 math)",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(0).op(OP.DUP2, OP.SLT).jumpiTo(`sl${u}`);
        a.push(3).op(OP.ADD);
        a.label(`sl${u}`);
        a.op(OP.NOT);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_25_sgt_jumpi",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "SGT + PUSH2 dst + JUMPI",
    description: "Candidate fusion: signed greater-than branch SGT + JUMPI (Uniswap tick math)",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(0).op(OP.DUP2, OP.SGT).jumpiTo(`sg${u}`);
        a.push(7).op(OP.ADD);
        a.label(`sg${u}`);
        a.op(OP.NOT);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_26_dup1_iszero_jumpi",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "DUP1 + ISZERO + PUSH2 dst + JUMPI",
    description: "Candidate fusion: preserve-and-branch-if-zero DUP1 + ISZERO + JUMPI",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.op(OP.DUP1).push(1).op(OP.AND, OP.DUP1, OP.ISZERO).jumpiTo(`dz${u}`);
        a.push(3).op(OP.ADD);
        a.label(`dz${u}`);
        a.op(OP.ADD).push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_27_dup2_eq_jumpi",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "DUP2 + EQ + PUSH2 dst + JUMPI",
    description: "Candidate fusion: loop-limit compare DUP2 + EQ + JUMPI",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(u).op(OP.DUP2, OP.EQ).jumpiTo(`de${u}`);
        a.label(`de${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_28_dup2_lt_jumpi",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "DUP2 + LT + PUSH2 dst + JUMPI",
    description: "Candidate fusion: Solidity for-loop header DUP2 + LT + JUMPI",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(1000).op(OP.DUP2, OP.LT).jumpiTo(`dl${u}`);
        a.label(`dl${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_29_dup2_gt_jumpi",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "DUP2 + GT + PUSH2 dst + JUMPI",
    description: "Candidate fusion: reverse-bound guard DUP2 + GT + JUMPI",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(2).op(OP.DUP2, OP.GT).jumpiTo(`dg${u}`);
        a.label(`dg${u}`);
        a.push(1).op(OP.ADD);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_30_for_loop_inc_lt",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "PUSH1 1 ADD DUP1 DUP3 LT PUSH2 loop JUMPI",
    description: "Candidate fusion: canonical Solidity unchecked { ++i } for-loop tail",
    code: (() => {
      const a = new Asm();
      a.push(4096).push(0); // [limit=4096, i=0]
      a.label("loop");
      a.push(1).op(OP.ADD, OP.DUP1, OP.DUP3, OP.LT).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_31_dec_jnz_loop",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "PUSH1 1 SWAP1 SUB DUP1 PUSH2 loop JUMPI",
    description: "Candidate fusion: countdown decrement-and-branch-if-nonzero loop",
    code: (() => {
      const a = new Asm();
      a.push(4096);
      a.label("loop");
      a.push(1).op(OP.SWAP1, OP.SUB, OP.DUP1).jumpiTo("loop");
      a.push(4096).op(OP.ADD).returnTop(true);
      return a.toHex();
    })(),
  });

  // --- B4. Packed Struct Bit-Field Unpacking & Updating ---
  add({
    name: "cand_32_unpack_u128",
    fusion_status: "candidate",
    group: "bit_packing",
    pattern: "PUSH1 0x80 SHR PUSH16 mask AND",
    description: "Candidate fusion: packed struct uint128 high-half unpack",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.pushN(32, WIDE_A).op(OP.XOR).push(128).op(OP.SHR).pushN(16, MASK128).op(OP.AND),
    }),
  });

  add({
    name: "cand_33_unpack_u64",
    fusion_status: "candidate",
    group: "bit_packing",
    pattern: "PUSH1 0x40 SHR PUSH8 mask AND",
    description: "Candidate fusion: packed struct uint64 field unpack",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.pushN(32, WIDE_B).op(OP.XOR).push(64).op(OP.SHR).pushN(8, MASK64).op(OP.AND),
    }),
  });

  add({
    name: "cand_34_unpack_u32",
    fusion_status: "candidate",
    group: "bit_packing",
    pattern: "PUSH1 0x20 SHR PUSH4 mask AND",
    description: "Candidate fusion: packed struct uint32 timestamp/block unpack",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.pushN(32, WIDE_A).op(OP.XOR).push(32).op(OP.SHR).pushN(4, MASK32).op(OP.AND),
    }),
  });

  add({
    name: "cand_35_unpack_u8",
    fusion_status: "candidate",
    group: "bit_packing",
    pattern: "PUSH1 0x08 SHR PUSH1 0xFF AND",
    description: "Candidate fusion: packed struct uint8/enum byte unpack",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.push(0x12345678n).op(OP.XOR).push(8).op(OP.SHR).push(0xff).op(OP.AND),
    }),
  });

  add({
    name: "cand_36_pack_clear_or_update",
    fusion_status: "candidate",
    group: "bit_packing",
    pattern: "NOT AND SWAP1 SHL OR",
    description: "Candidate fusion: packed storage struct bit-field clear & merge update",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 10,
      body: (a) => {
        // Update bits [64..128) in acc
        a.op(OP.DUP1).push(64).op(OP.PUSH1, 0x37).op(OP.SHL); // [acc, acc, newField<<64]
        a.op(OP.SWAP1).pushN(8, MASK64).push(64).op(OP.SHL, OP.NOT, OP.AND, OP.OR, OP.XOR);
      },
    }),
  });

  add({
    name: "cand_37_signextend_i128",
    fusion_status: "candidate",
    group: "bit_packing",
    pattern: "PUSH1 0x0F + SIGNEXTEND",
    description: "Candidate fusion: Solidity int128 sign extension (Uniswap V3 liquidity delta)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.push(0x0f).op(OP.SIGNEXTEND).push(0x1357n).op(OP.XOR),
    }),
  });

  add({
    name: "cand_38_signextend_i64",
    fusion_status: "candidate",
    group: "bit_packing",
    pattern: "PUSH1 0x07 + SIGNEXTEND",
    description: "Candidate fusion: Solidity int64 / int24 tick sign extension",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.push(0x07).op(OP.SIGNEXTEND).push(0x2468n).op(OP.XOR),
    }),
  });

  add({
    name: "cand_39_push_byte_extract",
    fusion_status: "candidate",
    group: "bit_packing",
    pattern: "PUSH1 idx + BYTE",
    description: "Candidate fusion: constant byte extraction PUSH1 + BYTE",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a, u) => a.op(OP.DUP1).push(u & 31).op(OP.BYTE, OP.ADD).push(0x1010101n).op(OP.MUL),
    }),
  });

  add({
    name: "cand_40_iszero_iszero_bool",
    fusion_status: "candidate",
    group: "solidity_idiom",
    pattern: "ISZERO + ISZERO",
    description: "Candidate fusion: Solidity boolean normalization !!x (ISZERO + ISZERO)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      body: (a) => a.op(OP.DUP1, OP.ISZERO, OP.ISZERO, OP.ADD),
    }),
  });

  add({
    name: "cand_41_twos_complement_neg",
    fusion_status: "candidate",
    group: "solidity_idiom",
    pattern: "PUSH0 + SUB (or NOT + PUSH1 1 + ADD)",
    description: "Candidate fusion: unary negation PUSH0 + SUB",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      body: (a, u) => a.op(OP.PUSH0, OP.SUB).push(u + 3).op(OP.ADD),
    }),
  });

  // --- B5. Unfused Stack+Op Pairs (SWAP1+op, DUP1+op, POP cascades) ---
  add({
    name: "cand_42_swap1_sub",
    fusion_status: "candidate",
    group: "stack_op",
    pattern: "SWAP1 + SUB",
    description: "Candidate fusion: reverse subtraction SWAP1 + SUB (one of top-5 EVM bigrams!)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      body: (a, u) => a.push(u + 1).op(OP.SWAP1, OP.SUB),
    }),
  });

  add({
    name: "cand_43_swap1_div",
    fusion_status: "candidate",
    group: "stack_op",
    pattern: "SWAP1 + DIV",
    description: "Candidate fusion: Solidity x / c compiled as PUSH c + SWAP1 + DIV",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 8,
      body: (a, u) => a.push(0x100000001n).op(OP.OR).push(u + 3).op(OP.SWAP1, OP.DIV),
    }),
  });

  add({
    name: "cand_44_swap1_shl",
    fusion_status: "candidate",
    group: "stack_op",
    pattern: "SWAP1 + SHL",
    description: "Candidate fusion: dynamic shift left SWAP1 + SHL",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.op(OP.DUP1).push(3).op(OP.AND, OP.SWAP1, OP.SWAP1, OP.SHL).push(1).op(OP.OR),
    }),
  });

  add({
    name: "cand_45_swap1_shr",
    fusion_status: "candidate",
    group: "stack_op",
    pattern: "SWAP1 + SHR",
    description: "Candidate fusion: dynamic shift right SWAP1 + SHR",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.pushN(32, WIDE_A).op(OP.XOR).op(OP.DUP1).push(7).op(OP.AND, OP.SWAP1, OP.SWAP1, OP.SHR),
    }),
  });

  add({
    name: "cand_46_swap1_pop",
    fusion_status: "candidate",
    group: "stack_op",
    pattern: "SWAP1 + POP",
    description: "Candidate fusion: Solidity function epilogue return-value hoist SWAP1 + POP",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      body: (a, u) => a.push(u + 1).op(OP.DUP2, OP.ADD, OP.SWAP1, OP.POP),
    }),
  });

  add({
    name: "cand_47_pop_pop_pop",
    fusion_status: "candidate",
    group: "stack_op",
    pattern: "POP + POP + POP (multi-pop)",
    description: "Candidate fusion: Solidity block-exit multi-POP stack cleanup",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.op(OP.DUP1, OP.DUP1, OP.DUP1, OP.POP, OP.POP, OP.POP).push(1).op(OP.ADD),
    }),
  });

  add({
    name: "cand_48_push0_dup1_dup1",
    fusion_status: "candidate",
    group: "stack_op",
    pattern: "PUSH0 + DUP1 + DUP1 + DUP1",
    description: "Candidate fusion: Solidity zero-arg CALL/RETURN stack setup",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.op(OP.PUSH0, OP.DUP1, OP.DUP1, OP.DUP1, OP.ADD, OP.ADD, OP.ADD, OP.ADD).push(1).op(OP.ADD),
    }),
  });

  add({
    name: "cand_49_dup_swap_yul_ir",
    fusion_status: "candidate",
    group: "stack_op",
    pattern: "DUP3 SWAP2 DUP4 SWAP1 (Yul --via-ir stack scheduling)",
    description: "Candidate fusion: deep DUP/SWAP stack shuffling emitted by solc --via-ir",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1).push(2).push(3).push(4); // [cnt, a, b, c, d]
      a.label("loop");
      for (let u = 0; u < 10; u++) {
        // [cnt, a, b, c, d] -> DUP3 (+1) -> SWAP2 -> DUP4 (+1) -> SWAP1 -> ADD (-1) -> XOR (-1) -> back to 5 items!
        a.op(OP.DUP3, OP.SWAP2, OP.DUP4, OP.SWAP1, OP.ADD, OP.XOR);
      }
      a.op(OP.SWAP4).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP4, OP.DUP5).jumpiTo("loop");
      a.op(OP.ADD, OP.ADD, OP.ADD, OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  // --- B6. Unfused PUSH + Arithmetic / Bitwise Ops ---
  add({
    name: "cand_50_push_sar",
    fusion_status: "candidate",
    group: "bitwise_candidate",
    pattern: "PUSH1 shift + SAR",
    description: "Candidate fusion: constant arithmetic right shift PUSH1 + SAR (unfused!)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 16,
      body: (a, u) => a.pushN(32, WIDE_A).op(OP.XOR).push(1 + (u & 7)).op(OP.SAR),
    }),
  });

  add({
    name: "cand_51_push_mod",
    fusion_status: "candidate",
    group: "arithmetic_candidate",
    pattern: "PUSH1 m + MOD",
    description: "Candidate fusion: constant modulo PUSH + MOD (unfused!)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a, u) => a.push(0x10001n).op(OP.ADD).push(97 + u * 2).op(OP.SWAP1, OP.MOD),
    }),
  });

  add({
    name: "cand_52_push_sdiv",
    fusion_status: "candidate",
    group: "arithmetic_candidate",
    pattern: "PUSH1 d + SDIV",
    description: "Candidate fusion: signed division SDIV (unfused!)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 8,
      body: (a, u) => a.push(0x1000001n).op(OP.ADD).push(7 + u).op(OP.SWAP1, OP.SDIV),
    }),
  });

  add({
    name: "cand_53_push_smod",
    fusion_status: "candidate",
    group: "arithmetic_candidate",
    pattern: "PUSH1 m + SMOD",
    description: "Candidate fusion: signed modulo SMOD (unfused!)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 8,
      body: (a, u) => a.push(0x100001n).op(OP.ADD).push(31 + u).op(OP.SWAP1, OP.SMOD),
    }),
  });

  add({
    name: "cand_54_push_exp_10",
    fusion_status: "candidate",
    group: "arithmetic_candidate",
    pattern: "PUSH1 10 + EXP",
    description: "Candidate fusion: ERC-20 decimals scaling 10**d (PUSH1 10 + EXP)",
    code: buildUnrolledPattern({
      iters: 128,
      unroll: 4,
      body: (a, u) => a.push(6 + (u & 12)).push(10).op(OP.EXP, OP.ADD),
    }),
  });

  add({
    name: "cand_55_push_addmod_bn254",
    fusion_status: "candidate",
    group: "arithmetic_candidate",
    pattern: "PUSH32 p + ADDMOD",
    description: "Candidate fusion: ZK/elliptic field modular addition ADDMOD(a, b, BN254_P)",
    code: buildUnrolledPattern({
      iters: 256,
      unroll: 8,
      body: (a, u) => a.pushN(32, BN254_P).op(OP.SWAP1).push(0x12345 + u).op(OP.ADDMOD),
    }),
  });

  add({
    name: "cand_56_push_mulmod_bn254",
    fusion_status: "candidate",
    group: "arithmetic_candidate",
    pattern: "PUSH32 p + MULMOD",
    description: "Candidate fusion: ZK/elliptic field modular multiplication MULMOD(a, b, BN254_P)",
    code: buildUnrolledPattern({
      iters: 256,
      unroll: 8,
      body: (a, u) => a.pushN(32, BN254_P).op(OP.SWAP1).push(0x9e3779b9 + u).op(OP.MULMOD),
    }),
  });

  // --- B7. Storage & Transient Storage Idioms ---
  add({
    name: "cand_57_push_sload_warm",
    fusion_status: "candidate",
    group: "storage_candidate",
    pattern: "PUSH1 slot + SLOAD",
    description: "Candidate fusion: constant storage slot read PUSH1 + SLOAD (warm)",
    storage: Array.from({ length: 8 }, (_, i) => [pad32(i), pad32(i * 100 + 7)]),
    code: buildUnrolledPattern({
      iters: 256,
      unroll: 8,
      body: (a, u) => a.push(u & 7).op(OP.SLOAD, OP.ADD),
    }),
  });

  add({
    name: "cand_58_push_sstore_warm",
    fusion_status: "candidate",
    group: "storage_candidate",
    pattern: "PUSH1 slot + SSTORE",
    description: "Candidate fusion: constant storage slot write PUSH1 + SSTORE (warm dirty)",
    storage: Array.from({ length: 4 }, (_, i) => [pad32(i), pad32(i + 1)]),
    code: buildUnrolledPattern({
      iters: 128,
      unroll: 4,
      body: (a, u) => a.push(1).op(OP.ADD, OP.DUP1).push(u & 3).op(OP.SSTORE),
    }),
  });

  add({
    name: "cand_59_swap1_sstore",
    fusion_status: "candidate",
    group: "storage_candidate",
    pattern: "SWAP1 + SSTORE",
    description: "Candidate fusion: Solidity storage write SWAP1 + SSTORE",
    storage: [[pad32(0), pad32(1)]],
    code: buildUnrolledPattern({
      iters: 128,
      unroll: 4,
      body: (a) => a.push(1).op(OP.ADD, OP.DUP1, OP.PUSH0, OP.SWAP1, OP.SWAP1, OP.SSTORE),
    }),
  });

  add({
    name: "cand_60_dup1_sload",
    fusion_status: "candidate",
    group: "storage_candidate",
    pattern: "DUP1 + SLOAD",
    description: "Candidate fusion: load-and-keep-slot DUP1 + SLOAD (for RMW)",
    storage: Array.from({ length: 8 }, (_, i) => [pad32(i), pad32(i * 11 + 5)]),
    code: buildUnrolledPattern({
      iters: 256,
      unroll: 8,
      body: (a, u) => a.push(u & 7).op(OP.DUP1, OP.SLOAD, OP.ADD, OP.ADD),
    }),
  });

  add({
    name: "cand_61_erc20_balance_rmw",
    fusion_status: "candidate",
    group: "storage_candidate",
    pattern: "DUP1 SLOAD DUP3 ADD SWAP1 SSTORE",
    description: "Candidate fusion: ERC-20 balance read-modify-write update",
    storage: [[pad32(0), pad32(1000)]],
    code: buildUnrolledPattern({
      iters: 128,
      unroll: 4,
      body: (a) => a.push(7).op(OP.PUSH0, OP.DUP1, OP.SLOAD, OP.DUP3, OP.ADD, OP.SWAP1, OP.SSTORE, OP.ADD),
    }),
  });

  add({
    name: "cand_62_push_tload",
    fusion_status: "candidate",
    group: "transient_candidate",
    pattern: "PUSH1 slot + TLOAD",
    description: "Candidate fusion: Cancun constant transient read PUSH1 + TLOAD",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 8,
      prologue: (a) => {
        for (let k = 0; k < 8; k++) a.push(k * 9 + 1).push(k).op(OP.TSTORE);
      },
      body: (a, u) => a.push(u & 7).op(OP.TLOAD, OP.ADD),
    }),
  });

  add({
    name: "cand_63_push_tstore",
    fusion_status: "candidate",
    group: "transient_candidate",
    pattern: "PUSH1 slot + TSTORE",
    description: "Candidate fusion: Cancun constant transient write PUSH1 + TSTORE",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 8,
      body: (a, u) => a.push(1).op(OP.ADD, OP.DUP1).push(u & 7).op(OP.TSTORE),
    }),
  });

  add({
    name: "cand_64_reentrancy_guard_tstore",
    fusion_status: "candidate",
    group: "solidity_idiom",
    pattern: "PUSH0 TLOAD JUMPI + PUSH1 1 PUSH0 TSTORE ... PUSH0 PUSH0 TSTORE",
    description: "Candidate fusion: EIP-1153 OpenZeppelin/Solady transient reentrancy guard",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 4; u++) {
        a.op(OP.PUSH0, OP.TLOAD).jumpiTo(`reent${u}`);
        a.push(1).op(OP.PUSH0, OP.TSTORE);
        a.push(7).op(OP.ADD);
        a.op(OP.PUSH0, OP.PUSH0, OP.TSTORE);
        a.jumpTo(`ok${u}`);
        a.label(`reent${u}`);
        a.op(OP.INVALID);
        a.label(`ok${u}`);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_65_reentrancy_guard_sstore",
    fusion_status: "candidate",
    group: "solidity_idiom",
    pattern: "SLOAD EQ JUMPI + SSTORE(2) ... SSTORE(1)",
    description: "Candidate fusion: classic non-zero SSTORE reentrancy guard (1 -> 2 -> 1)",
    storage: [[pad32(0), pad32(1)]],
    code: (() => {
      const a = new Asm();
      a.push(128).push(1);
      a.label("loop");
      for (let u = 0; u < 4; u++) {
        a.op(OP.PUSH0, OP.SLOAD).push(2).op(OP.EQ).jumpiTo(`r${u}`);
        a.push(2).op(OP.PUSH0, OP.SSTORE);
        a.push(5).op(OP.ADD);
        a.push(1).op(OP.PUSH0, OP.SSTORE);
        a.jumpTo(`k${u}`);
        a.label(`r${u}`);
        a.op(OP.INVALID);
        a.label(`k${u}`);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  // --- B8. DeFi Math, Solady & Access-Control Idioms ---
  add({
    name: "cand_66_fixedpoint_wad_mul",
    fusion_status: "candidate",
    group: "defi_math",
    pattern: "MUL + PUSH8 1e18 + SWAP1 + DIV",
    description: "Candidate fusion: WAD 18-decimal fixed-point mulWad (x * y / 1e18)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 8,
      seed: 1_500_000_000_000_000_000n,
      body: (a) => {
        a.push(1_000_000_000_000_000_007n).op(OP.MUL);
        a.push(1_000_000_000_000_000_000n).op(OP.SWAP1, OP.DIV);
      },
    }),
  });

  add({
    name: "cand_67_fixedpoint_q96_mul",
    fusion_status: "candidate",
    group: "defi_math",
    pattern: "MUL + PUSH1 96 + SHR",
    description: "Candidate fusion: Uniswap V3 Q96 fixed-point multiply-shift ((a * b) >> 96)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 8,
      seed: 1n << 96n,
      body: (a) => a.push((1n << 96n) + 17n).op(OP.MUL).push(96).op(OP.SHR).push(1n << 96n).op(OP.OR),
    }),
  });

  add({
    name: "cand_68_solady_branchless_min",
    fusion_status: "candidate",
    group: "defi_math",
    pattern: "DUP2 DUP2 XOR DUP3 DUP3 LT MUL XOR",
    description: "Candidate fusion: Solady branchless min(a, b) = b ^ ((a ^ b) * (a < b))",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 8,
      body: (a, u) => {
        // [acc] -> push b -> [acc, b]
        // DUP2 DUP2 XOR -> [acc, b, acc^b]
        // DUP3 DUP3 LT -> [acc, b, acc^b, (b < acc)]
        // MUL -> [acc, b, (acc^b)*(b<acc)]
        // XOR -> [acc, b ^ ((acc^b)*(b<acc))]
        // SWAP1 POP -> [min] -> + 13
        a.push(0x5000 + u * 31);
        a.op(OP.DUP2, OP.DUP2, OP.XOR, OP.DUP3, OP.DUP3, OP.LT, OP.MUL, OP.XOR);
        a.op(OP.SWAP1, OP.POP).push(13).op(OP.ADD);
      },
    }),
  });

  add({
    name: "cand_69_solady_clz_log2",
    fusion_status: "candidate",
    group: "defi_math",
    pattern: "CLZ + PUSH1 255 + SUB (Osaka bit-width)",
    description: "Candidate fusion: Osaka EIP-7939 integer log2 = 255 - CLZ(x)",
    code: buildUnrolledPattern({
      iters: 512,
      unroll: 12,
      body: (a) => a.op(OP.DUP1, OP.CLZ).push(255).op(OP.SUB, OP.ADD).push(3).op(OP.MUL).push(1).op(OP.OR),
    }),
  });

  add({
    name: "cand_70_only_owner_modifier",
    fusion_status: "candidate",
    group: "solidity_idiom",
    pattern: "CALLER PUSH0 SLOAD EQ ISZERO PUSH2 rev JUMPI",
    description: "Candidate fusion: Solidity onlyOwner access-control check",
    storage: [[pad32(0), pad32(0x1111111111111111111111111111111111111111n)]],
    code: (() => {
      const a = new Asm();
      a.push(256).push(1);
      a.label("loop");
      for (let u = 0; u < 4; u++) {
        a.op(OP.CALLER, OP.PUSH0, OP.SLOAD, OP.EQ, OP.ISZERO).jumpiTo(`no${u}`);
        a.push(1).op(OP.ADD);
        a.jumpTo(`ok${u}`);
        a.label(`no${u}`);
        a.op(OP.INVALID);
        a.label(`ok${u}`);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_71_deadline_timestamp_guard",
    fusion_status: "candidate",
    group: "solidity_idiom",
    pattern: "TIMESTAMP GT PUSH2 rev JUMPI",
    description: "Candidate fusion: Uniswap/DEX deadline check (block.timestamp > deadline)",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.push(0x70000000n).op(OP.TIMESTAMP, OP.GT).jumpiTo(`exp${u}`);
        a.push(1).op(OP.ADD);
        a.jumpTo(`ok${u}`);
        a.label(`exp${u}`);
        a.op(OP.INVALID);
        a.label(`ok${u}`);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_72_addr_zero_guard",
    fusion_status: "candidate",
    group: "solidity_idiom",
    pattern: "PUSH20 mask AND ISZERO PUSH2 rev JUMPI",
    description: "Candidate fusion: ERC-20 non-zero recipient guard (to == address(0))",
    code: (() => {
      const a = new Asm();
      a.push(512).push(0x1111111111111111111111111111111111111111n);
      a.label("loop");
      for (let u = 0; u < 8; u++) {
        a.op(OP.DUP1).pushN(20, MASK160).op(OP.AND, OP.ISZERO).jumpiTo(`z${u}`);
        a.push(1).op(OP.ADD);
        a.jumpTo(`ok${u}`);
        a.label(`z${u}`);
        a.op(OP.INVALID);
        a.label(`ok${u}`);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_73_dynamic_jump_ret",
    fusion_status: "candidate",
    group: "control_flow_candidate",
    pattern: "PUSH2 ret_pc + PUSH2 fn + JUMP ... SWAP1 JUMP",
    description: "Candidate fusion: Solidity internal function call & dynamic return JUMP",
    code: (() => {
      const a = new Asm();
      a.push(512).push(1);
      a.label("loop");
      for (let u = 0; u < 4; u++) {
        a.pushLabel(`ret${u}`).op(OP.SWAP1).jumpTo("helper");
        a.label(`ret${u}`);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);

      a.label("helper"); // stack: [..., ret_pc, acc]
      a.push(17).op(OP.ADD).op(OP.SWAP1, OP.JUMP);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_74_calldatacopy_mptr",
    fusion_status: "candidate",
    group: "memory",
    pattern: "CALLDATASIZE PUSH0 PUSH1 0x40 MLOAD CALLDATACOPY",
    description: "Candidate fusion: Solidity bytes calldata-to-memory copy",
    calldata: "0x" + "5a".repeat(256),
    code: buildUnrolledPattern({
      iters: 256,
      unroll: 8,
      prologue: (a) => a.push(0x80).push(0x40).op(OP.MSTORE),
      body: (a) => a.op(OP.CALLDATASIZE, OP.PUSH0).push(0x40).op(OP.MLOAD, OP.CALLDATACOPY).push(0x80).op(OP.MLOAD, OP.XOR),
    }),
  });

  add({
    name: "cand_75_merkle_proof_step",
    fusion_status: "candidate",
    group: "solidity_idiom",
    pattern: "DUP2 DUP2 LT JUMPI + MSTORE(0) MSTORE(32) KECCAK256",
    description: "Candidate fusion: OpenZeppelin MerkleProof commutative hash pair step",
    code: (() => {
      const a = new Asm();
      a.push(256).push(0x1122334455667788n);
      a.label("loop");
      for (let u = 0; u < 4; u++) {
        a.pushN(32, WIDE_A + BigInt(u)); // [acc, proof]
        a.op(OP.DUP2, OP.DUP2, OP.LT).jumpiTo(`swap${u}`);
        a.op(OP.PUSH0, OP.MSTORE).push(0x20).op(OP.MSTORE);
        a.jumpTo(`h${u}`);
        a.label(`swap${u}`);
        a.push(0x20).op(OP.MSTORE, OP.PUSH0, OP.MSTORE);
        a.label(`h${u}`);
        a.push(0x40).op(OP.PUSH0, OP.KECCAK256);
      }
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  add({
    name: "cand_76_selector_bsearch_16",
    fusion_status: "candidate",
    group: "solidity_dispatch",
    pattern: "16-way Solidity binary-search selector tree (DUP1 PUSH4 GT JUMPI)",
    description: "Candidate fusion: 16-function Solidity dispatcher binary-search walk",
    code: (() => {
      const a = new Asm();
      a.push(512).push(0x88888888n);
      a.label("loop");
      // 4 levels of binary search (log2(16) = 4 comparisons) + leaf EQ check
      a.op(OP.DUP1).pushN(4, 0x80000000n).op(OP.GT).jumpiTo("hi1");
      a.jumpTo("leaf");
      a.label("hi1");
      a.op(OP.DUP1).pushN(4, 0xc0000000n).op(OP.GT).jumpiTo("leaf");
      a.op(OP.DUP1).pushN(4, 0xa0000000n).op(OP.GT).jumpiTo("leaf");
      a.op(OP.DUP1).pushN(4, 0x90000000n).op(OP.GT).jumpiTo("leaf");
      a.op(OP.DUP1).pushN(4, 0x88888888n).op(OP.EQ).jumpiTo("leaf");
      a.label("leaf");
      a.push(1).op(OP.ADD).push(0xffffffffn).op(OP.AND).push(0x88000000n).op(OP.OR);
      a.op(OP.SWAP1).push(1).op(OP.SWAP1, OP.SUB, OP.SWAP1, OP.DUP2).jumpiTo("loop");
      a.op(OP.SWAP1, OP.POP).returnTop(true);
      return a.toHex();
    })(),
  });

  return specs;
}

const specs = buildAll();
const implementedCount = specs.filter((s) => s.fusion_status === "implemented").length;
const candidateCount = specs.filter((s) => s.fusion_status === "candidate").length;

const manifest = {
  schema_version: 1,
  suite: "fusions",
  tier: 3,
  generated_at: new Date().toISOString(),
  count: specs.length,
  implemented_count: implementedCount,
  candidate_count: candidateCount,
  candidate_to_implemented_ratio: Number((candidateCount / implementedCount).toFixed(2)),
  workloads: [],
};

for (const s of specs) {
  const w = makeWorkload({
    name: s.name,
    category: s.fusion_status === "implemented" ? "fusion_implemented" : "fusion_candidate",
    hardfork: "OSAKA",
    description: s.description,
    code: s.code,
    calldata: s.calldata ?? "0x",
    storage: s.storage ?? [],
    meta: {
      fusion_status: s.fusion_status,
      fusion_group: s.group,
      pattern: s.pattern,
      synthetic_op: s.synthetic_op ?? null,
    },
  });
  const file = `${s.name}.json`;
  fs.writeFileSync(path.join(OUT_DIR, file), JSON.stringify(w, null, 2) + "\n");
  manifest.workloads.push({
    name: s.name,
    fusion_status: s.fusion_status,
    fusion_group: s.group,
    pattern: s.pattern,
    synthetic_op: s.synthetic_op ?? null,
    description: s.description,
    hardfork: "OSAKA",
    file,
  });
}

fs.writeFileSync(path.join(OUT_DIR, "manifest.json"), JSON.stringify(manifest, null, 2) + "\n");
console.log(`Generated ${specs.length} fusion/candidate workloads (${implementedCount} implemented, ${candidateCount} candidates = ${manifest.candidate_to_implemented_ratio}x) in ${OUT_DIR}`);
