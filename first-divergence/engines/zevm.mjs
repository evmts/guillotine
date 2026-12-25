// zevm through its public JSON-RPC surface. ZEVM_MODULE: path of @evmts/zevm's index.js.
// TEVM_NODE: optional path of tevm main's packages/node/src/createZevmEngine.js; when set,
// requests go through tevm's engine wrapper, so the result describes tevm main's host layer.
import { pathToFileURL } from 'node:url'
import { opName, serve, word } from './common.mjs'

const { NativeNode } = await import(pathToFileURL(process.env.ZEVM_MODULE).href)
const wrapper = process.env.TEVM_NODE ? await import(pathToFileURL(process.env.TEVM_NODE).href) : null

function open(options) {
  const node = new NativeNode(options)
  if (wrapper) {
    const engine = wrapper.createZevmEngine({ backend: { rpc: (json) => node.rpc(json), close: () => node.close() } })
    return { call: (method, params) => engine.request({ method, params }), close: () => engine.close() }
  }
  const call = (method, params) => {
    const res = JSON.parse(node.rpc(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params })))
    if (res.error) throw new Error(`${method}: ${JSON.stringify(res.error)}`)
    return res.result
  }
  return { call: async (m, p) => call(m, p), close: () => node.close() }
}
const q = (v) => `0x${BigInt(v).toString(16)}`
const w = (v) => `0x${BigInt(v).toString(16).padStart(64, '0')}`

await serve(process.env.ENGINE_LABEL ?? 'zevm', async (job) => {
  const node = open({ chainId: 1, hardfork: job.fork.toLowerCase() })
  try {
    for (const [a, acc] of Object.entries(job.pre)) {
      await node.call('anvil_setBalance', [a, q(acc.balance)])
      await node.call('anvil_setNonce', [a, q(acc.nonce)])
      if (acc.code !== '0x') await node.call('anvil_setCode', [a, acc.code])
      for (const [k, v] of Object.entries(acc.storage)) await node.call('anvil_setStorageAt', [a, w(k), w(v)])
    }
    // debug_traceCall runs on the latest header, so mine one block that carries the fixture's context.
    const e = job.env
    if (BigInt(e.number) !== 1n) return { unsupported: `block number ${BigInt(e.number)}; the adapter mines block 1` }
    if (BigInt(e.blobBaseFee) !== 1n) return { unsupported: `blob base fee ${e.blobBaseFee}; no RPC method sets it` }
    await node.call('anvil_setCoinbase', [e.coinbase])
    await node.call('evm_setNextBlockTimestamp', [q(e.timestamp)])
    await node.call('anvil_setPrevRandao', [w(e.prevRandao)])
    await node.call('anvil_setNextBlockBaseFeePerGas', [q(e.baseFee)])
    await node.call('anvil_setBlockGasLimit', [q(e.gasLimit)])
    await node.call('evm_mine', [])
    // debug_traceCall subtracts intrinsic gas itself, so it receives the transaction gas limit.
    const t = await node.call('debug_traceCall', [{ from: job.sender, to: job.to, value: q(job.value), data: job.data, gas: q(job.txGas) }, 'latest', {}])
    return {
      steps: t.structLogs.map((s) => ({ pc: s.pc, op: opName(s.op), gas: Number(s.gas), depth: s.depth, stack: s.stack.map(word) })),
      success: !t.failed, output: t.returnValue.startsWith('0x') ? t.returnValue : `0x${t.returnValue}`,
    }
  } finally { await node.close() }
})
