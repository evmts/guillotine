// A plain BigInt interpreter for the same opcode subset as evm2wasm.mjs.
// It is the test oracle, so it shares no code or tables with the compiler and
// favors a literal reading of the specification over speed.
const MOD = 1n << 256n;
const u = (v) => BigInt.asUintN(256, v);
const s = (v) => BigInt.asIntN(256, v);
const abs = (v) => (v < 0n ? -v : v);

const ARITHMETIC = {
  0x01: (a, b) => a + b, 0x02: (a, b) => a * b, 0x03: (a, b) => a - b,
  0x04: (a, b) => (b ? a / b : 0n), 0x05: (a, b) => (b ? s(a) / s(b) : 0n),
  0x06: (a, b) => (b ? a % b : 0n), 0x07: (a, b) => (b ? s(a) % s(b) : 0n),
  0x0b: (a, b) => (a < 31n ? BigInt.asIntN(8 * (Number(a) + 1), b) : b),
  0x10: (a, b) => BigInt(a < b), 0x11: (a, b) => BigInt(a > b),
  0x12: (a, b) => BigInt(s(a) < s(b)), 0x13: (a, b) => BigInt(s(a) > s(b)), 0x14: (a, b) => BigInt(a === b),
  0x16: (a, b) => a & b, 0x17: (a, b) => a | b, 0x18: (a, b) => a ^ b,
  0x1a: (a, b) => (a < 32n ? (b >> (8n * (31n - a))) & 255n : 0n),
  0x1b: (a, b) => (a < 256n ? b << a : 0n), 0x1c: (a, b) => (a < 256n ? b >> a : 0n), 0x1d: (a, b) => s(b) >> (a < 256n ? a : 256n),
};
const ARITHMETIC_GAS = { 0x02: 5, 0x04: 5, 0x05: 5, 0x06: 5, 0x07: 5, 0x0b: 5 };

class Halt extends Error { constructor(status, output = new Uint8Array(0)) { super(); Object.assign(this, { status, output }); } }

/** @returns {{ status: number, gasLeft: number, output: Uint8Array }} */
export function interpret(code, input, gas, keccak256) {
  const stack = [], transient = new Map(), jumpdests = new Set();
  let memory = new Uint8Array(0), pc = 0;
  for (let i = 0; i < code.length; i++) {
    if (code[i] === 0x5b) jumpdests.add(i);
    if (code[i] >= 0x60 && code[i] <= 0x7f) i += code[i] - 0x5f;
  }
  const FAULT = 3, UNSUPPORTED = 4;
  const use = (n) => { gas -= n; if (gas < 0) throw new Halt(FAULT); };
  const pop = () => { if (!stack.length) throw new Halt(FAULT); return stack.pop(); };
  const push = (v) => { if (stack.length === 1024) throw new Halt(FAULT); stack.push(u(v)); };
  const need = (n) => { if (stack.length < n) throw new Halt(FAULT); };
  const cost = (w) => 3 * w + Math.floor((w * w) / 512);
  const touch = (offset, size) => { // returns a Number offset
    if (size === 0n) return 0;
    if (offset + size > 1n << 32n) throw new Halt(FAULT); // unaffordable at any gas this runner allows
    const now = memory.length / 32, then = Math.max(now, Math.ceil(Number(offset + size) / 32));
    use(cost(then) - cost(now));
    if (then > now) { const grown = new Uint8Array(then * 32); grown.set(memory); memory = grown; }
    return Number(offset);
  };
  const bytes = (v, n = 32) => { const b = new Uint8Array(n); for (let i = n - 1; i >= 0; i--) { b[i] = Number(v & 255n); v >>= 8n; } return b; };
  const number = (b) => b.reduce((v, x) => (v << 8n) | BigInt(x), 0n);
  const slice = (from, offset, size) => { const b = new Uint8Array(size); if (offset < BigInt(from.length)) b.set(from.subarray(Number(offset), Number(offset) + size)); return b; };
  const words = (size) => Number((size + 31n) / 32n);
  try {
    for (;;) {
      if (pc >= code.length) throw new Halt(1);
      const op = code[pc];
      if (ARITHMETIC[op]) { need(2); use(ARITHMETIC_GAS[op] ?? 3); const a = pop(), b = pop(); push(ARITHMETIC[op](a, b)); }
      else if (op >= 0x5f && op <= 0x7f) { use(op === 0x5f ? 2 : 3); push(number(slice(code, BigInt(pc + 1), op - 0x5f))); pc += op - 0x5f; }
      else if (op >= 0x80 && op <= 0x8f) { need(op - 0x7f); use(3); push(stack.at(0x7f - op)); }
      else if (op >= 0x90 && op <= 0x9f) { need(op - 0x8e); use(3); const i = stack.length - (op - 0x8e), t = stack.pop(); stack.push(stack[i]); stack[i] = t; }
      else switch (op) {
        case 0x00: throw new Halt(1);
        case 0x08: { need(3); use(8); const a = pop(), b = pop(), n = pop(); push(n ? (a + b) % n : 0n); break; }
        case 0x09: { need(3); use(8); const a = pop(), b = pop(), n = pop(); push(n ? (a * b) % n : 0n); break; }
        case 0x0a: {
          need(2); let a = pop(), e = pop(), r = 1n;
          use(10 + 50 * (e ? Math.ceil(e.toString(16).length / 2) : 0));
          for (; e; e >>= 1n) { if (e & 1n) r = (r * a) % MOD; a = (a * a) % MOD; }
          push(r); break;
        }
        case 0x15: need(1); use(3); push(BigInt(pop() === 0n)); break;
        case 0x19: need(1); use(3); push(~pop()); break;
        case 0x1e: { need(1); use(5); const a = pop(); push(a ? BigInt(256 - a.toString(2).length) : 256n); break; }
        case 0x20: { need(2); const o = pop(), n = pop(); use(30); const at = touch(o, n); use(6 * words(n)); push(number(keccak256(memory.subarray(at, at + Number(n))))); break; }
        case 0x34: case 0x3d: use(2); push(0n); break;
        case 0x35: need(1); use(3); push(number(slice(input, pop(), 32))); break;
        case 0x36: use(2); push(BigInt(input.length)); break;
        case 0x37: case 0x39: { need(3); const to = pop(), from = pop(), n = pop(); use(3); const at = touch(to, n); use(3 * words(n)); memory.set(slice(op === 0x37 ? input : code, from, Number(n)), at); break; }
        case 0x38: use(2); push(BigInt(code.length)); break;
        case 0x50: need(1); use(2); pop(); break;
        case 0x51: { need(1); use(3); const at = touch(pop(), 32n); push(number(memory.subarray(at, at + 32))); break; }
        case 0x52: { need(2); use(3); const at = touch(pop(), 32n); memory.set(bytes(pop()), at); break; }
        case 0x53: { need(2); use(3); const at = touch(pop(), 1n); memory[at] = Number(pop() & 255n); break; }
        case 0x56: case 0x57: {
          need(op - 0x55); use(op === 0x56 ? 8 : 10);
          const to = pop(), taken = op === 0x56 || pop() !== 0n;
          if (!taken) break;
          if (to >= BigInt(code.length) || !jumpdests.has(Number(to))) throw new Halt(FAULT);
          pc = Number(to); continue;
        }
        case 0x58: use(2); push(BigInt(pc)); break;
        case 0x59: use(2); push(BigInt(memory.length)); break;
        case 0x5a: use(2); push(BigInt(gas)); break;
        case 0x5b: use(1); break;
        case 0x5c: need(1); use(100); push(transient.get(pop()) ?? 0n); break;
        case 0x5d: { need(2); use(100); const k = pop(); transient.set(k, pop()); break; }
        case 0x5e: { need(3); const to = pop(), from = pop(), n = pop(); use(3); const at = touch(to, n), f = touch(from, n); use(3 * words(n)); memory.copyWithin(at, f, f + Number(n)); break; }
        case 0xf3: case 0xfd: { need(2); const o = pop(), n = pop(), at = touch(o, n); throw new Halt(op === 0xf3 ? 1 : 2, memory.slice(at, at + Number(n))); }
        case 0xfe: throw new Halt(FAULT);
        default: throw new Halt(UNSUPPORTED);
      }
      pc++;
    }
  } catch (e) {
    if (!(e instanceof Halt)) throw e;
    return { status: e.status, gasLeft: e.status > 2 ? 0 : gas, output: e.output };
  }
}
