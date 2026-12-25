// Published tevm 1.x (EthereumJS interpreter). TEVM_DIR: directory whose node_modules holds tevm.
import { createRequire } from 'node:module'
import path from 'node:path'
import { pathToFileURL } from 'node:url'
import { hex, opName, serve, word } from './common.mjs'

const require = createRequire(path.join(process.env.TEVM_DIR, 'package.json'))
const load = (id) => import(pathToFileURL(require.resolve(id)).href)
const { createTevmNode } = await load('tevm/node')
const { createCommon, mainnet } = await load('tevm/common')
const { createAddress, createAccount, hexToBytes } = { ...(await load('tevm/address').catch(() => ({}))), ...(await load('tevm/utils')) }
// Left-pad explicitly: viem's hexToBytes({ size }) pads on the right.
const word32 = (v) => hexToBytes(`0x${BigInt(v).toString(16).padStart(64, '0')}`)
const address = createAddress ?? (await load('tevm')).createAddress

await serve(process.env.ENGINE_LABEL ?? 'tevm-ethereumjs', async (job) => {
  const node = createTevmNode({ common: createCommon({ ...mainnet, hardfork: job.fork.toLowerCase(), loggingLevel: 'error', eips: [] }), loggingLevel: 'error' })
  await node.ready()
  const vm = await node.getVm()
  const sm = vm.stateManager
  // A new node prefunds development accounts, address zero included; the fixture owns the whole state.
  for (const a of await sm.getAccountAddresses()) await sm.deleteAccount(address(a.toString()))
  for (const [a, acc] of Object.entries(job.pre)) {
    const who = address(a)
    await sm.putAccount(who, createAccount({ nonce: BigInt(acc.nonce), balance: BigInt(acc.balance) }))
    if (acc.code !== '0x') await (sm.putCode ?? sm.putContractCode).call(sm, who, hexToBytes(acc.code))
    for (const [k, v] of Object.entries(acc.storage)) {
      const put = sm.putStorage ?? sm.putContractStorage
      await put.call(sm, who, word32(k), word32(v))
    }
  }
  const e = job.env
  const header = { number: BigInt(e.number), timestamp: BigInt(e.timestamp), coinbase: address(e.coinbase), gasLimit: BigInt(e.gasLimit),
    baseFeePerGas: BigInt(e.baseFee), prevRandao: word32(e.prevRandao), difficulty: 0n, getBlobGasPrice: () => BigInt(e.blobBaseFee) }
  const steps = []
  const onStep = (s, next) => {
    steps.push({ pc: s.pc, op: opName(s.opcode.name === 'INVALID' ? 'INVALID' : s.opcode.name), gas: Number(s.gasLeft), depth: s.depth + 1, stack: s.stack.map(word) })
    next?.()
  }
  vm.evm.events.on('step', onStep)
  try {
    // EIP-2929/3651: runCall sits below the transaction layer, so pre-warm sender, target, coinbase and precompiles.
    const precompiles = [...vm.evm.precompiles.keys()].map((k) => `0x${k.replace(/^0x/, '').padStart(40, '0')}`)
    for (const a of [job.sender, job.to, job.env.coinbase, ...precompiles]) vm.evm.journal.addAlwaysWarmAddress(a, true)
    const r = await vm.evm.runCall({ caller: address(job.sender), origin: address(job.sender), to: address(job.to), value: BigInt(job.value),
      data: hexToBytes(job.data), gasLimit: BigInt(job.gas), gasPrice: BigInt(job.gasPrice), block: { header } })
    return { steps, success: r.execResult.exceptionError === undefined, output: hex(r.execResult.returnValue),
      halt: r.execResult.exceptionError?.error }
  } finally { vm.evm.events.off('step', onStep) }
})
