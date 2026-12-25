// Official blockchain tests (ethereum/execution-spec-tests) against an engine.
// usage: node blocks.mjs <blockchain_tests dir> <engine> [path filter] [parallel runs]
// Every chain becomes a world whose blocks run one after the other: the system calls
// that begin a block, its transactions, rewards or withdrawals, and its requests. After
// each block the gas used, receipts root, state root, logs bloom, blob gas and requests
// hash must be its header's. An invalid block runs in a world of its own: the engine must
// refuse a transaction or system call of it, or come to other values than its header has.
import { blockFee, bytes, decodeHash, files, forkAt, FORKS, h, inWorlds, preState, txLines } from "./fixtures.mjs"

const [dir, engine, filter = "", parallel = "4"] = process.argv.slice(2)
const GENERAL = 17
const pool = inWorlds(engine, Number(parallel))

// The lines of a block after `parent`, and what they must print. Undefined, with the
// reason counted, when the engine does not cover it.
function blockLines(test, block, parent, hashes) {
  const head = block.blockHeader
  const name = forkAt(test.network, head.timestamp), fork = FORKS[name]
  if (fork === undefined) return pool.skip(`fork ${name} is before the ported transaction rules`)
  const lines = [`fork ${h(fork)}`], wanted = []
  if (fork >= 16) {
    lines.push(`excess ${h(parent.excessBlobGas ?? 0)} ${h(parent.blobGasUsed ?? 0)} ${h(parent.baseFeePerGas ?? 0)}`)
    const next = BigInt(head.excessBlobGas)
    wanted.push(`excess ${h(next)} ${h(blockFee(next, name, test.config))}`)
  }
  lines.push(`block ${h(head.number)} ${h(head.timestamp)} ${h(head.difficulty)} ${h(head.mixHash)} ${h(head.coinbase)} ${h(head.gasLimit)} ${h(head.baseFeePerGas ?? 0)} ${fork >= 16 ? h(blockFee(BigInt(head.excessBlobGas), name, test.config)) : 0} 0`)
  lines.push("bhash" + hashes.slice(-256).reverse().map((x) => " " + decodeHash(x)).join(""), "open")
  // A system call to an address without code does nothing.
  if (fork >= 16) lines.push(`start f3df6d732807ef1319fb7b8bb8522d0beac02 ${bytes(head.parentBeaconBlockRoot)}`), wanted.push("system")
  if (fork >= GENERAL) lines.push(`start f90827f1c53a10cb7a02335b175320002935 ${bytes(head.parentHash)}`), wanted.push("system")
  for (const tx of block.transactions) {
    const text = txLines({ ...tx, accessList: tx.accessList, blobs: tx.blobVersionedHashes, input: tx.data }, Number(tx.type ?? 0), pool.skip)
    if (text === undefined) return undefined
    lines.push(...text)
    wanted.push("tx")
  }
  const reward = fork >= 14 ? 0n : fork >= 6 ? 2n * 10n ** 18n : fork === 5 ? 3n * 10n ** 18n : 5n * 10n ** 18n
  if (reward > 0n) {
    const uncles = block.uncleHeaders ?? []
    for (const u of uncles) lines.push(`withdraw ${h(u.coinbase)} ${h(((8n + BigInt(u.number) - BigInt(head.number)) * reward) / 8n)}`)
    lines.push(`withdraw ${h(head.coinbase)} ${h(reward + (reward / 32n) * BigInt(uncles.length))}`)
  }
  if (block.withdrawals?.length > 0) lines.push("withdraw" + block.withdrawals.map((w) => ` ${h(w.address)} ${h(BigInt(w.amount) * 10n ** 9n)}`).join(""))
  lines.push("seal")
  wanted.push(`block ${h(head.gasUsed)} ${decodeHash(head.receiptTrie)} ${decodeHash(head.stateRoot)} ${bytes(head.bloom)} ${h(head.blobGasUsed ?? 0)} ${fork >= GENERAL ? bytes(head.requestsHash) : "-"}`)
  return { lines, wanted }
}

function judge(output, wanted, rejects) {
  const lines = output.split("\n").filter((l) => l !== "" && !l.startsWith("log "))
  if (rejects) return lines.some((l) => l.startsWith("rejected ")) ? "" : `accepted, wanted ${rejects}`
  for (let i = 0; i < wanted.length; i++) {
    const got = lines[i] ?? "nothing"
    if (wanted[i].includes(" ") ? got !== wanted[i] : got.split(" ")[0] !== wanted[i]) return `${got.slice(0, 900)}, wanted ${wanted[i].slice(0, 900)}`
  }
  return lines.length > wanted.length ? "more output than the blocks give" : ""
}

// A header with a wrong blob gas or requests hash: all else must be as it says, unless
// the blobs are more than a block may have.
function mismatch(output, wanted, why) {
  const lines = output.split("\n").filter((l) => l !== "" && !l.startsWith("log "))
  if (/ABOVE_LIMIT/.test(why) && lines.at(-1) === "rejected BlobGasExceedsBlock") return ""
  const got = lines.pop()?.split(" "), want = wanted.at(-1).split(" "), field = why.includes("REQUESTS") ? 6 : 5
  const before = judge(lines.join("\n"), wanted.slice(0, -1), "")
  if (before !== "") return before
  const differ = want.flatMap((w, i) => (w === got[i] ? [] : [i]))
  return differ.length === 1 && differ[0] === field ? "" : `fields ${differ} differ, wanted ${why}`
}

let blocks = 0, refused = 0
for (const path of files(dir, filter)) {
  for (const [name, test] of path.tests) {
    const world = ["reset", `chain ${h(test.config?.chainid ?? 1)}`, ...preState(test.pre)], wanted = []
    let parent = test.genesisBlockHeader, complete = true, count = 0
    const hashes = [parent.hash], label = `${path.name} ${name.split("::").pop()}`
    for (const block of test.blocks) {
      if (block.expectException === undefined) {
        const next = blockLines(test, block, parent, hashes)
        if (next === undefined) { complete = false; break }
        world.push(...next.lines)
        wanted.push(...next.wanted)
        parent = block.blockHeader
        hashes.push(parent.hash)
        count++
        continue
      }
      const why = block.expectException
      const decoded = block.rlp_decoded ?? block
      if (decoded.blockHeader === undefined) { pool.skip(`invalid block without decoded fields: ${why}`); continue }
      const blob = /INCORRECT_EXCESS_BLOB_GAS/.test(why)
      const values = /BLOB_GAS_USED|INVALID_REQUESTS/.test(why)
      if (!blob && !values && !/TransactionException|SYSTEM_CONTRACT|INVALID_DEPOSIT/.test(why)) { pool.skip(`rule of the block's encoding: ${why}`); continue }
      const next = blockLines(test, decoded, parent, hashes)
      if (next === undefined) continue
      if (blob) await pool.add(`${label} (invalid)`, [`reset`, ...next.lines.slice(0, 2)], (o) => (o.trim() !== next.wanted[0] ? "" : `accepted, wanted ${why}`))
      else if (values) await pool.add(`${label} (invalid)`, [...world, ...next.lines], (o) => mismatch(o, [...wanted, ...next.wanted], why))
      else await pool.add(`${label} (invalid)`, [...world, ...next.lines], (o) => judge(o, [], why))
      refused++
    }
    if (count > 0) await pool.add(label, world, (o) => judge(o, wanted, ""))
    blocks += count
  }
}
process.exitCode = await pool.finish(`${blocks} valid blocks, ${refused} invalid blocks`)
