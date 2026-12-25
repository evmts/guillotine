// Raw blocks with one thing changed, and why each must be refused.
// usage: node headers.mjs <blockchain_tests dir> <out file without extension>
// Takes small official fixtures, imports their first blocks as they are, and then one at a
// time with a header field, a signature or the structure changed; every root and hash above
// the change is made to fit again, so that only the changed rule can fail. Writes the case
// and, as <out>.want, the output that Ethereum's rules ask for: no engine takes part.
import { readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { createMPT } from "@ethereumjs/mpt"
import { RLP } from "@ethereumjs/rlp"
import { bytes, forkAt, FORKS, h, keccak, preState } from "./fixtures.mjs"

const [dir, out] = process.argv.slice(2)
// Files, and the network whose first test is taken.
const TAKEN = [
  ["constantinople/eip1014_create2/test_recreate.json", ["Berlin", "Istanbul", "London", "Paris"]],
  ["frontier/opcodes/test_double_kill.json", ["Frontier", "Homestead"]],
  ["frontier/opcodes/test_calldatasize.json", ["Frontier", "Homestead"]],
  ["berlin/eip2930_access_list/test_transaction_intrinsic_gas_cost.json", ["Berlin", "London"]],
  ["shanghai/eip4895_withdrawals/test_use_value_in_contract.json", ["Shanghai", "Cancun", "Prague"]],
  ["prague/eip6110_deposits/test_extra_logs.json", ["Prague"]],
]
const hex = (b) => Buffer.from(b).toString("hex")
const encode = (x) => Buffer.from(RLP.encode(x))
const int = (n) => (BigInt(n) === 0n ? Buffer.alloc(0) : Buffer.from(h(n).padStart(2 * Math.ceil(h(n).length / 2), "0"), "hex"))
const num = (b) => BigInt("0x" + (hex(b) || "0"))
const hash = (b) => Buffer.from(keccak(b), "hex")
const flip = (b) => { const c = Buffer.from(b); c[c.length - 1] ^= 1; return c }
async function root(items) {
  const trie = await createMPT()
  for (const [i, item] of items.entries()) await trie.put(encode(int(i)), item instanceof Uint8Array ? item : encode(item))
  return Buffer.from(trie.root())
}
const F = { parent: 0, uncles: 1, coinbase: 2, state: 3, txs: 4, receipts: 5, bloom: 6, difficulty: 7, number: 8, limit: 9, used: 10, time: 11, extra: 12, mix: 13, nonce: 14, base: 15, withdrawals: 16, blob: 17, excess: 18, beacon: 19, requests: 20 }
const ORDER = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n

const lines = [], want = []
for (const [file, networks] of TAKEN) {
  const tests = Object.values(JSON.parse(readFileSync(join(dir, file), "utf8")))
  for (const network of networks) {
    const test = tests.find((t) => t.network === network)
    const fork = FORKS[forkAt(network, 0)], genesis = RLP.decode(test.genesisRLP)
    const world = (first, body, forks = [fork, fork]) => lines.push("reset", `chain ${h(test.config.chainid)}`, `fork ${h(forks[0])}`, ...preState(test.pre), `genesis ${hex(encode(first))}`, `fork ${h(forks[1])}`, ...body.map((b) => `import ${b}`))
    world(genesis, test.blocks.map((b) => bytes(b.rlp)))
    for (const b of test.blocks) want.push(`imported ${b.blockHeader.hash.slice(2)}`)

    const block = RLP.decode(test.blocks[0].rlp)
    // Imports the first block after `change` made another of it. No reason means it is valid.
    const altered = (change, reason, first = genesis, forks = undefined) => {
      const b = structuredClone(block).map((x) => x)
      const bad = change(b) ?? hex(encode(b))
      world(first, [bad], forks)
      want.push(reason === "" ? `imported ${keccak(encode(b[0]))}` : `invalid ${reason}`)
    }
    const field = (f, value, reason) => altered((b) => { b[0][F[f]] = typeof value === "bigint" ? int(value) : value }, reason)
    const old = block[0], parent = genesis[0], limit = num(parent[F.limit]), step = limit / 1024n
    field("parent", flip(old[F.parent]), "InvalidParentHash")
    field("uncles", flip(old[F.uncles]), "InvalidUncles")
    // Before Byzantium the receipts hold a state root as well.
    field("coinbase", flip(old[F.coinbase]), fork < 5 ? "InvalidReceiptsRoot" : "InvalidStateRoot")
    field("coinbase", old[F.coinbase].slice(1), "InvalidLength")
    field("state", flip(old[F.state]), "InvalidStateRoot")
    field("txs", flip(old[F.txs]), "InvalidTransactionsRoot")
    field("receipts", flip(old[F.receipts]), "InvalidReceiptsRoot")
    field("bloom", flip(old[F.bloom]), "InvalidLogsBloom")
    field("bloom", old[F.bloom].slice(1), "InvalidLength")
    field("number", num(old[F.number]) + 1n, "InvalidNumber")
    field("number", 0n, "InvalidNumber")
    field("number", Buffer.from([0, 1]), "InvalidInteger")
    field("number", Buffer.alloc(9, 1), "InvalidInteger")
    field("limit", limit + step, "InvalidGasLimit")
    field("limit", limit - step, "InvalidGasLimit")
    if (fork >= 6) {
      field("limit", limit + step - 1n, "")
      field("limit", limit - step + 1n, "")
      field("time", num(parent[F.time]) + 1n, fork >= 16 ? "InvalidStateRoot" : "")
    }
    // 5000 is the least, whatever the parent has.
    const low = structuredClone(genesis)
    low[0][F.limit] = int(5000)
    for (const [gas, reason] of [[5000n, "InvalidGasUsed"], [4999n, "InvalidGasLimit"]])
      altered((b) => { b[0][F.parent] = hash(encode(low[0])); b[0][F.limit] = int(gas) }, reason, low, [fork, fork])
    field("used", num(old[F.used]) + 1n, "InvalidGasUsed")
    field("used", num(old[F.limit]) + 1n, "InvalidGasUsed")
    field("time", num(parent[F.time]), "InvalidTimestamp")
    field("extra", Buffer.alloc(32, 7), "")
    field("extra", Buffer.alloc(33, 7), "InvalidExtraData")
    if (fork >= 14) {
      field("difficulty", 1n, "InvalidDifficulty")
      field("nonce", Buffer.alloc(8, 1), "InvalidDifficulty")
      altered((b) => { b[2] = [old]; b[0][F.uncles] = hash(encode(b[2])) }, "InvalidUncles")
    }
    if (fork >= 11) {
      field("base", num(old[F.base]) + 1n, "InvalidBaseFee")
      field("base", num(old[F.base]) - 1n, "InvalidBaseFee")
      // The fee after a parent that used less or more than its target.
      for (const [used, fee] of [[limit, 7n], [limit / 2n + 1n, 7n], [limit / 2n, 7n], [limit / 2n - 1n, 7n], [0n, 7n], [limit, 800n], [0n, 801n], [limit / 3n, 12345n], [limit - 5n, 12345n]]) {
        const target = limit / 2n, change = (fee * (used > target ? used - target : target - used)) / target / 8n
        const next = used === target ? fee : used > target ? fee + (change || 1n) : fee - change
        const first = structuredClone(genesis)
        first[0][F.used] = int(used)
        first[0][F.base] = int(fee)
        for (const wrong of [0n, 1n]) altered((b) => {
          b[0][F.parent] = hash(encode(first[0]))
          b[0][F.base] = int(next + wrong)
          b[0][F.state] = Buffer.alloc(32)
          b[0][F.used] = int(num(b[0][F.limit]) + wrong)
        // The gas used is checked before the fee, so only it can pass on to the outcome.
        }, wrong === 1n ? "InvalidGasUsed" : next > 10n ? "MaxFeeBelowBaseFee" : "InvalidGasUsed", first)
        altered((b) => { b[0][F.parent] = hash(encode(first[0])); b[0][F.base] = int(next + 1n) }, "InvalidBaseFee", first)
      }
    }
    if (fork === 11) {
      // The block that brings EIP-1559: twice the gas limit, and a fee of one gwei.
      const first = structuredClone(genesis)
      first[0].length = 15
      for (const [gas, fee, reason] of [[2n * limit, 10n ** 9n, "MaxFeeBelowBaseFee"], [limit, 10n ** 9n, "InvalidGasLimit"], [2n * limit, 7n, "InvalidBaseFee"]])
        altered((b) => { b[0][F.parent] = hash(encode(first[0])); b[0][F.limit] = int(gas); b[0][F.base] = int(fee) }, reason, first, [10, 11])
    }
    if (fork >= 15) {
      field("withdrawals", flip(old[F.withdrawals]), "InvalidWithdrawalsRoot")
      altered((b) => { b[3].push(b[3][0] ?? [int(0), int(0), Buffer.alloc(20, 9), int(1)]) }, "InvalidWithdrawalsRoot")
    }
    if (fork >= 16) {
      field("blob", 1n, "InvalidBlobGasUsed")
      field("blob", 131072n, "InvalidBlobGasUsed")
      field("blob", 131072n * 22n, "InvalidBlobGasUsed")
      field("excess", num(old[F.excess]) + 131072n, "InvalidExcessBlobGas")
      field("beacon", flip(old[F.beacon]), "InvalidStateRoot")
    }
    if (fork >= 17) field("requests", flip(old[F.requests]), "InvalidRequestsHash")
    // structure
    altered((b) => { b[0].push(Buffer.alloc(32)) }, "InvalidStructure")
    altered((b) => { b[0].pop() }, "InvalidStructure")
    altered((b) => { b.push([]) }, "InvalidStructure")
    altered((b) => hex(encode(b)) + "00", "InvalidStructure")
    altered((b) => hex(encode(b)).slice(0, -2), "InvalidStructure")
    altered((b) => hex(encode(hex(encode(b)))), "InvalidStructure")

    // signatures: v, r and s are a transaction's last three fields
    const signed = async (change, reason) => {
      const b = structuredClone(block), raw = b[1][0], typed = raw instanceof Uint8Array
      const fields = typed ? RLP.decode(raw.slice(1)) : raw
      change(fields, typed)
      b[1][0] = typed ? Buffer.concat([raw.slice(0, 1), encode(fields)]) : fields
      b[0][F.txs] = await root(b[1])
      altered((x) => { x.splice(0, x.length, ...b) }, reason)
    }
    const at = (t) => t.length
    await signed((t) => { t[at(t) - 2] = int(0) }, "InvalidSignature")
    await signed((t) => { t[at(t) - 1] = int(0) }, "InvalidSignature")
    await signed((t) => { t[at(t) - 2] = int(ORDER) }, "InvalidSignature")
    await signed((t) => { t[at(t) - 1] = int(ORDER) }, "InvalidSignature")
    await signed((t) => { t[at(t) - 3] = int(29) }, "InvalidSignature")
    await signed((t) => { t.push(int(0)) }, "InvalidStructure")
    // The other signature of the same key: EIP-2 forbids it.
    const high = (t, typed) => { t[at(t) - 1] = int(ORDER - num(t[at(t) - 1])); t[at(t) - 3] = int(typed ? 1n - num(t[at(t) - 3]) : num(t[at(t) - 3]) % 2n === 1n ? num(t[at(t) - 3]) + 1n : num(t[at(t) - 3]) - 1n) }
    await signed(high, fork === 0 ? "" : "InvalidSignature")
    if (block[1][0] instanceof Uint8Array) await signed((t) => { t[0] = int(2) }, "InvalidChainId")
  }
}
writeFileSync(`${out}.case`, lines.join("\n") + "\n")
writeFileSync(`${out}.want`, want.join("\n") + "\n")
console.log(`${want.length} outcomes`)
