// Validate the archived signed envelopes before using the pre-decoded Metal input.
// Dependencies are installed outside the checkout. See README.md.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { resolve } from 'node:path'
import { hrtime } from 'node:process'

const require = createRequire(resolve(process.argv[2] ?? '.', 'package.json'))
const { Transaction } = require('micro-eth-signer')
const { MerklePatriciaTrie } = require('@ethereumjs/mpt')
const { encode } = require('@ethereumjs/rlp')
const { keccak_256 } = require('@noble/hashes/sha3.js')
const asHex = bytes => '0x'+Buffer.from(bytes).toString('hex')
const reader = name => readFileSync(new URL(name, import.meta.url), 'utf8')
const { genesis, parent, block, receipts } = JSON.parse(reader('./cancun.json'))
const strip = hex => {
  assert.match(hex, /^0x[0-9a-f]*$/i)
  return hex.slice(2).toLowerCase()
}
const hex = n => BigInt(n).toString(16)
const dec = n => BigInt(n).toString(10)

function addBloom(bloom, address) {
  const digest = Buffer.from(keccak_256(Buffer.from(strip(address),'hex')))
  for (let i=0; i<6; i+=2) {
    const bit = digest.readUInt16BE(i) & 2047
    bloom[255-(bit>>3)] |= 1 << (bit & 7)
  }
}

async function check() {
  const lines = ['fork cancun']
  for (const [address, v] of Object.entries(genesis.alloc)) {
    assert.equal(v.storage, undefined)
    lines.push(['account', strip(address), dec(v.nonce ?? 0), hex(v.balance), v.code ? strip(v.code) : '-'].join(' '))
  }
  assert.equal(block.parentHash, parent.hash)
  assert.equal(parent.stateRoot, '0x2eaacb4400c6d1f1f4e5c47260f01cf540a0da1fe0dca847377469a510828e50')
  assert.equal(block.stateRoot, '0x8c9e5e0be86508ab373e3dd4e6cc204e4d63bc2a498a703b50aa3277799c68c5')
  assert.equal(block.excessBlobGas, '0x0')
  assert.equal(block.withdrawals.length, 0)
  lines.push(['block', dec(block.blockNumber), dec(block.timestamp), dec(block.gasLimit), hex(block.baseFeePerGas),
    '1', hex(block.prevRandao), genesis.config.chainId, strip(block.feeRecipient)].join(' '), 'hash '+strip(parent.hash))
  const trie = new MerklePatriciaTrie(), transactions = new MerklePatriciaTrie()
  const bloom = Buffer.alloc(256)
  assert.equal(block.transactions.length, 6)
  assert.equal(receipts.length, block.transactions.length)
  let gas = 0n
  for (const [i, envelope] of block.transactions.entries()) {
    const tx = Transaction.fromHex(envelope)
    await transactions.put(encode(i), Buffer.from(strip(envelope), 'hex'))
    const r = receipts[i], f = tx.raw
    assert.ok(envelope.startsWith('0x02') && tx.verifySignature())
    assert.equal(f.chainId, BigInt(genesis.config.chainId))
    assert.equal(f.data, '0x')
    assert.deepEqual(f.accessList, [])
    assert.equal(tx.hash, r.transactionHash)
    assert.equal(strip(tx.sender), strip(r.from))
    assert.equal(strip(f.to), strip(r.to))
    assert.equal(r.blockHash, block.blockHash)
    assert.equal(BigInt(r.transactionIndex), BigInt(i))
    lines.push(['tx',2,strip(tx.sender),strip(f.to),dec(f.nonce),dec(f.gasLimit),hex(f.maxFeePerGas),
      hex(f.maxPriorityFeePerGas),hex(f.value),'-'].join(' '))
    gas += BigInt(r.gasUsed)
    assert.equal(gas, BigInt(r.cumulativeGasUsed))
    assert.equal(r.status, i === 2 ? '0x0' : '0x1')
    assert.equal(Number(r.gasUsed), [0x5208,0xaaed,0xa865,0x6821,0xa8c4,0x5208][i])
    const logs = r.logs.map(l => [l.address, l.topics, l.data])
    const value = i === 1 ? 1 : i === 3 ? 2 : 0
    assert.deepEqual(logs, value ? [['0x'+'aa'.repeat(20), [], '0x'+hex(value).padStart(64,'0')]] : [])
    const receiptBloom = Buffer.alloc(256)
    for (const [address] of logs) {
      addBloom(receiptBloom, address)
      addBloom(bloom, address)
    }
    assert.equal(asHex(receiptBloom),r.logsBloom)
    const body = encode([Number(r.status),gas,receiptBloom,logs])
    await trie.put(encode(i), Uint8Array.of(2, ...body))
  }
  assert.equal(gas, BigInt(block.gasUsed))
  assert.equal(asHex(trie.root()),block.receiptsRoot)
  assert.equal(asHex(bloom),block.logsBloom)
  // This development chain has an empty withdrawal trie and a zero parent beacon root.
  const header = encode([block.parentHash, parent.sha3Uncles, block.feeRecipient, block.stateRoot,
    transactions.root(), trie.root(), bloom, 0, BigInt(block.blockNumber), BigInt(block.gasLimit),
    gas, BigInt(block.timestamp), block.extraData, block.prevRandao, '0x0000000000000000',
    BigInt(block.baseFeePerGas), new MerklePatriciaTrie().root(), BigInt(block.blobGasUsed),
    BigInt(block.excessBlobGas), '0x'+'00'.repeat(32)])
  assert.equal(asHex(keccak_256(header)),block.blockHash)
  assert.equal(block.blockHash, '0x7a5415f73924cd612379efcb11394b5add06208b6cc9d2ae6acc87e5733028f3')
  assert.equal([...lines,'run',''].join('\n'),expectedBatch)
}

const expectedBatch = reader('./cancun.batch')
const samples = []
for (let i=0; i<12; ++i) {
  const start = hrtime.bigint()
  await check()
  if (i >= 2) samples.push(Number(hrtime.bigint()-start))
}
console.log(JSON.stringify({block:block.blockHash, receiptsRoot:block.receiptsRoot, verify_ns:samples}))
