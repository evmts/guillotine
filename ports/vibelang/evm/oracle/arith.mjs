// Dense 256-bit arithmetic. usage: node arith.mjs <seed> <programs> <out file>
import { writeFileSync } from "node:fs"
const [seed, count, out] = process.argv.slice(2)
let a = Number(seed) >>> 0
function rnd() {
  a = (a + 0x6d2b79f5) >>> 0
  let t = a
  t = Math.imul(t ^ (t >>> 15), t | 1)
  t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296
}
const int = (n) => Math.floor(rnd() * n)
const M = (1n << 256n) - 1n
function word() {
  const k = int(9)
  if (k === 0) return BigInt(int(300))
  if (k === 1) return M - BigInt(int(300))
  if (k === 2) return (1n << BigInt(int(256))) + BigInt(int(3)) - 1n & M
  if (k === 3) return (1n << 255n) + BigInt(int(3)) - 1n
  let v = 0n
  for (let i = 0; i < 16; i++) v = (v << 16n) | BigInt(k < 6 ? (int(3) === 0 ? int(65536) : int(2) * 65535) : int(65536))
  return v >> BigInt(int(3) === 0 ? 0 : int(256))
}
const OPS = [[1, 2], [2, 2], [3, 2], [4, 2], [4, 2], [5, 2], [6, 2], [6, 2], [7, 2], [8, 3], [9, 3], [9, 3], [0x0a, 2], [0x0b, 2], [0x10, 2], [0x11, 2],
  [0x12, 2], [0x13, 2], [0x14, 2], [0x15, 1], [0x16, 2], [0x17, 2], [0x18, 2], [0x19, 1], [0x1a, 2], [0x1b, 2], [0x1c, 2], [0x1d, 2], [0x1e, 1]]
const push = (v) => "7f" + v.toString(16).padStart(64, "0")
const lines = ["fork 12"]
for (let p = 0; p < Number(count); p++) {
  let code = ""
  for (let i = 0; i < 100; i++) {
    const [op, n] = OPS[int(OPS.length)]
    const args = Array.from({ length: n }, word)
    if (int(12) === 0) args[0] = args[n - 1]
    // Divisors that have a path of their own: powers of two, those around 2^21, 2^256 - 1.
    if ((op >= 4 && op <= 9) && int(3) === 0) args[0] = [1n << BigInt(int(256)), BigInt(1 + int(2097160)), 2097150n + BigInt(int(4)), M][int(4)]
    if ((op >= 0x1a && op <= 0x1d) || op === 0x0b) if (int(4)) args[n - 1] = BigInt(int(260))
    code += args.map(push).join("") + op.toString(16).padStart(2, "0") + "61" + (i * 32).toString(16).padStart(4, "0") + "52"
  }
  lines.push(`code 1000000 11 aa 0 - ${code}610c805ff3`)
}
writeFileSync(out, lines.join("\n") + "\n")
