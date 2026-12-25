// Converts bench/compare/workloads/*.json into engine case files.
// usage: node workload.mjs <workloads dir> <out dir> [txn]
// With `txn` the call is a whole transaction, which the Zig side runs on `Evm`, its fast
// engine, instead of `MinimalEvm`. Osaka caps a transaction's gas (EIP-7825), so
// workloads that need more run as Prague then.
import { mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs"
import { basename, join } from "node:path"

const FORKS = ["FRONTIER", "HOMESTEAD", "DAO", "TANGERINE_WHISTLE", "SPURIOUS_DRAGON", "BYZANTIUM", "CONSTANTINOPLE", "PETERSBURG",
  "ISTANBUL", "MUIR_GLACIER", "BERLIN", "LONDON", "ARROW_GLACIER", "GRAY_GLACIER", "MERGE", "SHANGHAI", "CANCUN", "PRAGUE", "OSAKA"]
const [from, to, whole] = process.argv.slice(2)
mkdirSync(to, { recursive: true })
const num = (x) => BigInt(x ?? 0).toString(16)
const bytes = (x) => (x === undefined || x === "0x" || x === "" ? "-" : x.replace(/^0x/, "").toLowerCase())
for (const file of readdirSync(from)) {
  if (!file.endsWith(".json") || file === "manifest.json") continue
  const w = JSON.parse(readFileSync(join(from, file), "utf8"))
  let fork = FORKS.indexOf(w.hardfork)
  if (fork < 0) throw new Error(`${file}: unknown fork ${w.hardfork}`)
  const b = w.block, t = w.tx
  if (whole && fork === 18 && BigInt(t.gas_limit) > 1n << 24n) fork = 17
  const out = [`fork ${fork.toString(16)}`, `chain ${num(b.chain_id)}`,
    `block ${num(b.number)} ${num(b.timestamp)} 0 ${num(b.prevrandao)} ${num(b.coinbase)} ${num(b.gas_limit)} ${num(b.basefee)} 1 0`,
    `tx ${num(t.caller)} ${num(t.gas_price)}`]
  for (const a of w.accounts) {
    out.push(`acct ${num(a.address)} ${num(a.balance)} ${num(a.nonce)} ${bytes(a.code)}`)
    const slots = Array.isArray(a.storage) ? a.storage : Object.entries(a.storage)
    for (const s of slots) {
      const [k, v] = Array.isArray(s) ? s : [s.key ?? s.slot, s.value]
      out.push(`slot ${num(a.address)} ${num(k)} ${num(v)}`)
    }
  }
  if (whole) out.push(`txn 0 ${num(t.caller)} ${num(t.to)} - ${num(t.gas_limit)} ${num(t.gas_price)} - ${num(t.value)} - ${bytes(t.input)}`, "state", "root")
  else out.push(`run ${num(t.gas_limit)} ${num(t.caller)} ${num(t.to)} ${num(t.value)} ${bytes(t.input)}`, "state")
  writeFileSync(join(to, basename(file, ".json") + ".case"), out.join("\n") + "\n")
}
