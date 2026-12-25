// evm2wasm: compile EVM runtime bytecode to a WebAssembly module, in the page.
//
// No toolchain, no dependencies, one file. The browser's own optimizing
// compiler is the code generator back end. Coverage and semantics match
// bench/compare/runners/tinygo: one zero-value Osaka call frame, no accounts,
// logs, creation or nested calls, and at most 2^24 gas (the EIP-7825 cap).
//
// Pipeline: decode -> specialize basic blocks on (stack height, known return
// addresses) -> structured Wasm with every EVM stack slot in Wasm locals.
// Code whose jumps cannot be resolved falls back to a br_table dispatcher over
// a stack in linear memory. Both paths check stack and gas once per block.

export const Status = { Success: 1, Reverted: 2, Fault: 3, Unsupported: 4 };
export const MAX_GAS = 1 << 24;

// ---------------------------------------------------------------- memory map
const U = 0, V = 128, Q = 192, OUT = 320; // division digits, hash result
const STACK = 1024, CODE = STACK + 1024 * 32;
const MEMLIMIT = 4 << 20; // every expansion affordable with 2^24 gas fits
const SMALL = 64, TABLE = 1 << 18; // 2^24 gas pays for fewer than 2^18 TSTOREs
const NOLABEL = 0xffff;
const align = (n, a) => Math.ceil(n / a) * a;

// ------------------------------------------------------------ Wasm encoding
const I32 = 0x7f, I64 = 0x7e, V128 = 0x7b;
const TYPES = { i32: I32, i64: I64, v128: V128 };
const PLAIN = {
  unreachable: 0x00, return: 0x0f, drop: 0x1a, select: 0x1b,
  "i32.eqz": 0x45, "i32.eq": 0x46, "i32.ne": 0x47, "i32.lt_s": 0x48, "i32.lt_u": 0x49, "i32.gt_s": 0x4a,
  "i32.gt_u": 0x4b, "i32.le_u": 0x4d, "i32.ge_s": 0x4e, "i32.ge_u": 0x4f,
  "i64.eqz": 0x50, "i64.eq": 0x51, "i64.ne": 0x52, "i64.lt_s": 0x53, "i64.lt_u": 0x54, "i64.gt_s": 0x55,
  "i64.gt_u": 0x56, "i64.le_u": 0x58, "i64.ge_u": 0x5a,
  "i32.clz": 0x67, "i32.add": 0x6a, "i32.sub": 0x6b, "i32.mul": 0x6c, "i32.and": 0x71, "i32.or": 0x72,
  "i32.shl": 0x74, "i32.shr_u": 0x76,
  "i64.clz": 0x79, "i64.add": 0x7c, "i64.sub": 0x7d, "i64.mul": 0x7e, "i64.div_u": 0x80, "i64.rem_u": 0x82,
  "i64.and": 0x83, "i64.or": 0x84, "i64.xor": 0x85, "i64.shl": 0x86, "i64.shr_s": 0x87, "i64.shr_u": 0x88,
  "i32.wrap_i64": 0xa7, "i64.extend_i32_u": 0xad,
};
const LOADS = { "i64.load": 0x29, "i32.load": 0x28, "i32.load16_u": 0x2f, "i64.load32_u": 0x35 };
const STORES = { "i64.store": 0x37, "i32.store": 0x36, "i64.store32": 0x3e, "i32.store8": 0x3a };

class Bytes {
  constructor(size = 256) { this.a = new Uint8Array(size); this.n = 0; }
  room(k) {
    if (this.n + k <= this.a.length) return;
    const b = new Uint8Array(Math.max(this.a.length * 2, this.n + k));
    b.set(this.a.subarray(0, this.n));
    this.a = b;
  }
  u8(...v) { this.room(v.length); for (const x of v) this.a[this.n++] = x; return this; }
  uleb(v) { this.room(5); while (v > 127) { this.a[this.n++] = (v & 127) | 128; v >>>= 7; } this.a[this.n++] = v; return this; }
  sleb(v) { // v is a signed 32-bit number
    this.room(5);
    for (;;) {
      const b = v & 127; v >>= 7;
      if ((v === 0 && !(b & 64)) || (v === -1 && b & 64)) { this.a[this.n++] = b; return this; }
      this.a[this.n++] = b | 128;
    }
  }
  sleb64(v) { // v is any BigInt, taken modulo 2^64
    v = BigInt.asIntN(64, v);
    if (v >= -0x40000000n && v < 0x40000000n) return this.sleb(Number(v));
    this.room(10);
    for (;;) {
      const b = Number(v & 127n); v >>= 7n;
      if ((v === 0n && !(b & 64)) || (v === -1n && b & 64)) { this.a[this.n++] = b; return this; }
      this.a[this.n++] = b | 128;
    }
  }
  bytes(b) { this.room(b.length); this.a.set(b, this.n); this.n += b.length; return this; }
  str(s) { const b = new TextEncoder().encode(s); return this.uleb(b.length).bytes(b); }
  done() { return this.a.subarray(0, this.n); }
}

// ------------------------------------------------------------ runtime library
// Helpers are written in a small folded text format. A bare integer is an i64
// constant, a `w` suffix makes it i32, a bare name reads a local.
const GLOBALS = ["gas", "outPtr", "outLen", "msize", "pc", "epoch", "seed"]; // the last two are i64
const seq = (n, f) => Array.from({ length: n }, (_, i) => f(i)).join(" ");
const names = (p, n = 4) => seq(n, (i) => p + i);
const params = (p, n = 4) => seq(n, (i) => `(param ${p}${i} i64)`);
const quad = "(result i64 i64 i64 i64)";
// (hi, lo) = a * b through 32-bit halves. No portable Wasm opcode returns the high half.
const WIDE = "(local xl i64)(local xh i64)(local yl i64)(local yh i64)(local m i64)(local t i64)(local lo i64)(local hi i64)";
const wide = (a, b) => `
  (set xl (i64.and ${a} 0xffffffff)) (set xh (i64.shr_u ${a} 32)) (set yl (i64.and ${b} 0xffffffff)) (set yh (i64.shr_u ${b} 32))
  (set t (i64.mul xl yh))
  (set m (i64.add (i64.add (i64.shr_u (i64.mul xl yl) 32) (i64.and t 0xffffffff)) (i64.mul xh yl)))
  (set hi (i64.add (i64.add (i64.mul xh yh) (i64.shr_u t 32)) (i64.shr_u m 32))) (set lo (i64.mul ${a} ${b}))`;
// r[i + j] += a[i] * b[j] + c, with the high half left in c. The sum cannot overflow 128 bits.
const step = (i, j) => `${wide("a" + i, "b" + j)}
  (set lo (i64.add lo c)) (set hi (i64.add hi (i64.extend_i32_u (i64.lt_u lo c))))
  (set r${i + j} (i64.add r${i + j} lo)) (set c (i64.add hi (i64.extend_i32_u (i64.lt_u r${i + j} lo))))`;
const store4 = (at, p) => seq(4, (i) => `(i64.store ${at + 8 * i} 0w ${p}${i})`);
const load4 = (at) => seq(4, (i) => `(i64.load ${at + 8 * i} 0w)`);
const or4 = (p, from = 0) => { let s = p + "3"; for (let i = 2; i >= from; i--) s = `(i64.or ${s} ${p}${i})`; return s; };
const neg4 = (p) => `(set c 1) ` + seq(4, (i) =>
  `(set ${p}${i} (i64.add (i64.xor ${p}${i} -1) c)) (set c (i64.and c (i64.extend_i32_u (i64.eqz ${p}${i}))))`);
const divide = (name, wanted, at) => `
(func ${name} ${params("a")} ${params("b")} ${quad}
  (if (i64.eqz ${or4("b")}) (then (return 0 0 0 0)))
  (if (i64.eqz (i64.or ${or4("a", 1)} ${or4("b", 1)})) (then (return (${wanted} a0 b0) 0 0 0)))
  ${store4(U, "a")} ${seq(4, (i) => `(i64.store ${U + 32 + 8 * i} 0w 0)`)} ${store4(V, "b")}
  (call knuth 8w) ${load4(at)})`;

// knuth: schoolbook long division (Knuth, TAOCP 2, 4.3.1 D) on 32-bit digits.
// In: count digits at U, eight at V (nonzero). Out: quotient at Q, remainder at U.
const RUNTIME = `
(func knuth (param m i32) (local n i32)(local j i32)(local i i32)(local s i64)(local r i64)(local top i64)(local next i64)
  (local num i64)(local q i64)(local h i64)(local p i64)(local c i64)(local b i64)(local d i64)
  ${seq(8, (i) => `(i64.store ${Q + 8 * i} 0w 0)`)}
  (set n 8w) (while (i64.eqz (i64.load32_u ${V - 4} (i32.shl n 2w))) (set n (i32.sub n 1w)))
  (while (i32.gt_s m 0w) (if (i64.eqz (i64.load32_u 0 (i32.shl (i32.sub m 1w) 2w))) (then (set m (i32.sub m 1w)) (br 1))) (br 1))
  (if (i32.lt_s m n) (then (return)))
  (set top (i64.load32_u ${V - 4} (i32.shl n 2w)))
  (if (i32.eq n 1w) (then
    (set j (i32.shl m 2w))
    (while j
      (set j (i32.sub j 4w)) (set num (i64.or (i64.shl h 32) (i64.load32_u 0 j)))
      (i64.store32 ${Q} j (i64.div_u num top)) (set h (i64.rem_u num top)) (i64.store32 0 j 0))
    (i64.store32 0 0w h) (return)))
  (set s (i64.sub (i64.clz top) 32)) (set r (i64.sub 32 s))
  (set i (i32.shl n 2w)) (set h 0) (set j 0w)
  (while (i32.lt_u j i) (set p (i64.load32_u ${V} j)) (i64.store32 ${V} j (i64.or (i64.shl p s) h)) (set h (i64.shr_u p r)) (set j (i32.add j 4w)))
  (set i (i32.shl m 2w)) (set h 0) (set j 0w)
  (while (i32.lt_u j i) (set p (i64.load32_u 0 j)) (i64.store32 0 j (i64.or (i64.shl p s) h)) (set h (i64.shr_u p r)) (set j (i32.add j 4w)))
  (i64.store32 0 i h)
  (set n (i32.shl n 2w)) (set j (i32.sub i n))
  (set top (i64.load32_u ${V - 4} n)) (set next (i64.load32_u ${V - 8} n))
  (while (i32.ge_s j 0w)
    (set num (i64.or (i64.shl (i64.load32_u 0 (i32.add j n)) 32) (i64.load32_u 0 (i32.sub (i32.add j n) 4w))))
    (set q (i64.div_u num top)) (set h (i64.sub num (i64.mul q top)))
    (set d (i64.load32_u 0 (i32.sub (i32.add j n) 8w)))
    (while (i32.or (i64.gt_u q 0xffffffff) (i64.gt_u (i64.mul q next) (i64.or (i64.shl h 32) d)))
      (set q (i64.sub q 1)) (set h (i64.add h top)) (if (i64.gt_u h 0xffffffff) (then (br 2))))
    (set c 0) (set b 0) (set i 0w)
    (while (i32.lt_u i n)
      (set p (i64.add (i64.mul q (i64.load32_u ${V} i)) c)) (set c (i64.shr_u p 32))
      (set d (i64.sub (i64.sub (i64.load32_u 0 (i32.add i j)) b) (i64.and p 0xffffffff)))
      (i64.store32 0 (i32.add i j) d) (set b (i64.shr_u d 63)) (set i (i32.add i 4w)))
    (set d (i64.sub (i64.sub (i64.load32_u 0 (i32.add j n)) b) c)) (i64.store32 0 (i32.add j n) d)
    (if (i64.lt_s d 0) (then
      (set q (i64.sub q 1)) (set c 0) (set i 0w)
      (while (i32.lt_u i n)
        (set d (i64.add (i64.add (i64.load32_u 0 (i32.add i j)) (i64.load32_u ${V} i)) c))
        (i64.store32 0 (i32.add i j) d) (set c (i64.shr_u d 32)) (set i (i32.add i 4w)))
      (i64.store32 0 (i32.add j n) (i64.add (i64.load32_u 0 (i32.add j n)) c))))
    (i64.store32 ${Q} j q) (set j (i32.sub j 4w)))
  (set i 0w)
  (while (i32.lt_u i n)
    (i64.store32 0 i (i64.or (i64.shr_u (i64.load32_u 0 i) s) (i64.shl (i64.load32_u 4 i) r))) (set i (i32.add i 4w))))
${divide("div", "i64.div_u", Q)}
${divide("mod", "i64.rem_u", U)}
(func sdiv ${params("a")} ${params("b")} ${quad} (local s i64)(local c i64)${seq(4, (i) => `(local r${i} i64)`)}
  (set s (i64.xor a3 b3))
  (if (i64.lt_s a3 0) (then ${neg4("a")})) (if (i64.lt_s b3 0) (then ${neg4("b")}))
  (setn ${names("r")} (call div ${names("a")} ${names("b")}))
  (if (i64.lt_s s 0) (then ${neg4("r")})) ${names("r")})
(func smod ${params("a")} ${params("b")} ${quad} (local s i64)(local c i64)${seq(4, (i) => `(local r${i} i64)`)}
  (set s a3)
  (if (i64.lt_s a3 0) (then ${neg4("a")})) (if (i64.lt_s b3 0) (then ${neg4("b")}))
  (setn ${names("r")} (call mod ${names("a")} ${names("b")}))
  (if (i64.lt_s s 0) (then ${neg4("r")})) ${names("r")})
(func mul ${params("a")} ${params("b")} ${quad} ${WIDE} (local c i64)${seq(4, (i) => `(local r${i} i64)`)}
  (if (i64.eqz (i64.or ${or4("a", 1)} ${or4("b", 1)})) (then ${wide("a0", "b0")} (return lo hi 0 0)))
  ${seq(4, (i) => `(set c 0) ${seq(3 - i, (j) => step(i, j))} (set r3 (i64.add (i64.add r3 c) (i64.mul a${i} b${3 - i})))`)}
  ${names("r")})
(func addmod ${params("a")} ${params("b")} ${params("n")} ${quad} (local c i64)(local d i64)
  (if (i64.eqz ${or4("n")}) (then (return 0 0 0 0)))
  ${seq(4, (i) => `(set d (i64.add a${i} b${i})) (set a${i} (i64.add d c))
    (set c (i64.or (i64.extend_i32_u (i64.lt_u d b${i})) (i64.extend_i32_u (i64.lt_u a${i} d))))`)}
  ${store4(U, "a")} (i64.store ${U + 32} 0w c) ${seq(3, (i) => `(i64.store ${U + 40 + 8 * i} 0w 0)`)} ${store4(V, "n")}
  (call knuth 9w) ${load4(U)})
(func mulmod ${params("a")} ${params("b")} ${params("n")} ${quad} ${WIDE} (local c i64)${seq(8, (i) => `(local r${i} i64)`)}
  (if (i64.eqz ${or4("n")}) (then (return 0 0 0 0)))
  ${seq(4, (i) => `(set c 0) ${seq(4, (j) => step(i, j))} (set r${i + 4} c)`)}
  ${seq(8, (i) => `(i64.store ${U + 8 * i} 0w r${i})`)} (i64.store ${U + 64} 0w 0) ${store4(V, "n")}
  (call knuth 16w) ${load4(U)})
(func exp ${params("a")} ${params("e")} ${quad} ${seq(4, (i) => `(local r${i} i64)`)}
  (set r0 1)
  (while (i64.ne ${or4("e")} 0)
    (if (i32.wrap_i64 (i64.and e0 1)) (then (setn ${names("r")} (call mul ${names("r")} ${names("a")}))))
    ${seq(3, (i) => `(set e${i} (i64.or (i64.shr_u e${i} 1) (i64.shl e${i + 1} 63)))`)} (set e3 (i64.shr_u e3 1))
    (if (i64.ne ${or4("e")} 0) (then (setn ${names("a")} (call mul ${names("a")} ${names("a")})))))
  ${names("r")})
(func shl ${params("a")} (param s i64) ${quad} (local r i64)(local l i64)
  (if (i64.gt_u s 255) (then (return 0 0 0 0)))
  (if (i32.wrap_i64 (i64.and s 64)) (then (set a3 a2) (set a2 a1) (set a1 a0) (set a0 0)))
  (if (i32.wrap_i64 (i64.and s 128)) (then (set a3 a1) (set a2 a0) (set a1 0) (set a0 0)))
  (set r (i64.and s 63)) (set l (i64.xor r 63))
  (i64.shl a0 r) ${seq(3, (i) => `(i64.or (i64.shl a${i + 1} r) (i64.shr_u (i64.shr_u a${i} 1) l))`)})
(func shr ${params("a")} (param s i64) (param f i64) ${quad} (local r i64)(local l i64)
  (if (i64.gt_u s 255) (then (return f f f f)))
  (if (i32.wrap_i64 (i64.and s 64)) (then (set a0 a1) (set a1 a2) (set a2 a3) (set a3 f)))
  (if (i32.wrap_i64 (i64.and s 128)) (then (set a0 a2) (set a1 a3) (set a2 f) (set a3 f)))
  (set r (i64.and s 63)) (set l (i64.xor r 63))
  ${seq(3, (i) => `(i64.or (i64.shr_u a${i} r) (i64.shl (i64.shl a${i + 1} 1) l))`)}
  (i64.or (i64.shr_u a3 r) (i64.shl (i64.shl f 1) l)))
(func copyin (param to i32)(param from i32)(param len i32) ${params("s")} (param size i32) (local n i32)
  (if (i32.and (i64.eqz ${or4("s", 1)}) (i64.lt_u s0 (i64.extend_i32_u len))) (then
    (set n (i32.sub len (i32.wrap_i64 s0))) (if (i32.gt_u n size) (then (set n size)))
    (memory.copy to (i32.add from (i32.wrap_i64 s0)) n)))
  (memory.fill (i32.add to n) 0w (i32.sub size n)))
(func grow (param end i32)(param msize i32)(param gas i32) (result i32) (local w i32)(local o i32)
  (set w (i32.shr_u (i32.add end 31w) 5w)) (set o (i32.shr_u msize 5w))
  (i32.sub gas (i32.sub (i32.add (i32.mul w 3w) (i32.shr_u (i32.mul w w) 9w)) (i32.add (i32.mul o 3w) (i32.shr_u (i32.mul o o) 9w)))))
(func find ${params("k")} (param at i32)(param seed i64) (result i32) (local h i32)(local e i32)
  (if (i32.and (i64.eqz ${or4("k", 1)}) (i64.lt_u k0 ${SMALL})) (then (return (i32.add at (i32.mul (i32.wrap_i64 k0) 72w)))))
  (set h (i32.wrap_i64 (i64.shr_u (i64.mul (i64.xor (i64.xor (i64.xor (i64.mul (i64.xor k0 seed) 0x9e3779b97f4a7c15) k1)
    (i64.mul (i64.xor k2 (i64.shr_u seed 7)) 0xc2b2ae3d27d4eb4f)) k3) 0xff51afd7ed558ccd) 46)))
  (while 1w
    (set e (i32.add (i32.add at ${SMALL * 72}w) (i32.mul h 72w)))
    (if (i64.ne (i64.load 64 e) (global epoch)) (then (return e)))
    (if (i64.eqz (i64.or (i64.or (i64.xor k0 (i64.load 0 e)) (i64.xor k1 (i64.load 8 e)))
        (i64.or (i64.xor k2 (i64.load 16 e)) (i64.xor k3 (i64.load 24 e))))) (then (return e)))
    (set h (i32.and (i32.add h 1w) ${TABLE - 1}w)))
  (unreachable))
(func tload ${params("k")} (param at i32)(param seed i64) ${quad} (local e i32)
  (set e (call find ${names("k")} at seed))
  (if (i64.ne (i64.load 64 e) (global epoch)) (then (return 0 0 0 0)))
  ${seq(4, (i) => `(i64.load ${32 + 8 * i} e)`)})
(func tstore ${params("k")} ${params("v")} (param at i32)(param seed i64) (local e i32)
  (set e (call find ${names("k")} at seed)) (i64.store 64 e (global epoch))
  ${seq(4, (i) => `(i64.store ${8 * i} e k${i}) (i64.store ${32 + 8 * i} e v${i})`)})
`;

// Folded text -> [{ name, params, results, body }].
function assemble(source, base) {
  const tokens = source.match(/[()]|[^\s()]+/g);
  let at = 0;
  const read = () => {
    if (tokens[at++] !== "(") return tokens[at - 1];
    const list = [];
    while (tokens[at] !== ")") list.push(read());
    at++;
    return list;
  };
  const functions = [];
  while (at < tokens.length) functions.push(read());
  const index = new Map(functions.map((f, i) => [f[1], base + i]));
  return functions.map((f) => {
    const locals = new Map(), types = [[], [], []], out = new Bytes();
    const rest = f.slice(2).filter((x) => {
      const slot = { param: 0, result: 1, local: 2 }[x[0]];
      if (typeof x === "string" || slot === undefined) return true;
      if (slot === 1) types[1] = x.slice(1).map((t) => TYPES[t]);
      else { locals.set(x[1], locals.size); types[slot].push(TYPES[x[2]]); }
      return false;
    });
    const local = (name) => {
      if (!locals.has(name)) throw new Error(`${f[1]}: unknown name ${name}`);
      return locals.get(name);
    };
    const emit = (x) => {
      if (typeof x === "string") {
        if (/^-?\d+w$/.test(x)) out.u8(0x41).sleb(parseInt(x));
        else if (/^-?\d/.test(x)) out.u8(0x42).sleb64(BigInt(x));
        else out.u8(0x20).uleb(local(x));
        return;
      }
      const [head, ...args] = x;
      if (head === "set") { emit(args[1]); out.u8(0x21).uleb(local(args[0])); }
      else if (head === "setn") { emit(args.at(-1)); for (const n of args.slice(0, -1).reverse()) out.u8(0x21).uleb(local(n)); }
      else if (head === "global") out.u8(0x23).uleb(GLOBALS.indexOf(args[0]));
      else if (head === "call") { args.slice(1).forEach(emit); out.u8(0x10).uleb(index.get(args[0])); }
      else if (head === "br") out.u8(0x0c).uleb(Number(args[0]));
      else if (head === "if") { emit(args[0]); out.u8(0x04, 0x40); args[1].slice(1).forEach(emit); out.u8(0x0b); }
      else if (head === "while") {
        out.u8(0x02, 0x40, 0x03, 0x40); emit(args[0]); out.u8(0x45, 0x0d, 1); args.slice(1).forEach(emit); out.u8(0x0c, 0, 0x0b, 0x0b);
      } else if (head === "memory.copy") { args.forEach(emit); out.u8(0xfc, 10, 0, 0); }
      else if (head === "memory.fill") { args.forEach(emit); out.u8(0xfc, 11, 0); }
      else if (LOADS[head] || STORES[head]) { args.slice(1).forEach(emit); out.u8(LOADS[head] ?? STORES[head], 0).uleb(Number(args[0])); }
      else if (PLAIN[head] !== undefined) { args.forEach(emit); out.u8(PLAIN[head]); }
      else throw new Error(`${f[1]}: unknown form ${head}`);
    };
    rest.forEach(emit);
    const body = new Bytes().uleb(types[2].length);
    for (const t of types[2]) body.u8(1, t);
    return { name: f[1], params: types[0], results: types[1], body: body.bytes(out.done()).u8(0x0b).done() };
  });
}
const HASH = 0; // the only import: keccak(ptr, len, out)
const HELPERS = assemble(RUNTIME, 1);
const HELPER = Object.fromEntries(HELPERS.map((f, i) => [f.name, i + 1]));

// ------------------------------------------------------------------- decoding
// [fixed gas, inputs, outputs], or undefined when the opcode is out of scope.
const INFO = new Array(256);
const def = (from, to, gas, i, o) => { for (let op = from; op <= to; op++) INFO[op] = [gas, i, o]; };
def(0x00, 0x00, 0, 0, 0); def(0x01, 0x01, 3, 2, 1); def(0x02, 0x02, 5, 2, 1); def(0x03, 0x03, 3, 2, 1);
def(0x04, 0x07, 5, 2, 1); def(0x08, 0x09, 8, 3, 1); def(0x0a, 0x0a, 10, 2, 1); def(0x0b, 0x0b, 5, 2, 1);
def(0x10, 0x14, 3, 2, 1); def(0x15, 0x15, 3, 1, 1); def(0x16, 0x18, 3, 2, 1); def(0x19, 0x19, 3, 1, 1);
def(0x1a, 0x1d, 3, 2, 1); def(0x1e, 0x1e, 5, 1, 1); def(0x20, 0x20, 30, 2, 1);
for (const op of [0x34, 0x36, 0x38, 0x3d, 0x58, 0x59, 0x5a, 0x5f]) def(op, op, 2, 0, 1);
def(0x35, 0x35, 3, 1, 1); def(0x37, 0x37, 3, 3, 0); def(0x39, 0x39, 3, 3, 0); def(0x50, 0x50, 2, 1, 0);
def(0x51, 0x51, 3, 1, 1); def(0x52, 0x53, 3, 2, 0); def(0x56, 0x56, 8, 1, 0); def(0x57, 0x57, 10, 2, 0);
def(0x5b, 0x5b, 1, 0, 0); def(0x5c, 0x5c, 100, 1, 1); def(0x5d, 0x5d, 100, 2, 0); def(0x5e, 0x5e, 3, 3, 0);
def(0x60, 0x7f, 3, 0, 1); def(0xf3, 0xf3, 0, 2, 0); def(0xfd, 0xfd, 0, 2, 0); def(0xfe, 0xfe, 0, 0, 0);
for (let n = 1; n <= 16; n++) { def(0x7f + n, 0x7f + n, 3, n, n + 1); def(0x8f + n, 0x8f + n, 3, n + 1, n + 1); }
const TERMINAL = new Set([0x00, 0x56, 0x57, 0xf3, 0xfd, 0xfe]);

const word = (code, from, n) => {
  let v = 0n;
  for (let i = 0; i < n; i++) v = (v << 8n) | BigInt(code[from + i] ?? 0);
  return v;
};

// A block runs to the next JUMPDEST, terminator or out-of-scope opcode.
function decode(code) {
  const blocks = [], labels = new Int32Array(code.length).fill(-1);
  let b = null;
  for (let pc = 0; pc < code.length;) {
    const op = code[pc], info = INFO[op], push = op >= 0x5f && op <= 0x7f ? op - 0x5f : 0;
    if (!b || op === 0x5b || !info) {
      b = { index: blocks.length, pc, ops: [], need: 0, peak: 0, height: 0, unsupported: !info };
      blocks.push(b);
      if (op === 0x5b) labels[pc] = b.index;
    }
    if (!info) { b = null; pc++; continue; }
    b.need = Math.max(b.need, info[1] - b.height);
    b.height += info[2] - info[1];
    b.peak = Math.max(b.peak, b.height);
    b.ops.push({ pc, op, imm: op >= 0x5f && op <= 0x7f ? word(code, pc + 1, push) : null });
    if (TERMINAL.has(op)) b = null;
    pc += 1 + push;
  }
  return { code, blocks, labels };
}

// ----------------------------------------------------- block specialization
// A node is a block plus the height and return addresses it is entered with.
// Two calls of one Solidity function become two nodes, so `JUMP` back to the
// caller has a static target. Returns null when a target stays unknown, when the
// stack gets too tall to keep in locals, or when the work exceeds a fixed budget.
const TALLEST = 256, BUDGET = 1 << 19; // stack slots visited; large real contracts need under 2^18
function specialize({ blocks, labels, code }) {
  const limit = Math.max(512, blocks.length * 4), nodes = [], byKey = new Map();
  let budget = BUDGET;
  const target = (v) => (v !== null && v < BigInt(code.length) ? labels[Number(v)] : -1);
  const enter = (index, stack) => {
    if (index >= blocks.length) return -1; // running off the end is STOP
    const known = stack.map((v) => (target(v) >= 0 ? v : null));
    const key = `${index}:${known.length}:${known.map((v) => v ?? "").join()}`;
    if (!byKey.has(key)) { byKey.set(key, nodes.length); nodes.push({ id: nodes.length, block: blocks[index], known, next: [] }); }
    return byKey.get(key);
  };
  if (blocks.length) enter(0, []);
  for (let at = 0; at < nodes.length; at++) {
    if (nodes.length > limit) return null;
    const node = nodes[at], b = node.block, s = node.known.slice();
    if (b.unsupported) continue;
    if (s.length > TALLEST || (budget -= s.length) < 0) return null;
    if (s.length < b.need || s.length + b.peak > 1024) { node.fault = true; continue; }
    let next = [b.index + 1];
    for (const { pc, op, imm } of b.ops) {
      if (imm !== null) s.push(imm);
      else if (op === 0x58) s.push(BigInt(pc));
      else if (op >= 0x80 && op <= 0x8f) s.push(s[s.length - (op - 0x7f)]);
      else if (op >= 0x90 && op <= 0x9f) { const i = s.length - (op - 0x8e), j = s.length - 1; [s[i], s[j]] = [s[j], s[i]]; }
      else if (op === 0x56 || op === 0x57) {
        const to = s.pop(), cond = op === 0x57 ? s.pop() : 1n;
        if (to === null && cond !== 0n) return null;
        const jump = target(to);
        next = cond === 0n ? [b.index + 1] : cond !== null ? [jump] : [jump, b.index + 1];
        if (cond !== 0n && jump < 0) next[0] = -2; // a taken invalid jump faults
        node.cond = cond === null;
      } else if (TERMINAL.has(op)) next = [];
      else if (op === 0x34 || op === 0x3d) s.push(0n); // CALLVALUE and RETURNDATASIZE
      else { const [, i, o] = INFO[op]; s.length -= i; for (let k = 0; k < o; k++) s.push(null); }
    }
    node.next = next.map((i) => (i === -2 ? -2 : enter(i, s)));
  }
  return nodes;
}

// Reverse postorder, dominators, loop headers and merge points.
// Returns null when the graph is irreducible.
function structure(nodes) {
  const order = [], state = new Uint8Array(nodes.length), walk = [[0, 0]];
  state[0] = 1;
  while (walk.length) {
    const top = walk.at(-1), next = nodes[top[0]].next;
    // The fallthrough edge is visited last, so it directly follows its block.
    if (top[1] === next.length) { order.push(top[0]); walk.pop(); continue; }
    const to = next[top[1]++];
    if (to >= 0 && !state[to]) { state[to] = 1; walk.push([to, 0]); }
  }
  order.reverse();
  const rpo = new Int32Array(nodes.length).fill(-1), idom = new Int32Array(nodes.length).fill(-1), preds = nodes.map(() => []);
  order.forEach((id, i) => { rpo[id] = i; });
  for (const n of nodes) for (const to of n.next) if (to >= 0) preds[to].push(n.id);
  idom[0] = 0;
  for (let changed = true; changed;) {
    changed = false;
    for (const id of order.slice(1)) {
      let best = -1;
      for (const p of preds[id]) {
        if (idom[p] < 0) continue;
        if (best < 0) { best = p; continue; }
        let a = p, b = best;
        while (a !== b) { while (rpo[a] > rpo[b]) a = idom[a]; while (rpo[b] > rpo[a]) b = idom[b]; }
        best = a;
      }
      if (idom[id] !== best) { idom[id] = best; changed = true; }
    }
  }
  const children = nodes.map(() => []), loop = new Uint8Array(nodes.length), merge = new Uint8Array(nodes.length);
  for (const id of order) {
    let forward = 0;
    for (const p of preds[id]) {
      if (rpo[p] < rpo[id]) { forward++; continue; }
      let a = p;
      while (rpo[a] > rpo[id]) a = idom[a];
      if (a !== id) return null;
      loop[id] = 1;
    }
    if (forward > 1) { merge[id] = 1; children[idom[id]].push(id); } // ascending order
  }
  return { rpo, children, loop, merge };
}

// ------------------------------------------------------------- code generation
// A stack value is four 64-bit limbs, least significant first. A limb is a
// BigInt constant or the number of a Wasm local. `cond` names an i32 local
// that holds the same 0/1 value, so ISZERO and JUMPI need no conversion.
const M64 = (1n << 64n) - 1n;
const limbs = (v) => [v & M64, (v >> 64n) & M64, (v >> 128n) & M64, (v >> 192n) & M64];
const isConst = (v) => v.every((l) => typeof l === "bigint");
const value = (v) => v[0] | (v[1] << 64n) | (v[2] << 128n) | (v[3] << 192n);
const width = (v) => { let n = 4; while (n && v[n - 1] === 0n) n--; return n; };
const wrap = (v) => limbs(BigInt.asUintN(256, v));
const log2 = (v) => (v > 0n && (v & (v - 1n)) === 0n ? v.toString(2).length - 1 : -1);
const REVERSE = [15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0];
const bswap = (v) => { let r = 0n; for (let i = 0; i < 8; i++) { r = (r << 8n) | (v & 255n); v >>= 8n; } return r; };

const [LEN, GAS, MSIZE, SP, LOW, TARGET, PTR, FIXED] = [0, 1, 2, 3, 4, 5, 6, 7]; // i32 locals

class Generator {
  constructor(layout, slots) {
    this.at = layout;
    this.o = new Bytes(1 << 14);
    this.types = [...new Array(FIXED - 2).fill(I32), ...new Array(slots * 4).fill(I64)];
    this.nest = []; // open Wasm blocks, outermost first
    this.labels = new Map(); // label -> its positions in `nest`
    this.free = { [I32]: [], [I64]: [], [V128]: [] };
    this.live = [];
  }
  // ---- raw emission
  temp(type) {
    let l = this.free[type].pop();
    if (l === undefined) { l = this.types.length + 2; this.types.push(type); }
    this.live.push(l);
    return l;
  }
  release(...roots) { // recycle every temporary that no value in `roots` still names
    const keep = new Set();
    for (const list of roots) for (const v of list) { for (const l of v) keep.add(l); keep.add(v.cond); }
    this.live = this.live.filter((l) => keep.has(l) || !this.free[this.types[l - 2]].push(l));
  }
  op(...names) { for (const n of names) this.o.u8(PLAIN[n]); return this; }
  get(l) { if (typeof l === "bigint") this.o.u8(0x42).sleb64(l); else this.o.u8(0x20).uleb(l); return this; }
  set(l) { this.o.u8(0x21).uleb(l); return this; }
  tee(l) { this.o.u8(0x22).uleb(l); return this; }
  int(v) { this.o.u8(0x41).sleb(v); return this; }
  mem(op, offset) { this.o.u8(op, 0).uleb(offset); return this; }
  call(name) { this.o.u8(0x10).uleb(HELPER[name]); return this; }
  global(name, set) { this.o.u8(set ? 0x24 : 0x23).uleb(GLOBALS.indexOf(name)); return this; }
  open(op, label) {
    this.o.u8(op, 0x40);
    if (!this.labels.has(label)) this.labels.set(label, []);
    this.labels.get(label).push(this.nest.push(label) - 1);
  }
  close() { this.o.u8(0x0b); this.labels.get(this.nest.pop()).pop(); }
  to(label) { return this.nest.length - 1 - this.labels.get(label).at(-1); }
  br(label, conditional) { this.o.u8(conditional ? 0x0d : 0x0c).uleb(this.to(label)); }
  faultIf() { this.br("fault", true); }
  i64() { const t = this.temp(I64); this.set(t); return t; }
  bit() { const t = this.temp(I32); this.set(t); const v = [null, 0n, 0n, 0n]; v.cond = t; return v; }
  all(v) { for (const l of this.full(v)) this.get(l); return this; }
  result() { const r = [this.temp(I64), this.temp(I64), this.temp(I64), this.temp(I64)]; for (const l of r.slice().reverse()) this.set(l); return r; }
  full(v) { // materialize a comparison result as a limb
    if (v[0] === null) { this.o.u8(0x20).uleb(v.cond); this.op("i64.extend_i32_u"); v[0] = this.i64(); }
    return v;
  }
  charge(n) {
    if (!n) return;
    this.get(GAS).int(n).op("i32.sub").tee(GAS).int(0).op("i32.lt_s").faultIf();
  }
  chargeTop() { // cost is on the Wasm stack
    this.set(PTR); this.get(GAS).get(PTR).op("i32.sub").tee(GAS).int(0).op("i32.lt_s").faultIf();
  }

  // ---- arithmetic
  add(a, b) {
    const r = [];
    let c = 0n;
    for (let i = 0; i < 4; i++) {
      let x = a[i], y = b[i];
      if (typeof x === "bigint" && typeof y === "bigint" && typeof c === "bigint") {
        const s = x + y + c; r.push(s & M64); c = s >> 64n; continue;
      }
      if (y === 0n) [x, y] = [y, x];
      if (x === 0n) { // y + carry
        if (c === 0n) { r.push(y); continue; }
        if (y === 0n) { r.push(c); c = 0n; continue; }
        const s = this.temp(I64);
        this.get(y).get(c).op("i64.add").set(s); r.push(s);
        if (i < 3) { this.get(s).get(c).op("i64.lt_u", "i64.extend_i32_u"); c = this.i64(); }
        continue;
      }
      let s = this.temp(I64);
      this.get(x).get(y).op("i64.add").set(s);
      if (i < 3) { this.get(s).get(y).op("i64.lt_u", "i64.extend_i32_u"); }
      const first = i < 3 ? this.i64() : null;
      if (c !== 0n) {
        const t = this.temp(I64);
        this.get(s).get(c).op("i64.add").set(t);
        if (i < 3) { this.get(t).get(c).op("i64.lt_u", "i64.extend_i32_u").get(first).op("i64.or"); c = this.i64(); }
        s = t;
      } else c = first;
      r.push(s);
    }
    return r;
  }
  sub(a, b) {
    const r = [];
    let c = 0n;
    for (let i = 0; i < 4; i++) {
      const x = a[i], y = b[i];
      if (typeof x === "bigint" && typeof y === "bigint" && typeof c === "bigint") {
        const s = x - y - c; r.push(s & M64); c = s < 0n ? 1n : 0n; continue;
      }
      if (y === 0n && c === 0n) { r.push(x); continue; }
      const s = this.temp(I64);
      this.get(x).get(y).op("i64.sub").set(s);
      let borrow = 0n;
      if (i < 3 && y !== 0n) { this.get(x).get(y).op("i64.lt_u", "i64.extend_i32_u"); borrow = this.i64(); }
      if (c === 0n) { r.push(s); c = borrow; continue; }
      const t = this.temp(I64);
      this.get(s).get(c).op("i64.sub").set(t); r.push(t);
      if (i === 3) continue;
      this.get(s).get(c).op("i64.lt_u", "i64.extend_i32_u");
      if (borrow !== 0n) this.get(borrow).op("i64.or");
      c = this.i64();
    }
    return r;
  }
  mul(a, b) {
    if (isConst(a)) [a, b] = [b, a];
    if (isConst(b)) {
      const k = value(b);
      if (k === 0n) return limbs(0n);
      if (log2(k) >= 0) return this.shl(a, log2(k));
    }
    if (width(a) === 1) [a, b] = [b, a];
    if (width(b) <= 1) return this.scale(a, b[0]);
    this.all(a).all(b).call("mul");
    return this.result();
  }
  scale(a, y) { // four limbs times one
    const r = [];
    let c = 0n;
    for (let i = 0; i < 4; i++) {
      if (a[i] === 0n) { r.push(c); c = 0n; continue; }
      this.get(a[i]).get(y).op("i64.mul");
      if (c !== 0n) this.get(c).op("i64.add");
      r.push(this.i64());
      if (i === 3) break;
      const hi = this.high(a[i], y);
      if (c === 0n) { c = hi; continue; }
      this.get(hi).get(r[i]).get(c).op("i64.lt_u", "i64.extend_i32_u", "i64.add");
      c = this.i64();
    }
    return r;
  }
  high(x, y) { // upper 64 bits of a 128-bit product
    const LOW32 = 0xffffffffn, half = (v) => {
      if (typeof v === "bigint") return [v & LOW32, v >> 32n];
      this.get(v).get(LOW32).op("i64.and"); const l = this.i64();
      this.get(v).get(32n).op("i64.shr_u"); return [l, this.i64()];
    };
    const [xl, xh] = half(x), [yl, yh] = half(y);
    this.get(xl).get(yl).op("i64.mul").get(32n).op("i64.shr_u").get(xh).get(yl).op("i64.mul", "i64.add"); // below 2^64
    if (yh === 0n) { this.get(32n).op("i64.shr_u"); return this.i64(); }
    const m = this.i64();
    this.get(xl).get(yh).op("i64.mul").get(m).get(LOW32).op("i64.and", "i64.add").get(32n).op("i64.shr_u");
    this.get(m).get(32n).op("i64.shr_u").get(xh).get(yh).op("i64.mul", "i64.add", "i64.add");
    return this.i64();
  }
  divide(name, a, b) {
    if (isConst(b) && (name === "div" || name === "mod")) {
      const k = value(b), s = log2(k);
      if (k === 0n) return limbs(0n);
      if (s >= 0) return name === "div" ? this.shr(a, s, 0n) : this.bitwise("i64.and", a, limbs(k - 1n));
    }
    if (width(a) <= 1 && isConst(b) && width(b) <= 1 && (name === "div" || name === "mod")) {
      this.get(a[0]).get(b[0]).op(name === "div" ? "i64.div_u" : "i64.rem_u");
      return [this.i64(), 0n, 0n, 0n];
    }
    if (isConst(b) && value(b) < 1n << 32n && (name === "div" || name === "mod")) return this.short(a, b[0], name === "div");
    this.all(a).all(b).call(name);
    return this.result();
  }
  short(a, d, quotient) { // divide by a constant below 2^32, one or two digits per limb
    const q = [0n, 0n, 0n, 0n];
    let rem = 0n;
    const digit = (n) => { // n / d, leaving the remainder in rem
      this.get(n).get(d).op("i64.div_u"); const t = this.i64();
      this.get(n).get(t).get(d).op("i64.mul", "i64.sub"); rem = this.i64();
      return t;
    };
    for (let i = 3; i >= 0; i--) {
      if (rem === 0n) { if (a[i] !== 0n) q[i] = digit(a[i]); continue; }
      const part = (shift) => {
        this.get(rem).get(32n).op("i64.shl").get(a[i]);
        if (shift) this.get(32n).op("i64.shr_u"); else this.get(0xffffffffn).op("i64.and");
        this.op("i64.or");
        return digit(this.i64());
      };
      const hi = part(true), lo = part(false);
      if (quotient) { this.get(hi).get(32n).op("i64.shl").get(lo).op("i64.or"); q[i] = this.i64(); }
    }
    return quotient ? q : [rem, 0n, 0n, 0n];
  }
  bitwise(op, a, b) {
    return a.map((x, i) => {
      let y = b[i];
      if (typeof x === "bigint") [x, y] = [y, x];
      if (typeof x === "bigint") return op === "i64.and" ? x & y : op === "i64.or" ? x | y : x ^ y;
      if (op === "i64.and" ? y === M64 : y === 0n) return x;
      if (op === "i64.and" && y === 0n) return 0n;
      if (op === "i64.or" && y === M64) return M64;
      this.get(x).get(y).op(op);
      return this.i64();
    });
  }
  shl(a, s) {
    const q = s >> 6, r = BigInt(s & 63);
    return [0, 1, 2, 3].map((i) => this.funnel(a[i - q] ?? 0n, "i64.shl", r, a[i - q - 1] ?? 0n, "i64.shr_u"));
  }
  shr(a, s, fill) {
    const q = s >> 6, r = BigInt(s & 63);
    return [0, 1, 2, 3].map((i) => this.funnel(a[i + q] ?? fill, "i64.shr_u", r, a[i + q + 1] ?? fill, "i64.shl"));
  }
  funnel(x, op, r, y, other) {
    if (r === 0n) return x;
    const by = (l, o, n) => (typeof l === "bigint" ? (o === "i64.shl" ? (l << n) & M64 : l >> n) : (this.get(l).get(n).op(o), this.i64()));
    const p = by(x, op, r), q = by(y, other, 64n - r);
    return this.bitwise("i64.or", [p], [q])[0];
  }
  amount(s) { // clamp a 256-bit shift to one limb; the helpers treat > 255 as 256
    if (width(s) <= 1) return s[0];
    this.get(256n).get(s[0]);
    this.orAll(s.slice(1)).get(0n).op("i64.ne", "select");
    return this.i64();
  }
  orAll(ls) {
    const live = ls.filter((l) => l !== 0n);
    if (!live.length) return this.get(0n);
    live.forEach((l, i) => { this.get(l); if (i) this.op("i64.or"); });
    return this;
  }
  shift(op, s, a) {
    if (isConst(s)) {
      const n = value(s) > 255n ? 256 : Number(value(s));
      if (op === 0x1b) return this.shl(a, n);
      return this.shr(a, n, op === 0x1d ? this.sign(a) : 0n);
    }
    const n = this.amount(s), fill = op === 0x1d ? this.sign(a) : 0n;
    this.all(a).get(n);
    if (op === 0x1b) this.call("shl"); else this.get(fill).call("shr");
    return this.result();
  }
  sign(a) {
    if (typeof a[3] === "bigint") return a[3] >> 63n ? M64 : 0n;
    this.get(a[3]).get(63n).op("i64.shr_s");
    return this.i64();
  }
  less(a, b, signed) {
    let t = null; // null means false so far
    for (let i = 0; i < 4; i++) {
      const x = a[i], y = b[i], cmp = signed && i === 3 ? "i64.lt_s" : "i64.lt_u";
      if (x === 0n && y === 0n) continue;
      if (y === 0n && cmp === "i64.lt_u") { // x < 0 never holds; keep t only when x is zero
        if (t === null) continue;
        this.get(x).op("i64.eqz").get(t).op("i32.and");
      } else {
        this.get(x).get(y).op(cmp);
        if (t !== null) this.get(x).get(y).op("i64.eq").get(t).op("i32.and", "i32.or");
      }
      t = this.temp(I32); this.set(t);
    }
    if (t === null) this.int(0); else this.get(t);
    return this.bit();
  }
  zero(a) {
    if (a.cond !== undefined) this.get(a.cond).op("i32.eqz");
    else this.orAll(a).op("i64.eqz");
    return this.bit();
  }
  binary(op, a, b) {
    if (isConst(a) && isConst(b)) {
      const x = value(a), y = value(b), fold = { 1: () => x + y, 2: () => x * y, 3: () => x - y, 4: () => (y ? x / y : 0n), 6: () => (y ? x % y : 0n) }[op];
      if (fold) return wrap(fold());
    }
    switch (op) {
      case 0x01: return this.add(a, b);
      case 0x02: return this.mul(a, b);
      case 0x03: return this.sub(a, b);
      case 0x04: return this.divide("div", a, b);
      case 0x05: return this.divide("sdiv", a, b);
      case 0x06: return this.divide("mod", a, b);
      case 0x07: return this.divide("smod", a, b);
      case 0x0b: return this.extend(a, b);
      case 0x10: return this.less(a, b, false);
      case 0x11: return this.less(b, a, false);
      case 0x12: return this.less(a, b, true);
      case 0x13: return this.less(b, a, true);
      case 0x14: return this.zero(this.bitwise("i64.xor", a, b));
      case 0x16: return this.bitwise("i64.and", a, b);
      case 0x17: return this.bitwise("i64.or", a, b);
      case 0x18: return this.bitwise("i64.xor", a, b);
      case 0x1a: return this.byte(a, b);
      default: return this.shift(op, a, b);
    }
  }
  byte(i, a) {
    if (isConst(i)) {
      if (value(i) > 31n) return limbs(0n);
      const n = 31 - Number(value(i)), l = this.funnel(a[n >> 3], "i64.shr_u", BigInt((n & 7) * 8), 0n, "i64.shl");
      return this.bitwise("i64.and", [l, 0n, 0n, 0n], limbs(255n));
    }
    const at = this.amount(i);
    this.get(256n).get(248n).get(at).get(3n).op("i64.shl", "i64.sub").get(at).get(31n).op("i64.gt_u", "select");
    const s = this.i64(); // 256 for an index above 31, which shifts everything out
    this.all(a).get(s).get(0n).call("shr");
    return this.bitwise("i64.and", this.result(), limbs(255n));
  }
  extend(k, a) {
    if (isConst(k)) {
      if (value(k) > 30n) return a;
      const s = 248 - 8 * Number(value(k)), x = this.shl(a, s);
      return this.shr(x, s, this.sign(x));
    }
    const at = this.amount(k);
    this.get(0n).get(248n).get(at).get(3n).op("i64.shl", "i64.sub").get(at).get(30n).op("i64.gt_u", "select");
    const s = this.i64();
    this.all(a).get(s).call("shl");
    const x = this.result(), fill = this.sign(x);
    this.all(x).get(s).get(fill).call("shr");
    return this.result();
  }
  clz(a) {
    this.get(a[0]).op("i64.clz").get(192n).op("i64.add");
    for (let i = 1; i < 4; i++) { // the highest nonzero limb wins
      const t = this.i64();
      this.get(a[i]).op("i64.clz").get(BigInt(192 - 64 * i)).op("i64.add").get(t).get(a[i]).get(0n).op("i64.ne", "select");
    }
    return [this.i64(), 0n, 0n, 0n];
  }
  exp(a, e) {
    if (isConst(e)) {
      this.charge(50 * Math.ceil(value(e).toString(2).replace(/^0$/, "").length / 8));
      if (value(e) === 0n) return limbs(1n);
      if (value(e) === 1n) return a;
      if (value(e) === 2n) return this.mul(a, a);
      if (isConst(a)) {
        let r = 1n, x = value(a);
        for (let n = value(e); n; n >>= 1n) { if (n & 1n) r = BigInt.asUintN(256, r * x); x = BigInt.asUintN(256, x * x); }
        return limbs(r);
      }
    } else {
      this.get(256n).get(this.clz(e)[0]).op("i64.sub").get(7n).op("i64.add").get(3n).op("i64.shr_u", "i32.wrap_i64").int(50).op("i32.mul");
      this.chargeTop();
      if (isConst(a) && value(a) === 2n) { this.all(limbs(1n)).get(this.amount(e)).call("shl"); return this.result(); }
    }
    this.all(a).all(e).call("exp");
    return this.result();
  }

  // ---- memory. An i32 quantity is { k: constant } or { l: local }.
  put(q) { return q.l === undefined ? this.int(q.k) : this.get(q.l); }
  fits(v) { // fault unless v <= MEMLIMIT, then narrow it to i32
    if (isConst(v)) { const x = value(v); if (x <= BigInt(MEMLIMIT)) return { k: Number(x) }; this.int(1).faultIf(); return { k: 0 }; }
    if (width(v) > 1) this.orAll(v.slice(1)).op("i64.eqz", "i32.eqz").faultIf();
    this.get(v[0]).get(BigInt(MEMLIMIT)).op("i64.gt_u").faultIf();
    this.get(v[0]).op("i32.wrap_i64");
    const l = this.temp(I32); this.set(l);
    return { l };
  }
  ensure(off, size) { // charge for growth to off + size, which is nonzero
    const end = off.l === undefined && size.l === undefined ? { k: off.k + size.k } : { l: this.temp(I32) };
    if (end.l !== undefined) this.put(off).put(size).op("i32.add").set(end.l);
    if (end.l === undefined && end.k <= this.known) return;
    this.get(MSIZE).put(end).op("i32.lt_u"); this.open(0x04, null);
    this.put(end).int(MEMLIMIT).op("i32.gt_u").faultIf();
    this.put(end).get(MSIZE).get(GAS).call("grow").tee(GAS).int(0).op("i32.lt_s").faultIf();
    this.put(end).int(31).op("i32.add").int(-32).op("i32.and").set(MSIZE);
    this.close();
    if (end.l === undefined) this.known = end.k;
  }
  address(off) { return off.l === undefined ? (this.int(0), this.at.mem + off.k) : (this.get(off.l), this.at.mem); }
  loadWord(push, offset) { // big-endian 32 bytes to limbs, through two byte-reversing shuffles
    const r = [];
    for (const at of [16, 0]) {
      push(); this.o.u8(0xfd).uleb(0).u8(0).uleb(offset + at);
      const t = this.temp(V128); this.set(t);
      this.get(t).get(t).o.u8(0xfd).uleb(13).u8(...REVERSE); this.set(t);
      for (const lane of [0, 1]) { this.get(t).o.u8(0xfd).uleb(29).u8(lane); r.push(this.i64()); }
    }
    return r;
  }
  storeWord(push, offset, v) {
    [[16, 0], [0, 2]].forEach(([at, i]) => {
      push();
      const lo = v[i], hi = v[i + 1];
      if (typeof lo === "bigint" && typeof hi === "bigint") {
        this.o.u8(0xfd).uleb(12);
        for (let x = bswap(hi) | (bswap(lo) << 64n), k = 0; k < 16; k++, x >>= 8n) this.o.u8(Number(x & 255n));
      } else {
        this.get(lo).o.u8(0xfd).uleb(18);
        this.get(hi).o.u8(0xfd).uleb(30).u8(1);
        const t = this.temp(V128); this.set(t);
        this.get(t).get(t).o.u8(0xfd).uleb(13).u8(...REVERSE);
      }
      this.o.u8(0xfd).uleb(11).u8(0).uleb(offset + at);
    });
  }
  region(off, size, body) { // run body(off, size) with memory grown; nothing happens for size 0
    if (isConst(size) && value(size) === 0n) return;
    const n = this.fits(size), dynamic = n.l !== undefined;
    if (dynamic) { this.get(n.l); this.open(0x04, null); }
    const known = this.known, o = this.fits(off);
    this.ensure(o, n);
    body(o, n);
    if (dynamic) { this.close(); this.known = known; }
  }
  words(size, cost) { // cost per word, rounded up
    if (size.l === undefined) { this.charge(cost * Math.ceil(size.k / 32)); return; }
    this.get(size.l).int(31).op("i32.add").int(5).op("i32.shr_u").int(cost).op("i32.mul");
    this.chargeTop();
  }
  finish(status, off, size) {
    this.int(0).global("outLen", true);
    if (off) this.region(off, size, (o, n) => { this.put(o).int(this.at.mem).op("i32.add").global("outPtr", true); this.put(n).global("outLen", true); });
    this.get(GAS).global("gas", true).get(MSIZE).global("msize", true).int(status).op("return");
  }
  fail(status, pc) {
    if (pc !== undefined) this.int(pc).global("pc", true);
    this.int(0).global("gas", true).int(0).global("outLen", true).get(MSIZE).global("msize", true).int(status).op("return");
  }

  // ---- one basic block on a symbolic stack
  body(block, stack, roots = []) {
    const pop = () => this.full(stack.pop()), push = (v) => stack.push(v);
    const segments = [0]; // GAS observes the exact charge, so a new segment starts after it
    for (const { op } of block.ops) { segments[segments.length - 1] += INFO[op][0]; if (op === 0x5a) segments.push(0); }
    let segment = 0;
    this.known = 0;
    this.charge(segments[segment++]);
    for (const { pc, op, imm } of block.ops) {
      if (this.live.length > 512 + 5 * (stack.length + roots.length)) this.release(stack, roots); // engines cap locals at 50,000
      if (imm !== null) push(limbs(imm));
      else if (op >= 0x80 && op <= 0x8f) push(stack[stack.length - (op - 0x7f)]);
      else if (op >= 0x90 && op <= 0x9f) { const i = stack.length - (op - 0x8e), j = stack.length - 1; [stack[i], stack[j]] = [stack[j], stack[i]]; }
      else if (op === 0x15) push(this.zero(stack.pop()));
      else if (op === 0x0a) push(this.exp(pop(), pop()));
      else if ((op >= 1 && op <= 7) || op === 0x0b || (op >= 0x10 && op <= 0x1d && op !== 0x19)) push(this.binary(op, pop(), pop()));
      else switch (op) {
        case 0x08: case 0x09: this.all(pop()).all(pop()).all(pop()).call(op === 8 ? "addmod" : "mulmod"); push(this.result()); break;
        case 0x19: push(this.bitwise("i64.xor", pop(), limbs((1n << 256n) - 1n))); break;
        case 0x1e: push(this.clz(pop())); break;
        case 0x20: {
          const off = pop(), size = pop();
          let at = { k: 0 }, n = { k: 0 };
          if (!isConst(size)) {
            at = { l: this.temp(I32) }; n = { l: this.temp(I32) };
            this.int(0).set(at.l).int(0).set(n.l);
          }
          this.region(off, size, (o, s) => {
            this.words(s, 6);
            if (at.l === undefined) { at = o; n = s; } else { this.put(o).set(at.l); this.put(s).set(n.l); }
          });
          this.put(at).int(this.at.mem).op("i32.add").put(n).int(OUT); this.o.u8(0x10).uleb(HASH);
          push(this.loadWord(() => this.int(0), OUT));
          break;
        }
        case 0x34: case 0x3d: push(limbs(0n)); break; // zero-value frame without child calls
        case 0x35: {
          const off = pop();
          if (width(off) > 1) this.orAll(off.slice(1)).op("i64.eqz"); else this.int(1);
          this.get(off[0]).get(LEN).op("i64.extend_i32_u", "i64.lt_u", "i32.and").set(PTR);
          this.get(off[0]).op("i32.wrap_i64").get(LEN).get(PTR).op("select").set(PTR); // past the end reads the zero padding
          push(this.loadWord(() => this.get(PTR), this.at.input));
          break;
        }
        case 0x36: this.get(LEN).op("i64.extend_i32_u"); push([this.i64(), 0n, 0n, 0n]); break;
        case 0x37: case 0x39: {
          const to = pop(), from = pop(), size = pop(), code = op === 0x39;
          this.region(to, size, (o, n) => {
            this.words(n, 3);
            this.put(o).int(this.at.mem).op("i32.add").int(code ? CODE : this.at.input);
            if (code) this.int(this.at.size); else this.get(LEN);
            this.all(from).put(n).call("copyin");
          });
          break;
        }
        case 0x38: push(limbs(BigInt(this.at.size))); break;
        case 0x50: stack.pop(); break;
        case 0x51: { const o = this.fits(pop()); this.ensure(o, { k: 32 }); push(this.loadWord(() => this.address(o), this.at.mem + (o.k ?? 0))); break; }
        case 0x52: { const o = this.fits(pop()), v = pop(); this.ensure(o, { k: 32 }); this.storeWord(() => this.address(o), this.at.mem + (o.k ?? 0), v); break; }
        case 0x53: {
          const o = this.fits(pop()), v = pop();
          this.ensure(o, { k: 1 });
          const at = this.address(o);
          this.get(v[0]).op("i32.wrap_i64").mem(STORES["i32.store8"], at);
          break;
        }
        case 0x58: push(limbs(BigInt(pc))); break;
        case 0x59: this.get(MSIZE).op("i64.extend_i32_u"); push([this.i64(), 0n, 0n, 0n]); break;
        case 0x5a: this.get(GAS).op("i64.extend_i32_u"); push([this.i64(), 0n, 0n, 0n]); this.charge(segments[segment++]); break;
        case 0x5b: break;
        case 0x5c: push(this.transient(pop())); break;
        case 0x5d: { const key = pop(); this.transient(key, pop()); break; }
        case 0x5e: {
          const to = pop(), from = pop(), size = pop();
          this.region(to, size, (o, n) => {
            this.words(n, 3);
            const f = this.fits(from);
            this.ensure(f, n);
            this.put(o).int(this.at.mem).op("i32.add").put(f).int(this.at.mem).op("i32.add").put(n).o.u8(0xfc, 10, 0, 0);
          });
          break;
        }
        case 0x00: this.finish(Status.Success); break;
        case 0xf3: this.finish(Status.Success, pop(), pop()); break;
        case 0xfd: this.finish(Status.Reverted, pop(), pop()); break;
        case 0xfe: this.int(1).faultIf(); break;
        // 0x56 and 0x57 are left to the caller, which owns the control flow
      }
    }
    return stack;
  }
  transient(key, v) { // load, or store v. Keys below SMALL index a direct table.
    const r = v ? null : [0, 1, 2, 3].map(() => this.temp(I64)), narrow = width(key) <= 1, at = this.temp(I32);
    const slow = () => {
      this.all(key);
      if (v) this.all(v);
      this.int(this.at.table).global("seed").call(v ? "tstore" : "tload");
      if (r) for (const l of r.slice().reverse()) this.set(l);
    };
    if (!narrow || (isConst(key) && key[0] >= BigInt(SMALL))) { slow(); return r; }
    if (!isConst(key)) { this.get(key[0]).get(BigInt(SMALL)).op("i64.lt_u"); this.open(0x04, null); }
    this.get(key[0]).op("i32.wrap_i64").int(72).op("i32.mul").int(this.at.table).op("i32.add").set(at);
    if (v) {
      this.get(at).global("epoch").mem(STORES["i64.store"], 64);
      v.forEach((l, i) => this.get(at).get(l).mem(STORES["i64.store"], 32 + 8 * i));
    } else {
      this.get(at).mem(LOADS["i64.load"], 64).global("epoch").op("i64.eq");
      const live = this.temp(I32); this.set(live);
      r.forEach((l, i) => this.get(at).mem(LOADS["i64.load"], 32 + 8 * i).get(0n).get(live).op("select").set(l));
    }
    if (!isConst(key)) { this.o.u8(0x05); slow(); this.close(); }
    return r;
  }
  condition(v) { // leave an i32 truth value on the Wasm stack
    if (v.cond !== undefined) return this.get(v.cond);
    return this.orAll(v).get(0n).op("i64.ne");
  }
}

// Every reachable jump is resolved: stack slots are Wasm locals and control
// flow is nested blocks and loops (Ramsey, "Beyond Relooper", ICFP 2022).
// Returns false when the nesting is too deep to generate recursively.
const DEEPEST = 500;
function structured(g, nodes, { rpo, children, loop, merge }) {
  const slot = (i) => [0, 1, 2, 3].map((l) => FIXED + 4 * i + l);
  // Returns the node to continue with when it belongs right here, so chains need no recursion.
  const branch = (from, to) => {
    if (to === -2) g.br("fault");
    else if (to === -1) g.finish(Status.Success);
    else if (rpo[to] <= rpo[from] || merge[to]) g.br(to);
    else return to;
  };
  const flush = (stack, node) => { // parallel assignment through the Wasm operand stack
    const known = node.next.filter((n) => n >= 0).map((n) => nodes[n].known)[0], targets = [];
    if (!known) return;
    stack.forEach((v, i) => {
      if (known[i] !== null) return; // the successor already treats it as a constant
      const s = slot(i);
      g.full(v).forEach((l, k) => { if (l !== s[k]) { targets.push([l, s[k]]); } });
    });
    for (const [l] of targets) g.get(l);
    for (const [, s] of targets.reverse()) g.set(s);
  };
  const emit = (node) => {
    const b = node.block;
    if (b.unsupported) return g.fail(Status.Unsupported, b.pc);
    if (node.fault) return g.br("fault");
    g.release();
    const stack = g.body(b, node.known.map((v, i) => (v === null ? slot(i) : limbs(v)))), last = b.ops.at(-1).op;
    if (TERMINAL.has(last) && last !== 0x56 && last !== 0x57) return;
    if (last === 0x56 || last === 0x57) stack.pop();
    const cond = last === 0x57 ? stack.pop() : null;
    if (!node.cond) { flush(stack, node); return branch(node.id, node.next[0]); }
    const c = g.temp(I32);
    g.condition(cond).set(c);
    flush(stack, node);
    const [taken, next] = node.next;
    g.get(c);
    if (taken === -2) g.br("fault", true);
    else if (rpo[taken] <= rpo[node.id] || merge[taken]) g.br(taken, true);
    else { g.open(0x04, null); tree(taken); g.close(); }
    return branch(node.id, next);
  };
  let shallow = true;
  const tree = (id) => {
    while (id !== undefined) {
      if (g.nest.length > DEEPEST) shallow = false;
      if (!shallow) return;
      const inner = children[id], header = loop[id];
      if (header) g.open(0x03, id);
      for (let i = inner.length - 1; i >= 0; i--) g.open(0x02, inner[i]);
      const next = emit(nodes[id]);
      if (!header && !inner.length) { id = next; continue; }
      tree(next);
      id = undefined;
      inner.forEach((c, i) => {
        g.close();
        if (!header && i === inner.length - 1) id = c; else tree(c);
      });
      if (header) g.close();
    }
  };
  tree(0);
  return shallow;
}

// Some jump target is only known at run time. One loop dispatches over every
// JUMPDEST; forward jumps to a constant skip the dispatcher.
function dispatched(g, { blocks, labels, code }) {
  const entries = blocks.filter((b, i) => i === 0 || labels[b.pc] === i), order = new Map(entries.map((b, i) => [b.index, i]));
  g.open(0x03, "top");
  for (const b of entries.slice().reverse()) g.open(0x02, b.index);
  g.get(TARGET).o.u8(0x0e).uleb(entries.length);
  for (const b of entries) g.o.uleb(g.to(b.index));
  g.o.uleb(g.to("fault"));
  const jump = (index, from) => {
    if (index < 0) return g.br("fault");
    if (index > from) return g.br(index);
    g.int(order.get(index)).set(TARGET); g.br("top");
  };
  for (const b of blocks) {
    if (order.has(b.index)) g.close();
    if (b.unsupported) { g.fail(Status.Unsupported, b.pc); continue; }
    g.release();
    g.get(SP).int(b.need).op("i32.sub").tee(LOW).int(1024 - b.peak - b.need).op("i32.gt_u").faultIf();
    if (1024 - b.peak - b.need < 0) { g.br("fault"); continue; }
    g.get(LOW).int(5).op("i32.shl").set(LOW);
    // Slot i counts up from the deepest word this block touches. Unused loads are dead code to the engine.
    const word = (i, l) => STACK + 32 * i + 8 * l;
    const before = Array.from({ length: b.need }, (_, i) => [0, 1, 2, 3].map((l) => { g.get(LOW).mem(LOADS["i64.load"], word(i, l)); return g.i64(); }));
    const stack = g.body(b, before.slice(), before);
    const last = b.ops.at(-1).op;
    if (TERMINAL.has(last) && last !== 0x56 && last !== 0x57) continue;
    const to = last === 0x56 || last === 0x57 ? g.full(stack.pop()) : null, cond = g.temp(I32);
    if (last === 0x57) g.condition(stack.pop()).set(cond);
    stack.forEach((v, i) => g.full(v).forEach((l, k) => {
      if (before[i]?.[k] !== l) g.get(LOW).get(l).mem(STORES["i64.store"], word(i, k));
    }));
    const delta = b.height;
    if (delta) g.get(SP).int(delta).op("i32.add").set(SP);
    const leave = () => {
      if (isConst(to)) return jump(value(to) < BigInt(code.length) ? labels[Number(value(to))] : -1, b.index);
      if (width(to) > 1) g.orAll(to.slice(1)).op("i64.eqz", "i32.eqz").faultIf();
      g.get(to[0]).get(BigInt(code.length)).op("i64.ge_u").faultIf();
      g.get(to[0]).op("i32.wrap_i64").int(1).op("i32.shl").mem(LOADS["i32.load16_u"], g.at.labels).set(TARGET);
      g.br("top");
    };
    if (last === 0x56) leave();
    if (last === 0x57) { g.get(cond); g.open(0x04, null); leave(); g.close(); }
  }
  g.finish(Status.Success); // ran off the end
  g.close();
}

function layoutOf(code, transient, dispatch) {
  const labels = align(CODE + code.length, 16), mem = align(labels + (dispatch ? 2 * code.length : 0), 64);
  const table = mem + MEMLIMIT + 64, input = table + (transient ? (SMALL + TABLE) * 72 : 0);
  return { size: code.length, labels, mem, table, input: align(input, 64) };
}

/** Compile runtime bytecode. The result is a complete, cacheable Wasm module. */
export function compile(code, { dispatch = false } = {}) {
  if (code.length >= NOLABEL) throw new RangeError("code exceeds 65,534 bytes");
  const program = decode(code), transient = program.blocks.some((b) => b.ops.some((o) => o.op === 0x5c || o.op === 0x5d));
  let nodes = dispatch ? null : specialize(program), shape = null, g;
  const slots = nodes ? nodes.reduce((m, n) => Math.max(m, n.known.length), 0) : 0;
  if (nodes?.length) shape = structure(nodes);
  const direct = !program.blocks.length || shape !== null;
  const layout = layoutOf(code, transient, !direct);
  g = new Generator(layout, direct ? slots : 0);
  // Frame setup: zero what the previous call touched, start a transient epoch.
  g.int(layout.mem).int(0).global("msize").o.u8(0xfc, 11, 0);
  g.global("epoch").get(1n).op("i64.add").global("epoch", true);
  g.open(0x02, "fault");
  if (!program.blocks.length) g.finish(Status.Success);
  else if (!direct) dispatched(g, program);
  else if (!structured(g, nodes, shape)) return compile(code, { dispatch: true });
  g.close();
  g.fail(Status.Fault);
  g.op("unreachable");

  // Types, imports, functions, memory, globals, exports, code, data.
  const types = [], typeOf = (p, r) => {
    const key = p.join() + ">" + r.join(), i = types.findIndex((t) => t.key === key);
    if (i >= 0) return i;
    types.push({ key, p, r });
    return types.length - 1;
  };
  const hashType = typeOf([I32, I32, I32], []), helperTypes = HELPERS.map((f) => typeOf(f.params, f.results)), runType = typeOf([I32, I32], [I32]);
  const out = new Bytes(1 << 15).u8(0, 0x61, 0x73, 0x6d, 1, 0, 0, 0);
  const section = (id, fill) => { const b = new Bytes(); fill(b); out.u8(id).uleb(b.n).bytes(b.done()); };
  section(1, (b) => { b.uleb(types.length); for (const t of types) b.u8(0x60).uleb(t.p.length).u8(...t.p).uleb(t.r.length).u8(...t.r); });
  section(2, (b) => b.u8(1).str("evm").str("keccak").u8(0).uleb(hashType));
  section(3, (b) => { b.uleb(HELPERS.length + 1); for (const t of helperTypes) b.uleb(t); b.uleb(runType); });
  section(5, (b) => b.u8(1, 0).uleb(Math.ceil((layout.input + 4096) / 65536)));
  section(6, (b) => {
    b.uleb(GLOBALS.length);
    GLOBALS.forEach((_, i) => (i < 5 ? b.u8(I32, 1, 0x41, 0, 0x0b) : b.u8(I64, 1, 0x42, 0, 0x0b)));
  });
  section(7, (b) => {
    b.uleb(6).str("memory").u8(2, 0).str("run").u8(0).uleb(HELPERS.length + 1);
    for (const n of ["gas", "outPtr", "outLen", "seed"]) b.str(n).u8(3).uleb(GLOBALS.indexOf(n));
  });
  section(10, (b) => {
    b.uleb(HELPERS.length + 1);
    for (const f of HELPERS) b.uleb(f.body.length).bytes(f.body);
    const groups = [];
    for (const t of g.types) if (groups.at(-1)?.[1] === t) groups.at(-1)[0]++; else groups.push([1, t]);
    const head = new Bytes().uleb(groups.length);
    for (const [n, t] of groups) head.uleb(n).u8(t);
    b.uleb(head.n + g.o.n + 1).bytes(head.done()).bytes(g.o.done()).u8(0x0b);
  });
  section(11, (b) => {
    const segments = [[CODE, code]];
    if (!direct) {
      const map = new Uint8Array(2 * code.length).fill(0xff);
      program.blocks.filter((x, i) => i === 0 || program.labels[x.pc] === i).forEach((x, i) => {
        if (program.labels[x.pc] === x.index) { map[2 * x.pc] = i & 255; map[2 * x.pc + 1] = i >> 8; }
      });
      segments.push([layout.labels, map]);
    }
    b.uleb(segments.length);
    for (const [at, data] of segments) b.u8(0, 0x41).sleb(at).u8(0x0b).uleb(data.length).bytes(data);
  });
  return { wasm: out.done().slice(), layout, mode: direct ? "structured" : "dispatch", blocks: program.blocks.length, nodes: direct ? nodes?.length ?? 0 : program.blocks.length };
}

/** One reusable call frame around a compiled contract. */
export class Contract {
  constructor(instance, layout) {
    this.x = instance.exports;
    this.input = layout.input;
    this.previous = 0;
    this.x.seed.value = crypto.getRandomValues(new BigInt64Array(1))[0];
    this.view = new Uint8Array(this.x.memory.buffer);
  }
  /** Run one call with `gas` frame gas. Read `output` before the next call. */
  run(input, gas) {
    if (!(gas >= 0 && gas <= MAX_GAS)) throw new RangeError("gas outside [0, 2^24]");
    const n = input.length, end = this.input + Math.max(n, this.previous) + 32;
    if (end > this.view.length) {
      this.x.memory.grow(Math.ceil((end - this.view.length) / 65536));
      this.view = new Uint8Array(this.x.memory.buffer);
    }
    this.view.set(input, this.input);
    if (this.previous > n) this.view.fill(0, this.input + n, this.input + this.previous);
    this.previous = n;
    return this.x.run(n, gas);
  }
  get gasLeft() { return this.x.gas.value; }
  get output() { return this.view.slice(this.x.outPtr.value, this.x.outPtr.value + this.x.outLen.value); }
}

/** Instantiate `compile` output. `keccak256` maps bytes to a 32-byte digest. */
export async function instantiate(compiled, { keccak256 }) {
  let contract;
  const keccak = (ptr, len, to) => contract.view.set(keccak256(contract.view.subarray(ptr, ptr + len)), to);
  const { instance } = await WebAssembly.instantiate(compiled.wasm, { evm: { keccak } });
  contract = new Contract(instance, compiled.layout);
  return contract;
}

/** Osaka intrinsic gas and EIP-7623 calldata floor for a plain call. */
export function transactionGas(input) {
  let tokens = 0;
  for (const b of input) tokens += b ? 4 : 1;
  return { intrinsic: 21000 + 4 * tokens, floor: 21000 + 10 * tokens };
}

export const fromHex = (s) => Uint8Array.from(s.replace(/^0x/, "").match(/../g) ?? [], (x) => parseInt(x, 16));
export const toHex = (b) => "0x" + Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
