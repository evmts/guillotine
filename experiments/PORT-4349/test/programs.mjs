// Seeded program generators. Every failure can be replayed from its seed.
export function rng(seed) { // xorshift128+ over BigInt-free 32-bit state (mulberry32)
  let a = seed >>> 0;
  const next = () => { a = (a + 0x6d2b79f5) | 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return (t ^ (t >>> 14)) >>> 0; };
  const r = (n) => next() % n;
  r.pick = (list) => list[r(list.length)];
  r.bytes = (n) => Uint8Array.from({ length: n }, () => next() & 255);
  return r;
}

const ONES = (1n << 256n) - 1n;
/** Operands biased to the places where limb arithmetic breaks. */
export function operand(r) {
  const bit = BigInt(r(257)), small = BigInt(r(300));
  switch (r(9)) {
    case 0: return small;
    case 1: return (1n << bit) & ONES;
    case 2: return ((1n << bit) - 1n) & ONES;
    case 3: return (ONES - small) & ONES;
    case 4: return (1n << 255n) + small;
    case 5: return BigInt(r(2 ** 32)) * BigInt(r.pick([1, 2 ** 32, 3]));
    case 6: { // limbs drawn from {0, 1, max, random}
      let v = 0n;
      for (let i = 0; i < 4; i++) v = (v << 64n) | r.pick([0n, 1n, (1n << 64n) - 1n, (BigInt(r(2 ** 32)) << 32n) | BigInt(r(2 ** 32))]);
      return v;
    }
    case 7: { // 32-bit digits drawn from extremes, which reaches the rare division corrections
      let v = 0n;
      for (let i = 0; i < 8; i++) v = (v << 32n) | r.pick([0n, 1n, 0x7fffffffn, 0x80000000n, 0xfffffffen, 0xffffffffn]);
      return v;
    }
    default: return BigInt("0x" + Array.from(r.bytes(1 + r(32)), (b) => b.toString(16).padStart(2, "0")).join(""));
  }
}

export class Asm {
  constructor() { this.code = []; this.labels = new Map(); this.fixes = []; }
  op(...b) { this.code.push(...b); return this; }
  push(v, width) {
    v = BigInt(v);
    const n = width ?? Math.ceil(v.toString(16).length / 2) * (v ? 1 : 0);
    this.code.push(0x5f + n);
    for (let i = n - 1; i >= 0; i--) this.code.push(Number((v >> BigInt(8 * i)) & 255n));
    return this;
  }
  label(name) { this.labels.set(name, this.code.length); return this.op(0x5b); }
  ref(name) { this.op(0x61); this.fixes.push([this.code.length, name]); return this.op(0, 0); }
  bytes() {
    for (const [at, name] of this.fixes) { const pc = this.labels.get(name); this.code[at] = pc >> 8; this.code[at + 1] = pc & 255; }
    return Uint8Array.from(this.code);
  }
}

const BINARY = [1, 2, 3, 4, 5, 6, 7, 0x0a, 0x0b, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17, 0x18, 0x1a, 0x1b, 0x1c, 0x1d];
const word = (v) => Uint8Array.from({ length: 32 }, (_, i) => Number((v >> BigInt(8 * (31 - i))) & 255n));

/** One opcode on edge operands, given as constants or as calldata, returning the result word. */
export function opcodeCase(r) {
  const a = new Asm(), args = [], ternary = r(5) === 0;
  const op = ternary ? r.pick([8, 9]) : r(8) === 0 ? r.pick([0x15, 0x19, 0x1e]) : r.pick(BINARY);
  const arity = ternary ? 3 : [0x15, 0x19, 0x1e].includes(op) ? 1 : 2;
  const input = [];
  for (let i = 0; i < arity; i++) {
    let v = operand(r);
    if (i === arity - 1 && [0x0b, 0x1a, 0x1b, 0x1c, 0x1d].includes(op) && r(4)) v = BigInt(r(r.pick([34, 260])));
    if (r(2)) a.push(v, r(3) ? undefined : 32);
    else { a.push(input.length * 32).op(0x35); input.push(v); }
  }
  a.op(op);
  if (r(3) === 0) a.op(0x15); // comparison results take a different path into ISZERO
  a.op(0x5f, 0x52).push(32).op(0x5f, 0xf3);
  const data = new Uint8Array(input.length * 32);
  input.forEach((v, i) => data.set(word(v), i * 32));
  return { code: a.bytes(), input: data, gas: 100000 };
}

/** A random structured program: straight-line work, branches, bounded loops, internal calls, memory. */
export function program(r) {
  const a = new Asm(), calls = [];
  let labels = 0, height = 0;
  const fresh = () => "l" + labels++;
  const push = () => { if (r(4)) a.push(operand(r)); else if (r(2)) a.push(r(200)).op(0x35); else a.op(r.pick([0x36, 0x38, 0x3d, 0x34, 0x58, 0x59, 0x5a])); height++; };
  const want = (n) => { while (height < n) push(); };
  const offset = () => { a.push(r(12) ? r(700) : operand(r)); height++; };
  const size = () => { a.push(r(12) ? r(120) : operand(r)); height++; };
  const steps = (n, depth) => { for (let i = 0; i < n; i++) step(depth); };
  const step = (depth) => {
    const k = r(33);
    if (k < 5) push();
    else if (k < 12) { want(2); a.op(r.pick(BINARY)); height--; }
    else if (k < 13) { want(3); a.op(r.pick([8, 9])); height -= 2; }
    else if (k < 14) { want(1); a.op(r.pick([0x15, 0x19, 0x1e])); }
    else if (k < 17) { want(1); const n = 1 + r(Math.min(16, height)); a.op(0x7f + n); height++; }
    else if (k < 19) { want(2); const n = 1 + r(Math.min(16, height - 1)); a.op(0x8f + n); }
    else if (k < 20) { want(1); a.op(0x50); height--; }
    else if (k < 22) { want(1); offset(); a.op(r.pick([0x52, 0x52, 0x53])); height -= 2; }
    else if (k < 23) { offset(); a.op(0x51); }
    else if (k < 24) { size(); offset(); a.op(0x20); height--; }
    else if (k < 25) { size(); offset(); offset(); a.op(r.pick([0x37, 0x39, 0x5e])); height -= 3; }
    else if (k < 26) {
      a.push(r(4) ? r.pick([3n, 63n, 64n, 1n << 64n, 1n << 200n]) : operand(r)); height++; // few keys, so calls collide
      if (r(2)) { want(2); a.op(0x90, 0x81, 0x5d, 0x5c); height--; } // store under a key, then read it back
      else a.op(0x5c);
    } else if (k < 29) { // read a key that a later step may store: a stale value shows up in the next call
      a.push(r.pick([3n, 63n, 64n])).op(0x80, 0x5c, 0x15, 0x90, 0x81, 0x90, 0x5d); height++;
    } else if (k < 31 && depth) { // if / else
      const other = fresh(), end = fresh();
      want(2); a.ref(other).op(0x57); height--;
      const h = height;
      steps(1 + r(4), depth - 1); level(h); a.ref(end).op(0x56);
      a.label(other); height = h; steps(r(4), depth - 1); level(h); a.label(end);
    } else if (k < 32 && depth) { // counted loop with the counter on the stack
      const top = fresh(), out = fresh(), n = 1 + r(6);
      a.push(n); height++; const h = height;
      a.label(top).op(0x80, 0x15).ref(out).op(0x57);
      steps(1 + r(4), depth - 1); level(h);
      a.push(1).op(0x90, 0x03).ref(top).op(0x56).label(out);
    } else { // internal call, as Solidity compiles one
      const f = calls.length && r(2) ? r.pick(calls) : null, back = fresh();
      if (!f) { const name = "f" + calls.length; calls.push(name); }
      want(1); a.ref(back).op(0x90).ref(f ?? calls.at(-1)).op(0x56).label(back);
    }
  };
  const level = (h) => { while (height > h) { a.op(0x50); height--; } while (height < h) push(); };
  steps(4 + r(24), 2);
  want(3); a.op(0x5f, 0x52).push(32).op(0x52).push(r(3) ? 64 : r(300)).push(r(40)).op(r(5) ? 0xf3 : 0xfd);
  for (const f of calls) { // stack: back, argument
    a.label(f); height = 1;
    for (let i = r(5); i > 0; i--) a.op(0x80, r.pick(BINARY));
    a.op(0x90, 0x56);
  }
  return { code: a.bytes(), input: r.bytes(r(5) ? r(130) : 0), gas: r(4) ? 200000 : r(3000) };
}

/** Blocks wired at random: loops, irreducible graphs, shared targets entered at different heights. */
export function spaghetti(r) {
  const a = new Asm(), count = 2 + r(7);
  for (let i = r(6); i > 0; i--) a.push(operand(r));
  for (let b = 0; b < count; b++) {
    const target = () => "b" + (r(4) ? b + 1 + r(count - b) : r(count + 1)); // mostly forward, so many runs finish
    a.label("b" + b);
    for (let i = r(6); i > 0; i--) {
      const k = r(10);
      if (k < 4) a.push(r(3) ? r(9) : operand(r));
      else if (k < 5) a.push(r(64)).op(0x35);
      else if (k < 6) a.op(0x7f + 1 + r(3));
      else if (k < 7) a.op(0x8f + 1 + r(3));
      else if (k < 8) a.op(0x50);
      else if (k < 9) a.op(r.pick(BINARY));
      else a.op(r.pick([0x5a, 0x59, 0x36])).push(r(96)).op(0x52);
    }
    const exit = r(12);
    if (exit < 5) a.op(0x5a).push(1 + r(5)).op(0x90, 0x06).ref(target()).op(0x57); // branch on remaining gas
    else if (exit < 7) a.push(r(40)).op(0x35).ref(target()).op(0x57);
    else if (exit < 9) a.ref(target()).op(0x56);
    else if (exit < 10) a.ref(target()).ref(target()).op(0x56); // leave a code pointer behind
    else if (exit < 11) a.op(0x56); // jump to whatever is on the stack
  }
  a.label("b" + count).op(0x5f, 0x52, 0x59, 0x52).push(96).op(0x5f, 0xf3); // expose the stack that is left
  return { code: a.bytes(), input: r.bytes(r(96)), gas: r(6000) };
}

/** Structured program with random byte damage, plus pure noise from the supported opcodes. */
export function hostile(r) {
  const p = program(r);
  if (r(3)) {
    for (let i = 1 + r(4); i > 0; i--) p.code[r(p.code.length)] = r(256);
    return p;
  }
  const pool = [0, 1, 2, 3, 4, 6, 8, 9, 0x0a, 0x10, 0x14, 0x15, 0x19, 0x1b, 0x1e, 0x20, 0x35, 0x36, 0x37, 0x39, 0x50, 0x51, 0x52, 0x53, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x5b, 0x5b, 0x5b, 0x5c, 0x5d, 0x5e, 0x5f, 0x60, 0x60, 0x60, 0x61, 0x80, 0x81, 0x82, 0x90, 0x91, 0xf3, 0xfd, 0xfe];
  p.code = Uint8Array.from({ length: 1 + r(90) }, () => r.pick(pool));
  p.gas = r(5000);
  return p;
}
