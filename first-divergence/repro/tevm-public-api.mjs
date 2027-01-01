// Adapter-free check of the disagreement through tevm 1.x's public client.
// usage: TEVM_DIR=<dir with tevm installed> node tevm-public-api.mjs <fixture.json> [fork]
import fs from 'node:fs'
import { createRequire } from 'node:module'
import path from 'node:path'
import { pathToFileURL } from 'node:url'
import { toJob } from '../fixture.mjs'

const require = createRequire(path.join(process.env.TEVM_DIR, 'package.json'))
const load = (id) => import(pathToFileURL(require.resolve(id)).href)
const { createMemoryClient } = await load('tevm')
const { createCommon, mainnet } = await load('tevm/common')
const fork = process.argv[3] ?? 'Cancun'
const tests = JSON.parse(fs.readFileSync(process.argv[2]))
const id = Object.keys(tests).find((k) => tests[k].post[fork])
const { job, post } = toJob(id, tests[id], fork)
const w = (v) => `0x${BigInt(v).toString(16).padStart(64, '0')}`
// Storage root of the collision account ({1: 1}), used only by the control run.
const roots = JSON.parse(process.env.STORAGE_ROOTS ?? '{}')

for (const control of [false, true]) {
  if (control && !Object.keys(roots).length) continue
  const client = createMemoryClient({ common: createCommon({ ...mainnet, hardfork: fork.toLowerCase(), loggingLevel: 'error', eips: [] }), loggingLevel: 'error' })
  for (const [address, a] of Object.entries(job.pre)) {
    const r = await client.tevmSetAccount({ address, nonce: BigInt(a.nonce), balance: BigInt(a.balance),
      ...(a.code !== '0x' ? { deployedBytecode: a.code } : {}),
      ...(Object.keys(a.storage).length ? { state: Object.fromEntries(Object.entries(a.storage).map(([k, v]) => [w(k), w(v)])) } : {}),
      ...(control && roots[address] ? { storageRoot: roots[address] } : {}) })
    if (r.errors) throw new Error(JSON.stringify(r.errors))
  }
  const r = await client.tevmCall({ from: job.sender, to: job.to, value: BigInt(job.value), data: job.data, gas: BigInt(job.txGas),
    createTransaction: 'always', throwOnFail: false })
  await client.tevmMine()
  const receipt = await client.getTransactionReceipt({ hash: r.txHash })
  const slots = {}
  const keys = new Set([...Object.keys(post[job.to].storage), ...Array.from({ length: 11 }, (_, i) => `0x${i.toString(16)}`)].map((k) => `0x${BigInt(k).toString(16)}`))
  for (const k of keys) {
    const v = await client.getStorageAt({ address: job.to, slot: w(k) })
    if (v && v !== '0x' && BigInt(v) !== 0n) slots[k] = `0x${BigInt(v).toString(16)}`
  }
  console.log(JSON.stringify({ fork, control: control ? 'storageRoot supplied' : 'as published', receipt: { status: receipt.status, gasUsed: String(receipt.gasUsed) }, targetStorage: slots, fixtureStorage: post[job.to].storage }))
}
