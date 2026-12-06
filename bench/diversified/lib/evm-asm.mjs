/**
 * Lightweight, zero-dependency EVM bytecode assembler & canonical workload builder
 * for diversified anti-overfitting benchmark suites (hardforks, fusions/candidates,
 * diagnostics, and randomized synthetic blocks).
 *
 * Every emitted contract terminates via `RETURN(0, 32)` with a deterministic
 * non-zero 32-byte checksum so cross-EVM differential verification catches both
 * gas mismatches and silent semantic bugs.
 */

export const OP = {
  STOP: 0x00,
  ADD: 0x01,
  MUL: 0x02,
  SUB: 0x03,
  DIV: 0x04,
  SDIV: 0x05,
  MOD: 0x06,
  SMOD: 0x07,
  ADDMOD: 0x08,
  MULMOD: 0x09,
  EXP: 0x0a,
  SIGNEXTEND: 0x0b,

  LT: 0x10,
  GT: 0x11,
  SLT: 0x12,
  SGT: 0x13,
  EQ: 0x14,
  ISZERO: 0x15,
  AND: 0x16,
  OR: 0x17,
  XOR: 0x18,
  NOT: 0x19,
  BYTE: 0x1a,
  SHL: 0x1b,
  SHR: 0x1c,
  SAR: 0x1d,
  CLZ: 0x1e,

  KECCAK256: 0x20,

  ADDRESS: 0x30,
  BALANCE: 0x31,
  ORIGIN: 0x32,
  CALLER: 0x33,
  CALLVALUE: 0x34,
  CALLDATALOAD: 0x35,
  CALLDATASIZE: 0x36,
  CALLDATACOPY: 0x37,
  CODESIZE: 0x38,
  CODECOPY: 0x39,
  GASPRICE: 0x3a,
  EXTCODESIZE: 0x3b,
  EXTCODECOPY: 0x3c,
  RETURNDATASIZE: 0x3d,
  RETURNDATACOPY: 0x3e,
  EXTCODEHASH: 0x3f,

  BLOCKHASH: 0x40,
  COINBASE: 0x41,
  TIMESTAMP: 0x42,
  NUMBER: 0x43,
  DIFFICULTY: 0x44,
  PREVRANDAO: 0x44,
  GASLIMIT: 0x45,
  CHAINID: 0x46,
  SELFBALANCE: 0x47,
  BASEFEE: 0x48,
  BLOBHASH: 0x49,
  BLOBBASEFEE: 0x4a,

  POP: 0x50,
  MLOAD: 0x51,
  MSTORE: 0x52,
  MSTORE8: 0x53,
  SLOAD: 0x54,
  SSTORE: 0x55,
  JUMP: 0x56,
  JUMPI: 0x57,
  PC: 0x58,
  MSIZE: 0x59,
  GAS: 0x5a,
  JUMPDEST: 0x5b,
  TLOAD: 0x5c,
  TSTORE: 0x5d,
  MCOPY: 0x5e,
  PUSH0: 0x5f,

  PUSH1: 0x60,
  PUSH2: 0x61,
  PUSH3: 0x62,
  PUSH4: 0x63,
  PUSH8: 0x67,
  PUSH10: 0x69,
  PUSH16: 0x6f,
  PUSH20: 0x73,
  PUSH32: 0x7f,

  DUP1: 0x80,
  DUP2: 0x81,
  DUP3: 0x82,
  DUP4: 0x83,
  DUP5: 0x84,
  DUP6: 0x85,
  DUP7: 0x86,
  DUP8: 0x87,
  DUP9: 0x88,
  DUP10: 0x89,
  DUP11: 0x8a,
  DUP12: 0x8b,
  DUP13: 0x8c,
  DUP14: 0x8d,
  DUP15: 0x8e,
  DUP16: 0x8f,

  SWAP1: 0x90,
  SWAP2: 0x91,
  SWAP3: 0x92,
  SWAP4: 0x93,
  SWAP5: 0x94,
  SWAP6: 0x95,
  SWAP7: 0x96,
  SWAP8: 0x97,
  SWAP9: 0x98,
  SWAP10: 0x99,
  SWAP11: 0x9a,
  SWAP12: 0x9b,
  SWAP13: 0x9c,
  SWAP14: 0x9d,
  SWAP15: 0x9e,
  SWAP16: 0x9f,

  LOG0: 0xa0,
  LOG1: 0xa1,
  LOG2: 0xa2,
  LOG3: 0xa3,
  LOG4: 0xa4,

  CREATE: 0xf0,
  CALL: 0xf1,
  CALLCODE: 0xf2,
  RETURN: 0xf3,
  DELEGATECALL: 0xf4,
  CREATE2: 0xf5,
  STATICCALL: 0xfa,
  REVERT: 0xfd,
  INVALID: 0xfe,
  SELFDESTRUCT: 0xff,
};

export class Asm {
  constructor() {
    this.bytes = [];
    this.labels = new Map();
    this.fixups = [];
  }

  get pc() {
    return this.bytes.length;
  }

  op(...ops) {
    for (const b of ops) {
      if (typeof b !== "number" || b < 0 || b > 255) {
        throw new Error(`Invalid opcode byte: ${b}`);
      }
      this.bytes.push(b);
    }
    return this;
  }

  raw(hexStr) {
    const clean = hexStr.replace(/^0x/i, "");
    if (clean.length % 2 !== 0) throw new Error(`Odd hex length: ${hexStr}`);
    for (let i = 0; i < clean.length; i += 2) {
      this.bytes.push(parseInt(clean.slice(i, i + 2), 16));
    }
    return this;
  }

  /** Push an integer using minimal PUSH1..PUSH32 (never PUSH0, safe on Frontier+). */
  push(val) {
    let n = typeof val === "bigint" ? val : BigInt(val);
    if (n < 0n) throw new Error(`Negative push value: ${val}`);
    if (n === 0n) {
      this.bytes.push(OP.PUSH1, 0x00);
      return this;
    }
    const hex = n.toString(16);
    const padded = hex.length % 2 === 1 ? "0" + hex : hex;
    const len = padded.length / 2;
    if (len > 32) throw new Error(`Value exceeds 32 bytes: ${val}`);
    this.bytes.push(OP.PUSH1 + len - 1);
    for (let i = 0; i < padded.length; i += 2) {
      this.bytes.push(parseInt(padded.slice(i, i + 2), 16));
    }
    return this;
  }

  /** Push exact N-byte big-endian immediate (1..32). */
  pushN(byteLen, val) {
    if (byteLen < 1 || byteLen > 32) throw new Error(`Bad pushN length: ${byteLen}`);
    const n = typeof val === "bigint" ? val : BigInt(val);
    const hex = n.toString(16).padStart(byteLen * 2, "0");
    if (hex.length > byteLen * 2) throw new Error(`Value overflows PUSH${byteLen}: ${val}`);
    this.bytes.push(OP.PUSH1 + byteLen - 1);
    for (let i = 0; i < hex.length; i += 2) {
      this.bytes.push(parseInt(hex.slice(i, i + 2), 16));
    }
    return this;
  }

  /** Push 0 using PUSH0 (Shanghai+) or PUSH1 0 (Frontier+). */
  pushZero(usePush0 = true) {
    if (usePush0) this.bytes.push(OP.PUSH0);
    else this.bytes.push(OP.PUSH1, 0x00);
    return this;
  }

  label(name) {
    if (this.labels.has(name)) throw new Error(`Duplicate label: ${name}`);
    this.labels.set(name, this.bytes.length);
    this.bytes.push(OP.JUMPDEST);
    return this;
  }

  /** Emit PUSH2 <label_pc> patched at assemble time. */
  pushLabel(name) {
    this.bytes.push(OP.PUSH2);
    this.fixups.push({ offset: this.bytes.length, name });
    this.bytes.push(0x00, 0x00);
    return this;
  }

  jumpTo(name) {
    return this.pushLabel(name).op(OP.JUMP);
  }

  jumpiTo(name) {
    return this.pushLabel(name).op(OP.JUMPI);
  }

  /** Return the top-of-stack word via MSTORE(0) + RETURN(0, 32). */
  returnTop(usePush0 = false) {
    this.pushZero(usePush0).op(OP.MSTORE);
    this.push(32).pushZero(usePush0).op(OP.RETURN);
    return this;
  }

  toHex() {
    const out = Uint8Array.from(this.bytes);
    for (const { offset, name } of this.fixups) {
      const target = this.labels.get(name);
      if (target === undefined) throw new Error(`Undefined label: ${name}`);
      if (target > 0xffff) throw new Error(`Label ${name} exceeds 64KB: ${target}`);
      out[offset] = (target >> 8) & 0xff;
      out[offset + 1] = target & 0xff;
    }
    let hex = "0x";
    for (let i = 0; i < out.length; i++) {
      hex += out[i].toString(16).padStart(2, "0");
    }
    return hex;
  }
}

export const CALLER = "0x1111111111111111111111111111111111111111";
export const TARGET = "0xcccccccccccccccccccccccccccccccccccccccc";
export const HELPER = "0x2222222222222222222222222222222222222222";
export const HELPER2 = "0x3333333333333333333333333333333333333333";

/**
 * Build a canonical workload JSON compatible with ALL 7 compare-* runners.
 */
export function makeWorkload({
  name,
  category,
  hardfork = "OSAKA",
  description,
  code,
  calldata = "0x",
  value = "0x0",
  gasLimit = "0x1000000", // 16,777,216 (EIP-7825 Osaka compliant)
  extraAccounts = [],
  storage = [],
  accessList = [],
  meta = {},
}) {
  return {
    name,
    category,
    source: `guillotine:bench/diversified/${category}#${name}`,
    description,
    hardfork,
    jit_eligible: true,
    ...meta,
    block: {
      number: "0x1945000",
      timestamp: "0x69345000",
      coinbase: "0x0000000000000000000000000000000000000000",
      basefee: "0x0",
      prevrandao: "0x0000000000000000000000000000000000000000000000000000000000000042",
      gas_limit: "0x7fffffffffffffff",
      chain_id: "0x1",
    },
    accounts: [
      {
        address: CALLER,
        balance: "0x7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
        nonce: 0,
        code: "0x",
        storage: [],
      },
      {
        address: TARGET,
        balance: "0x1000000000000000000",
        nonce: 1,
        code,
        storage,
      },
      ...extraAccounts,
    ],
    tx: {
      caller: CALLER,
      to: TARGET,
      value,
      input: calldata,
      gas_limit: gasLimit,
      gas_price: "0x0",
      nonce: 0,
      access_list: accessList,
    },
  };
}

export function pad32(val) {
  const n = typeof val === "bigint" ? val : BigInt(val);
  return "0x" + n.toString(16).padStart(64, "0");
}
