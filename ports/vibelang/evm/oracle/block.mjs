// Builds block-execution cases out of the real contracts in bench/compare/workloads.
// usage: node block.mjs <case dir from workload.mjs> <out dir>
// A block is what an execution client runs: the EIP-4788 and EIP-2935 system calls,
// transactions of every type in the rough proportions of mainnet, then withdrawals.
// Contract calls repeat the workloads' own calldata; token transfers get fresh
// recipients. The callee's outcome is not assumed: both engines must agree on it.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"

const [from, to] = process.argv.slice(2)
mkdirSync(to, { recursive: true })
let a = 1
const rnd = (n) => {
  a = (a + 0x6d2b79f5) >>> 0
  let t = Math.imul(a ^ (a >>> 15), a | 1)
  t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
  return Math.floor((((t ^ (t >>> 14)) >>> 0) / 4294967296) * n)
}
const h = (n) => n.toString(16)

// Weight of each contract per 100 or so contract calls, tokens first. The four with
// signatures or one-time orders succeed once per block and then revert.
const MIX = { usdt: 40, weth: 10, usdc_proxy: 5, uniswap_v3_pool: 14, uniswap_v2_pair: 8, univ2_router: 6,
  uniswap_v4_pool_manager: 1, universal_router: 1, aggregation_router_v6: 1, entry_point_v0_7: 1, curve_3pool: 2, curve_tricrypto2: 2,
  balancer_vault: 2, seaport: 2, push0_proxy: 1, succinct_staking: 1, precompile_ecrecover: 1, precompile_sha256: 1 }
const SHARED = "cccccccccccccccccccccccccccccccccccccccc"
const jobs = {}
const accounts = new Map()
const slots = new Map()
let block = ""
for (const [i, name] of Object.keys(MIX).entries()) {
  // Many workloads put their contract at the same address: give each its own.
  const own = h(0xc0de0000 + i).padStart(40, "a")
  const text = readFileSync(join(from, name + ".case"), "utf8").replaceAll(` ${SHARED} `, ` ${own} `)
  for (const line of text.split("\n")) {
    const f = line.split(" ")
    if (f[0] === "acct" && !(accounts.has(f[1]) && f[4] === "-")) accounts.set(f[1], f)
    if (f[0] === "slot") slots.set(f[1] + " " + f[2], line)
    if (f[0] === "block" && name === "usdt") block = f
    if (f[0] === "run") jobs[name] = f
  }
}
const pool = Object.entries(MIX).flatMap(([name, n]) => Array(n).fill(name))
const SENDERS = Array.from({ length: 80 }, (_, i) => h(0x5e4d0000 + i * 7919).padStart(40, "b"))
const BASE = 1000000000n
block[7] = h(BASE)
// The deployed code of the two system contracts, from the EIPs.
const SYSTEM = {
  "f3df6d732807ef1319fb7b8bb8522d0beac02": "3373fffffffffffffffffffffffffffffffffffffffe14604d57602036146024575f5ffd5b5f35801560495762001fff810690815414603c575f5ffd5b62001fff01545f5260205ff35b5f5ffd5b62001fff42064281555f359062001fff015500",
  "f90827f1c53a10cb7a02335b175320002935": "3373fffffffffffffffffffffffffffffffffffffffe14604657602036036042575f35600143038111604257611fff81430311604257611fff9006545f5260205ff35b5f5ffd5b5f35611fff60014303065500",
}

function transactions(count) {
  const lines = []
  for (let i = 0; i < count; i++) {
    const tip = h(BigInt(1 + rnd(2000000000)))
    const legacy = rnd(100) < 25
    const price = h(BASE * 2n + BigInt(rnd(1000000000)))
    const fee = `${price} ${legacy ? "-" : tip}`
    const kind = legacy ? 0 : 2
    if (rnd(100) < 30) {
      const target = rnd(3) === 0 ? h(0x4e30000 + rnd(1 << 24)).padStart(40, "d") : SENDERS[rnd(80)]
      lines.push(`txn ${kind} ${SENDERS[rnd(80)]} ${target} - 5208 ${fee} ${h(1 + rnd(1 << 30))} - -`)
      continue
    }
    const name = pool[rnd(pool.length)]
    const [, gas, caller, target, value, input] = jobs[name]
    let data = input
    if (name === "usdt") data = input.slice(0, 32) + h(rnd(1 << 30)).padStart(40, "7") + h(1 + rnd(5000)).padStart(64, "0")
    let type = kind
    if (!legacy && rnd(100) < 6) {
      lines.push(`access ${target} 0 1`)
      if (rnd(2) === 0) type = 1
    }
    lines.push(`txn ${h(type)} ${caller} ${target} - ${gas} ${type === 1 ? `${price} -` : fee} ${value} - ${data}`)
  }
  return lines
}

function world(txs) {
  const out = ["reset", "fork 12", "chain 1", block.join(" ")]
  for (const s of SENDERS) out.push(`acct ${s} de0b6b3a764000000 0 -`)
  for (const [at, code] of Object.entries(SYSTEM)) out.push(`acct ${at} 0 1 ${code}`)
  for (const f of accounts.values()) {
    // Workload callers pay for gas here.
    const funded = f[4] === "-" ? h(BigInt("0x" + f[2]) + (1n << 90n)) : f[2]
    out.push(`acct ${f[1]} ${funded} ${f[3]} ${f[4]}`)
  }
  out.push(...slots.values())
  for (const at of Object.keys(SYSTEM)) out.push(`system ${at} ${h(rnd(1 << 30)).padStart(64, "5")}`)
  out.push(...transactions(txs))
  out.push("withdraw" + Array.from({ length: 16 }, () => ` ${SENDERS[rnd(80)]} ${h(BigInt(17000000 + rnd(1000000)) * 1000000000n)}`).join(""))
  out.push("state", "root")
  return out
}

for (const [name, txs] of [["block_small", 50], ["block_mainnet", 250], ["block_full", 1000]]) writeFileSync(join(to, name + ".case"), world(txs).join("\n") + "\n")
