// guillotine-mini. GM_SDK: directory of the TypeScript/WASM SDK package; GM_WASM: reactor under test.
import fs from 'node:fs'
import path from 'node:path'
import { pathToFileURL } from 'node:url'
import { opName, serve, word } from './common.mjs'

const sdk = await import(pathToFileURL(path.join(process.env.GM_SDK, 'dist/index.js')).href)
const wasm = fs.readFileSync(process.env.GM_WASM)
await serve(process.env.ENGINE_LABEL ?? 'guillotine-mini', async (job) => {
  const evm = await sdk.createEvm({ wasm, hardfork: job.fork.toLowerCase(), logLevel: 0 })
  try {
    const e = job.env
    evm.setBlockContext({ chainId: 1n, blockNumber: BigInt(e.number), timestamp: BigInt(e.timestamp), coinbase: e.coinbase,
      gasLimit: BigInt(e.gasLimit), baseFee: BigInt(e.baseFee), prevRandao: BigInt(e.prevRandao), blobBaseFee: BigInt(e.blobBaseFee) })
    for (const [a, acc] of Object.entries(job.pre)) {
      evm.setBalance(a, BigInt(acc.balance)); evm.setNonce(a, BigInt(acc.nonce))
      if (acc.code !== '0x') evm.setCode(a, acc.code)
      for (const [k, v] of Object.entries(acc.storage)) evm.setStorage(a, BigInt(k), BigInt(v))
    }
    const { result, steps } = await evm.trace({ to: job.to, caller: job.sender, origin: job.sender, value: BigInt(job.value),
      data: job.data, gas: BigInt(job.gas), gasPrice: BigInt(job.gasPrice) })
    return {
      steps: steps.map((s) => ({ pc: Number(s.pc), op: opName(s.op), gas: Number(BigInt(s.gas)), depth: s.depth, stack: s.stack.map(word) })),
      success: result.success, output: result.outputHex,
    }
  } finally { evm.dispose?.() }
})
