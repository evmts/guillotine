// Seeded bytecode for `evm.call` and `block.run`: every opcode byte on every supported fork, gas
// limits around the exact cost, and random programs that keep the stack valid, so most of them get
// past the first instruction. These find differences; official fixtures decide who is right.
import { interesting, random, word } from "./ops.mjs";
import { FORKS, blockWords } from "./fixtures.mjs";

const hex2 = (n) => n.toString(16).padStart(2, "0");
const push = (v) => { const s = v === 0n ? "" : v.toString(16); const t = s.length % 2 ? `0${s}` : s; return v === 0n ? "5f" : hex2(0x5f + t.length / 2) + t; };
const pushWord = (v) => `7f${word(v)}`;
/** Store the top of the stack and return it. */
const RETURN_TOP = "5f5260205ff3";
const ZERO = "0".repeat(64);

function opcodeCases(fork) {
  const out = [];
  const add = (code, gas = "f4240", value = ZERO, input = "-") => out.push({ op: "evm.call", args: [fork, gas, value, input, code], origin: "edge" });
  // Small operands: offsets and sizes stay affordable, and the seven CALL arguments make sense.
  const small = [0x20n, 0x40n, 0n, 0x20n, 0x04n, 0x7n, 0x1000n, 1n].map(push).join("");
  const data = Array.from({ length: 68 }, (_, i) => hex2(i + 1)).join("");
  for (let b = 0; b < 256; b++) {
    const operand = b >= 0x60 && b <= 0x7f ? "a5".repeat(b - 0x5f) : "";
    const deep = b >= 0x80 && b <= 0x9f ? "6001".repeat(12) : "";
    add(`${deep}${small}${hex2(b)}${operand}${RETURN_TOP}`, "f4240", ZERO, data);
    add(hex2(b)); // stack underflow, or a truncated PUSH
    add(`${deep}${small}${hex2(b)}${operand}00`, "1e"); // too little gas for most
  }
  add("5b600056", "186a0"); // JUMPDEST loop until out of gas
  add("600456fe5b00");
  add("600356605b00"); // jump into PUSH data
  add("5f".repeat(1024) + "00");
  add("5f".repeat(1025) + "00"); // stack overflow
  add(`${push(1n << 40n)}51`); // memory expansion beyond any gas
  add(`${pushWord((1n << 256n) - 1n)}51`);
  for (let gas = 0; gas < 40; gas++) add(`600160020160035f5260205ff3`, gas.toString(16)); // every prefix of one straight line
  for (const gas of [2300, 2301, 2302, 5000, 22100, 22106, 22107]) add("60015f5500", gas.toString(16)); // SSTORE stipend rule
  return out;
}

const BINARY = [1, 2, 3, 4, 5, 6, 7, 0x0a, 0x0b, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17, 0x18, 0x1a, 0x1b, 0x1c, 0x1d];
const NULLARY = [0x30, 0x32, 0x33, 0x34, 0x36, 0x38, 0x3a, 0x3d, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x4a, 0x58, 0x59, 0x5a];

/**
 * A program of about `size` steps for `fork`. `callees` are addresses it may call. Opcodes the fork
 * lacks still appear, but seldom, so that most programs run to their end.
 */
export function randomProgram(r, size, fork, callees = []) {
  const has = (since) => parseInt(fork, 16) >= since || r.below(60) === 0;
  let code = "", depth = 0;
  const emit = (text, delta) => { code += text; depth += delta; };
  const need = (n) => { while (depth < n) emit(r.below(3) ? push(interesting(r)) : push(BigInt(r.below(64))), 1); };
  const offset = () => push(BigInt(r.below(256)));
  const steps = (budget, level) => {
    for (let i = 0; i < budget; i++) {
      if (depth > 900) emit("50".repeat(100), -100);
      switch (r.below(18)) {
        case 0: case 1: case 2: case 3: need(2); emit(hex2(BINARY[r.below(BINARY.length)]), -1); break;
        case 4: need(3); emit(r.below(2) ? "08" : "09", -2); break;
        case 5: need(1); emit(r.below(4) === 0 && has(18) ? "1e" : r.below(2) ? "15" : "19", 0); break;
        case 6: { const op = NULLARY[r.below(NULLARY.length)]; if (op !== 0x4a || has(16)) emit(hex2(op), 1); break; }
        case 7: { const n = 1 + r.below(16); need(n); emit(hex2(0x7f + n), 1); break; }
        case 8: { const n = 1 + r.below(16); need(n + 1); emit(hex2(0x8f + n), 0); break; }
        case 9: need(1); emit(offset() + (r.below(4) ? "52" : "53"), -1); break;
        case 10: emit(`${offset()}51`, 1); break;
        case 11: need(1); emit(push(BigInt(r.below(4))) + (r.below(4) || !has(16) ? "55" : "5d"), -1); break;
        case 12: emit(push(BigInt(r.below(4))) + (r.below(4) || !has(16) ? "54" : "5c"), 1); break;
        case 13: emit(`${push(BigInt(r.below(100)))}${offset()}20`, 1); break;
        case 14: emit(push(interesting(r) >> (r.below(2) ? 248n : 0n)) + "35", 1); break;
        case 15: emit(`${push(BigInt(r.below(80)))}${offset()}${offset()}${r.below(3) === 0 && has(16) ? "5e" : r.below(2) ? "37" : "39"}`, 0); break;
        case 16: { const topics = r.below(5); need(topics); emit(`${push(BigInt(r.below(64)))}${offset()}${hex2(0xa0 + topics)}`, -topics); break; }
        default:
          if (level > 1) break;
          if (callees.length && r.below(2)) {
            const op = ["f1", "f4", "fa"][r.below(3)], to = callees[r.below(callees.length)];
            emit(`${push(32n)}${offset()}${push(BigInt(r.below(64)))}${offset()}${op === "f1" ? push(BigInt(r.below(3))) : ""}${push(BigInt(to))}61${(r.below(60000) + 2000).toString(16).padStart(4, "0")}${op}`, 1);
          } else {
            // if (cond) { ... }; PUSH2 is patched so the target is exact, and the body is depth-neutral.
            need(1);
            const at = code.length;
            emit("61000057", -1);
            const before = depth;
            steps(1 + r.below(4), level + 1);
            if (depth < before) while (depth < before) emit("5f", 1);
            else emit("50".repeat(depth - before), before - depth);
            code = `${code.slice(0, at)}61${(code.length / 2).toString(16).padStart(4, "0")}${code.slice(at + 6)}`;
            emit("5b", 0);
          }
      }
    }
  };
  steps(size, 0);
  // Expose what is left: up to eight stack words, then all of low memory.
  for (let i = Math.min(depth, 8); i > 0; i--) emit(`${push(BigInt(0x100 + 32 * i))}52`, -1);
  return code + (r.below(8) ? "6102405ff3" : ["6102405ffd", "00", "fe"][r.below(3)]);
}

export function callCases({ count, seed }) {
  const out = Object.values(FORKS).flatMap(opcodeCases);
  const r = random(BigInt(seed) ^ 0xca11n), forks = Object.values(FORKS);
  for (let i = 0; i < count; i++) {
    const input = r.below(4) ? Array.from({ length: 1 + r.below(100) }, () => hex2(r.below(3) ? r.below(256) : 0)).join("") : "-";
    // Precompiles 2 to 4 only: hash and copy. The curve precompiles have official fixtures.
    const fork = forks[r.below(forks.length)];
    out.push({ op: "evm.call", origin: "random", args: [fork, (r.below(6) ? 1000000 : r.below(3000)).toString(16), word(BigInt(r.below(3))), input, randomProgram(r, 4 + r.below(60), fork, [2, 3, 4, 0x1001])] });
  }
  return out;
}

/** Blocks of random programs that call each other. Some transactions are invalid on purpose. */
export function blockCases({ count, seed }) {
  const r = random(BigInt(seed) ^ 0xb10cn), names = Object.keys(FORKS), out = [];
  for (let i = 0; i < count; i++) {
    const name = names[r.below(names.length)], fork = FORKS[name];
    const contract = (k) => `0x${"c0".repeat(18)}${hex2(0x10)}${hex2(k + 1)}`, sender = (k) => `0x${"5e".repeat(19)}${hex2(k + 1)}`;
    const contracts = 1 + r.below(4), senders = 1 + r.below(3), pre = {};
    const all = Array.from({ length: contracts }, (_, k) => contract(k));
    all.forEach((a) => { pre[a] = { balance: `0x${r.below(1000).toString(16)}`, nonce: "0x1", code: `0x${randomProgram(r, 4 + r.below(40), fork, all)}`, storage: r.below(2) ? { "0x0": "0x1", "0x2": `0x${word(r.word())}` } : {} }; });
    const next = [];
    for (let k = 0; k < senders; k++) { pre[sender(k)] = { balance: r.below(12) ? "0xde0b6b3a7640000" : "0xf4240", nonce: "0x3", code: "0x", storage: {} }; next.push(3); }
    const baseFee = 7 + r.below(2) * 1000, txs = [];
    for (let k = 0, n = 1 + r.below(6); k < n; k++) {
      const from = r.below(senders), dynamic = r.below(2) === 1, wrong = r.below(12) === 0, cheap = dynamic && r.below(12) === 0;
      const create = r.below(8) === 0;
      const tx = { sender: sender(from), to: create ? "" : r.below(5) ? all[r.below(all.length)] : sender(r.below(senders)), nonce: `0x${(next[from] + (wrong ? 1 : 0)).toString(16)}`, gasLimit: `0x${(r.below(16) ? 100000 + r.below(400000) : 21000 + r.below(2000)).toString(16)}`, value: `0x${r.below(5).toString(16)}`,
        data: create ? `0x${randomProgram(r, 3 + r.below(10), fork, all)}` : r.below(2) ? `0x${word(r.word())}` : "0x" };
      if (dynamic) Object.assign(tx, { type: "0x2", maxFeePerGas: `0x${(cheap ? baseFee - 1 : baseFee + 5 + r.below(50)).toString(16)}`, maxPriorityFeePerGas: `0x${r.below(5).toString(16)}`, accessList: r.below(2) ? [{ address: all[0], storageKeys: ["0x0", "0x1"] }] : [] });
      else Object.assign(tx, { type: "0x0", gasPrice: `0x${(baseFee + r.below(50)).toString(16)}` });
      if (!wrong && !cheap) next[from]++;
      txs.push(tx);
    }
    const env = { currentNumber: "0x64", currentTimestamp: "0x65a00000", currentGasLimit: "0x1c9c380", currentCoinbase: `0x${"cb".repeat(20)}`, currentBaseFee: `0x${baseFee.toString(16)}`, currentRandom: `0x${word(r.word())}`, currentExcessBlobGas: "0x0" };
    out.push({ op: "block.run", origin: "random", args: blockWords({ fork: name, env, chainId: "0x1", pre, txs }) });
  }
  return out;
}
