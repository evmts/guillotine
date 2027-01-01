// Seeded generator of engine cases. usage: node fuzz.mjs <seed> <worlds> <out file> [chain]
// With `chain` a world holds whole transactions, system calls and withdrawals.
// Every world has its own fork, block, accounts, three or fewer transactions and a
// state dump. Programs are built from stack-aware snippets, so that most of them
// run deep, plus raw bytes, so that every fault is reached.
import { writeFileSync } from "node:fs"
import { secp256k1 } from "@noble/curves/secp256k1.js"
import { keccak_256 } from "@noble/hashes/sha3.js"

const [seedText, worldsText, out, mode] = process.argv.slice(2)
let a = Number(seedText) >>> 0
// mulberry32
function rnd() {
  a = (a + 0x6d2b79f5) >>> 0
  let t = a
  t = Math.imul(t ^ (t >>> 15), t | 1)
  t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296
}
const int = (n) => Math.floor(rnd() * n)
const pick = (list) => list[int(list.length)]
const chance = (p) => rnd() < p
const h = (n, w = 0) => n.toString(16).padStart(w, "0")
const M = (1n << 256n) - 1n

// `wild` worlds may use any byte, offset and stack height. The others only use what
// their fork defines and what the stack holds, so they mostly run to the end.
let wild = true
let fork = 0
let whole = false // whether whole transactions are sent

const INTRODUCED = { 0xf4: 1, 0x3d: 5, 0x3e: 5, 0xfa: 5, 0xfd: 5, 0x1b: 6, 0x1c: 6, 0x1d: 6, 0x3f: 6, 0xf5: 6, 0x46: 8, 0x47: 8, 0x48: 11,
  0x5f: 15, 0x49: 16, 0x4a: 16, 0x5c: 16, 0x5d: 16, 0x5e: 16, 0x1e: 18, 0x4b: 19 }
const POPS = { 0: 0, 0x08: 3, 0x09: 3, 0x15: 1, 0x19: 1, 0x1e: 1, 0x20: 2, 0x31: 1, 0x35: 1, 0x37: 3, 0x39: 3, 0x3b: 1, 0x3c: 4, 0x3e: 3,
  0x3f: 1, 0x40: 1, 0x49: 1, 0x50: 1, 0x51: 1, 0x52: 2, 0x53: 2, 0x54: 1, 0x55: 2, 0x56: 1, 0x57: 2, 0x5b: 0, 0x5c: 1, 0x5d: 2, 0x5e: 3,
  0xf0: 3, 0xf1: 7, 0xf2: 7, 0xf3: 2, 0xf4: 6, 0xf5: 4, 0xfa: 6, 0xfd: 2, 0xff: 1 }
const SILENT = new Set([0, 0x37, 0x39, 0x3c, 0x3e, 0x50, 0x52, 0x53, 0x55, 0x56, 0x57, 0x5b, 0x5d, 0x5e, 0xf3, 0xfd, 0xff])

// Rewrites a snippet for the fork. Returns undefined when the fork lacks an opcode
// or the stack does not hold what it pops, else [code, new height].
function fit(code, height) {
  if (wild) return [code, height]
  let out = ""
  for (let i = 0; i < code.length;) {
    let op = parseInt(code.slice(i, i + 2), 16)
    if (op >= 0x60 && op < 0x80) {
      const n = 2 + 2 * (op - 0x5f)
      out += code.slice(i, i + n)
      i += n
      height++
      continue
    }
    if (op === 0x5f && fork < 15) { out += "6000"; i += 2; height++; continue }
    if ((INTRODUCED[op] ?? 0) > fork) return undefined
    const known = op < 0x0c || (op >= 0x10 && op < 0x1f) || op === 0x20 || (op >= 0x30 && op < 0x4c) || (op >= 0x50 && op < 0xa5) ||
      (op >= 0xf0 && op < 0xf6) || op === 0xfa || op === 0xfd || op === 0xff
    if (!known) return undefined
    if (op >= 0x80 && op < 0x90) { if (height < op - 0x7f) return undefined; height++ }
    else if (op >= 0x90 && op < 0xa0) { if (height < op - 0x8e) return undefined }
    else if (op >= 0xa0 && op < 0xa5) { if (height < op - 0x9e) return undefined; height -= op - 0x9e }
    else {
      const pops = POPS[op] ?? (op < 0x1e ? 2 : 0)
      if (height < pops) return undefined
      height += (SILENT.has(op) ? 0 : 1) - pops
    }
    out += code.slice(i, i + 2)
    i += 2
  }
  return [out, height]
}

function word() {
  const k = int(10)
  if (k < 3) return BigInt(int(5))
  if (k === 3) return M - BigInt(int(4))
  if (k === 4) return (1n << BigInt(int(256))) - BigInt(int(2))
  if (k === 5) return (1n << 255n) + BigInt(int(3)) - 1n
  if (k === 6) return BigInt(int(300))
  let v = 0n
  for (let i = 0; i < 8; i++) v = (v << 32n) | (chance(0.3) ? (chance(0.5) ? 0n : 0xffffffffn) : BigInt(int(4294967296)))
  return v >> BigInt(int(256))
}

function push(v) {
  let t = v.toString(16)
  if (t.length % 2) t = "0" + t
  if (v === 0n && chance(0.3)) return "5f"
  if (chance(0.1)) t = t.padStart(Math.min(64, t.length + 2 * int(6)), "0")
  return h(0x5f + t.length / 2) + t
}
const p = (n) => push(BigInt(n))
const CONTRACTS = [0xc1n, 0xc2n, 0xc3n]
const EOA = 0xe0an
function address() {
  const k = int(10)
  if (k < 5) return pick(CONTRACTS)
  if (k === 5) return EOA
  if (k === 6) return BigInt(1 + int(0x12))
  if (k === 7) return pick([0n, 0x100n, 0xdeadn, 0xc0bn])
  if (k === 8) return word()
  return pick(CONTRACTS) | (1n << 200n)
}
const offset = () => (wild && chance(0.03) ? word() : BigInt(int(chance(0.1) ? 5000 : 200)))
const size = () => (wild && chance(0.03) ? word() : BigInt(chance(0.15) ? 0 : int(chance(0.05) ? 3000 : 100)))

const BINARY = [1, 2, 3, 4, 5, 6, 7, 0x0a, 0x0b, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17, 0x18, 0x1a, 0x1b, 0x1c, 0x1d]
const UNARY = [0x15, 0x19, 0x1e, 0x31, 0x35, 0x3b, 0x3f, 0x40, 0x49]
const NULLARY = [0x30, 0x32, 0x33, 0x34, 0x36, 0x38, 0x3a, 0x3d, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x4a, 0x4b, 0x58, 0x59, 0x5a]

function initCode(depth) {
  const k = int(6)
  if (k === 0) return "" // empty deployment
  if (k === 1) return "60ef60005360016000f3" // EIP-3541
  if (k === 2) return program(depth + 1)
  if (k === 3) return p(int(200)) + "5f52" + p(1 + int(60)) + p(int(20)) + "fd"
  if (k === 4) return "38" + "5f5f39" + p(int(chance(0.1) ? 30000 : 90)) + "5ff3"
  const body = pick(["60015f5500", "33ff", "5f355f5260205ff3", "5f5f5f5f5f335af100", "00", "3d5ffd"])
  return h(0x5f + body.length / 2) + body + "5f52" + p(body.length / 2) + p(32 - body.length / 2) + "f3"
}

function putMemory(hex, at) {
  let s = ""
  for (let i = 0; i < hex.length; i += 64) s += "7f" + hex.slice(i, i + 64).padEnd(64, "0") + p(at + i / 2) + "52"
  return s
}

function snippet(depth) {
  const k = int(34)
  if (k < 5) return push(word()) + push(word()) + h(pick(BINARY), 2)
  if (k === 5) return push(word()) + push(word()) + push(word()) + pick(["08", "09"])
  if (k < 8) {
    const op = pick(UNARY)
    return push([0x31, 0x3b, 0x3f].includes(op) ? address() : chance(0.6) ? BigInt(int(260)) : word()) + h(op, 2)
  }
  if (k < 10) return h(pick(NULLARY), 2)
  if (k === 10) return push(word()) + push(offset()) + pick(["52", "53"])
  if (k === 11) return push(offset()) + "51"
  if (k < 15) return p(int(3)) + p(int(4)) + "55"
  if (k === 15) return p(int(4)) + "54"
  if (k === 16) return chance(0.5) ? p(int(3)) + p(int(3)) + "5d" : p(int(3)) + "5c"
  if (k === 17) return push(size()) + push(offset()) + "20"
  if (k === 18) return push(size()) + push(offset()) + push(offset()) + pick(["37", "39", "3e", "5e"])
  if (k === 19) return push(size()) + push(offset()) + push(offset()) + push(address()) + "3c"
  if (k === 20) { const n = int(5); let s = ""; for (let i = 0; i < n; i++) s += push(word()); return s + push(size()) + push(offset()) + h(0xa0 + n) }
  if (k === 21) return h(0x80 + int(chance(0.1) ? 16 : 4))
  if (k === 22) return h(0x90 + int(chance(0.1) ? 16 : 4))
  if (k === 23) return "50"
  if (k < 29) {
    // Amsterdam transactions leave STATICCALL to chain.mjs: Evm keeps the state gas of
    // an SSTORE or CALL that a static frame refuses, although it means to give it back.
    const op = pick(whole && fork >= 19 ? [0xf1, 0xf1, 0xf2, 0xf4] : [0xf1, 0xf1, 0xf2, 0xf4, 0xfa])
    let s = push(size()) + push(offset()) + push(size()) + push(offset())
    if (op === 0xf1 || op === 0xf2) s += chance(0.6) ? p(0) : chance(0.8) ? p(int(4)) : push(word())
    s += push(address()) + (chance(0.5) ? "5a" : chance(0.8) ? p(int(60000)) : push(word())) + h(op)
    return s + (chance(0.3) ? "3d5f5f3e" : "")
  }
  if (k === 29 && depth < 3) {
    const code = (fit(initCode(depth), 0) ?? [""])[0]
    const at = int(40)
    const two = chance(0.5)
    return putMemory(code, at) + (two ? p(int(2)) : "") + (chance(0.97) ? p(code.length / 2) : push(size())) + p(at) +
      (chance(0.7) ? p(0) : p(int(4))) + (two ? "f5" : "f0") + (chance(0.3) ? "8031503b" : "")
  }
  if (k === 30) return h(int(256), 2)
  if (k === 31) return p(int(2)) + "JUMPI" // resolved by program()
  if (k === 32 && chance(0.3)) return push(size()) + push(offset()) + pick(["f3", "fd"])
  if (k === 33 && chance(0.2)) return push(address()) + "ff"
  if (k === 33 && chance(0.1)) return push(word()) + pick(["56", "57"])
  return "5a50"
}

function piece(depth, height) {
  for (;;) {
    const s = snippet(depth)
    const jumps = s.endsWith("JUMPI")
    if (!wild && s.length === 2 && chance(0.7)) continue
    const f = fit(jumps ? s.slice(0, -5) : s, height)
    if (f !== undefined) return [f[0], jumps ? f[1] - 1 : f[1], jumps]
  }
}

function program(depth = 0) {
  let code = ""
  let height = 0
  const n = 3 + int(depth === 0 ? 22 : 8)
  for (let i = 0; i < n; i++) {
    const [s, next, jumps] = piece(depth, height)
    code += s
    height = next
    if (!jumps) continue
    // The skipped part must leave the height alone for both paths to agree.
    let skipped = ""
    for (;;) {
      const [body, after, inner] = piece(depth, height)
      if (inner || (!wild && after !== height && !/(f3|fd|ff)$/.test(body))) continue
      skipped = body
      break
    }
    const target = code.length / 2 + 4 + skipped.length / 2
    code += "61" + h(target, 4) + "57" + skipped + "5b"
  }
  if (height > 0 || wild) code += (fit("5f52" + "60205ff3", 1) ?? [""])[0]
  return code
}

const lines = []

function head() {
  lines.push("reset", `fork ${h(fork)}`, `chain ${h(1 + int(3))}`)
}

// ---- whole transactions ----

const CHAIN_FORKS = [0, 1, 3, 4, 5, 8, 10, 11, 15, 16, 17, 17, 18, 18, 19, 19, 20]
// Accounts with published test keys: they sign authorizations and send.
const KEYS = [1, 2, 3].map((k) => new Uint8Array(32).fill(0, 0, 31).fill(k, 31))
const hexOf = (b) => Buffer.from(b).toString("hex")
const SIGNERS = KEYS.map((k) => BigInt("0x" + hexOf(keccak_256(secp256k1.getPublicKey(k, false).slice(1)).slice(12))))
const COINBASE = 0xcbn
const DELEGATE = "ef0100"

function rlpInteger(v) {
  if (v === 0n) return "80"
  let t = v.toString(16)
  if (t.length % 2) t = "0" + t
  return t.length === 2 && v < 128n ? t : h(0x80 + t.length / 2) + t
}

function authorization(chain) {
  const signer = int(3)
  const id = pick([0n, BigInt(chain), BigInt(chain), BigInt(chain), 9n])
  const target = pick([...CONTRACTS, 0n, SIGNERS[int(3)], 4n])
  const nonce = chance(0.05) ? 0xffffffffffffffffn : BigInt(int(4))
  const body = rlpInteger(id) + "94" + h(target, 40) + rlpInteger(nonce)
  const hash = keccak_256(Buffer.from("05" + h(0xc0 + body.length / 2) + body, "hex"))
  const sig = secp256k1.sign(hash, KEYS[signer], { prehash: false, format: "recovered" })
  let parity = sig[0]
  let r = BigInt("0x" + hexOf(sig.slice(1, 33)))
  let t = BigInt("0x" + hexOf(sig.slice(33)))
  const order = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n
  const damage = int(20)
  if (damage === 0) { t = order - t; parity ^= 1 } // the high half, which EIP-7702 refuses
  if (damage === 1) parity += 27
  if (damage === 2) r = order
  if (damage === 3) t = 0n
  if (damage === 4) r ^= 1n
  return `auth ${h(id)} ${h(target)} ${h(nonce)} ${h(parity)} ${h(r)} ${h(t)}`
}

function transaction(chain, base) {
  const latest = fork < 10 ? 0 : fork < 11 ? 1 : fork < 16 ? 2 : fork < 17 ? 3 : 4
  let type = chance(0.95) ? int(latest + 1) : int(6)
  const from = chance(0.03) ? pick(CONTRACTS) : pick(SIGNERS)
  const make = chance(0.15)
  const to = make && type < 3 ? "-" : h(chance(0.1) ? pick([...SIGNERS, 0xdeadn, 0x100n, BigInt(1 + int(17)), COINBASE]) : pick(CONTRACTS))
  let input = to === "-" ? initCode(0) : Array.from({ length: int(80) }, () => h(chance(0.5) ? 0 : int(256), 2)).join("")
  if (chance(0.03)) input = "ff".repeat(int(3000))
  if (type > 0 && chance(0.5)) {
    const n = 1 + int(2)
    for (let i = 0; i < n; i++) lines.push(`access ${h(pick([...CONTRACTS, 0xdeadn]))}` + Array.from({ length: int(4) }, () => " " + h(int(4))).join(""))
  }
  if (type === 4 || chance(0.01)) for (let i = int(chance(0.1) ? 1 : 4); i >= 0; i--) lines.push(authorization(chain))
  const blobs = type === 3 ? 1 + int(chance(0.1) ? 10 : 6) : chance(0.02) ? 1 : 0
  lines.push("blob" + Array.from({ length: blobs }, () => " " + (chance(0.98) ? "01" : "02") + h(word() >> 8n, 62)).join(""))
  const capped = chance(0.98) ? type >= 2 : chance(0.5)
  const price = chance(0.04) ? BigInt(int(base + 1)) : chance(0.03) ? word() : BigInt(base + int(50))
  const tip = capped ? h(chance(0.03) ? word() : BigInt(int(20))) : "-"
  const cap = type === 3 ? (chance(0.9) ? h(5 + int(9)) : "-") : chance(0.01) ? "7" : "-"
  // Amsterdam keeps what is above the cap apart, for new state.
  const gas = fork >= 19 && chance(0.4) ? 16777200 + int(chance(0.5) ? 40 : 1200000) : chance(0.8) ? 200000 + int(3000000) : chance(0.1) ? 16777210 + int(20) : 20990 + int(60000)
  const nonce = chance(0.02) ? h(int(4)) : "-"
  const value = chance(0.6) ? 0n : chance(0.05) ? word() : BigInt(int(1000))
  const verb = chance(0.85) ? "txn" : chance(0.5) ? "sim" : "simfree"
  lines.push(`${verb} ${h(type)} ${verb === "simfree" && chance(0.3) ? "beef" : h(from)} ${to} ${nonce} ${h(gas)} ${h(price)} ${tip} ${h(value)} ${cap} ${input || "-"}`)
}

function chainWorld() {
  whole = true
  fork = pick(CHAIN_FORKS)
  wild = chance(0.15)
  head()
  const chain = parseInt(lines.at(-1).slice(6), 16)
  const base = fork >= 11 ? int(100) : 0
  lines.push(`block ${h(300 + int(400))} ${h(int(1e9))} ${h(word())} ${h(word())} ${h(COINBASE)} ${h(30000000 + int(9))} ${h(base)} ${h(fork >= 16 ? 1 + int(8) : 0)} 0`)
  for (const s of SIGNERS) {
    const code = fork >= 17 && chance(0.2) ? DELEGATE + h(pick([...CONTRACTS, 4n, 0xdeadn]), 40) : "-"
    lines.push(`acct ${h(s)} ${h(chance(0.03) ? BigInt(int(1e9)) : 10n ** 20n)} ${h(int(3))} ${code}`)
  }
  for (const c of CONTRACTS) {
    lines.push(`acct ${h(c)} ${h(int(1000))} ${h(1 + int(3))} ${program()}`)
    for (let k = 0; k < 4; k++) if (chance(0.4)) lines.push(`slot ${h(c)} ${h(k)} ${h(int(3))}`)
  }
  for (let t = 1 + int(5); t > 0; t--) {
    if (chance(0.08)) lines.push(`system ${h(pick([...CONTRACTS, 0xdeadn]))} ${chance(0.5) ? "-" : h(word(), 64)}`)
    else transaction(chain, base)
  }
  if (chance(0.3)) {
    const batch = Array.from({ length: 1 + int(4) }, () => `${h(pick([...SIGNERS, 0xfeedn, ...CONTRACTS]))} ${h(chance(0.05) ? M : chance(0.2) ? 0 : int(1e9))}`)
    lines.push("withdraw " + batch.join(" "))
  }
  lines.push("state", "root")
}

function messageWorld() {
  fork = int(21)
  wild = chance(0.3)
  head()
  lines.push(`block ${h(int(400))} ${h(int(1e9))} ${h(word())} ${h(word())} ${h(pick([0n, 0xc1n, 0xcbn]))} ${h(30000000 + int(9))} ${h(word())} ${h(word())} ${h(int(1e9))}`)
  lines.push(`tx ${h(pick([EOA, 0xc2n]))} ${h(word())}`)
  if (chance(0.5)) lines.push("bhash" + Array.from({ length: int(5) }, () => " " + h(word())).join(""))
  if (chance(0.5)) lines.push("blob" + Array.from({ length: int(4) }, () => " " + h(word())).join(""))
  if (fork >= 19 && chance(0.5)) lines.push(`reservoir ${h(int(1000000))}`)
  lines.push(`acct ${h(EOA)} ${h(chance(0.1) ? M : BigInt(int(1e9)))} ${h(int(3))} -`)
  for (const c of CONTRACTS) {
    lines.push(`acct ${h(c)} ${h(int(10))} ${h(chance(0.03) ? 0xffffffffffffffffn : int(3))} ${program()}`)
    for (let k = 0; k < 4; k++) if (chance(0.4)) lines.push(`slot ${h(c)} ${h(k)} ${h(int(3))}`)
  }
  const txs = 1 + int(3)
  for (let t = 0; t < txs; t++) {
    const gas = chance(wild ? 0.5 : 0.85) ? 1000000 + int(2000000) : 20990 + int(chance(0.5) ? 3000 : 150000)
    const input = Array.from({ length: int(80) }, () => h(int(256), 2)).join("") || "-"
    lines.push(`run ${h(gas)} ${h(EOA)} ${h(pick(CONTRACTS))} ${h(chance(0.7) ? 0 : int(5))} ${input}`)
  }
  lines.push("state")
}

for (let w = 0; w < Number(worldsText); w++) {
  if (mode === "chain") chainWorld()
  else messageWorld()
}
writeFileSync(out, lines.join("\n") + "\n")
