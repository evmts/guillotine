// The operations an adapter may implement, their case generators and, for u256, a reference model
// written from the Yellow Paper definitions on BigInt. The reference is a third opinion: when it and
// the Zig baseline disagree, the run fails before any candidate is judged.
import { fail } from "./util.mjs";

const M = (1n << 256n) - 1n;
const SIGN = 1n << 255n;
const wrap = (x) => x & M;
const signed = (x) => (x & SIGN ? x - (1n << 256n) : x);
const abs = (x) => (x < 0n ? -x : x);
const bool = (x) => (x ? 1n : 0n);
export const word = (x) => x.toString(16).padStart(64, "0");

function pow(base, e) {
  let r = 1n;
  for (let b = base; e; e >>= 1n) { if (e & 1n) r = wrap(r * b); b = wrap(b * b); }
  return r;
}

/** name: [EVM opcode, arity, reference]. The first argument is the top of the stack. */
export const U256 = {
  "u256.add": [0x01, 2, (a, b) => wrap(a + b)],
  "u256.mul": [0x02, 2, (a, b) => wrap(a * b)],
  "u256.sub": [0x03, 2, (a, b) => wrap(a - b)],
  "u256.div": [0x04, 2, (a, b) => (b ? a / b : 0n)],
  "u256.sdiv": [0x05, 2, (a, b) => (b ? wrap(signed(a) / signed(b)) : 0n)],
  "u256.mod": [0x06, 2, (a, b) => (b ? a % b : 0n)],
  "u256.smod": [0x07, 2, (a, b) => { if (!b) return 0n; const r = abs(signed(a)) % abs(signed(b)); return wrap(signed(a) < 0n ? -r : r); }],
  "u256.addmod": [0x08, 3, (a, b, n) => (n ? (a + b) % n : 0n)],
  "u256.mulmod": [0x09, 3, (a, b, n) => (n ? (a * b) % n : 0n)],
  "u256.exp": [0x0a, 2, pow],
  "u256.signextend": [0x0b, 2, (k, x) => { if (k > 30n) return x; const bits = 8n * (k + 1n); return wrap(BigInt.asIntN(Number(bits), x)); }],
  "u256.lt": [0x10, 2, (a, b) => bool(a < b)],
  "u256.gt": [0x11, 2, (a, b) => bool(a > b)],
  "u256.slt": [0x12, 2, (a, b) => bool(signed(a) < signed(b))],
  "u256.sgt": [0x13, 2, (a, b) => bool(signed(a) > signed(b))],
  "u256.eq": [0x14, 2, (a, b) => bool(a === b)],
  "u256.iszero": [0x15, 1, (a) => bool(a === 0n)],
  "u256.and": [0x16, 2, (a, b) => a & b],
  "u256.or": [0x17, 2, (a, b) => a | b],
  "u256.xor": [0x18, 2, (a, b) => a ^ b],
  "u256.not": [0x19, 1, (a) => M ^ a],
  "u256.byte": [0x1a, 2, (i, x) => (i > 31n ? 0n : (x >> (8n * (31n - i))) & 255n)],
  "u256.shl": [0x1b, 2, (s, x) => (s > 255n ? 0n : wrap(x << s))],
  "u256.shr": [0x1c, 2, (s, x) => (s > 255n ? 0n : x >> s)],
  "u256.sar": [0x1d, 2, (s, x) => (s > 255n ? (x & SIGN ? M : 0n) : wrap(signed(x) >> s))],
  "u256.clz": [0x1e, 1, (a) => BigInt(256 - (a ? a.toString(2).length : 0))],
};
/** chain.<op> n a b c: x = a, then n times x = op(x, b, c) ^ a. Each step needs the one before. */
export const CHAIN = Object.fromEntries(["add", "mul", "sub", "div", "mod", "addmod", "mulmod"].map((o) => [`chain.${o}`, U256[`u256.${o}`][2]]));
export const OPS = [...Object.keys(U256), ...Object.keys(CHAIN), "evm.call", "block.run", "rpc.session"];

/** SplitMix64: the corpus is a function of the seed alone. */
export function random(seed) {
  let s = BigInt.asUintN(64, BigInt(seed));
  const next = () => {
    s = BigInt.asUintN(64, s + 0x9e3779b97f4a7c15n);
    let z = s;
    z = BigInt.asUintN(64, (z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n);
    z = BigInt.asUintN(64, (z ^ (z >> 27n)) * 0x94d049bb133111ebn);
    return z ^ (z >> 31n);
  };
  return { u64: next, below: (n) => Number(next() % BigInt(n)), word: () => (next() << 192n) | (next() << 128n) | (next() << 64n) | next() };
}

export const EDGES = [0n, 1n, 2n, 3n, 7n, 8n, 30n, 31n, 32n, 255n, 256n, 257n, (1n << 32n) - 1n, 1n << 32n, (1n << 53n) - 1n, 1n << 53n, (1n << 53n) + 1n, (1n << 63n) - 1n, 1n << 63n, (1n << 64n) - 1n, 1n << 64n,
  (1n << 128n) - 1n, 1n << 128n, (1n << 192n) + 1n, SIGN - 1n, SIGN, SIGN + 1n, M - 1n, M];

/** A value whose length, density and distance from a limb boundary vary. Uniform words miss all three. */
export function interesting(r) {
  switch (r.below(6)) {
    case 0: return EDGES[r.below(EDGES.length)];
    case 1: return r.word();
    case 2: return r.word() >> BigInt(r.below(256));
    case 3: return wrap((1n << BigInt(r.below(256))) + BigInt(r.below(5)) - 2n);
    case 4: return M ^ (r.word() >> BigInt(r.below(256)));
    default: return BigInt(r.below(300));
  }
}

export function u256Cases(ops, { edges = true, count, seed }) {
  const out = [];
  for (const op of ops) {
    if (!U256[op]) fail("OPS", `no generator for ${op}`);
    const arity = U256[op][1];
    if (edges) {
      const small = arity === 3 ? EDGES.filter((_, i) => i % 3 === 0 || i > 23) : EDGES;
      const walk = (args) => args.length === arity ? out.push({ op, args: args.map(word), origin: "edge" }) : small.forEach((e) => walk([...args, e]));
      walk([]);
    }
    const r = random(BigInt(seed) ^ BigInt(U256[op][0]) << 32n);
    for (let i = 0; i < count; i++) out.push({ op, args: Array.from({ length: arity }, () => word(interesting(r))), origin: "random" });
  }
  return out;
}

export function chainCases(ops, { count, seed }) {
  return ops.flatMap((op) => {
    if (!CHAIN[op]) fail("OPS", `no generator for ${op}`);
    const r = random(BigInt(seed) ^ BigInt(op.length * 131 + op.charCodeAt(6)));
    return Array.from({ length: count }, (_, i) => ({ op, args: [(i % 40).toString(16), word(interesting(r)), word(interesting(r)), word(interesting(r))], origin: "random" }));
  });
}

/** The answer of the reference model, or null when the operation has none. */
export function reference({ op, args }) {
  const v = args.map((a) => (a === "-" ? 0n : BigInt(`0x${a}`)));
  if (U256[op]) return `ok ${word(U256[op][2](...v))}`;
  if (!CHAIN[op]) return null;
  let x = v[1];
  for (let i = 0n; i < v[0]; i++) x = CHAIN[op](x, v[2], v[3]) ^ v[1];
  return `ok ${word(x)}`;
}
