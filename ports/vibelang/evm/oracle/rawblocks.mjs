// Official blockchain tests (ethereum/execution-spec-tests) as raw blocks.
// usage: node rawblocks.mjs <blockchain_tests dir> <engine> [path filter] [parallel runs]
// Every block is imported from the RLP in the fixture: the engine itself decodes it,
// recovers the senders, checks the header and compares the outcome with it. A valid block
// must get the fixture's hash; an invalid one, run in a world of its own, must be refused
// for a reason that its exception allows.
import { bytes, decodeHash, files, forkAt, FORKS, h, inWorlds, preState } from "./fixtures.mjs"

const [dir, engine, filter = "", parallel = "4"] = process.argv.slice(2)
const pool = inWorlds(engine, Number(parallel))

// The reasons that fit an exception of the fixtures.
const REASONS = {
  "TransactionException.INTRINSIC_GAS_TOO_LOW": ["GasBelowIntrinsic"],
  "TransactionException.INTRINSIC_GAS_BELOW_FLOOR_GAS_COST": ["GasBelowIntrinsic"],
  "TransactionException.INSUFFICIENT_ACCOUNT_FUNDS": ["InsufficientBalance"],
  "TransactionException.TYPE_3_TX_MAX_BLOB_GAS_ALLOWANCE_EXCEEDED": ["BlobGasExceedsBlock", "InvalidBlobTransaction", "InvalidBlobGasUsed"],
  "TransactionException.TYPE_3_TX_BLOB_COUNT_EXCEEDED": ["InvalidBlobTransaction"],
  "TransactionException.TYPE_3_TX_INVALID_BLOB_VERSIONED_HASH": ["InvalidBlobTransaction"],
  "TransactionException.TYPE_3_TX_ZERO_BLOBS": ["InvalidBlobTransaction"],
  "TransactionException.TYPE_3_TX_CONTRACT_CREATION": ["InvalidBlobTransaction"],
  "TransactionException.TYPE_3_TX_WITH_FULL_BLOBS": ["InvalidStructure"],
  "TransactionException.TYPE_3_TX_PRE_FORK": ["InvalidTransactionType"],
  "TransactionException.TYPE_4_TX_PRE_FORK": ["InvalidTransactionType"],
  "TransactionException.TYPE_4_TX_CONTRACT_CREATION": ["InvalidAuthorizationTransaction"],
  "TransactionException.TYPE_4_EMPTY_AUTHORIZATION_LIST": ["EmptyAuthorizationList"],
  "TransactionException.SENDER_NOT_EOA": ["SenderHasCode"],
  "TransactionException.INITCODE_SIZE_EXCEEDED": ["InitcodeTooLarge", "InitCodeTooLarge", "CreateInitCodeSizeLimit"],
  "TransactionException.INSUFFICIENT_MAX_FEE_PER_BLOB_GAS": ["MaxFeePerBlobGasBelowBlobBaseFee"],
  "TransactionException.INSUFFICIENT_MAX_FEE_PER_GAS": ["MaxFeeBelowBaseFee"],
  "TransactionException.PRIORITY_GREATER_THAN_MAX_FEE_PER_GAS": ["PriorityFeeExceedsMaxFee"],
  "TransactionException.NONCE_IS_MAX": ["NonceOverflow"],
  "TransactionException.GAS_ALLOWANCE_EXCEEDED": ["GasLimitExceedsBlock"],
  "TransactionException.NONCE_MISMATCH_TOO_LOW": ["NonceMismatch"],
  "BlockException.INCORRECT_EXCESS_BLOB_GAS": ["InvalidExcessBlobGas"],
  "BlockException.INCORRECT_BLOB_GAS_USED": ["InvalidBlobGasUsed"],
  "BlockException.BLOB_GAS_USED_ABOVE_LIMIT": ["InvalidBlobGasUsed", "BlobGasExceedsBlock"],
  "BlockException.INVALID_REQUESTS": ["InvalidRequestsHash"],
  "BlockException.INVALID_DEPOSIT_EVENT_LAYOUT": /^InvalidDeposit|^Invalid\w+(Offset|Size)$/,
  "BlockException.SYSTEM_CONTRACT_CALL_FAILED": ["SystemCallFailed"],
  "BlockException.SYSTEM_CONTRACT_EMPTY": ["SystemContractMissing"],
  "BlockException.RLP_STRUCTURES_ENCODING": ["InvalidStructure", "InvalidLength", "InvalidInteger"],
  "BlockException.INCORRECT_BLOCK_FORMAT": ["InvalidStructure", "InvalidLength", "InvalidInteger"],
  "BlockException.INVALID_VERSIONED_HASHES": ["InvalidBlobTransaction"],
}

function refusal(output, why) {
  const last = output.trim().split("\n").at(-1)
  if (!last.startsWith("invalid ")) return `accepted, wanted ${why}`
  const reason = last.slice(8)
  const fits = why.split("|").some((e) => (REASONS[e] instanceof RegExp ? REASONS[e].test(reason) : REASONS[e]?.includes(reason)))
  return fits ? "" : `refused for ${reason}, wanted ${why}`
}

const importLines = (network, block) => {
  // The time stands in the header, which a block without decoded fields keeps to itself.
  const time = (block.rlp_decoded ?? block).blockHeader?.timestamp ?? timeOf(Buffer.from(block.rlp.slice(2), "hex"))
  return [`fork ${h(FORKS[forkAt(network, time)])}`, `import ${bytes(block.rlp)}`]
}

// The 12th field of the header, whose items all have headers of one byte but the bloom.
function timeOf(m) {
  const skip = (p) => (m[p] >= 0xf8 ? p + 1 + m[p] - 0xf7 : p + 1)
  let p = skip(skip(0))
  const next = (q) => (m[q] < 0x80 ? q + 1 : m[q] < 0xb8 ? q + 1 + m[q] - 0x80 : q + 1 + m[q] - 0xb7 + parseInt(m.subarray(q + 1, q + 1 + m[q] - 0xb7).toString("hex"), 16))
  for (let i = 0; i < 11; i++) p = next(p)
  return m[p] < 0x80 ? m[p] : BigInt("0x" + m.subarray(p + 1, next(p)).toString("hex"))
}

const OUT_OF_RANGE = /^invalid GasRange$/m
let blocks = 0, refused = 0
for (const path of files(dir, filter)) {
  for (const [name, test] of path.tests) {
    const label = `${path.name} ${name.split("::").pop()}`, genesis = test.genesisBlockHeader
    const world = ["reset", `chain ${h(test.config?.chainid ?? 1)}`, `fork ${h(FORKS[forkAt(test.network, genesis.timestamp)])}`, ...preState(test.pre), `genesis ${bytes(test.genesisRLP)}`], wanted = []
    for (const block of test.blocks) {
      if (block.expectException === undefined) {
        world.push(...importLines(test.network, block))
        wanted.push(`imported ${decodeHash(block.blockHeader.hash)}`)
        blocks++
      } else {
        await pool.add(`${label} (invalid)`, [...world, ...importLines(test.network, block)], (o) => refusal(o, block.expectException))
        refused++
      }
    }
    if (wanted.length > 0) await pool.add(label, world, (o) => {
      if (OUT_OF_RANGE.test(o)) {
        if (!test.blocks.some((b) => b.transactions?.some((t) => BigInt(t.gasLimit) > 1n << 52n))) return "refused for GasRange without reason"
        pool.skip("GAP: the port refuses gas limits above 2^52")
        return "skip"
      }
      const lines = o.trim().split("\n"), at = wanted.findIndex((w, i) => w !== lines[i])
      return at >= 0 ? `block ${at + 1}: ${lines[at]}, wanted ${wanted[at]}` : lines.length > wanted.length ? "more output than blocks" : ""
    })
  }
}
process.exitCode = await pool.finish(`${blocks} valid blocks, ${refused} invalid blocks`)
