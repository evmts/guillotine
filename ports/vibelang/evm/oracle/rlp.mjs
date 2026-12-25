// RLP: valid items, damaged ones and random bytes. usage: node rlp.mjs <seed> <items> <out file>
import { writeFileSync } from "node:fs"
const [seed, count, out] = process.argv.slice(2)
let a = Number(seed) >>> 0
function rnd(n) {
  a = (a + 0x6d2b79f5) >>> 0
  let t = Math.imul(a ^ (a >>> 15), a | 1)
  t = (t + Math.imul(t ^ (t >>> 7), t | 61)) ^ t
  return ((t ^ (t >>> 14)) >>> 0) % n
}
const SIZES = [0, 1, 1, 2, 5, 32, 54, 55, 56, 57, 255, 256, 300]
const random = (n) => Array.from({ length: n }, () => rnd(4) === 0 ? 0 : rnd(256))
function header(base, n) {
  if (n < 56) return [base + n]
  const digits = []
  for (let r = n; r > 0; r = Math.floor(r / 256)) digits.unshift(r % 256)
  return [base + 55 + digits.length, ...digits]
}
const string = (b) => (b.length === 1 && b[0] < 0x80 ? b : [...header(0x80, b.length), ...b])
const list = (items) => { const body = items.flat(); return [...header(0xc0, body.length), ...body] }
const item = (depth) => (depth === 0 || rnd(3) === 0 ? string(random(SIZES[rnd(SIZES.length)])) : list(Array.from({ length: rnd(5) }, () => item(depth - 1))))
function nested(depth, inner) {
  let e = inner
  for (let i = 0; i < depth; i++) e = list([e])
  return e
}
const lines = ["rlp -"]
const put = (b) => lines.push("rlp " + (b.length === 0 ? "-" : Buffer.from(b).toString("hex")))
for (let b = 0; b < 256; b++) for (const rest of [[], [0], [0x7f], [0x80], [0, 0, 0], [1, ...random(60)], [56, ...random(56)], [56, ...random(55)], [55, ...random(55)], [1, 0, ...random(256)], random(70)]) put([b, ...rest])
for (const depth of [30, 31, 32, 33, 37, 100]) for (const inner of [[0x80], [0xc0], [1], string([1, 2, 3]), []]) put(nested(depth, inner))
for (let i = 0; i < Number(count); i++) {
  const e = item(4)
  put(e)
  if (e.length === 0) continue
  const cut = e.slice(0, rnd(e.length)), more = [...e, rnd(256)], bad = [...e]
  bad[rnd(Math.min(bad.length, 1 + rnd(bad.length)))] = rnd(256)
  put(cut); put(more); put(bad)
}
writeFileSync(out, lines.join("\n") + "\n")
