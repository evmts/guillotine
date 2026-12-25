// Directed cases for limits the fuzzer rarely reaches. usage: node directed.mjs <workloads dir> <out dir>
// limits.case        call depth, code and init code limits, collisions, memory
// precompile-*.case  every precompile through a contract, on valid inputs from the
//                    shipped workloads, truncations, single-byte damage and gas limits
import { mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
const [workloads, out] = process.argv.slice(2)
mkdirSync(out, { recursive: true })
const h = (n, w = 0) => n.toString(16).padStart(w, "0")
const p = (n) => { let t = h(n); if (t.length % 2) t = "0" + t; return h(0x5f + t.length / 2) + t }
const world = (fork) => ["reset", `fork ${h(fork)}`, "block 5 5 0 0 cb 1c9c380 7 1 0", "tx e0 1", "acct e0 ffffffff 0 -"]

{
  const lines = []
  const RETURN_TOP = "60005260206000f3"
  for (let fork = 0; fork < 21; fork++) {
    // Recursion to the depth limit: the callee counts itself in a storage slot.
    for (const call of ["600060006000600060003061ffff5a03f1", "60006000600060006000305af1"])
      lines.push(...world(fork), `acct c1 5 1 600054600101600055${call}${RETURN_TOP}`, "run 3b9aca00 e0 c1 0 -", "state")
    // CREATE recursion: init code copies itself.
    lines.push(...world(fork), `acct c1 5 1 38600060003938600060 00f0${RETURN_TOP}`.replace("60 00f0", "6000f0"), "run 5f5e100 e0 c1 0 -", "state")
    // Deposits and init code around the limits.
    for (const n of [24575, 24576, 24577, 49151, 49152, 49153]) {
      const init = p(n) + "6000f3"
      lines.push(...world(fork), `acct c1 5 1 ${h(0x5f + init.length / 2)}${init}600052${p(init.length / 2)}${p(32 - init.length / 2)}6000f03b${RETURN_TOP}`, "run 3b9aca00 e0 c1 0 -")
      lines.push(...world(fork), `acct c1 5 1 ${p(n)}60006000f0${RETURN_TOP}`, "run 3b9aca00 e0 c1 0 -", "state")
      lines.push(...world(fork), `acct c1 5 1 6007${p(n)}60006000f5${RETURN_TOP}`, "run 3b9aca00 e0 c1 0 -", "state")
    }
    // The same CREATE2 twice collides; nonce near its limit; EIP-3541 prefix.
    lines.push(...world(fork), `acct c1 5 1 6007600060006000f5600760006000600 0f5${RETURN_TOP}`.replace("600 0f5", "6000f5"), "run f4240 e0 c1 0 -", "state")
    lines.push(...world(fork), `acct c1 5 fffffffffffffffe 600060006000f0600060006000f0${RETURN_TOP}`, "run f4240 e0 c1 0 -", "state")
    for (const b of ["ee", "ef", "f0"])
      lines.push(...world(fork), `acct c1 5 1 69${"60" + b + "60005360016000f3"}600052600a60166000f0${RETURN_TOP}`, "run f4240 e0 c1 0 -", "state")
    // Memory expansion and out-of-range offsets.
    for (const at of [0, 31, 1023, 65535, 1048575, 16777215, 33554431, 4294967295, 4294967296, 2 ** 40, 2 ** 53])
      for (const gas of [0x186a0, 0x5f5e100]) lines.push(...world(fork), `acct c1 5 1 6001${p(BigInt(at))}5259${RETURN_TOP}`, `run ${h(gas)} e0 c1 0 -`)
    // SSTORE sentry and stipend: a value call to a contract that stores or logs.
    for (const body of ["600160005500", "60006000a000", "5a60005260206000f3", "6000545000"])
      for (const gas of [0, 1, 100, 2301]) lines.push(...world(fork), `acct c2 0 1 ${body}`, "slot c2 0 1",
        `acct c1 5 1 60206000600060006001 60c2${p(gas)}f1${RETURN_TOP}`.replace("6001 ", "6001"), "run 30d40 e0 c1 0 -", "state")
    // SSTORE at each small amount of gas around the 2300 sentry.
    for (let g = 2280; g < 2330; g += 3) lines.push(...world(fork), "acct c1 5 1 6001600055", "slot c1 0 1", `run ${h(21000 + 6 + g)} e0 c1 0 -`)
    // Coinbase warmth.
    lines.push(...world(fork), `acct c1 5 1 5a60cb31505a900360005260206000f3`, "run f4240 e0 c1 0 -")
    // JUMP into push data, onto a JUMPDEST after PUSH32, and off the end.
    for (const code of ["6003565b", "6004565b5b00", `602456${"7f" + "5b".repeat(32)}5b00`, `600556${"7f" + "5b".repeat(32)}5b00`, "600456605b00", "61ffff56"])
      lines.push(...world(fork), `acct c1 5 1 ${code}`, "run f4240 e0 c1 0 -")
    // Jumps at each amount of gas they may run short of, the JUMPDEST last; and past the
    // end, where other contracts have JUMPDESTs.
    for (const code of ["6003565b", "610004565b", "60016005575b", "6001610006575b", "600056", "6001600057", "5f600057", "600a56", "61002056", "6001601057"]) {
      lines.push(...world(fork), `acct c2 5 1 ${"5b".repeat(64)}`, `acct c1 5 1 ${code}`, `acct c3 5 1 ${"5b".repeat(64)}`)
      for (let g = 0; g < 20; g++) lines.push(`run ${h(21000 + g)} e0 c1 0 -`)
    }
  }
  writeFileSync(join(out, "limits.case"), lines.join("\n") + "\n")
}

const seen = {}
for (const file of readdirSync(workloads)) {
  if (!file.startsWith("precompile_")) continue
  const w = JSON.parse(readFileSync(join(workloads, file), "utf8"))
  ;(seen[parseInt(w.tx.to, 16)] ??= []).push(w.tx.input.replace(/^0x/, ""))
}
// The contract copies its call data to memory, calls precompile n with it and
// returns three words, gas before, success and gas after, then the return data.
const contract = (n, gas, call) => {
  const value = call === "fa" ? "" : "6000"
  const target = p(n) + (gas === 0 ? "5a" : p(gas)) + call
  const body = "366000600037" + "5a" + "6000" + "6000" + "36" + "6000" + value + target + "5a"
  // Stack: gas before, success, gas after. Without RETURNDATASIZE return the words only.
  const words = "600052" + "602052" + "604052"
  return body + words + (call === "fa" ? "3d600060603e" + "3d6060016000f3" : "60606000f3")
}
let state = 7
const rnd = (n) => { state = (Math.imul(state, 1103515245) + 12345) >>> 0; return (state >>> 8) % n }
const zero = (n) => "00".repeat(n)
const word = (n) => h(BigInt(n), 64)
const G1 = word(1) + word(2)
// The EIP-152 vectors.
const F_H = "48c9bdf267e6096a3ba7ca8485ae67bb2bf894fe72f36e3cf1361d5f3af54fa5d182e6ad7f520e511f6c3e2b8c68059b6bbd41fbabd9831f79217e1319cde05b"
const F_M = "616263" + zero(125)
const blake = (rounds, last) => h(rounds, 8) + F_H + F_M + "0300000000000000" + zero(8) + last
const modexp = (b, e, m) => word(b.length / 2) + word(e.length / 2) + word(m.length / 2) + b + e + m
const EXTRA = {
  2: ["", "61", zero(1000)], 3: ["", "61", zero(55), zero(64)], 4: ["", "0102", zero(33)],
  5: [modexp("03", "ffff", "0100"), modexp("", "", ""), modexp("", "05", ""), modexp("02", "", "05"), modexp("02", "", "01"), modexp("07", "01", "03"),
    modexp("ff".repeat(33), "01" + zero(40), "fd".repeat(33)), modexp("02", "03", "00"), word(1025) + word(1) + word(1) + zero(1027),
    word(1) + word(2n ** 64n) + word(1), word(0) + word(2n ** 200n) + word(0), modexp("ab".repeat(70), "03", "cd".repeat(70)), modexp("ab".repeat(1100), "03", "cd".repeat(1100)),
    modexp("05", "00".repeat(33) + "11", "0d")],
  6: ["", G1 + G1, G1, G1 + zero(64), word(1) + word(3) + G1, zero(128) + "ff"],
  7: ["", G1 + word(2), G1 + word(0), G1 + "ff".repeat(32), G1, word(1) + word(1) + word(1),
    G1 + "30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001"],
  8: ["", zero(192), G1 + zero(128), zero(191)],
  9: [blake(12, "01"), blake(12, "00"), blake(0, "01"), blake(1, "02"), blake(12, "01").slice(2), "", blake(1000, "01")],
  0x100: ["", zero(160)],
  0x0b: [zero(256)], 0x0c: [zero(160), ""], 0x0d: [zero(512)], 0x0e: [zero(288)], 0x0f: [zero(384), ""],
  0x10: [zero(64), zero(16) + "1a0111ea397fe69a4b1ba7b6434bacd764774b84f38512bf6730d2a0f6b0f6241eabfffeb153ffffb9feffffffffaaab", "01" + zero(63), zero(63) + "05"],
  0x11: [zero(128), zero(63) + "05" + zero(63) + "07"],
}
for (const [n, inputs] of Object.entries(EXTRA)) (seen[n] ??= []).push(...inputs)
// EIP-4844: a hash with another version byte is refused, whatever the rest says.
seen[0x0a]?.push(...seen[0x0a].slice(0, 3).map((input) => "02" + input.slice(2)))
for (const [n, inputs] of Object.entries(seen)) {
  const lines = []
  const all = new Set()
  for (const input of inputs) {
    all.add(input)
    const len = input.length / 2
    if (len === 0) continue
    all.add(input.slice(0, 2 * (len - 1)))
    all.add(input + "00")
    for (let i = 0; i < 6; i++) {
      const at = rnd(len) * 2
      all.add(input.slice(0, at) + h((parseInt(input.slice(at, at + 2), 16) + 1 + rnd(255)) & 255, 2) + input.slice(at + 2))
    }
    if (len <= 512) all.add(input + input)
  }
  for (const input of all) {
    for (const fork of [4, 5, 8, 10, 16, 17, 18]) {
      if (fork < 17 && Number(n) >= 0x0b && input !== inputs[0]) continue
      for (const gas of input === inputs[0] ? [0, 0xffff, 100, 2999, 3000, 3449, 3450, 6900, 45000, 50000, 375000, 60, 72, 15, 18] : [0])
        lines.push("reset", `fork ${h(fork)}`, `acct c1 9 1 ${contract(Number(n), gas, fork < 5 ? "f1" : "fa")}`,
          `run 1c9c380 e0 c1 0 ${input === "" ? "-" : input}`)
    }
  }
  writeFileSync(join(out, `precompile-${h(Number(n), 3)}.case`), lines.join("\n") + "\n")
}
