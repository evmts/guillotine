// PUSH+operation equivalence across gas/stack boundaries and full-width inputs.
// node oracle/fusions.mjs <seed> <count> <out.case>
import { writeFileSync } from "node:fs"
const [seed, count, file] = process.argv.slice(2)
if (!file || !Number.isSafeInteger(+seed) || !Number.isSafeInteger(+count) || +count < 1) throw Error("seed count out.case")
let state = +seed >>> 0
function roll(n) {
  state = (Math.imul(state, 1664525) + 1013904223) >>> 0
  return Math.floor(state * n / 2 ** 32)
}
const hex = (n, len) => n.toString(16).padStart(len, "0")
const push = (v, len) => hex(0x5f + len, 2) + hex(v, len * 2)
const word = n => push(n, 32)
const limit = (1n << 256n) - 1n
const edges = [0n, 1n, 2n, 255n, 65535n, 0xffffffffn, 0x100000000n, 1n << 160n, limit - 1n, limit]
const ops = ["01", "9003", "14", "16", "17", "18", "51", "52", "53"]
const lines = ["fork 12"]
function test(code, gas) { lines.push("code " + hex(21000 + gas, 1) + " 11 aa 0 - " + code) }
for (const op of ops) {
  for (let gas = 0; gas < 26; gas++) {
    test("60016001" + op + "5a5f5260205ff3", gas)
    test("6001" + op + "00", gas)
  }
  test("5f".repeat(1024) + "6001" + op + "00", 100000)
}
for (let i = 0; i < +count; i++) {
  const n = 1 + roll(2)
  const v = roll(2) ? roll(1 << (n * 8)) : [0, 1, 31, 32, 128, 255][roll(6)]
  const arg = roll(2) ? edges[roll(edges.length)] : BigInt("0x" + Array.from({ length: 8 }, () => hex(roll(2 ** 32), 8)).join(""))
  const op = ops[roll(ops.length)]
  const tail = op === "52" || op === "53" ? push(v, n) + "51" : ""
  const setup = roll(2) ? "7f" + "ff".repeat(32) + "601f52" : ""
  test(setup + word(arg) + push(v, n) + op + tail + "5f5260205ff3", 100000)
}
writeFileSync(file, lines.join("\n") + "\n")
