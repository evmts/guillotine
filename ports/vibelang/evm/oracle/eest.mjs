// Official state tests (ethereum/execution-spec-tests) against an engine.
// usage: node eest.mjs <state_tests dir> <engine> [path filter] [parallel runs]
// Every post entry of every fixture becomes a world: the pre-state, one transaction and
// a state root. The root, the hash of the logs and whether the transaction is rejected
// must be the fixture's.
import { blockFee, bytes, files, FORKS, h, inWorlds, keccak, preState, txLines } from "./fixtures.mjs"

const [dir, engine, filter = "", parallel = "4"] = process.argv.slice(2)
const pool = inWorlds(engine, Number(parallel))

function header(size, base) {
  if (size < 56) return Buffer.from([base + size])
  let n = size.toString(16)
  if (n.length % 2) n = "0" + n
  return Buffer.concat([Buffer.from([base + 55 + n.length / 2]), Buffer.from(n, "hex")])
}
function rlp(x) {
  if (Array.isArray(x)) {
    const body = Buffer.concat(x.map(rlp))
    return Buffer.concat([header(body.length, 0xc0), body])
  }
  return x.length === 1 && x[0] < 128 ? x : Buffer.concat([header(x.length, 0x80), x])
}

function world(test, forkName, post) {
  const fork = FORKS[forkName]
  if (fork === undefined) return pool.skip(`fork ${forkName} is before the ported transaction rules`)
  const env = test.env, tx = test.transaction, at = post.indexes
  const first = Number((post.txbytes ?? "0xff").slice(0, 4))
  const type = first < 0x80 ? first : tx.authorizationList !== undefined ? 4 : tx.blobVersionedHashes !== undefined ? 3 : tx.maxFeePerGas !== undefined ? 2 : tx.accessLists?.[at.data] ? 1 : 0
  const number = BigInt(env.currentNumber)
  const fee = fork >= 16 ? blockFee(BigInt(env.currentExcessBlobGas ?? 0), forkName, test.config) : 0n
  const lines = ["reset", `fork ${h(fork)}`, `chain ${h(test.config?.chainid ?? 1)}`,
    `block ${h(number)} ${h(env.currentTimestamp)} ${h(env.currentDifficulty)} ${h(env.currentRandom)} ${h(env.currentCoinbase)} ${h(env.currentGasLimit)} ${h(env.currentBaseFee)} ${h(fee)} 0`]
  // Test clients answer BLOCKHASH(n) with the hash of n in decimal.
  let hashes = ""
  for (let n = number - 1n; n >= 0n && n >= number - 256n; n--) hashes += " " + keccak(Buffer.from(n.toString()))
  if (hashes !== "") lines.push("bhash" + hashes)
  const sent = txLines({ ...tx, value: tx.value[at.value], gasLimit: tx.gasLimit[at.gas], input: tx.data[at.data], accessList: tx.accessLists?.[at.data], blobs: tx.blobVersionedHashes }, type, pool.skip)
  return sent && [...lines, ...preState(test.pre), ...sent, "root"]
}

function judge(output, post) {
  const lines = output.split("\n").filter((l) => l !== "")
  const outcome = lines[0] ?? "nothing", refused = outcome.startsWith("rejected ")
  if (refused !== (post.expectException !== undefined)) return `${outcome.slice(0, 80)}, wanted ${post.expectException ?? "success"}`
  if (lines.at(-1) !== `root ${bytes(post.hash)}`) return `${lines.at(-1)}, wanted ${post.hash}`
  const logs = lines.slice(1, -1).map((line) => {
    const f = line.split(" ").slice(1), data = f.pop()
    return [Buffer.from(f[0], "hex"), f.slice(1).map((t) => Buffer.from(t.padStart(64, "0"), "hex")), Buffer.from(data === "-" ? "" : data, "hex")]
  })
  return refused || keccak(rlp(logs)) === bytes(post.logs) ? "" : "other logs"
}

for (const file of files(dir, filter)) {
  for (const [name, test] of file.tests) {
    for (const [forkName, posts] of Object.entries(test.post)) {
      for (const post of posts) {
        const lines = world(test, forkName, post)
        if (lines !== undefined) await pool.add(`${file.name} ${name.split("::").pop()}`, lines, (output) => judge(output, post))
      }
    }
  }
}
process.exitCode = await pool.finish("state tests")
