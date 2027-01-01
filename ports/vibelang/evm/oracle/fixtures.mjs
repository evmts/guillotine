// What the runners of the official fixtures share: reading them, writing them as case
// lines, and running many worlds on an engine.
import { spawn } from "node:child_process"
import { mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, relative } from "node:path"
import { keccak_256 } from "@noble/hashes/sha3.js"

export const FORKS = { Frontier: 0, Homestead: 1, EIP150: 3, EIP158: 4, Byzantium: 5, Constantinople: 6, ConstantinopleFix: 7, Istanbul: 8, Berlin: 10, London: 11, Paris: 14, Shanghai: 15,
  Cancun: 16, Prague: 17, Osaka: 18 }
const LATER = { ParisToShanghaiAtTime15k: ["Paris", "Shanghai"], ShanghaiToCancunAtTime15k: ["Shanghai", "Cancun"], CancunToPragueAtTime15k: ["Cancun", "Prague"],
  PragueToOsakaAtTime15k: ["Prague", "Osaka"] }
// The fork that a network of the fixtures has at a time.
export function forkAt(network, time) {
  const change = LATER[network]
  return change === undefined ? network : change[Number(BigInt(time) >= 15000n)]
}
const LIMIT = 1n << 256n
export const h = (x) => BigInt(x === undefined || x === "" || x === "0x" ? 0 : x).toString(16)
export const bytes = (x) => (x === undefined || x === "" || x === "0x" ? "-" : x.slice(2).toLowerCase())
export const decodeHash = (x) => x.slice(2).toLowerCase().padStart(64, "0")
export const keccak = (b) => Buffer.from(keccak_256(b)).toString("hex")

const FRACTION = { Cancun: 3338477n, Prague: 5007716n, Osaka: 5007716n }
// EIP-4844's blob base fee, or the largest word when it is higher.
export function blockFee(excess, forkName, config) {
  const fraction = BigInt(config?.blobSchedule?.[forkName]?.baseFeeUpdateFraction ?? FRACTION[forkName])
  let i = 1n, out = 0n, term = fraction
  while (term > 0n) {
    out += term
    if (out / fraction >= LIMIT) return LIMIT - 1n
    term = (term * excess) / (fraction * i++)
  }
  return out / fraction
}

export function preState(pre) {
  const lines = []
  for (const [address, a] of Object.entries(pre)) {
    lines.push(`acct ${h(address)} ${h(a.balance)} ${h(a.nonce)} ${bytes(a.code)}`)
    for (const [k, v] of Object.entries(a.storage)) lines.push(`slot ${h(address)} ${h(k)} ${h(v)}`)
  }
  return lines
}

// The lines of a transaction, or undefined with the reason given to `skip`.
export function txLines(tx, type, skip) {
  const value = BigInt(tx.value || 0), cap = BigInt(tx.maxFeePerGas ?? tx.gasPrice), gas = BigInt(tx.gasLimit)
  if (value >= LIMIT || cap >= LIMIT || BigInt(tx.nonce) >> 64n || gas >> 64n) return skip("a transaction field is wider than its type")
  // The port keeps gas exact in a double, and refuses limits past 2^52.
  if (gas > 1n << 52n) return skip("GAP: the port refuses gas limits above 2^52")
  const lines = []
  for (const e of tx.accessList ?? []) lines.push(`access ${h(e.address)}` + e.storageKeys.map((k) => " " + h(k)).join(""))
  for (const a of tx.authorizationList ?? []) {
    if (BigInt(a.nonce) >> 64n || BigInt(a.chainId) >> 64n || BigInt(a.r) >= LIMIT || BigInt(a.s) >= LIMIT) return skip("an authorization field is wider than its type")
    lines.push(`auth ${h(a.chainId)} ${h(a.address)} ${h(a.nonce)} ${h(a.yParity ?? a.v)} ${h(a.r)} ${h(a.s)}`)
  }
  lines.push("blob" + (tx.blobs ?? []).map((b) => " " + decodeHash(b)).join(""))
  lines.push(`txn ${h(type)} ${h(tx.sender)} ${bytes(tx.to ?? "") === "-" ? "-" : h(tx.to)} ${h(tx.nonce)} ${h(gas)} ${h(cap)} ` +
    `${tx.maxFeePerGas === undefined ? "-" : h(tx.maxPriorityFeePerGas)} ${h(value)} ${tx.maxFeePerBlobGas === undefined ? "-" : h(tx.maxFeePerBlobGas)} ${bytes(tx.input)}`)
  return lines
}

// Every fixture file below `dir` whose path has `filter` in it, with its tests.
export function* files(dir, filter) {
  function* walk(at) {
    for (const name of readdirSync(at).sort()) {
      const path = join(at, name)
      if (statSync(path).isDirectory()) yield* walk(path)
      else if (name.endsWith(".json") && path.includes(filter)) yield { name: relative(dir, path), tests: Object.entries(JSON.parse(readFileSync(path, "utf8"))) }
    }
  }
  for (const file of walk(dir)) {
    fixtures++
    yield file
  }
}
let fixtures = 0

// Runs worlds on `engine`, many to a process, and collects what `check` says of each
// world's output: "", "skip" (which it counted itself) or how it is wrong.
export function inWorlds(engine, parallel) {
  const scratch = mkdtempSync(join(tmpdir(), "fixtures-"))
  const skipped = new Map(), failed = [], busy = new Set()
  let worlds = [], size = 0, shard = 0, passed = 0

  // A line of its own ends each world's output.
  const END = "excess abcdef1 0 0"
  const MARK = /^excess ab0def1 .*\n/m
  async function flush() {
    if (worlds.length === 0) return
    while (busy.size >= parallel) await Promise.race(busy)
    const batch = worlds, file = join(scratch, `${shard++}.case`)
    worlds = []
    size = 0
    writeFileSync(file, batch.map((w) => w.text).join("\n") + "\n")
    const job = new Promise((resolve) => {
      const child = spawn(engine, ["run", file], { stdio: ["ignore", "pipe", "pipe"] })
      const out = [], err = []
      child.stdout.on("data", (c) => out.push(c))
      child.stderr.on("data", (c) => err.push(c))
      child.on("close", (code) => {
        const parts = Buffer.concat(out).toString().split(MARK)
        for (const [i, w] of batch.entries()) {
          const why = i < parts.length - 1 ? w.check(parts[i]) : `no outcome (exit ${code}: ${Buffer.concat(err).toString().slice(0, 200).trim()})`
          if (why === "") passed++
          else if (why === "skip") continue
          else failed.push(`${w.name}: ${why}`)
        }
        rmSync(file)
        busy.delete(job)
        resolve()
      })
    })
    busy.add(job)
  }

  return {
    skip(why) { skipped.set(why, (skipped.get(why) ?? 0) + 1) },
    async add(name, lines, check) {
      const text = lines.join("\n") + "\nreset\n" + END
      worlds.push({ name, check, text })
      size += text.length
      if (size > 4000000) await flush()
    },
    // Prints the report and returns the exit code.
    async finish(what) {
      await flush()
      await Promise.all(busy)
      rmSync(scratch, { recursive: true })
      for (const f of failed) console.log("FAILED " + f)
      for (const [why, n] of skipped) console.log(`skipped ${n}: ${why}`)
      console.log(`${fixtures} fixtures, ${passed} passed, ${failed.length} failed; ${what}`)
      return failed.length > 0 ? 1 : 0
    },
  }
}
