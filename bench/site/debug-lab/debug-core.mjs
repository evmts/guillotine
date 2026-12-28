/**
 * EVM Benchmark Debug, Bytecode Analysis, Diff & Issue Attribution Core.
 *
 * Pure ES module (zero Node-only imports) so the exact same analyzer,
 * disassembler, fusion/JIT detector, diff engine, and issue detector run in:
 *   - Node/Bun benchmark harnesses (Guillotine bench/compare, zevm bench/cross-client)
 *   - Offline agent artifact generators
 *   - Live browser UI on benchmarks.tevm.sh (including BYOB custom bytecode)
 */

// ---------------------------------------------------------------------------
// 1. Complete Frontier -> Osaka EVM Opcode Table
// ---------------------------------------------------------------------------

const PRECOMPILE_NAMES = {
  0x01: "ecrecover",
  0x02: "sha256",
  0x03: "ripemd160",
  0x04: "identity",
  0x05: "modexp",
  0x06: "bn254_add",
  0x07: "bn254_mul",
  0x08: "bn254_pairing",
  0x09: "blake2f",
  0x0a: "kzg_point_eval",
  0x0b: "bls12_g1add",
  0x0c: "bls12_g1msm",
  0x0d: "bls12_g2add",
  0x0e: "bls12_g2msm",
  0x0f: "bls12_pairing",
  0x10: "bls12_map_fp_to_g1",
  0x11: "bls12_map_fp2_to_g2",
  0x100: "p256verify",
};

const KNOWN_SELECTORS = {
  "0xa9059cbb": "transfer(address,uint256)",
  "0x23b872dd": "transferFrom(address,address,uint256)",
  "0x095ea7b3": "approve(address,uint256)",
  "0x70a08231": "balanceOf(address)",
  "0xdd62ed3e": "allowance(address,address)",
  "0x18160ddd": "totalSupply()",
  "0x022c0d9f": "swap(uint256,uint256,address,bytes)",
  "0x128acb08": "swap(address,bool,int256,uint160,bytes)",
  "0x3593564c": "execute(bytes,bytes[],uint256)",
  "0x38ed1739": "swapExactTokensForTokens(...)",
  "0x7ff36ab5": "swapExactETHForTokens(...)",
  "0x18cbafe5": "swapExactTokensForETH(...)",
  "0xd0e30db0": "deposit()",
  "0x2e1a7d4d": "withdraw(uint256)",
  "0x1fad948c": "handleOps(UserOperation[],address)",
  "0x765e827f": "handleOps(PackedUserOperation[],address)",
  "0x3df02124": "exchange(int128,int128,uint256,uint256)",
  "0x52bbbe29": "swap(SingleSwap,FundManagement,uint256,uint256)",
  "0xac9650d8": "multicall(bytes[])",
  "0x82ad56cb": "aggregate3(Call3[])",
  "0x08c379a0": "Error(string)",
  "0x4e487b71": "Panic(uint256)",
};

const PANIC_CODES = {
  0x00: "Generic compiler panic",
  0x01: "Assertion violated (assert(false))",
  0x11: "Arithmetic overflow / underflow",
  0x12: "Division or modulo by zero",
  0x21: "Invalid enum conversion",
  0x22: "Incorrectly encoded storage byte array",
  0x31: "Pop on empty array",
  0x32: "Array index out of bounds",
  0x41: "Out of memory (too much allocated)",
  0x51: "Zero-initialized function pointer call",
};

function buildOpcodeTable() {
  const T = new Array(256);
  for (let i = 0; i < 256; i++) {
    T[i] = {
      code: i,
      name: `INVALID_0x${i.toString(16).padStart(2, "0")}`,
      category: "invalid",
      baseGas: 0,
      pops: 0,
      pushes: 0,
      immBytes: 0,
      terminates: true,
      jitKind: "invalid",
    };
  }
  const def = (code, name, category, baseGas, pops, pushes, jitKind, terminates = false) => {
    T[code] = { code, name, category, baseGas, pops, pushes, immBytes: 0, terminates, jitKind };
  };

  // Stop & Arithmetic
  def(0x00, "STOP", "control", 0, 0, 0, "control", true);
  def(0x01, "ADD", "arithmetic", 3, 2, 1, "inline_alu");
  def(0x02, "MUL", "arithmetic", 5, 2, 1, "inline_alu");
  def(0x03, "SUB", "arithmetic", 3, 2, 1, "inline_alu");
  def(0x04, "DIV", "arithmetic", 5, 2, 1, "helper_alu");
  def(0x05, "SDIV", "arithmetic", 5, 2, 1, "helper_alu");
  def(0x06, "MOD", "arithmetic", 5, 2, 1, "helper_alu");
  def(0x07, "SMOD", "arithmetic", 5, 2, 1, "helper_alu");
  def(0x08, "ADDMOD", "arithmetic", 8, 3, 1, "helper_alu");
  def(0x09, "MULMOD", "arithmetic", 8, 3, 1, "helper_alu");
  def(0x0a, "EXP", "arithmetic", 10, 2, 1, "gas_segment_break");
  def(0x0b, "SIGNEXTEND", "arithmetic", 5, 2, 1, "helper_alu");

  // Comparison & Bitwise
  def(0x10, "LT", "bitwise_cmp", 3, 2, 1, "inline_alu");
  def(0x11, "GT", "bitwise_cmp", 3, 2, 1, "inline_alu");
  def(0x12, "SLT", "bitwise_cmp", 3, 2, 1, "inline_alu");
  def(0x13, "SGT", "bitwise_cmp", 3, 2, 1, "inline_alu");
  def(0x14, "EQ", "bitwise_cmp", 3, 2, 1, "inline_alu");
  def(0x15, "ISZERO", "bitwise_cmp", 3, 1, 1, "inline_alu");
  def(0x16, "AND", "bitwise_cmp", 3, 2, 1, "inline_alu");
  def(0x17, "OR", "bitwise_cmp", 3, 2, 1, "inline_alu");
  def(0x18, "XOR", "bitwise_cmp", 3, 2, 1, "inline_alu");
  def(0x19, "NOT", "bitwise_cmp", 3, 1, 1, "inline_alu");
  def(0x1a, "BYTE", "bitwise_cmp", 3, 2, 1, "helper_alu");
  def(0x1b, "SHL", "bitwise_cmp", 3, 2, 1, "helper_alu");
  def(0x1c, "SHR", "bitwise_cmp", 3, 2, 1, "helper_alu");
  def(0x1d, "SAR", "bitwise_cmp", 3, 2, 1, "helper_alu");
  def(0x1e, "CLZ", "bitwise_cmp", 5, 1, 1, "helper_alu"); // EIP-7939 Osaka

  // Keccak
  def(0x20, "KECCAK256", "keccak", 30, 2, 1, "gas_segment_break");

  // Environmental
  def(0x30, "ADDRESS", "env", 2, 0, 1, "env");
  def(0x31, "BALANCE", "env", 100, 1, 1, "host_trampoline");
  def(0x32, "ORIGIN", "env", 2, 0, 1, "env");
  def(0x33, "CALLER", "env", 2, 0, 1, "env");
  def(0x34, "CALLVALUE", "env", 2, 0, 1, "env");
  def(0x35, "CALLDATALOAD", "env", 3, 1, 1, "memory");
  def(0x36, "CALLDATASIZE", "env", 2, 0, 1, "env");
  def(0x37, "CALLDATACOPY", "memory", 3, 3, 0, "host_trampoline");
  def(0x38, "CODESIZE", "env", 2, 0, 1, "env");
  def(0x39, "CODECOPY", "memory", 3, 3, 0, "host_trampoline");
  def(0x3a, "GASPRICE", "env", 2, 0, 1, "env");
  def(0x3b, "EXTCODESIZE", "env", 100, 1, 1, "host_trampoline");
  def(0x3c, "EXTCODECOPY", "memory", 100, 4, 0, "host_trampoline");
  def(0x3d, "RETURNDATASIZE", "env", 2, 0, 1, "host_trampoline");
  def(0x3e, "RETURNDATACOPY", "memory", 3, 3, 0, "host_trampoline");
  def(0x3f, "EXTCODEHASH", "env", 100, 1, 1, "host_trampoline");

  // Block Info
  def(0x40, "BLOCKHASH", "env", 20, 1, 1, "host_trampoline");
  def(0x41, "COINBASE", "env", 2, 0, 1, "env");
  def(0x42, "TIMESTAMP", "env", 2, 0, 1, "env");
  def(0x43, "NUMBER", "env", 2, 0, 1, "env");
  def(0x44, "PREVRANDAO", "env", 2, 0, 1, "env");
  def(0x45, "GASLIMIT", "env", 2, 0, 1, "env");
  def(0x46, "CHAINID", "env", 2, 0, 1, "env");
  def(0x47, "SELFBALANCE", "env", 5, 0, 1, "host_trampoline");
  def(0x48, "BASEFEE", "env", 2, 0, 1, "env");
  def(0x49, "BLOBHASH", "env", 3, 1, 1, "host_trampoline");
  def(0x4a, "BLOBBASEFEE", "env", 2, 0, 1, "env");

  // Stack, Memory, Storage, Flow
  def(0x50, "POP", "stack", 2, 1, 0, "stack");
  def(0x51, "MLOAD", "memory", 3, 1, 1, "memory");
  def(0x52, "MSTORE", "memory", 3, 2, 0, "memory");
  def(0x53, "MSTORE8", "memory", 3, 2, 0, "memory");
  def(0x54, "SLOAD", "storage", 100, 1, 1, "host_trampoline");
  def(0x55, "SSTORE", "storage", 100, 2, 0, "host_trampoline");
  def(0x56, "JUMP", "control", 8, 1, 0, "control", true);
  def(0x57, "JUMPI", "control", 10, 2, 0, "control");
  def(0x58, "PC", "control", 2, 0, 1, "stack");
  def(0x59, "MSIZE", "memory", 2, 0, 1, "memory");
  def(0x5a, "GAS", "env", 2, 0, 1, "env");
  def(0x5b, "JUMPDEST", "control", 1, 0, 0, "control");
  def(0x5c, "TLOAD", "storage", 100, 1, 1, "host_trampoline");
  def(0x5d, "TSTORE", "storage", 100, 2, 0, "host_trampoline");
  def(0x5e, "MCOPY", "memory", 3, 3, 0, "gas_segment_break");
  def(0x5f, "PUSH0", "stack", 2, 0, 1, "stack");

  // PUSH1..PUSH32
  for (let n = 1; n <= 32; n++) {
    T[0x5f + n] = {
      code: 0x5f + n,
      name: `PUSH${n}`,
      category: "stack",
      baseGas: 3,
      pops: 0,
      pushes: 1,
      immBytes: n,
      terminates: false,
      jitKind: "stack",
    };
  }
  // DUP1..DUP16
  for (let n = 1; n <= 16; n++) {
    def(0x7f + n, `DUP${n}`, "stack", 3, n, n + 1, "stack");
  }
  // SWAP1..SWAP16
  for (let n = 1; n <= 16; n++) {
    def(0x8f + n, `SWAP${n}`, "stack", 3, n + 1, n + 1, "stack");
  }
  // LOG0..LOG4
  for (let n = 0; n <= 4; n++) {
    def(0xa0 + n, `LOG${n}`, "logs", 375 + n * 375, 2 + n, 0, "host_trampoline");
  }

  // System / Calls
  def(0xf0, "CREATE", "calls", 32000, 3, 1, "host_trampoline");
  def(0xf1, "CALL", "calls", 100, 7, 1, "host_trampoline");
  def(0xf2, "CALLCODE", "calls", 100, 7, 1, "host_trampoline");
  def(0xf3, "RETURN", "control", 0, 2, 0, "gas_segment_break", true);
  def(0xf4, "DELEGATECALL", "calls", 100, 6, 1, "host_trampoline");
  def(0xf5, "CREATE2", "calls", 32000, 4, 1, "host_trampoline");
  def(0xfa, "STATICCALL", "calls", 100, 6, 1, "host_trampoline");
  def(0xfd, "REVERT", "control", 0, 2, 0, "gas_segment_break", true);
  def(0xfe, "INVALID", "invalid", 0, 0, 0, "invalid", true);
  def(0xff, "SELFDESTRUCT", "calls", 5000, 1, 0, "host_exit", true);

  return T;
}

export const OPCODE_TABLE = buildOpcodeTable();

export const CATEGORY_META = {
  arithmetic: { label: "Arithmetic (ALU)", color: "#f97316" },
  bitwise_cmp: { label: "Bitwise & Compare", color: "#fb923c" },
  stack: { label: "Stack (PUSH/DUP/SWAP)", color: "#38bdf8" },
  memory: { label: "Memory (MLOAD/MSTORE/COPY)", color: "#a855f7" },
  storage: { label: "Storage (SLOAD/SSTORE/T*)", color: "#f43f5e" },
  keccak: { label: "Keccak-256", color: "#eab308" },
  control: { label: "Control Flow (JUMP/JUMPI)", color: "#14b8a6" },
  calls: { label: "Calls & Creates", color: "#ec4899" },
  env: { label: "Context & Calldata", color: "#64748b" },
  logs: { label: "Logs (LOG0..4)", color: "#84cc16" },
  invalid: { label: "Invalid / Data", color: "#475569" },
};

// ---------------------------------------------------------------------------
// 2. Hex & Bytecode Helpers
// ---------------------------------------------------------------------------

export function cleanHex(raw) {
  if (typeof raw !== "string") return "";
  const stripped = raw.trim().replace(/^0x/i, "").replace(/\s+/g, "").toLowerCase();
  return stripped;
}

export function hexToBytes(hex) {
  const h = cleanHex(hex);
  if (!h.length) return new Uint8Array(0);
  const even = h.length % 2 === 0 ? h : `0${h}`;
  const out = new Uint8Array(even.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = parseInt(even.slice(i * 2, i * 2 + 2), 16) || 0;
  }
  return out;
}

export function bytesToHex(bytes, prefix = true) {
  let s = prefix ? "0x" : "";
  for (let i = 0; i < bytes.length; i++) {
    s += bytes[i].toString(16).padStart(2, "0");
  }
  return s;
}

/**
 * Lightweight deterministic 64-bit FNV-1a fingerprint hex (works identically
 * in browser and Node without async SubtleCrypto).
 */
export function fastFingerprintHex(bytes) {
  let h1 = 0xcbf29ce484222325n;
  let h2 = 0x100000001b3n;
  let mask = 0xffffffffffffffffn;
  for (let i = 0; i < bytes.length; i++) {
    h1 ^= BigInt(bytes[i]);
    h1 = (h1 * h2) & mask;
  }
  return h1.toString(16).padStart(16, "0");
}

/**
 * Detect trailing Solidity / Vyper CBOR metadata suffix so disassembly
 * distinguishes executable bytecode from embedded compiler metadata.
 */
function detectMetadataOffset(bytes) {
  if (bytes.length < 12) return bytes.length;
  const cborLen = (bytes[bytes.length - 2] << 8) | bytes[bytes.length - 1];
  if (cborLen >= 8 && cborLen <= 256 && cborLen + 2 < bytes.length) {
    const start = bytes.length - 2 - cborLen;
    // Solidity CBOR map starts with 0xa1..0xa5 and commonly contains "ipfs", "bzzr", or "solc"
    const head = bytes[start];
    if (head >= 0xa1 && head <= 0xa5) {
      let ascii = "";
      for (let i = start; i < bytes.length - 2; i++) {
        const b = bytes[i];
        ascii += b >= 32 && b <= 126 ? String.fromCharCode(b) : ".";
      }
      if (ascii.includes("ipfs") || ascii.includes("bzzr") || ascii.includes("solc") || ascii.includes("vyper")) {
        return start;
      }
    }
  }
  return bytes.length;
}

function isPushOp(code) {
  return code === 0x5f || (code >= 0x60 && code <= 0x7f);
}

function pushImmToBigInt(instr) {
  if (instr.opcode === 0x5f) return 0n;
  if (!instr.immHex) return 0n;
  return BigInt("0x" + instr.immHex);
}

function pushFitsU64(instr) {
  if (instr.opcode === 0x5f) return true;
  if (instr.immLen <= 8) return true;
  const v = pushImmToBigInt(instr);
  return v <= 0xffffffffffffffffn;
}

// ---------------------------------------------------------------------------
// 3. Disassembler + Guillotine-Faithful Fusion & Control-Flow Analysis
// ---------------------------------------------------------------------------

export function disassembleBytecode(hexStr) {
  const bytes = typeof hexStr === "string" ? hexToBytes(hexStr) : hexStr;
  const metadataOffset = detectMetadataOffset(bytes);
  const metadataBytesLen = bytes.length - metadataOffset;
  const instructions = [];
  const jumpdestSet = new Set();

  let pc = 0;
  let idx = 0;
  while (pc < metadataOffset) {
    const opcode = bytes[pc];
    const info = OPCODE_TABLE[opcode];
    const immLen = info.immBytes;
    const availImm = Math.min(immLen, Math.max(0, metadataOffset - pc - 1));
    let immHex = "";
    if (availImm > 0) {
      for (let j = 0; j < availImm; j++) {
        immHex += bytes[pc + 1 + j].toString(16).padStart(2, "0");
      }
    }
    const endPc = pc + 1 + availImm;
    let rawHex = "";
    for (let j = pc; j < endPc; j++) {
      rawHex += bytes[j].toString(16).padStart(2, "0");
    }
    const isJumpdest = opcode === 0x5b;
    if (isJumpdest) jumpdestSet.add(pc);

    instructions.push({
      idx,
      pc,
      endPc,
      opcode,
      name: info.name,
      category: info.category,
      baseGas: info.baseGas,
      pops: info.pops,
      pushes: info.pushes,
      immLen: availImm,
      immHex,
      rawHex,
      jitKind: info.jitKind,
      terminates: info.terminates,
      isJumpdest,
      staticJumpTarget: null,
      isBackEdge: false,
      fusion: null,
      precompileTarget: null,
      selectorHint: null,
    });
    pc = endPc;
    idx++;
  }

  // Pass 2: Static jump resolution, back-edge / loop detection, selectors, precompiles
  const staticJumps = [];
  const backEdges = [];
  const selectors = [];
  const precompileCalls = [];

  for (let i = 0; i < instructions.length; i++) {
    const ins = instructions[i];

    // Static JUMP / JUMPI target (preceded by PUSH*)
    if ((ins.opcode === 0x56 || ins.opcode === 0x57) && i > 0 && isPushOp(instructions[i - 1].opcode)) {
      const targetBig = pushImmToBigInt(instructions[i - 1]);
      if (targetBig <= 0xffffffn) {
        const targetPc = Number(targetBig);
        const valid = jumpdestSet.has(targetPc);
        ins.staticJumpTarget = targetPc;
        const isBack = valid && targetPc < ins.pc;
        ins.isBackEdge = isBack;
        staticJumps.push({ fromPc: ins.pc, toPc: targetPc, op: ins.name, valid, isBackEdge: isBack });
        if (isBack) {
          backEdges.push({
            loopHeaderPc: targetPc,
            latchPc: ins.pc,
            op: ins.name,
            spanBytes: ins.pc - targetPc,
          });
        }
      }
    }

    // Solidity function selector dispatcher: PUSH4 <sel> ... EQ
    if (ins.opcode === 0x63 && ins.immLen === 4) {
      const look = instructions.slice(i + 1, Math.min(instructions.length, i + 5));
      if (look.some((x) => x.opcode === 0x14 || x.opcode === 0x10 || x.opcode === 0x11)) {
        const selHex = `0x${ins.immHex}`;
        ins.selectorHint = KNOWN_SELECTORS[selHex] || selHex;
        if (!selectors.some((s) => s.selector === selHex)) {
          selectors.push({
            selector: selHex,
            pc: ins.pc,
            signature: KNOWN_SELECTORS[selHex] || null,
          });
        }
      }
    }

    // Precompile call detection: CALL / STATICCALL preceded by precompile address push.
    // Avoid false positives from Solidity `PUSH1 0x04` (selector length) in large contracts.
    if (ins.opcode === 0xfa || ins.opcode === 0xf1) {
      // In CALL/STATICCALL stack order, `address` is 2nd arg from top (just before `gas` push),
      // so the address literal typically sits 1-4 instructions before CALL/STATICCALL.
      const windowStart = Math.max(0, i - 4);
      for (let k = i - 1; k >= windowStart; k--) {
        const prev = instructions[k];
        if (isPushOp(prev.opcode) && prev.immLen <= 2) {
          const addrNum = Number(pushImmToBigInt(prev));
          if (!PRECOMPILE_NAMES[addrNum]) continue;
          // In large Solidity contracts (>1 KB), PUSH1 0x01/0x02/0x04 are ubiquitous integer/offset constants.
          // Only tag low precompiles in large contracts when explicitly in GAS-push + addr-push pattern (k === i - 2 or i - 1)
          // and skip 0x04 (identity) unless contract is small (<1 KB).
          if (bytes.length > 1024 && (addrNum === 0x04 || (addrNum <= 0x04 && i - k > 2))) continue;
          ins.precompileTarget = {
            address: `0x${addrNum.toString(16).padStart(40, "0")}`,
            shortAddress: `0x${addrNum.toString(16).padStart(2, "0")}`,
            name: PRECOMPILE_NAMES[addrNum],
          };
          precompileCalls.push({
            pc: ins.pc,
            callOp: ins.name,
            ...ins.precompileTarget,
          });
          break;
        }
      }
    }
  }

  // Pass 3: Guillotine-faithful Superinstruction Fusion detection
  // Mirrors Guillotine/src/opcodes/opcode_synthetic.zig exactly.
  const fusionSpans = [];
  const fusionByPattern = {};
  let fusedOpsCollapsed = 0;

  const markFusion = (startIdx, count, pattern, desc) => {
    const startPc = instructions[startIdx].pc;
    const endPc = instructions[startIdx + count - 1].endPc;
    const span = { startIdx, endIdx: startIdx + count - 1, startPc, endPc, count, pattern, desc };
    fusionSpans.push(span);
    fusionByPattern[pattern] = (fusionByPattern[pattern] || 0) + 1;
    fusedOpsCollapsed += count - 1;
    for (let k = 0; k < count; k++) {
      instructions[startIdx + k].fusion = {
        pattern,
        desc,
        role: k === 0 ? "head" : "tail",
        spanCount: count,
        startPc,
      };
    }
  };

  let i = 0;
  while (i < instructions.length) {
    const a = instructions[i];
    const b = instructions[i + 1];
    const c = instructions[i + 2];

    // 3-opcode control fusions: (ISZERO|EQ|LT|GT) + PUSHn + JUMPI -> *_JUMPI
    if (
      c &&
      (a.opcode === 0x15 || a.opcode === 0x14 || a.opcode === 0x10 || a.opcode === 0x11) &&
      isPushOp(b.opcode) &&
      c.opcode === 0x57 &&
      c.staticJumpTarget !== null &&
      jumpdestSet.has(c.staticJumpTarget)
    ) {
      const pat = `${a.name}_JUMPI`;
      markFusion(i, 3, pat, `${a.name}+PUSH+JUMPI static branch fusion`);
      i += 3;
      continue;
    }

    // 3-opcode arithmetic+stack fusion: PUSH + ADD + DUP1 -> PUSH_ADD_DUP1
    if (c && isPushOp(a.opcode) && b.opcode === 0x01 && c.opcode === 0x80) {
      const mode = pushFitsU64(a) ? "INLINE" : "WIDE";
      markFusion(i, 3, `PUSH_ADD_DUP1_${mode}`, "PUSH+ADD+DUP1 fusion");
      i += 3;
      continue;
    }

    // 2-opcode PUSH + op fusions
    if (b && isPushOp(a.opcode)) {
      // Static JUMP / JUMPI
      if (b.opcode === 0x56 && b.staticJumpTarget !== null && jumpdestSet.has(b.staticJumpTarget)) {
        markFusion(i, 2, "JUMP_TO_STATIC_LOCATION", "Direct static JUMP (skip jump table lookup)");
        i += 2;
        continue;
      }
      if (b.opcode === 0x57 && b.staticJumpTarget !== null && jumpdestSet.has(b.staticJumpTarget)) {
        markFusion(i, 2, "JUMPI_TO_STATIC_LOCATION", "Direct static JUMPI (skip jump table lookup)");
        i += 2;
        continue;
      }
      // AND_MASK160: PUSH20 0xff..ff + AND
      if (b.opcode === 0x16 && a.opcode === 0x73 && a.immHex === "ffffffffffffffffffffffffffffffffffffffff") {
        markFusion(i, 2, "AND_MASK160", "Solidity 160-bit address mask fusion");
        i += 2;
        continue;
      }
      // PUSH + SHL/SHR inline
      if ((b.opcode === 0x1b || b.opcode === 0x1c) && (a.opcode === 0x5f || a.opcode === 0x60)) {
        markFusion(i, 2, `PUSH_${b.name}_INLINE`, `PUSH+${b.name} inline shift fusion`);
        i += 2;
        continue;
      }
      // PUSH + MLOAD/MSTORE/MSTORE8 inline
      if ((b.opcode === 0x51 || b.opcode === 0x52 || b.opcode === 0x53) && pushFitsU64(a)) {
        markFusion(i, 2, `PUSH_${b.name}_INLINE`, `PUSH+${b.name} inline memory offset fusion`);
        i += 2;
        continue;
      }
      // PUSH + ADD/SUB/MUL/DIV/AND/OR/XOR
      if (
        b.opcode === 0x01 ||
        b.opcode === 0x02 ||
        b.opcode === 0x03 ||
        b.opcode === 0x04 ||
        b.opcode === 0x16 ||
        b.opcode === 0x17 ||
        b.opcode === 0x18
      ) {
        const mode = pushFitsU64(a) ? "INLINE" : "WIDE";
        markFusion(i, 2, `PUSH_${b.name}_${mode}`, `PUSH+${b.name} (${mode === "INLINE" ? "64-bit inline" : "wide limbs"}) fusion`);
        i += 2;
        continue;
      }
    }

    i++;
  }

  return {
    bytesLen: bytes.length,
    executableBytesLen: metadataOffset,
    metadataBytesLen,
    metadataOffset,
    fingerprint: fastFingerprintHex(bytes),
    instructions,
    jumpdests: Array.from(jumpdestSet).sort((a, b) => a - b),
    staticJumps,
    backEdges,
    selectors,
    precompileCalls,
    fusionSpans,
    fusionByPattern,
    fusedOpsCollapsed,
  };
}

// ---------------------------------------------------------------------------
// 4. High-Level Workload / Bytecode Bottleneck & JIT Profiling
// ---------------------------------------------------------------------------

export function analyzeBytecode(hexStr, opts = {}) {
  const dis = disassembleBytecode(hexStr);
  const { instructions, jumpdests, backEdges, fusionSpans, fusionByPattern, fusedOpsCollapsed } = dis;
  const totalOps = instructions.length;

  const categoryCounts = {};
  const opcodeCounts = {};
  const jitKindCounts = {};
  for (const cat of Object.keys(CATEGORY_META)) categoryCounts[cat] = 0;

  let basicBlocks = totalOps > 0 ? 1 : 0;
  for (let i = 0; i < totalOps; i++) {
    const ins = instructions[i];
    categoryCounts[ins.category] = (categoryCounts[ins.category] || 0) + 1;
    opcodeCounts[ins.name] = (opcodeCounts[ins.name] || 0) + 1;
    jitKindCounts[ins.jitKind] = (jitKindCounts[ins.jitKind] || 0) + 1;
    if (i > 0 && (ins.isJumpdest || instructions[i - 1].terminates || instructions[i - 1].opcode === 0x57)) {
      basicBlocks++;
    }
  }

  // Inspect opcodes inside detected loop bodies (headerPc..latchPc)
  const loopProfiles = backEdges.map((edge) => {
    const body = instructions.filter((ins) => ins.pc >= edge.loopHeaderPc && ins.pc <= edge.latchPc);
    const bodyCats = {};
    let bodyFusions = 0;
    for (const ins of body) {
      bodyCats[ins.category] = (bodyCats[ins.category] || 0) + 1;
      if (ins.fusion?.role === "head") bodyFusions++;
    }
    const hasKeccak = (bodyCats.keccak || 0) > 0;
    const hasStorage = (bodyCats.storage || 0) > 0;
    const hasCalls = (bodyCats.calls || 0) > 0;
    const hasMemory = (bodyCats.memory || 0) > 0;
    const aluPct = body.length ? Math.round((((bodyCats.arithmetic || 0) + (bodyCats.bitwise_cmp || 0)) / body.length) * 100) : 0;
    const kind = hasCalls
      ? "call-loop"
      : hasStorage
        ? "storage-loop"
        : hasKeccak
          ? "keccak-loop"
          : aluPct >= 18
            ? "alu-compute-loop"
            : hasMemory
              ? "memory-loop"
              : "control-loop";
    return {
      ...edge,
      opCount: body.length,
      fusionsInLoop: bodyFusions,
      aluPct,
      hasKeccak,
      hasStorage,
      hasCalls,
      hasMemory,
      kind,
    };
  });

  const fusedDispatches = Math.max(0, totalOps - fusedOpsCollapsed);
  const dispatchReductionPct = totalOps > 0 ? Number(((fusedOpsCollapsed / totalOps) * 100).toFixed(1)) : 0;
  const avgOpsPerBlock = basicBlocks > 0 ? Number((totalOps / basicBlocks).toFixed(2)) : 0;

  const topOpcodes = Object.entries(opcodeCounts)
    .sort((a, b) => b[1] - a[1])
    .slice(0, 12)
    .map(([name, count]) => ({
      name,
      count,
      pct: totalOps > 0 ? Number(((count / totalOps) * 100).toFixed(1)) : 0,
    }));

  const categoryShares = Object.entries(categoryCounts)
    .filter(([, c]) => c > 0)
    .sort((a, b) => b[1] - a[1])
    .map(([category, count]) => ({
      category,
      label: CATEGORY_META[category]?.label || category,
      color: CATEGORY_META[category]?.color || "#94a3b8",
      count,
      pct: totalOps > 0 ? Number(((count / totalOps) * 100).toFixed(1)) : 0,
    }));

  // JIT eligibility & characteristics (mirrors Guillotine src/jit/analysis.zig)
  const within24kLimit = dis.bytesLen <= 24576;
  const hostTrampolineOps = (jitKindCounts.host_trampoline || 0) + (jitKindCounts.host_exit || 0);
  const gasSegmentBreaks = (jitKindCounts.gas_segment_break || 0) + hostTrampolineOps;
  const invalidOps = jitKindCounts.invalid || 0;
  const aluOps = (categoryCounts.arithmetic || 0) + (categoryCounts.bitwise_cmp || 0);
  const storageOps = categoryCounts.storage || 0;
  const keccakOps = categoryCounts.keccak || 0;
  const callOps = categoryCounts.calls || 0;
  const memoryOps = categoryCounts.memory || 0;

  const isPrecompileBound =
    opts.category === "precompile" ||
    (dis.precompileCalls.length > 0 && dis.bytesLen < 1024 && totalOps < 250);

  // Primary performance regime classification
  const factors = [];
  const pushFactor = (id, label, score, evidence) => {
    if (score > 0) factors.push({ id, label, score, evidence });
  };

  if (isPrecompileBound) {
    const preNames = [...new Set(dis.precompileCalls.map((p) => p.name))].join(", ") || "precompile";
    pushFactor(
      "precompile",
      `Precompile Cryptography (${preNames})`,
      85,
      `${dis.precompileCalls.length} static precompile call site(s) (${preNames}); host crypto library speed (libsecp256k1/BLST/ADX/SHA-NI) dominates over EVM interpreter dispatch.`,
    );
  }
  if (loopProfiles.some((l) => l.hasKeccak) || (keccakOps > 0 && totalOps < 300)) {
    pushFactor(
      "keccak",
      "Keccak-256 Hashing Intensity",
      loopProfiles.some((l) => l.hasKeccak) ? 70 : 35,
      `${keccakOps} KECCAK256 opcode(s)${loopProfiles.some((l) => l.hasKeccak) ? " inside tight loop(s)" : ""}; asm-keccak (AVX2/BMI2/ARMv8-SHA3) and Keccak memoization policy directly swing throughput.`,
    );
  }
  if (loopProfiles.some((l) => l.hasStorage) || (storageOps >= 4 && totalOps < 800) || (opts.storageSlots || 0) >= 16) {
    pushFactor(
      "storage",
      "State & Storage Access Overhead",
      loopProfiles.some((l) => l.hasStorage) ? 68 : Math.min(55, storageOps * 2 + Math.min(25, (opts.storageSlots || 0) / 4)),
      `${storageOps} SLOAD/SSTORE/T* ops, ${opts.storageSlots || 0} pre-state storage slots; warm-slot hash table probing (HotSlot / FxHash) and journaling/undo-log cost dominate.`,
    );
  }
  if (loopProfiles.some((l) => l.kind === "alu-compute-loop") || (aluOps / Math.max(1, totalOps)) >= 0.18) {
    const aluShare = totalOps > 0 ? Math.round((aluOps / totalOps) * 100) : 0;
    pushFactor(
      "compute_dispatch",
      "256-bit ALU & Dispatch Loop Density",
      loopProfiles.some((l) => l.kind === "alu-compute-loop") ? 72 : Math.min(60, aluShare * 2),
      `${aluOps} ALU/bitwise ops (${aluShare}% of code), ${loopProfiles.length} loop back-edge(s), ${dispatchReductionPct}% Guillotine superinstruction compression (${fusionSpans.length} fused spans).`,
    );
  }
  if (callOps >= 3 || (opts.accountCount || 0) >= 5) {
    pushFactor(
      "calls_frames",
      "Cross-Contract Calls & Frame Allocation",
      Math.min(62, callOps * 5 + (opts.accountCount || 0) * 3),
      `${callOps} CALL/STATICCALL/DELEGATECALL/CREATE op(s) across ${opts.accountCount || 1} account(s); frame setup, stack/memory arena reuse, and sub-call journaling dictate speed.`,
    );
  }
  if (dis.bytesLen >= 8192) {
    pushFactor(
      "cold_analysis",
      "Cold Bytecode Analysis & JUMPDEST Scan",
      Math.min(65, Math.round((dis.bytesLen / 24576) * 65)),
      `${dis.bytesLen.toLocaleString("en-US")} B bytecode (${jumpdests.length} JUMPDESTs, ${basicBlocks} basic blocks); cold-pass dispatch schedule building & JIT compile latency strongly impact first-run time.`,
    );
  }
  if (memoryOps >= 10 && (memoryOps / Math.max(1, totalOps)) >= 0.08) {
    pushFactor(
      "memory",
      "EVM Linear Memory Expansion & Copy",
      Math.min(50, Math.round((memoryOps / Math.max(1, totalOps)) * 240)),
      `${memoryOps} MLOAD/MSTORE/MCOPY ops (${((memoryOps / Math.max(1, totalOps)) * 100).toFixed(1)}%); inline offset fusion and fast memory bounds/gas checks reduce loop overhead.`,
    );
  }
  if (factors.length === 0) {
    pushFactor(
      "dispatch_baseline",
      "Interpreter Dispatch & Basic-Block Overhead",
      50,
      `${totalOps} instructions across ${basicBlocks} basic blocks (avg ${avgOpsPerBlock} ops/block); tail-call threading vs switch dispatch and per-block vs per-opcode gas checks dominate.`,
    );
  }

  factors.sort((a, b) => b.score - a.score);
  const totalScore = factors.reduce((s, f) => s + f.score, 0) || 1;
  const normalizedFactors = factors.slice(0, 5).map((f) => ({
    id: f.id,
    label: f.label,
    weightPct: Math.round((f.score / totalScore) * 100),
    evidence: f.evidence,
  }));

  const primaryRegime = normalizedFactors[0]?.id || "dispatch_baseline";
  const primaryRegimeLabel = normalizedFactors[0]?.label || "Interpreter Dispatch";

  return {
    bytesLen: dis.bytesLen,
    executableBytesLen: dis.executableBytesLen,
    metadataBytesLen: dis.metadataBytesLen,
    fingerprint: dis.fingerprint,
    totalOps,
    fusedDispatches,
    fusionsMatched: fusionSpans.length,
    fusedOpsCollapsed,
    dispatchReductionPct,
    fusionByPattern,
    basicBlocks,
    avgOpsPerBlock,
    jumpdestCount: jumpdests.length,
    staticJumpCount: dis.staticJumps.length,
    loopCount: loopProfiles.length,
    loopProfiles: loopProfiles.slice(0, 24),
    selectorCount: dis.selectors.length,
    selectors: dis.selectors.slice(0, 32),
    precompileCalls: dis.precompileCalls.slice(0, 24),
    categoryCounts,
    categoryShares,
    topOpcodes,
    jitProfile: {
      within24kLimit,
      hostTrampolineOps,
      gasSegmentBreaks,
      invalidOps,
      hostTrampolinePct: totalOps > 0 ? Number(((hostTrampolineOps / totalOps) * 100).toFixed(1)) : 0,
      compileOutlook: !within24kLimit
        ? "exceeds-24k-code-cap"
        : isPrecompileBound
          ? "precompile-bound-minimal-jit-gain"
          : loopProfiles.some((l) => l.kind === "alu-compute-loop") && hostTrampolineOps < totalOps * 0.05
            ? "high-jit-upside-pure-compute"
            : hostTrampolineOps > totalOps * 0.1
              ? "mixed-jit-host-trampoline-bound"
              : "moderate-jit-upside",
    },
    bottleneck: {
      primaryRegime,
      primaryRegimeLabel,
      factors: normalizedFactors,
    },
    // Full instruction stream kept separately or truncated when writing compact artifacts
    _disassembly: dis,
  };
}

/**
 * Analyze a full canonical workload JSON (multiple accounts, target tx.to, calldata, storage).
 */
export function analyzeWorkloadJson(workloadJson) {
  const accounts = workloadJson.accounts || [];
  const txTo = (workloadJson.tx?.to || "").toLowerCase();
  const contracts = [];
  let totalCodeBytes = 0;
  let totalStorageSlots = 0;

  for (const acc of accounts) {
    const codeHex = cleanHex(acc.code || "");
    const slots = Array.isArray(acc.storage) ? acc.storage.length : 0;
    totalStorageSlots += slots;
    if (codeHex.length > 0) {
      const byteLen = codeHex.length / 2;
      totalCodeBytes += byteLen;
      const isTarget = (acc.address || "").toLowerCase() === txTo;
      const analysis = analyzeBytecode(codeHex, {
        category: workloadJson.category,
        accountCount: accounts.length,
        storageSlots: slots,
      });
      contracts.push({
        address: acc.address,
        isTarget,
        storageSlots: slots,
        bytesLen: analysis.bytesLen,
        executableBytesLen: analysis.executableBytesLen,
        metadataBytesLen: analysis.metadataBytesLen,
        fingerprint: analysis.fingerprint,
        totalOps: analysis.totalOps,
        fusedDispatches: analysis.fusedDispatches,
        fusionsMatched: analysis.fusionsMatched,
        dispatchReductionPct: analysis.dispatchReductionPct,
        basicBlocks: analysis.basicBlocks,
        avgOpsPerBlock: analysis.avgOpsPerBlock,
        jumpdestCount: analysis.jumpdestCount,
        loopCount: analysis.loopCount,
        loopProfiles: analysis.loopProfiles,
        selectorCount: analysis.selectorCount,
        selectors: analysis.selectors,
        precompileCalls: analysis.precompileCalls,
        categoryCounts: analysis.categoryCounts,
        categoryShares: analysis.categoryShares,
        topOpcodes: analysis.topOpcodes,
        fusionByPattern: analysis.fusionByPattern,
        jitProfile: analysis.jitProfile,
        bottleneck: analysis.bottleneck,
      });
    }
  }

  // Sort target contract first, then largest code
  contracts.sort((a, b) => (b.isTarget ? 1 : 0) - (a.isTarget ? 1 : 0) || b.bytesLen - a.bytesLen);
  const primary = contracts[0] || null;
  const calldataHex = cleanHex(workloadJson.tx?.input || "");
  const calldataSelector = calldataHex.length >= 8 ? `0x${calldataHex.slice(0, 8)}` : null;

  // Detect direct precompile transaction target (tx.to = 0x00..01..0x11 or 0x0100 with 0 contract code)
  let directPrecompile = null;
  if (txTo) {
    try {
      const addrBig = BigInt(txTo.startsWith("0x") ? txTo : `0x${txTo}`);
      if (addrBig <= 0xffffn && PRECOMPILE_NAMES[Number(addrBig)]) {
        directPrecompile = {
          address: workloadJson.tx.to,
          name: PRECOMPILE_NAMES[Number(addrBig)],
        };
      }
    } catch {}
  }

  // Aggregate opcode stats across all contracts in workload
  const aggCats = {};
  let aggOps = 0;
  let aggFusedCollapsed = 0;
  let aggLoops = 0;
  let aggJumpdests = 0;
  const aggPrecompiles = directPrecompile ? [directPrecompile.name] : [];
  for (const c of contracts) {
    aggOps += c.totalOps;
    aggFusedCollapsed += c.totalOps - c.fusedDispatches;
    aggLoops += c.loopCount;
    aggJumpdests += c.jumpdestCount;
    for (const [k, v] of Object.entries(c.categoryCounts || {})) {
      aggCats[k] = (aggCats[k] || 0) + v;
    }
    for (const p of c.precompileCalls || []) {
      if (!aggPrecompiles.includes(p.name)) aggPrecompiles.push(p.name);
    }
  }

  return {
    name: workloadJson.name,
    category: workloadJson.category,
    hardfork: workloadJson.hardfork,
    description: workloadJson.description || "",
    source: workloadJson.source || "",
    jitEligible: Boolean(workloadJson.jit_eligible),
    tx: {
      caller: workloadJson.tx?.caller || null,
      to: workloadJson.tx?.to || null,
      directPrecompile,
      calldataBytes: calldataHex.length / 2,
      calldataSelector,
      calldataSelectorName: calldataSelector ? KNOWN_SELECTORS[calldataSelector] || null : null,
      gasLimit: workloadJson.tx?.gas_limit || null,
      accessListCount: (workloadJson.tx?.access_list || []).length,
    },
    accountCount: accounts.length,
    contractCount: contracts.length,
    totalCodeBytes,
    totalStorageSlots,
    aggregate: {
      totalOps: aggOps,
      fusedDispatches: Math.max(0, aggOps - aggFusedCollapsed),
      dispatchReductionPct: aggOps > 0 ? Number(((aggFusedCollapsed / aggOps) * 100).toFixed(1)) : 0,
      loopCount: aggLoops,
      jumpdestCount: aggJumpdests,
      precompiles: aggPrecompiles,
      categoryCounts: aggCats,
      categoryShares: Object.entries(aggCats)
        .filter(([, c]) => c > 0)
        .sort((a, b) => b[1] - a[1])
        .map(([category, count]) => ({
          category,
          label: CATEGORY_META[category]?.label || category,
          color: CATEGORY_META[category]?.color || "#94a3b8",
          count,
          pct: aggOps > 0 ? Number(((count / aggOps) * 100).toFixed(1)) : 0,
        })),
    },
    primaryContract: primary || (directPrecompile
      ? {
          address: directPrecompile.address,
          isTarget: true,
          bytesLen: 0,
          totalOps: 0,
          fusedDispatches: 0,
          dispatchReductionPct: 0,
          basicBlocks: 0,
          loopCount: 0,
          precompileCalls: [directPrecompile],
          bottleneck: {
            primaryRegime: "precompile",
            primaryRegimeLabel: `Direct Native Precompile (${directPrecompile.name})`,
            factors: [
              {
                id: "precompile",
                label: `Native Precompile Kernel (${directPrecompile.name})`,
                weightPct: 100,
                evidence: `Transaction targets precompile ${directPrecompile.address} (${directPrecompile.name}) directly with ${calldataHex.length / 2} B calldata and 0 B EVM bytecode.`,
              },
            ],
          },
        }
      : null),
    contracts,
  };
}

// ---------------------------------------------------------------------------
// 5. Diff Engines: Bytecode Diff, Parity/Return-Data Diff, Engine Speed Diff
// ---------------------------------------------------------------------------

function formatInstrSignature(ins) {
  return ins.immHex ? `${ins.name} 0x${ins.immHex}` : ins.name;
}

/**
 * Compute an opcode-level side-by-side diff + structural comparison between
 * two EVM bytecodes. Uses LCS on up to 600 instructions per side (with clean
 * fallback to indexed chunk diff on massive 24KB contracts so it stays fast).
 */
export function diffBytecodes(hexA, hexB, labelA = "Bytecode A", labelB = "Bytecode B") {
  const analysisA = analyzeBytecode(hexA);
  const analysisB = analyzeBytecode(hexB);
  const insA = analysisA._disassembly.instructions;
  const insB = analysisB._disassembly.instructions;

  const sigA = insA.map(formatInstrSignature);
  const sigB = insB.map(formatInstrSignature);
  const identical = analysisA.fingerprint === analysisB.fingerprint && analysisA.bytesLen === analysisB.bytesLen;

  const ops = [];
  const MAX_LCS = 450;
  // Instructions left out of `ops` for display; the summary still counts them.
  const hidden = { added: 0, removed: 0, changed: 0, equal: 0 };

  if (identical) {
    const cap = Math.min(insA.length, 200);
    for (let i = 0; i < cap; i++) {
      ops.push({ type: "eq", a: insA[i], b: insB[i] });
    }
    const omitted = insA.length - cap;
    if (omitted > 0) {
      hidden.equal = omitted;
      ops.push({ type: "skip", count: omitted, label: `${omitted} identical trailing instructions omitted` });
    }
  } else if (insA.length <= MAX_LCS && insB.length <= MAX_LCS) {
    // Classic DP LCS on instruction signatures
    const m = sigA.length;
    const n = sigB.length;
    const dp = Array.from({ length: m + 1 }, () => new Uint16Array(n + 1));
    for (let i = m - 1; i >= 0; i--) {
      for (let j = n - 1; j >= 0; j--) {
        if (sigA[i] === sigB[j]) dp[i][j] = dp[i + 1][j + 1] + 1;
        else dp[i][j] = dp[i + 1][j] >= dp[i][j + 1] ? dp[i + 1][j] : dp[i][j + 1];
      }
    }
    let i = 0;
    let j = 0;
    while (i < m && j < n) {
      if (sigA[i] === sigB[j]) {
        ops.push({ type: "eq", a: insA[i], b: insB[j] });
        i++;
        j++;
      } else if (dp[i + 1][j] >= dp[i][j + 1]) {
        ops.push({ type: "del", a: insA[i], b: null });
        i++;
      } else {
        ops.push({ type: "add", a: null, b: insB[j] });
        j++;
      }
    }
    while (i < m) ops.push({ type: "del", a: insA[i++], b: null });
    while (j < n) ops.push({ type: "add", a: null, b: insB[j++] });
  } else {
    // Fast bounded prefix/suffix + windowed comparison for very large contracts
    let pref = 0;
    const minLen = Math.min(sigA.length, sigB.length);
    while (pref < minLen && sigA[pref] === sigB[pref]) pref++;
    const showPref = Math.min(pref, 40);
    for (let k = 0; k < showPref; k++) ops.push({ type: "eq", a: insA[k], b: insB[k] });
    if (pref > showPref) {
      hidden.equal += pref - showPref;
      ops.push({ type: "skip", count: pref - showPref, label: `${pref - showPref} identical leading instructions omitted` });
    }
    const maxWindow = 250;
    const lim = Math.min(Math.max(sigA.length, sigB.length), pref + maxWindow);
    for (let k = pref; k < lim; k++) {
      const a = insA[k] || null;
      const b = insB[k] || null;
      if (a && b && sigA[k] === sigB[k]) ops.push({ type: "eq", a, b });
      else if (a && b) ops.push({ type: "chg", a, b });
      else if (a) ops.push({ type: "del", a, b: null });
      else if (b) ops.push({ type: "add", a: null, b });
    }
    const rem = Math.max(sigA.length, sigB.length) - lim;
    if (rem > 0) {
      for (let k = lim; k < lim + rem; k++) {
        if (k >= sigB.length) hidden.removed++;
        else if (k >= sigA.length) hidden.added++;
        else if (sigA[k] === sigB[k]) hidden.equal++;
        else hidden.changed++;
      }
      ops.push({ type: "skip", count: rem, label: `${rem} trailing instructions truncated for display` });
    }
  }

  let { added, removed, changed, equal } = hidden;
  for (const op of ops) {
    if (op.type === "add") added++;
    else if (op.type === "del") removed++;
    else if (op.type === "chg") changed++;
    else if (op.type === "eq") equal++;
  }

  const allCats = new Set([...Object.keys(analysisA.categoryCounts), ...Object.keys(analysisB.categoryCounts)]);
  const categoryDiff = [];
  for (const cat of allCats) {
    const ca = analysisA.categoryCounts[cat] || 0;
    const cb = analysisB.categoryCounts[cat] || 0;
    if (ca === 0 && cb === 0) continue;
    categoryDiff.push({
      category: cat,
      label: CATEGORY_META[cat]?.label || cat,
      countA: ca,
      countB: cb,
      delta: cb - ca,
    });
  }
  categoryDiff.sort((x, y) => Math.abs(y.delta) - Math.abs(x.delta));

  return {
    labelA,
    labelB,
    identical,
    summary: {
      bytesA: analysisA.bytesLen,
      bytesB: analysisB.bytesLen,
      bytesDelta: analysisB.bytesLen - analysisA.bytesLen,
      opsA: analysisA.totalOps,
      opsB: analysisB.totalOps,
      opsDelta: analysisB.totalOps - analysisA.totalOps,
      fusionsA: analysisA.fusionsMatched,
      fusionsB: analysisB.fusionsMatched,
      dispatchReductionA: analysisA.dispatchReductionPct,
      dispatchReductionB: analysisB.dispatchReductionPct,
      loopsA: analysisA.loopCount,
      loopsB: analysisB.loopCount,
      blocksA: analysisA.basicBlocks,
      blocksB: analysisB.basicBlocks,
      added,
      removed,
      changed,
      equal,
    },
    categoryDiff,
    hunks: ops,
  };
}

/**
 * Decode standard Solidity revert payload (Error(string) or Panic(uint256)).
 */
export function decodeRevertPayload(hexStr) {
  const h = cleanHex(hexStr);
  if (h.length < 8) return null;
  const sel = `0x${h.slice(0, 8)}`;
  if (sel === "0x4e487b71" && h.length >= 72) {
    const code = Number(BigInt("0x" + h.slice(8, 72)));
    return {
      kind: "Panic",
      code,
      hexCode: `0x${code.toString(16).padStart(2, "0")}`,
      message: PANIC_CODES[code] || `Unknown Solidity Panic(0x${code.toString(16)})`,
    };
  }
  if (sel === "0x08c379a0" && h.length >= 136) {
    try {
      const offset = Number(BigInt("0x" + h.slice(8, 72))) * 2 + 8;
      const strLen = Number(BigInt("0x" + h.slice(offset, offset + 64)));
      const dataStart = offset + 64;
      const bytes = hexToBytes(h.slice(dataStart, dataStart + strLen * 2));
      const msg = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
      return { kind: "Error", message: msg };
    } catch {
      return { kind: "Error", message: "(malformed ABI string)" };
    }
  }
  return { kind: "CustomError", selector: sel, message: `Custom error selector ${sel}` };
}

const GAS_DELTA_HINTS = [
  { delta: 21000, hint: "Exact 21,000 gas: intrinsic transaction base fee (tx envelope vs raw CALL boundary)." },
  { delta: 2000, hint: "Exact 2,000 gas: EIP-2929 cold vs warm SLOAD delta (2100 cold - 100 warm)." },
  { delta: 2500, hint: "Exact 2,500 gas: EIP-2929 cold vs warm account access delta (2600 cold - 100 warm)." },
  { delta: 2900, hint: "Exact 2,900 gas: SSTORE warm clean-reset cost (2900)." },
  { delta: 4800, hint: "Exact 4,800 gas: EIP-3529 SSTORE clear refund (4800)." },
  { delta: 19900, hint: "Exact 19,900 gas: SSTORE zero->nonzero (20000) vs dirty warm (100)." },
  { delta: 20000, hint: "Exact 20,000 gas: SSTORE zero->nonzero fresh slot write." },
  { delta: 100, hint: "Exact 100 gas: single warm access list / SLOAD / CALL warm cost." },
  { delta: 30, hint: "Exact 30 gas: single KECCAK256 base cost." },
];

/**
 * Diff gas, status, and return-data bytes between two execution outputs
 * (used for parity failure diagnostics, bug reports, and live BYOB diffing).
 */
export function diffExecutionOutputs(a, b) {
  const gasA = a?.gas_used ?? null;
  const gasB = b?.gas_used ?? null;
  const gasDelta = gasA !== null && gasB !== null ? gasA - gasB : null;
  const gasHints = [];
  if (gasDelta !== null && gasDelta !== 0) {
    const absD = Math.abs(gasDelta);
    for (const h of GAS_DELTA_HINTS) {
      if (absD === h.delta) gasHints.push(h.hint);
      else if (absD > h.delta && absD % h.delta === 0 && absD / h.delta <= 50) {
        gasHints.push(`${absD / h.delta}× ${h.hint}`);
      }
    }
  }

  const hexA = cleanHex(a?.output_hex || a?.output_prefix || "");
  const hexB = cleanHex(b?.output_hex || b?.output_prefix || "");
  const bytesA = hexToBytes(hexA);
  const bytesB = hexToBytes(hexB);
  const maxLen = Math.max(bytesA.length, bytesB.length);
  let firstDiffByte = null;
  let differingBytes = 0;
  for (let i = 0; i < maxLen; i++) {
    if (bytesA[i] !== bytesB[i]) {
      if (firstDiffByte === null) firstDiffByte = i;
      differingBytes++;
    }
  }

  const wordDiffs = [];
  const totalWords = Math.min(16, Math.ceil(maxLen / 32));
  for (let w = 0; w < totalWords; w++) {
    const wa = hexA.slice(w * 64, (w + 1) * 64).padEnd(64, "·");
    const wb = hexB.slice(w * 64, (w + 1) * 64).padEnd(64, "·");
    if (wa !== wb) {
      wordDiffs.push({
        wordIndex: w,
        byteOffset: w * 32,
        hexA: `0x${wa}`,
        hexB: `0x${wb}`,
      });
    }
  }

  return {
    statusMatch: Boolean(a?.success) === Boolean(b?.success),
    gasMatch: gasA === gasB,
    gasA,
    gasB,
    gasDelta,
    gasHints,
    outputMatch: hexA === hexB && (a?.output_sha256 && b?.output_sha256 ? a.output_sha256 === b.output_sha256 : true),
    outputBytesA: a?.output_bytes ?? bytesA.length,
    outputBytesB: b?.output_bytes ?? bytesB.length,
    firstDiffByte,
    differingBytes,
    wordDiffs,
    revertA: a?.success === false ? decodeRevertPayload(hexA) : null,
    revertB: b?.success === false ? decodeRevertPayload(hexB) : null,
  };
}

// ---------------------------------------------------------------------------
// 6. Engine Architecture Knowledge Base & Speed Attribution ("WHY" Engine)
// ---------------------------------------------------------------------------

export const ENGINE_PROFILES = {
  "guillotine": {
    name: "Guillotine T1",
    language: "Zig",
    tier: "Tier 1 Fused TCO Interpreter",
    dispatch: "Pre-analyzed dispatch schedule with register-passing preserve_none tail calls + basic-block gas/stack batching + 25+ superinstruction fusions (PUSH+ALU, AND_MASK160, CMP+PUSH+JUMPI, static JUMP).",
    jit: false,
    keccakImpl: "keccak-asm (AVX2/ARMv8), uncached by default",
    strengths: ["superinstruction fusion", "basic-block gas batching", "preserve_none tail calls", "tiny peak RSS", "fast cold schedule build"],
    weaknesses: ["warm simulate() snapshots/reverts inside timer", "no LLVM loop vectorization in T1"],
  },
  "guillotine-default": {
    name: "Guillotine Default",
    language: "Zig",
    tier: "Tier 1 Fused TCO Interpreter",
    dispatch: "Pre-analyzed dispatch schedule with register-passing preserve_none tail calls + basic-block gas/stack batching + superinstruction fusions (uncached Keccak).",
    jit: false,
    keccakImpl: "keccak-asm (uncached)",
    strengths: ["superinstruction fusion", "preserve_none tail calls", "basic-block gas batching", "low cold latency"],
    weaknesses: ["no native JIT codegen"],
  },
  "guillotine-fastest": {
    name: "Guillotine Fastest",
    language: "Zig",
    tier: "Tier 1 Fused TCO Interpreter + 131k Keccak Cache",
    dispatch: "Tier 1 fused tail-call interpreter with symmetric 131,072-entry direct-mapped Keccak-256 memo table (inputs ≤128 B).",
    jit: false,
    keccakImpl: "keccak-asm + 131k direct-mapped memo cache",
    strengths: ["superinstruction fusion", "preserve_none tail calls", "131k Keccak cache on repeated mapping slots"],
    weaknesses: ["asymmetric vs uncached engines on Keccak-heavy workloads"],
  },
  "guillotine-nofusion": {
    name: "Guillotine No-Fusion",
    language: "Zig",
    tier: "Tier 1 TCO Interpreter (Fusions OFF — Ablation)",
    dispatch: "Tail-call dispatch with synthetic superinstructions disabled; isolates dispatch threading gains from bytecode fusion.",
    jit: false,
    keccakImpl: "keccak-asm (uncached)",
    strengths: ["clean fusion ablation baseline", "preserve_none tail calls"],
    weaknesses: ["executes 15–35% more dispatches than fused Guillotine T1"],
  },
  "guillotine-jit": {
    name: "Guillotine JIT",
    language: "Zig",
    tier: "Tier 2 Zero-LLVM Native JIT (x86-64 / AArch64)",
    dispatch: "Direct single-pass Zig machine-code emitter with virtual-stack register allocation (compiles in 10 µs–2 ms, 150–1000× faster than LLVM). Calls host trampolines for SLOAD/SSTORE/CALL/KECCAK.",
    jit: true,
    jitBackend: "zero-llvm",
    keccakImpl: "keccak-asm (uncached)",
    strengths: ["sub-millisecond JIT compile", "register-allocated 256-bit ALU loops", "eliminates interpreter dispatch", "dominates cold & realistic-warm JIT"],
    weaknesses: ["less aggressive loop unrolling/GVN than LLVM -O2 on tiny synthetic compute loops", "falls back to T1 on unsupported or >24KB bytecode"],
  },
  "kingfisher": {
    name: "Kingfisher T1",
    language: "Zig",
    tier: "Tier 1 TCO Interpreter (HotSlot Storage)",
    dispatch: "Zero-dependency Zig Tier 1 preserve_none TCO interpreter with single-probe HotSlot storage cache and lazy Tier 0 JUMPDEST scan.",
    jit: false,
    keccakImpl: "pure-Zig Keccak (uncached by default)",
    strengths: ["single-probe HotSlot storage fast path", "tight preserve_none TCO handlers", "fast cold lazy JUMPDEST analysis", "external state reset in harness"],
    weaknesses: ["pure-Zig crypto precompiles trail C/ADX on p256verify/kzg", "no WASM target"],
  },
  "kingfisher-jit": {
    name: "Kingfisher JIT",
    language: "Zig",
    tier: "Tier 2 Native JIT (ARM64 + x86-64)",
    dispatch: "Direct native JIT with inlined storage hot-paths; falls back to Kingfisher T1 when opcode coverage is incomplete.",
    jit: true,
    jitBackend: "zero-llvm",
    keccakImpl: "pure-Zig Keccak (uncached)",
    strengths: ["inlined storage ops in JIT", "fast native loop execution"],
    weaknesses: ["partial x86-64 JIT coverage (20/45 compiled vs 38/45 for Guillotine JIT)", "higher ARM64 RSS & compile latency than Guillotine JIT"],
  },
  "evm2": {
    name: "evm2 Stable",
    language: "Rust",
    tier: "Stable Match-Loop Interpreter (Alloy)",
    dispatch: "Rust stable match-dispatch interpreter (`dispatch_match`) with Fat-LTO and asm-keccak.",
    jit: false,
    keccakImpl: "asm-keccak (uncached in apples-to-apples, 131k cache in CLI default)",
    strengths: ["clean Rust memory layout", "asm-keccak", "fast precompiles"],
    weaknesses: ["match-loop indirect branch misprediction vs TCO", "no superinstruction fusion"],
  },
  "evm2-nightly": {
    name: "evm2 Nightly TCO",
    language: "Rust Nightly",
    tier: "Nightly Tail-Call Interpreter (--cfg tco)",
    dispatch: "Rust nightly explicit tail calls (`become`, `--cfg tco`) eliminating central match loop dispatch bottleneck + Fat-LTO.",
    jit: false,
    keccakImpl: "asm-keccak (uncached unless KC tagged)",
    strengths: ["threaded tail-call dispatch via rustc become", "strong branch prediction per opcode", "fast Rust precompiles"],
    weaknesses: ["no superinstruction fusion (executes every PUSH+op separately)", "no basic-block gas batching"],
  },
  "evm2-nightly-tco": {
    name: "evm2 Nightly TCO",
    language: "Rust Nightly",
    tier: "Nightly Tail-Call Interpreter (--cfg tco)",
    dispatch: "Rust nightly `--cfg tco` explicit tail-call dispatch with uncached asm-keccak.",
    jit: false,
    keccakImpl: "asm-keccak (uncached)",
    strengths: ["tail-call dispatch", "Fat-LTO"],
    weaknesses: ["no opcode fusion", "no basic-block gas batching"],
  },
  "evm2-jit": {
    name: "evm2 LLVM 23 JIT",
    language: "Rust + LLVM 23",
    tier: "LLVM 23.1.7 -O2 Native JIT",
    dispatch: "Lowers EVM bytecode to LLVM IR and runs full LLVM 23 -O2 optimizer (loop unrolling, GVN, SROA, register allocation, SIMD/constant folding). Compile takes 50 ms–1.3 s per contract.",
    jit: true,
    jitBackend: "llvm",
    keccakImpl: "asm-keccak (uncached)",
    strengths: ["full LLVM -O2 loop optimization on long warm synthetic compute loops (e.g. blake2b, sha256, snailtracer)", "constant propagation across basic blocks"],
    weaknesses: ["50–1,300 ms compile latency destroys cold-start & realistic-warm throughput", "high Peak RSS (58 MB binary + LLVM JIT memory)", "needs 4+ extra background cores on 1,000-block replay"],
  },
  "evm2-llvm-jit": {
    name: "evm2 LLVM 23 JIT",
    language: "Rust + LLVM 23",
    tier: "LLVM 23.1.7 -O2 Native JIT",
    dispatch: "LLVM 23.1.7 -O2 JIT lowering EVM bytecode to LLVM IR.",
    jit: true,
    jitBackend: "llvm",
    keccakImpl: "asm-keccak (uncached)",
    strengths: ["LLVM -O2 loop/register optimization on warm compute loops"],
    weaknesses: ["150–1,000× slower compile than zero-LLVM JITs", "severe cold-start penalty"],
  },
  "revm": {
    name: "revm v43",
    language: "Rust",
    tier: "Production Switch-Loop Interpreter",
    dispatch: "Modular Rust switch-table interpreter powering Reth and Foundry; checks stack bounds and gas per instruction with zero opcode fusion.",
    jit: false,
    keccakImpl: "asm-keccak (uncached unless keccak-cache-global enabled)",
    strengths: ["lowest cold CLI startup", "tiny RSS", "modular Inspector/Handler hooks", "battle-tested precompiles"],
    weaknesses: ["central switch dispatch branch mispredictions", "per-opcode gas & stack checks", "no superinstructions or JIT"],
  },
  "evmone-advanced": {
    name: "evmone Advanced",
    language: "C++20",
    tier: "Indirect-Threaded Basic-Block Interpreter",
    dispatch: "Pre-analyzes bytecode into `AdvancedCodeAnalysis` instruction table with basic-block gas & stack-height batching and direct function pointer threading.",
    jit: false,
    keccakImpl: "ethash/keccak C implementation (uncached)",
    strengths: ["basic-block gas/stack pre-computation", "libsecp256k1 precompiles"],
    weaknesses: ["analysis cost penalizes cold first-pass", "larger instruction table memory footprint", "no native JIT or 256-bit superinstruction fusion"],
  },
  "evmone-baseline": {
    name: "evmone Baseline",
    language: "C++20",
    tier: "Switch Interpreter with Minimal Analysis",
    dispatch: "C++20 switch-loop interpreter using compact JUMPDEST bitmask; avoids heavy cold analysis.",
    jit: false,
    keccakImpl: "ethash/keccak C (uncached)",
    strengths: ["fast cold bytecode analysis", "compact memory footprint", "strong on huge cold contracts"],
    weaknesses: ["per-opcode gas & stack checks in warm loops"],
  },
  "ethrex-levm": {
    name: "ethrex-levm",
    language: "Rust",
    tier: "Match-Loop Interpreter",
    dispatch: "Clean Rust match-loop EVM interpreter built for the ethrex execution client.",
    jit: false,
    keccakImpl: "Rust Keccak (uncached)",
    strengths: ["readable spec-faithful Rust architecture", "moderate RSS"],
    weaknesses: ["match-loop dispatch overhead", "per-opcode gas/stack checks", "no fusion or JIT"],
  },
  "gevm": {
    name: "gevm",
    language: "Go",
    tier: "Optimized Go Interpreter",
    dispatch: "Go EVM interpreter with pre-decoded jump tables and reduced allocations compared to geth.",
    jit: false,
    keccakImpl: "Go sha3 / assembly Keccak",
    strengths: ["3× faster than geth while staying in Go"],
    weaknesses: ["Go runtime GC pressure & high RSS on block replays", "Go bounds checks & indirect dispatch overhead"],
  },
  "geth": {
    name: "go-ethereum (geth)",
    language: "Go",
    tier: "Reference Go Interpreter",
    dispatch: "Canonical Ethereum reference jump-table interpreter in Go using `uint256.Int` stack ops and per-opcode dynamic gas/memory callbacks.",
    jit: false,
    keccakImpl: "Go crypto/sha3",
    strengths: ["canonical Ethereum reference semantics", "mature state & tracing ecosystem"],
    weaknesses: ["Go indirect jump-table function call per opcode", "GC allocation pressure (high RSS)", "per-opcode stack/gas overhead (~4–10× behind fused/JIT engines)"],
  },
  "revmc": {
    name: "revmc (LLVM 22 AOT)",
    language: "Rust + LLVM 22",
    tier: "Ahead-of-Time LLVM 22 Compiler",
    dispatch: "Compiles EVM bytecode ahead of time through LLVM 22 into native functions invoked from revm.",
    jit: true,
    jitBackend: "llvm",
    keccakImpl: "revm host Keccak",
    strengths: ["strong warm compute speed on pre-compiled contracts"],
    weaknesses: ["150 ms–6.2 s AOT compile latency disqualifies cold/dynamic workloads"],
  },
};

export function getEngineProfile(engineId) {
  if (ENGINE_PROFILES[engineId]) return ENGINE_PROFILES[engineId];
  const base = engineId.replace(/-(default|fastest|native|cached|uncached|1t.*|pgo.*|bolt.*)$/i, "");
  return (
    ENGINE_PROFILES[base] || {
      name: engineId,
      language: "Unknown",
      tier: "EVM Engine",
      dispatch: "Standard EVM execution engine.",
      jit: engineId.includes("jit"),
      keccakImpl: "standard",
      strengths: [],
      weaknesses: [],
    }
  );
}

export function fmtNsShort(ns) {
  if (ns === null || ns === undefined || !Number.isFinite(ns)) return "—";
  if (ns < 1_000) return `${ns.toFixed(0)} ns`;
  if (ns < 1_000_000) return `${(ns / 1_000).toFixed(2)} µs`;
  if (ns < 1_000_000_000) return `${(ns / 1_000_000).toFixed(2)} ms`;
  return `${(ns / 1_000_000_000).toFixed(2)} s`;
}

/**
 * Compute a deep, evidence-backed diff between Engine A and Engine B on a
 * single workload, including concrete attribution bullets and a deterministic
 * baseline technical explanation (which can be augmented by an LLM pass).
 */
export function diffEnginesOnWorkload({ workloadName, workloadAnalysis, mode, engineAId, engineBId, resultA, resultB, extraContext = {} }) {
  const profA = getEngineProfile(engineAId);
  const profB = getEngineProfile(engineBId);

  const nsA = resultA?.median_ns ?? null;
  const nsB = resultB?.median_ns ?? null;
  const ratioBoverA = nsA > 0 && nsB > 0 ? nsB / nsA : null; // >1 means A is faster
  const isTie = ratioBoverA !== null && ratioBoverA >= 0.95 && ratioBoverA <= 1.05;
  const winner = ratioBoverA === null ? null : isTie ? "tie" : ratioBoverA > 1 ? engineAId : engineBId;
  const winnerRatio = ratioBoverA === null ? null : ratioBoverA >= 1 ? ratioBoverA : 1 / ratioBoverA;

  const compileA = resultA?.compile_ns ?? null;
  const compileB = resultB?.compile_ns ?? null;
  const coldA = extraContext.coldA?.median_ns ?? null;
  const coldB = extraContext.coldB?.median_ns ?? null;
  const coldRatioA = coldA > 0 && nsA > 0 ? coldA / nsA : null;
  const coldRatioB = coldB > 0 && nsB > 0 ? coldB / nsB : null;

  // Calls the warm winner needs to recover its extra compile time (a missing compile time counts as 0)
  let breakevenCalls = null;
  const compileDeltaA = (compileA ?? 0) - (compileB ?? 0);
  if (compileDeltaA > 0 && nsA > 0 && nsB > nsA) {
    breakevenCalls = Math.ceil(compileDeltaA / (nsB - nsA));
  } else if (compileDeltaA < 0 && nsB > 0 && nsA > nsB) {
    breakevenCalls = Math.ceil(-compileDeltaA / (nsA - nsB));
  }

  // Build concrete evidence factors explaining WHY
  const primary = workloadAnalysis?.primaryContract || null;
  const agg = workloadAnalysis?.aggregate || null;
  const bottleneck = primary?.bottleneck || null;
  const drivers = [];

  if (mode === "cold" && (coldRatioA > 2 || coldRatioB > 2 || (primary?.bytesLen || 0) >= 4096)) {
    drivers.push({
      factor: "Cold Startup, Analysis & JIT Compilation",
      impact: "high",
      detail: `Cold first-pass includes bytecode decoding (${(workloadAnalysis?.totalCodeBytes || 0).toLocaleString("en-US")} B across ${workloadAnalysis?.contractCount || 1} contract(s), ${agg?.jumpdestCount || 0} JUMPDESTs) and any JIT compilation. ${
        compileA || compileB
          ? `Compile latency: ${profA.name} ${fmtNsShort(compileA)} vs ${profB.name} ${fmtNsShort(compileB)}.`
          : `Cold/warm ratios: ${profA.name} ${coldRatioA ? coldRatioA.toFixed(1) + "×" : "—"} vs ${profB.name} ${coldRatioB ? coldRatioB.toFixed(1) + "×" : "—"}.`
      }`,
    });
  }

  if (profA.jit !== profB.jit || (profA.jit && profB.jit)) {
    const jitDetail =
      profA.jit && profB.jit
        ? `Both engines compile to native code (${profA.jitBackend || "native"} vs ${profB.jitBackend || "native"}). ${
            breakevenCalls ? `Warm speedup takes ~${breakevenCalls.toLocaleString("en-US")} calls to amortize compile-time delta.` : ""
          } Host trampolines make up ${primary?.jitProfile?.hostTrampolinePct ?? 0}% of static opcodes.`
        : `${profA.jit ? profA.name : profB.name} runs native JIT code while ${profA.jit ? profB.name : profA.name} interprets bytecode. ${
            primary?.loopCount > 0
              ? `${primary.loopCount} tight loop back-edge(s) amplify native register allocation.`
              : "Without deep loops, JIT gains come mainly from eliminating dispatch & stack traffic."
          }`;
    drivers.push({ factor: "JIT Codegen vs Interpreter Dispatch", impact: "high", detail: jitDetail });
  }

  if ((agg?.dispatchReductionPct || 0) >= 8) {
    const noFusionNs = extraContext.nofusionNs ?? null;
    const fusionGain = noFusionNs && nsA && engineAId.startsWith("guillotine") ? noFusionNs / nsA : null;
    drivers.push({
      factor: "Superinstruction Fusion & Basic-Block Batching",
      impact: agg.dispatchReductionPct >= 18 ? "high" : "medium",
      detail: `Bytecode compresses ${agg.totalOps.toLocaleString("en-US")} raw EVM opcodes → ${agg.fusedDispatches.toLocaleString("en-US")} fused dispatches (-${agg.dispatchReductionPct}%), across ${primary?.basicBlocks || 0} basic blocks (avg ${primary?.avgOpsPerBlock || 0} ops/block).${
        fusionGain ? ` Measured fusion ablation on this workload: ${fusionGain.toFixed(2)}× speedup.` : ""
      }`,
    });
  }

  if (bottleneck?.primaryRegime === "storage" || (agg?.categoryCounts?.storage || 0) >= 4) {
    drivers.push({
      factor: "Storage Hashing & Warm-Slot Probing",
      impact: "high",
      detail: `${agg?.categoryCounts?.storage || 0} SLOAD/SSTORE/T* ops and ${workloadAnalysis?.totalStorageSlots || 0} pre-state slots. Single-probe HotSlot caches (Kingfisher) and flat warm-slot hash tables beat generic nested map lookups and journaling.`,
    });
  }

  if (bottleneck?.primaryRegime === "keccak" || (agg?.categoryCounts?.keccak || 0) > 0) {
    drivers.push({
      factor: "Keccak-256 Permutation & Memoization Policy",
      impact: bottleneck?.primaryRegime === "keccak" ? "high" : "medium",
      detail: `${agg?.categoryCounts?.keccak || 0} KECCAK256 opcodes detected. Performance reflects asm-keccak SIMD quality and whether a bounded 131k Keccak memo cache is enabled (symmetric OFF in apples-to-apples tables).`,
    });
  }

  if (bottleneck?.primaryRegime === "precompile" || (agg?.precompiles?.length || 0) > 0) {
    drivers.push({
      factor: "Native Precompile Crypto Backend",
      impact: "high",
      detail: `Invokes precompile(s): ${(agg?.precompiles || []).join(", ")}. Execution time is dominated by native crypto kernels (libsecp256k1, BLST, ADX/BMI2 big-int, SHA-NI) rather than EVM bytecode dispatch.`,
    });
  }

  if ((profA.language === "Go") !== (profB.language === "Go")) {
    drivers.push({
      factor: "Runtime Overhead (Go GC & Jump-Table Calls vs Native Zig/Rust/C++)",
      impact: "medium",
      detail: `Go EVM engines (${profA.language === "Go" ? profA.name : profB.name}) pay per-opcode indirect jump-table dispatch, bounds checks, and GC allocation pressure relative to zero-GC Zig/Rust/C++ engines.`,
    });
  }

  const headline =
    winner === null
      ? `Incomplete timing data to compare ${profA.name} vs ${profB.name} on ${workloadName} (${mode}).`
      : winner === "tie"
        ? `${profA.name} (${fmtNsShort(nsA)}) and ${profB.name} (${fmtNsShort(nsB)}) are statistically tied (${ratioBoverA.toFixed(2)}×, within ±5%) on ${workloadName} (${mode}).`
        : `${winner === engineAId ? profA.name : profB.name} is ${winnerRatio.toFixed(2)}× faster than ${
            winner === engineAId ? profB.name : profA.name
          } on ${workloadName} (${mode}: ${fmtNsShort(nsA)} vs ${fmtNsShort(nsB)}).`;

  return {
    workload: workloadName,
    mode,
    engineA: {
      id: engineAId,
      name: profA.name,
      tier: profA.tier,
      median_ns: nsA,
      mgas_per_sec: resultA?.mgas_per_sec ?? null,
      compile_ns: compileA,
      peak_rss_kb: resultA?.peak_rss_kb ?? null,
      jit_compiled: resultA?.jit_compiled ?? null,
      cold_over_warm: coldRatioA ? Number(coldRatioA.toFixed(2)) : null,
    },
    engineB: {
      id: engineBId,
      name: profB.name,
      tier: profB.tier,
      median_ns: nsB,
      mgas_per_sec: resultB?.mgas_per_sec ?? null,
      compile_ns: compileB,
      peak_rss_kb: resultB?.peak_rss_kb ?? null,
      jit_compiled: resultB?.jit_compiled ?? null,
      cold_over_warm: coldRatioB ? Number(coldRatioB.toFixed(2)) : null,
    },
    speedupAOverB: ratioBoverA !== null ? Number(ratioBoverA.toFixed(3)) : null,
    deltaNs: nsA !== null && nsB !== null ? Number((nsA - nsB).toFixed(2)) : null,
    winner,
    isTie,
    breakevenCalls,
    primaryRegime: bottleneck?.primaryRegime || "dispatch_baseline",
    primaryRegimeLabel: bottleneck?.primaryRegimeLabel || "Interpreter Dispatch",
    headline,
    drivers,
  };
}

/**
 * Aggregate head-to-head diff of Engine A vs Engine B across an entire benchmark suite.
 */
export function diffEnginePairAcrossSuite({ modeResults, workloadMetaMap, workloadAnalysisMap, engineAId, engineBId, mode = "warm" }) {
  const rows = [];
  const byCategory = {};
  const byRegime = {};
  const ratios = [];
  let winsA = 0;
  let winsB = 0;
  let ties = 0;

  for (const [wName, bucket] of Object.entries(modeResults || {})) {
    const rA = bucket?.[engineAId];
    const rB = bucket?.[engineBId];
    if (!rA || !rB || !(rA.median_ns > 0) || !(rB.median_ns > 0)) continue;
    const ratio = rB.median_ns / rA.median_ns; // >1 means A is faster
    ratios.push(ratio);
    const isTie = ratio >= 0.95 && ratio <= 1.05;
    if (isTie) ties++;
    else if (ratio > 1) winsA++;
    else winsB++;

    const meta = workloadMetaMap?.[wName] || {};
    const wa = workloadAnalysisMap?.[wName] || null;
    const cat = meta.category || "other";
    const regime = wa?.primaryContract?.bottleneck?.primaryRegime || "unknown";
    if (!byCategory[cat]) byCategory[cat] = [];
    byCategory[cat].push(ratio);
    if (!byRegime[regime]) byRegime[regime] = [];
    byRegime[regime].push(ratio);

    rows.push({
      workload: wName,
      category: cat,
      regime,
      regimeLabel: wa?.primaryContract?.bottleneck?.primaryRegimeLabel || regime,
      codeBytes: wa?.totalCodeBytes ?? meta.code_bytes ?? null,
      dispatchReductionPct: wa?.aggregate?.dispatchReductionPct ?? null,
      loopCount: wa?.aggregate?.loopCount ?? null,
      medianA: rA.median_ns,
      medianB: rB.median_ns,
      mgasA: rA.mgas_per_sec ?? null,
      mgasB: rB.mgas_per_sec ?? null,
      speedupAOverB: Number(ratio.toFixed(3)),
      winner: isTie ? "tie" : ratio > 1 ? engineAId : engineBId,
    });
  }

  const gm = (arr) => (arr.length ? Number(Math.exp(arr.reduce((s, v) => s + Math.log(v), 0) / arr.length).toFixed(3)) : null);
  const sortedByRatio = [...rows].sort((a, b) => b.speedupAOverB - a.speedupAOverB);

  return {
    engineA: engineAId,
    engineB: engineBId,
    mode,
    count: rows.length,
    geomeanAOverB: gm(ratios),
    winsA,
    winsB,
    ties,
    byCategory: Object.fromEntries(Object.entries(byCategory).map(([k, v]) => [k, { count: v.length, geomeanAOverB: gm(v) }])),
    byRegime: Object.fromEntries(Object.entries(byRegime).map(([k, v]) => [k, { count: v.length, geomeanAOverB: gm(v) }])),
    topWinsA: sortedByRatio.filter((r) => r.winner === engineAId).slice(0, 6),
    topWinsB: sortedByRatio.filter((r) => r.winner === engineBId).reverse().slice(0, 6),
    rows: sortedByRatio,
  };
}

// ---------------------------------------------------------------------------
// 7. Automated Issue, Anomaly & Regression Detector + Repro Bundle Builders
// ---------------------------------------------------------------------------

export function detectBenchmarkIssues({ bareMetalResults, verification, jitAllWorkloads, blocks1000Configs, workloadAnalyses = {} }) {
  const issues = [];
  let seq = 1;
  const addIssue = (item) => {
    issues.push({ id: `ISS-${String(seq++).padStart(3, "0")}`, ...item });
  };

  // 1. Differential parity & execution failures
  for (const [wName, ver] of Object.entries(verification || {})) {
    if (ver && ver.all_match === false) {
      for (const d of ver.discrepancies || []) {
        addIssue({
          severity: "critical",
          category: "parity_mismatch",
          title: `Parity failure: ${d.engine} on ${wName} (${d.mode})`,
          workload: wName,
          engine: d.engine,
          mode: d.mode,
          metric: d.error,
          why: `Differential consensus gate detected a mismatch (${d.error}). Bytecode & output diff must be audited before trusting timings.`,
          reproCmd: `node bench/compare/run.mjs --filter ${wName} --engines ${d.engine},revm --modes ${d.mode}`,
        });
      }
    }
  }

  // 2. Scan 45-workload bare-metal results for speed outliers, JIT fallbacks, anti-JIT, cold cliffs, high variance
  const warmMap = bareMetalResults?.warm || {};
  const coldMap = bareMetalResults?.cold || {};
  const jitMap = bareMetalResults?.jit || {};

  for (const [wName, wBucket] of Object.entries(warmMap)) {
    const wa = workloadAnalyses[wName];
    const entries = Object.entries(wBucket || {}).filter(([, r]) => r && r.median_ns > 0);
    if (entries.length < 2) continue;

    entries.sort((a, b) => a[1].median_ns - b[1].median_ns);
    const [fastestId, fastestRes] = entries[0];

    // Check if Guillotine T1 trails fastest comparable-tier interpreter peer, or Guillotine JIT trails fastest peer overall
    const interpEntries = entries.filter(([id]) => !id.includes("jit") && id !== "revmc");
    const fastestInterp = interpEntries[0] || null;
    const comparePairs = [];
    if (fastestInterp && fastestInterp[0] !== "guillotine") {
      comparePairs.push(["guillotine", fastestInterp[0], fastestInterp[1]]);
    }
    if (fastestId !== "guillotine-jit" && fastestId !== "guillotine") {
      comparePairs.push(["guillotine-jit", fastestId, fastestRes]);
    }
    for (const [targetId, peerId, peerRes] of comparePairs) {
      const targetRes = wBucket[targetId];
      if (!targetRes || !(targetRes.median_ns > 0)) continue;
      const slowRatio = targetRes.median_ns / peerRes.median_ns;
      if (slowRatio >= 1.45) {
        const regime = wa?.primaryContract?.bottleneck?.primaryRegimeLabel || "execution path";
        addIssue({
          severity: slowRatio >= 2.0 ? "high" : "medium",
          category: "speed_outlier",
          title: `${getEngineProfile(targetId).name} trails ${getEngineProfile(peerId).name} by ${slowRatio.toFixed(2)}× on ${wName}`,
          workload: wName,
          engine: targetId,
          compareEngine: peerId,
          mode: "warm",
          metric: `${fmtNsShort(targetRes.median_ns)} vs ${fmtNsShort(peerRes.median_ns)} (${slowRatio.toFixed(2)}× slower)`,
          why: `Dominant workload factor: ${regime}. ${
            wa?.primaryContract?.bottleneck?.factors?.[0]?.evidence || "Inspect bytecode disassembly and hot-loop dispatch."
          }`,
          reproCmd: `node bench/compare/run.mjs --filter ${wName} --engines ${targetId},${peerId} --modes warm`,
        });
      }
    }

    // Anti-JIT check: guillotine-jit slower than guillotine T1 interpreter on warm workload
    const gT1 = wBucket["guillotine"];
    const gJit = wBucket["guillotine-jit"] || jitMap?.[wName]?.["guillotine-jit"];
    if (gT1?.median_ns > 0 && gJit?.median_ns > 0) {
      if (gJit.jit_compiled === false && wa?.category !== "precompile") {
        addIssue({
          severity: "medium",
          category: "jit_fallback",
          title: `Guillotine JIT fell back to interpreter on ${wName}`,
          workload: wName,
          engine: "guillotine-jit",
          mode: "jit",
          metric: `interpreted_frames=${gJit.jit_interpreted_frames ?? "nonzero"}, code=${wa?.totalCodeBytes ?? "?"} B`,
          why: `Contract did not execute 100% natively (${
            wa?.primaryContract?.jitProfile?.within24kLimit === false
              ? "exceeds 24 KB JIT code limit"
              : "unsupported opcode, sub-call initcode, or bailout during compilation"
          }).`,
          reproCmd: `zig-out/bin/guillotine-compare --engine guillotine-jit --workload bench/compare/workloads/${wName}.json --mode jit`,
        });
      } else if (gJit.median_ns > gT1.median_ns * 1.08) {
        const regRatio = gJit.median_ns / gT1.median_ns;
        addIssue({
          severity: "high",
          category: "anti_jit_regression",
          title: `Anti-JIT regression: Guillotine JIT is ${regRatio.toFixed(2)}× slower than T1 on ${wName}`,
          workload: wName,
          engine: "guillotine-jit",
          compareEngine: "guillotine",
          mode: "warm",
          metric: `JIT ${fmtNsShort(gJit.median_ns)} vs T1 ${fmtNsShort(gT1.median_ns)}`,
          why: `Native codegen underperforms Tier 1 fused interpreter—commonly caused by frequent host trampolines (${wa?.primaryContract?.jitProfile?.hostTrampolinePct ?? "?"}% of opcodes) or spill overhead.`,
          reproCmd: `node bench/compare/run.mjs --filter ${wName} --engines guillotine,guillotine-jit --modes warm,jit`,
        });
      }
    }

    // Sampling variance / jitter check (when IQR/p95 present)
    for (const [engId, res] of entries) {
      if (res.iqr_ns > 0 && res.median_ns > 0 && res.iqr_ns / res.median_ns > 0.2) {
        addIssue({
          severity: "low",
          category: "high_variance",
          title: `High timing variance (${((res.iqr_ns / res.median_ns) * 100).toFixed(0)}% IQR) on ${engId} / ${wName}`,
          workload: wName,
          engine: engId,
          mode: "warm",
          metric: `median=${fmtNsShort(res.median_ns)}, IQR=${fmtNsShort(res.iqr_ns)}`,
          why: "High inter-quartile spread indicates CPU frequency scaling, host noise, GC pauses, or short timer-granularity jitter.",
          reproCmd: `taskset -c 8 node bench/compare/run.mjs --filter ${wName} --engines ${engId} --modes warm`,
        });
      }
    }

    // Cold startup cliff check
    const cBucket = coldMap[wName];
    if (cBucket) {
      for (const [engId, cRes] of Object.entries(cBucket)) {
        const wRes = wBucket[engId];
        if (cRes?.median_ns > 0 && wRes?.median_ns > 0 && cRes.median_ns / wRes.median_ns >= 20 && cRes.median_ns >= 100_000) {
          const cliff = cRes.median_ns / wRes.median_ns;
          addIssue({
            severity: "medium",
            category: "cold_compile_cliff",
            title: `Cold-start cliff (${cliff.toFixed(1)}× cold/warm) on ${getEngineProfile(engId).name} / ${wName}`,
            workload: wName,
            engine: engId,
            mode: "cold",
            metric: `cold=${fmtNsShort(cRes.median_ns)} vs warm=${fmtNsShort(wRes.median_ns)}`,
            why: `Bytecode analysis / JUMPDEST scanning / JIT compile dominates first execution on ${(wa?.totalCodeBytes || 0).toLocaleString("en-US")} B contract(s).`,
            reproCmd: `node bench/compare/run.mjs --filter ${wName} --engines ${engId} --modes warm,cold`,
          });
        }
      }
    }
  }

  // 3. Scan 66-workload JIT suite (Guillotine JIT vs evm2 LLVM 23 JIT)
  for (const jw of jitAllWorkloads || []) {
    const gWarm = jw.warm?.g?.median_ns;
    const eWarm = jw.warm?.e?.median_ns;
    const eCompile = jw.warm?.e?.compile_ns;
    const gCompile = jw.warm?.g?.compile_ns;
    if (gWarm > 0 && eWarm > 0 && gWarm / eWarm >= 2.0) {
      const ratio = gWarm / eWarm;
      addIssue({
        severity: ratio >= 4.0 ? "high" : "medium",
        category: "jit_llvm_gap",
        title: `LLVM 23 JIT beats Guillotine JIT by ${ratio.toFixed(2)}× warm on ${jw.name}`,
        workload: jw.name,
        engine: "guillotine-jit",
        compareEngine: "evm2-llvm-jit",
        mode: "jit",
        metric: `Guillotine ${fmtNsShort(gWarm)} (compile ${fmtNsShort(gCompile)}) vs LLVM 23 ${fmtNsShort(eWarm)} (compile ${fmtNsShort(eCompile)})`,
        why: `LLVM -O2 performs multi-pass loop-invariant hoisting, GVN, and aggressive 256-bit narrowing on tight hot loops—at the cost of ${
          eCompile && gCompile ? `${Math.round(eCompile / gCompile)}×` : "100×+"
        } slower compilation.`,
        reproCmd: `node bench/compare/run.mjs --filter ${jw.name} --engines guillotine-jit,evm2-jit --modes jit`,
      });
    }
  }

  // 4. Scan 1,000-block configs for disclosed fairness flags / asymmetries
  for (const cfg of blocks1000Configs || []) {
    if (cfg.unrealistic) {
      addIssue({
        severity: "info",
        category: "harness_asymmetry",
        title: `Realism flag on 1,000-block row: ${cfg.short_name || cfg.name}`,
        workload: "blocks_1000",
        engine: cfg.id,
        mode: "blocks_1000",
        metric: `Cold ${cfg.cold_mgas ?? "—"} MGas/s`,
        why: cfg.unrealistic_reason || "Timed measurement depends on information from the timed blocks themselves.",
        reproCmd: `See Methodology §1 (Realism Flags) on benchmarks.tevm.sh`,
      });
    }
    if ((cfg.cores || cfg.threads || 1) > 1 && (cfg.cores || 1) !== 16) {
      addIssue({
        severity: "info",
        category: "harness_asymmetry",
        title: `Multi-core budget (${cfg.cores || cfg.threads} cores) on 1,000-block row: ${cfg.short_name || cfg.name}`,
        workload: "blocks_1000",
        engine: cfg.id,
        mode: "blocks_1000",
        metric: `${cfg.cores || cfg.threads} cores · Cold ${cfg.cold_mgas ?? "—"} MGas/s`,
        why: "Uses extra background cores (e.g. LLVM background compile workers) compared to 1-core pinned rows; excluded from 1-core headline rankings.",
        reproCmd: `Filter with "Show 1-Core Only" in the 1,000-Block table.`,
      });
    }
  }

  const sevOrder = { critical: 0, high: 1, medium: 2, low: 3, info: 4 };
  issues.sort((a, b) => (sevOrder[a.severity] ?? 9) - (sevOrder[b.severity] ?? 9));
  return issues;
}

/**
 * Format a pre-filled GitHub Issue markdown body for any benchmark issue,
 * parity failure, or performance gap.
 */
export function buildGitHubIssueMarkdown({ title, issue, workloadAnalysis, engineDiff, parityDiff, environment }) {
  const lines = [];
  lines.push(`## ${title || issue?.title || "Benchmark Issue Report"}`);
  lines.push("");
  if (issue) {
    lines.push(`- **Severity:** \`${issue.severity}\` | **Category:** \`${issue.category}\``);
    if (issue.workload) lines.push(`- **Workload:** \`${issue.workload}\``);
    if (issue.engine) lines.push(`- **Engine:** \`${issue.engine}\`${issue.compareEngine ? ` vs \`${issue.compareEngine}\`` : ""}`);
    if (issue.metric) lines.push(`- **Observed:** ${issue.metric}`);
    if (issue.why) lines.push(`- **Initial Diagnosis:** ${issue.why}`);
    lines.push("");
  }
  if (parityDiff && (!parityDiff.gasMatch || !parityDiff.outputMatch || !parityDiff.statusMatch)) {
    lines.push("### Parity Diff");
    lines.push(`- **Gas:** \`${parityDiff.gasA}\` vs \`${parityDiff.gasB}\` (delta \`${parityDiff.gasDelta}\`)`);
    if (parityDiff.gasHints?.length) lines.push(`- **Gas Delta Hint:** ${parityDiff.gasHints.join(" | ")}`);
    lines.push(`- **Output Match:** \`${parityDiff.outputMatch}\` (first differing byte: \`${parityDiff.firstDiffByte ?? "n/a"}\`)`);
    if (parityDiff.revertA) lines.push(`- **Decoded Revert A:** \`${parityDiff.revertA.kind}\` — ${parityDiff.revertA.message}`);
    if (parityDiff.revertB) lines.push(`- **Decoded Revert B:** \`${parityDiff.revertB.kind}\` — ${parityDiff.revertB.message}`);
    lines.push("");
  }
  if (engineDiff) {
    lines.push("### Engine Comparison");
    lines.push(`- **Summary:** ${engineDiff.headline}`);
    for (const d of engineDiff.drivers || []) {
      lines.push(`- **${d.factor}:** ${d.detail}`);
    }
    lines.push("");
  }
  if (workloadAnalysis) {
    const p = workloadAnalysis.primaryContract;
    lines.push("### Bytecode Anatomy");
    lines.push(
      `- **Size:** ${workloadAnalysis.totalCodeBytes} B across ${workloadAnalysis.contractCount} contract(s), ${workloadAnalysis.aggregate?.totalOps ?? 0} opcodes, ${workloadAnalysis.aggregate?.dispatchReductionPct ?? 0}% Guillotine fusion compression, ${workloadAnalysis.aggregate?.loopCount ?? 0} loop(s)`,
    );
    if (p?.bottleneck) lines.push(`- **Dominant Bottleneck:** ${p.bottleneck.primaryRegimeLabel}`);
    if (p?.topOpcodes?.length) {
      lines.push(`- **Top Opcodes:** ${p.topOpcodes.slice(0, 6).map((o) => `\`${o.name}\` (${o.pct}%)`).join(", ")}`);
    }
    lines.push("");
  }
  if (issue?.reproCmd) {
    lines.push("### Reproduction Command");
    lines.push("```bash");
    lines.push(issue.reproCmd);
    lines.push("```");
    lines.push("");
  }
  if (environment) {
    lines.push("### Environment");
    lines.push("```json");
    lines.push(JSON.stringify(environment, null, 2));
    lines.push("```");
  }
  return lines.join("\n");
}

/**
 * Build a self-contained, token-efficient Markdown prompt/artifact for coding
 * agents (Claude Code, Codex, Antigravity, Smithers) to investigate & fix an issue.
 */
export function buildAgentDebugPrompt({ workloadName, workloadAnalysis, engineDiff, aiExplanation, issue, artifactUrl }) {
  const lines = [];
  lines.push(`# Agent Benchmark Debug Brief: \`${workloadName || issue?.workload || "suite"}\``);
  lines.push("");
  if (artifactUrl) lines.push(`Machine-readable artifact: \`${artifactUrl}\``);
  if (issue) {
    lines.push(`## Target Issue (${issue.severity.toUpperCase()} · ${issue.category})`);
    lines.push(`- **Title:** ${issue.title}`);
    lines.push(`- **Observed:** ${issue.metric}`);
    lines.push(`- **Why:** ${issue.why}`);
    if (issue.reproCmd) lines.push(`- **Repro:** \`${issue.reproCmd}\``);
    lines.push("");
  }
  if (engineDiff) {
    lines.push(`## Head-to-Head Diff (${engineDiff.engineA.name} vs ${engineDiff.engineB.name} · ${engineDiff.mode})`);
    lines.push(engineDiff.headline);
    for (const d of engineDiff.drivers || []) {
      lines.push(`- **${d.factor} [${d.impact}]:** ${d.detail}`);
    }
    lines.push("");
  }
  if (aiExplanation?.summary) {
    lines.push(`## Grounded AI Technical Analysis (${aiExplanation.model || "telemetry-grounded"})`);
    lines.push(aiExplanation.summary);
    if (aiExplanation.why_fastest) lines.push(`- **Why fastest wins:** ${aiExplanation.why_fastest}`);
    if (aiExplanation.why_slowest) lines.push(`- **Why slower engines lag:** ${aiExplanation.why_slowest}`);
    if (aiExplanation.optimization_opportunities?.length) {
      lines.push("- **Actionable optimization targets:**");
      for (const opt of aiExplanation.optimization_opportunities) lines.push(`  - ${opt}`);
    }
    lines.push("");
  }
  if (workloadAnalysis) {
    const agg = workloadAnalysis.aggregate;
    lines.push(`## Bytecode Fingerprint`);
    lines.push(
      `- Contracts: ${workloadAnalysis.contractCount} (${workloadAnalysis.totalCodeBytes} B total), Opcodes: ${agg?.totalOps}, Fused dispatches: ${agg?.fusedDispatches} (-${agg?.dispatchReductionPct}%), Loops: ${agg?.loopCount}, JUMPDESTs: ${agg?.jumpdestCount}`,
    );
    if (agg?.precompiles?.length) lines.push(`- Precompiles: ${agg.precompiles.join(", ")}`);
    if (agg?.categoryShares?.length) {
      lines.push(`- Category mix: ${agg.categoryShares.slice(0, 6).map((c) => `${c.category}=${c.pct}%`).join(", ")}`);
    }
  }
  return lines.join("\n");
}
