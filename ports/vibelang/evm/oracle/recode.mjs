// RLP written again: items @ethereumjs/rlp encodes, which must come back unchanged, as the
// reader only takes the one valid encoding. usage: node recode.mjs <seed> <items> <out>
// Writes <out>.case and <out>.want.
import { writeFileSync } from "node:fs"
import { RLP } from "@ethereumjs/rlp"
const [seed, count, out] = process.argv.slice(2)
let a = Number(seed) >>> 0
function rnd(n) {
  a = (a + 0x6d2b79f5) >>> 0
  let t = Math.imul(a ^ (a >>> 15), a | 1)
  t = (t + Math.imul(t ^ (t >>> 7), t | 61)) ^ t
  return ((t ^ (t >>> 14)) >>> 0) % n
}
const SIZES = [0, 1, 1, 2, 32, 54, 55, 56, 57, 254, 255, 256, 257]
const bytes = (n) => Uint8Array.from({ length: n }, () => rnd(256))
const item = (depth) => depth === 0 || rnd(3) === 0 ? bytes(SIZES[rnd(SIZES.length)]) : Array.from({ length: rnd(6) }, () => item(depth - 1))
const items = Array.from({ length: Number(count) }, () => item(1 + rnd(6)))
for (let b = 0; b < 256; b++) items.push(Uint8Array.from([b]))
for (const n of [...SIZES, 65534, 65535, 65536, 65537, 1 << 20]) items.push(bytes(n), [bytes(n)], [[], bytes(n), [bytes(1)]])
// Lists around each header's limit, of one-byte items, and 31 deep; 200 lists in one.
for (const n of [54, 55, 56, 57, 255, 256, 65535, 65536]) items.push(Array.from({ length: n }, () => Uint8Array.from([rnd(128)])))
let deep = bytes(3)
for (let i = 0; i < 31; i++) items.push(deep = [deep])
items.push(Array.from({ length: 200 }, () => [bytes(2), []]))
const lines = items.map((i) => "recode " + Buffer.from(RLP.encode(i)).toString("hex")).join("\n") + "\n"
writeFileSync(out + ".case", lines)
writeFileSync(out + ".want", lines)
console.log(`${items.length} items`)
