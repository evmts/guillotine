// guillotine through its published SDK. Run with Bun: the Linux prebuild is an FFI library.
// GUILLOTINE_SDK: directory of the @tevm/guillotine package.
// The SDK traces only under Osaka rules. Each case therefore also runs untraced on the requested
// fork, and the trace is used only if both runs end with the same result and gas. Equal results are
// not enough when both runs burn all gas, so traces that reach a rule Osaka changed are refused too.
import path from 'node:path'
import { pathToFileURL } from 'node:url'
import { opName, serve, word } from './common.mjs'

const g = await import(pathToFileURL(path.join(process.env.GUILLOTINE_SDK, 'dist/index.js')).href)
const { Address, Bytes, GuillotineEvm, U256 } = g

const CALLS = new Set(['CALL', 'CALLCODE', 'DELEGATECALL', 'STATICCALL'])
// Precompiles added or repriced after each fork: MODEXP (EIP-7883), P256VERIFY, and before Prague the BLS set.
const changed = (fork) => new Set([0x05n, 0x100n, ...(fork === 'Prague' ? [] : [0x0bn, 0x0cn, 0x0dn, 0x0en, 0x0fn, 0x10n, 0x11n])])
function forkSensitive(steps, fork) {
  // The SDK exposes no blob base fee setter, on any fork.
  if (steps.some((s) => s.op === 'BLOBBASEFEE')) return 'SDK cannot set the blob base fee'
  if (fork === 'Osaka') return null
  const targets = changed(fork)
  const hit = steps.find((s) => s.op === 'CLZ' || (CALLS.has(s.op) && s.stack.length > 1 && targets.has(BigInt(s.stack.at(-2)) & ((1n << 160n) - 1n))))
  return hit ? `SDK traces only Osaka rules and pc=${hit.pc} ${hit.op} depends on a rule Osaka changed` : null
}

async function execute(job, options) {
  const e = job.env
  const evm = await GuillotineEvm.create({ number: BigInt(e.number), timestamp: BigInt(e.timestamp), gasLimit: BigInt(e.gasLimit),
    coinbase: Address.fromHex(e.coinbase), baseFee: BigInt(e.baseFee), chainId: 1n, prevRandao: Bytes.fromHex(`0x${BigInt(e.prevRandao).toString(16).padStart(64, '0')}`) }, options)
  try {
    for (const [a, acc] of Object.entries(job.pre)) {
      const who = Address.fromHex(a)
      await evm.setBalance(who, U256.fromBigInt(BigInt(acc.balance)))
      await evm.setNonce(who, BigInt(acc.nonce))
      if (acc.code !== '0x') await evm.setCode(who, Bytes.fromHex(acc.code))
      for (const [k, v] of Object.entries(acc.storage)) await evm.setStorage(who, U256.fromBigInt(BigInt(k)), U256.fromBigInt(BigInt(v)))
    }
    // The call interface charges intrinsic gas itself, so it receives the transaction gas limit.
    return await evm.call({ caller: Address.fromHex(job.sender), to: Address.fromHex(job.to), value: U256.fromBigInt(BigInt(job.value)),
      input: Bytes.fromHex(job.data), gas: BigInt(job.txGas) })
  } finally { evm.dispose() }
}

await serve(process.env.ENGINE_LABEL ?? 'guillotine-sdk', async (job) => {
  if (!['Osaka', 'Prague', 'Cancun'].includes(job.fork)) return { unsupported: `SDK traces only Osaka rules; ${job.fork} differs too much` }
  const plain = await execute(job, { hardfork: job.fork.toLowerCase() })
  const traced = await execute(job, { tracing: true })
  if (plain.success !== traced.success || plain.gasLeft !== traced.gasLeft || plain.output.toHex() !== traced.output.toHex())
    return { unsupported: `SDK traces only Osaka rules and the ${job.fork} result differs from the Osaka one` }
  const t = JSON.parse(traced.traceJson)
  const steps = t.structLogs.map((s) => ({ pc: s.pc, op: opName(s.op), gas: Number(s.gas), depth: s.depth, stack: s.stack.map(word).reverse() }))
  const refused = forkSensitive(steps, job.fork)
  if (refused) return { unsupported: refused }
  return {
    steps, success: traced.success, output: traced.output.toHex(), halt: traced.errorMessage ?? undefined,
  }
})
