// EIP-8141 differential inputs. node oracle/frames.mjs <seed> <count> <out.case>
// Both runners read the exact same payloads. Print every result and its post-state.
import { writeFileSync } from "node:fs"
const [seed, count, path] = process.argv.slice(2)
if (!path || !Number.isSafeInteger(+seed) || !Number.isSafeInteger(+count) || +count < 0) throw Error("seed count out.case")
let state = +seed >>> 0
function roll(n) {
  state = (Math.imul(state, 1664525) + 1013904223) >>> 0
  return Math.floor(state * n / 2 ** 32)
}
const hex = n => n.toString(16)
const byte = n => hex(n).padStart(2, "0")
const lines = []
const approval = "60025f5faa"
const verify = "frame 1 1111 10000 -"
const send = "frame 2 2222 30000 -"
const sponsor = "frame 1 3333 10000 -"
const regular = "frame 0 2222 30000 aabbcc"
const write = "61beef60015500"
const back = "5f5260205ff3"
const put = (frames, code = write, wallet = approval, options = {}) => {
  lines.push("reset", "fork " + (options.fork ?? "14"), "chain 1", "block 1 1 0 0 9999 1c9c380 a 0 0",
    "acct 1111 " + (options.balance ?? "3b9aca00") + " 0 " + wallet, "acct 2222 0 1 " + code,
    "acct 3333 3b9aca00 0 60015f5faa", ...frames,
    (options.action ?? "txn") + " 6 1111 - " + (options.nonce ?? "0") + " " + (options.limit ?? "c3500") + " 14 2 0 - -",
    "state", "root")
}
put([])
put([verify, send])
put([verify, send], write, approval, {fork:"13"})
put([send])
put([regular])
put([sponsor, regular])
put([sponsor, send])
put([verify, sponsor, send], write, "5f5f5faa")
put([verify, send, sponsor])
put([verify, send, verify])
put([verify, send], write, "600160015560025f5faa")
put([verify, send], write, "5f5ffd")
put([verify, send], write, "60035f5faa")
put([verify, send], write, "5f5f5f5f61222261fffffa00")
put([verify, send], approval, "5f5f5f5f61222261fffffa00")
put([verify, send], write, approval, {balance:"0"})
put([verify, send], write, approval, {action:"sim"})
put([verify, send], write, approval, {action:"simfree", balance:"0"})
put([verify, send], write, approval, {nonce:"1"})
put([verify, send], write, approval, {limit:"5208"})
put(["frame 1 1111 4c4b41 -"], write, approval, {limit:"600000"})
put(["frame 1 1111 4c4b40 -"], write, approval, {limit:"600000"})
for (const n of [63, 64]) put([verify, ...Array(n).fill("frame 0 4444 0 -")])
for (const code of ["33", "32", "34", "46", "60035fb5", "60015fb5", "60015fb3", "5f6001b3", "60045f5f6001b45f51", "60205f5f6002b25f51"]) {
  put(["frame 1 1111 10000 010203", regular], code + back)
}
for (const id of [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 255]) {
  for (const opcode of ["b0", "b1"]) put(["noncekey 112233", "access 2222 1 2", verify, send], "60" + byte(id) + opcode + back)
}
for (let i = 0; i < +count; i++) {
  const bytes = Array.from({length: roll(100)}, () => byte(roll(256))).join("") || "-"
  const mode = roll(3)
  const payload = "frame " + mode + " 2222 " + hex(roll(300000)) + " " + bytes
  const size = roll(96), offset = roll(100), dest = roll(64), index = roll(5)
  const copy = "60" + byte(size) + "60" + byte(offset) + "60" + byte(dest) + "60" + byte(index) +
    (roll(2) ? "b4" : "b2") + "60a05ff3"
  const code = [copy, write, "5f5ffd", "fe", "5f5fa000", "335f5260205ff3", "60086000b5" + back,
    "6008b0" + back, "60" + byte(offset) + "60" + byte(index) + "b3" + back][roll(9)]
  const frames = [verify, payload]
  if (roll(3) === 1) frames.push(sponsor)
  if (roll(3) === 1) frames.unshift("noncekey " + hex(roll(2 ** 32)))
  if (roll(3) === 1) frames.unshift("access 2222 " + hex(roll(2 ** 32)))
  put(frames, code, [approval, approval, "5f5f5faa", "60015f5faa"][roll(4)],
    {action:["txn", "sim", "simfree"][roll(3)], limit:hex(roll(900000))})
}
writeFileSync(path, lines.join("\n") + "\n")
