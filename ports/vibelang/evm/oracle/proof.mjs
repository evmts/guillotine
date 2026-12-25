// Merkle proofs: sound ones made by @ethereumjs/mpt, the same with one thing changed, and
// nodes built by hand. usage: node proof.mjs <seed> <tries> <out>
// Writes <out>.case for the Zig oracle and <out>-made.case with <out>-made.want, the proofs
// @ethereumjs/mpt makes: Zig's MerkleTrie also hashes nodes below 32 bytes, which belong in
// their parent, so it is asked only for tries that have none.
import { writeFileSync } from "node:fs"
import { RLP } from "@ethereumjs/rlp"
import { createMPT, createMerkleProof } from "@ethereumjs/mpt"
import { keccak_256 } from "@noble/hashes/sha3.js"
const [seed, tries, out] = process.argv.slice(2)
let a = Number(seed) >>> 0
function rnd(n) {
  a = (a + 0x6d2b79f5) >>> 0
  let t = Math.imul(a ^ (a >>> 15), a | 1)
  t = (t + Math.imul(t ^ (t >>> 7), t | 61)) ^ t
  return ((t ^ (t >>> 14)) >>> 0) % n
}
const bytes = (n) => Uint8Array.from({ length: n }, () => rnd(5) === 0 ? 0 : rnd(256))
const hex = (b) => b.length === 0 ? "-" : Buffer.from(b).toString("hex")
const hash = (b) => keccak_256(b)
const lines = []
const made = []
const want = []
const check = (root, key, value, nodes) => lines.push(["proof", hex(root), hex(key), value === null ? "none" : hex(value), ...nodes.map(hex)].join(" "))
const damage = (b) => {
  const c = Uint8Array.from(b)
  c[rnd(c.length)] ^= 1 << rnd(8)
  return c
}
for (let t = 0; t < Number(tries); t++) {
  // Few distinct bytes make long shared paths; short values make embedded nodes.
  const size = [1, 2, 4, 20, 32, 32][rnd(6)]
  const spread = [2, 17, 256][rnd(3)]
  const key = () => Uint8Array.from({ length: size }, () => rnd(3) === 0 ? 0x11 : rnd(spread))
  const pairs = Array.from({ length: [1, 2, 3, 8, 40][rnd(5)] }, () => [key(), bytes([1, 1, 3, 31, 32, 33, 60, 110][rnd(8)])])
  const long = rnd(2) === 0
  if (long) for (const p of pairs) p[1] = bytes(32 + rnd(40))
  for (const p of pairs) if (p[1].every((b) => b === 0)) p[1][0] = 7
  if (rnd(6) === 0) pairs.push([pairs[0][0], bytes(long ? 33 : 4).fill(9)])
  const mpt = await createMPT()
  const held = new Map()
  for (const [k, v] of pairs) { await mpt.put(k, v); held.set(hex(k), v) }
  const root = mpt.root()
  const near = Uint8Array.from(pairs[0][0])
  near[rnd(size)] ^= 1 << rnd(8)
  for (const k of [pairs[0][0], pairs[rnd(pairs.length)][0], near, key(), key().subarray(0, rnd(size + 1)), Uint8Array.from([...key(), 1]).subarray(0, 32)]) {
    const line = ["prove", hex(k), ...pairs.flat().map(hex)].join(" ")
    if (long) lines.push(line)
    if (k.length !== size) continue
    const nodes = await createMerkleProof(mpt, k)
    made.push(line)
    want.push(["prove", hex(root), ...nodes.filter((n, i) => i === 0 || n.length > 31).map(hex)].join(" "))
    const value = held.get(hex(k)) ?? null
    check(root, k, value, nodes)
    check(root, k, value === null ? bytes(3) : null, nodes)
    check(root, k, value === null ? new Uint8Array(0) : damage(value), nodes)
    check(root, k, value === null ? bytes(32) : value.subarray(1), nodes)
    check(damage(root), k, value, nodes)
    check(root, damage(k), value, nodes)
    check(root, damage(k), null, nodes)
    check(root, k.subarray(0, k.length - 1), null, nodes)
    check(root, Uint8Array.from([...k, 0]), value, nodes)
    for (let i = 0; i < nodes.length; i++) check(root, k, value, nodes.filter((_, j) => j !== i))
    const i = rnd(nodes.length)
    check(root, k, value, nodes.map((n, j) => i === j ? damage(n) : n))
    check(root, k, value, [...nodes].reverse())
    // Damaged nodes whose hashes hold, from the root down one level.
    const bad = damage(nodes[0])
    check(hash(bad), k, value, [bad, ...nodes.slice(1)])
    check(hash(bad), k, null, [bad, ...nodes.slice(1)])
    if (nodes.length > 1) {
      const child = damage(nodes[1])
      const from = Buffer.from(nodes[0]).indexOf(Buffer.from(hash(nodes[1])))
      const parent = Uint8Array.from(nodes[0])
      if (from >= 0) { parent.set(hash(child), from); check(hash(parent), k, value, [parent, child, ...nodes.slice(2)]) }
    }
  }
}
// By hand: every path flag, every shape of node, and what may stand for a child.
const list = (n) => { let e = [1]; for (let i = 0; i < n; i++) e = [e]; return e }
const VALUES = [Uint8Array.from([]), Uint8Array.from([5]), bytes(31), bytes(32).fill(7), bytes(33), [], [Uint8Array.from([0x31]), Uint8Array.from([5])], [Uint8Array.from([0x31]), bytes(27)], [Uint8Array.from([0x31]), bytes(28).fill(200)],
  [Uint8Array.from([0x31]), bytes(29).fill(200)], [Uint8Array.from([0x31]), bytes(30).fill(200)], ...[6, 7, 8, 9, 10, 11].map(list)]
const each = (node, extra = []) => {
  const root = RLP.encode(node)
  for (const k of [[], [0x11], [0x10], [0x01], [0x11, 0x11], [0x12]])
    for (const v of [null, Uint8Array.from([]), Uint8Array.from([5]), bytes(32).fill(7)]) check(hash(root), Uint8Array.from(k), v, [root, ...extra])
}
const none = () => Array.from({ length: 17 }, () => new Uint8Array(0))
for (let flag = 0; flag < 16; flag++) for (const path of [[flag * 16], [flag * 16 + 1], [flag * 16 + 1, 0x11], [flag * 16, 0x11]]) for (const v of VALUES) each([Uint8Array.from(path), v])
for (const path of [Uint8Array.from([]), []]) for (const v of VALUES) each([path, v])
// Too deep an item in an embedded node counts even where the path ends before it.
for (const n of [5, 6, 7, 8, 9, 10]) for (const at of [0, 1]) {
  const leaf = [Uint8Array.from([0x32]), list(n)]
  const branch = none()
  branch[at] = leaf
  each(branch)
  each([Uint8Array.from([0x10 + at]), leaf])
}
for (const v of VALUES) for (const at of [0, 1, 2, 16]) { const branch = none(); branch[at] = v; each(branch) }
for (const n of [0, 1, 3, 4, 15, 16, 18, 19, 40]) each(Array.from({ length: n }, () => new Uint8Array(0)))
for (const node of [Uint8Array.from([]), Uint8Array.from([5]), bytes(40)]) each(node)
// Extensions with an empty path, one inside another, end when no more steps are allowed.
let chain = RLP.encode([Uint8Array.from([0x20]), Uint8Array.from([5])])
const nodes = [chain]
for (let i = 0; i < 6; i++) {
  chain = RLP.encode([Uint8Array.from([0]), hash(chain)])
  nodes.push(chain)
  for (const k of [[], [0x11], [0x11, 0x11]]) for (const v of [null, Uint8Array.from([5])]) check(hash(chain), Uint8Array.from(k), v, nodes)
}
// Whatever is not one RLP item, as the root and as a child.
for (const wrong of ["", "81", "8105", "b801", "b80005", "c1", "c0c0", "0505", "c181", "f800", "b90001"]) {
  const node = Uint8Array.from(Buffer.from(wrong, "hex"))
  const branch = none()
  branch[1] = hash(node)
  for (const v of [null, Uint8Array.from([5])]) {
    check(hash(node), Uint8Array.from([0x11]), v, [node])
    check(hash(RLP.encode(branch)), Uint8Array.from([0x11]), v, [RLP.encode(branch), node])
  }
}
lines.push("prove -", "prove 11", "proof 0 11 none", `proof ${"0".repeat(64)} 11 05 - -`)
writeFileSync(out + ".case", lines.join("\n") + "\n")
writeFileSync(out + "-made.case", made.join("\n") + "\n")
writeFileSync(out + "-made.want", want.join("\n") + "\n")
console.log(`${lines.length} lines, ${made.length} proofs made`)
