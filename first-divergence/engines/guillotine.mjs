// guillotine through its CLI (`guillotine trace --tracer struct`). GUILLOTINE_BIN: built executable.
// The CLI installs one contract and fixes the block context; jobs that need more are refused.
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import { opName, serve, word } from './common.mjs'

const run = promisify(execFile)
const CONTEXT = new Set(['BALANCE', 'SELFBALANCE', 'ORIGIN', 'GASPRICE', 'BLOCKHASH', 'COINBASE', 'TIMESTAMP', 'NUMBER', 'PREVRANDAO',
  'GASLIMIT', 'BASEFEE', 'BLOBHASH', 'BLOBBASEFEE'])
// Position from the top of the stack of the address each opcode touches.
const TARGET = { EXTCODESIZE: 1, EXTCODECOPY: 1, EXTCODEHASH: 1, SELFDESTRUCT: 1, CALL: 2, CALLCODE: 2, DELEGATECALL: 2, STATICCALL: 2 }
const VALUE = { CREATE2: 1, CALL: 3, CALLCODE: 3 }
const FORKS = new Set(['Osaka', 'Prague', 'Cancun', 'Shanghai'])
await serve(process.env.ENGINE_LABEL ?? 'guillotine', async (job) => {
  if (!FORKS.has(job.fork)) return { unsupported: `fork ${job.fork} is not compiled into the CLI` }
  const others = Object.entries(job.pre).filter(([a, acc]) => a !== job.to && (acc.code !== '0x' || Object.keys(acc.storage).length))
  if (others.length) return { unsupported: 'CLI installs one contract; this case needs other accounts with code or storage' }
  const args = ['trace', '--tracer', 'struct', '--max-steps', '1000000', '--stack-items', '1024', '--hardfork', job.fork.toUpperCase(),
    '--code', job.pre[job.to].code, '--to', job.to, '--caller', job.sender, '--value', BigInt(job.value).toString(),
    '--calldata', job.data, '--gas', job.txGas, '--format', 'json']
  for (const [k, v] of Object.entries(job.pre[job.to].storage)) args.push('--storage', `${BigInt(k)}=${BigInt(v)}`)
  // A reverted or halted execution exits nonzero but still prints the trace.
  const { stdout, stderr } = await run(process.env.GUILLOTINE_BIN, args, { maxBuffer: 1 << 30 }).catch((e) => e)
  let t
  try { t = JSON.parse(stdout) } catch { throw new Error(`unparseable CLI output: ${stderr || stdout}`) }
  t = t.data ?? t
  if (!t.struct_logs) throw new Error(JSON.stringify(t))
  if (t.truncated) throw new Error('trace truncated')
  const steps = t.struct_logs.map((s) => ({ pc: s.pc, op: opName(s.op), gas: Number(s.gas), depth: s.depth, stack: s.stack.map(word).reverse() }))
  const context = steps.find((s) => CONTEXT.has(s.op))
  // The CLI's block has coinbase 0x0, which EIP-3651 makes warm; the fixture's address zero is cold.
  const zero = steps.find((s) => s.op in TARGET && s.stack.length >= TARGET[s.op] && BigInt(s.stack.at(-TARGET[s.op])) === 0n)
  if (zero) return { unsupported: `CLI fixes coinbase to 0x0, so pc=${zero.pc} ${zero.op} on address zero is warm there` }
  // It cannot set the contract's nonce or balance either, so created addresses and value transfers differ.
  const funded = steps.find((s) => s.op === 'CREATE' || (s.op in VALUE && s.stack.length >= VALUE[s.op] && BigInt(s.stack.at(-VALUE[s.op])) !== 0n))
  if (funded) return { unsupported: `CLI cannot set the contract nonce and balance that pc=${funded.pc} ${funded.op} depends on` }
  if (context) return { unsupported: `CLI fixes the block and balance context that pc=${context.pc} ${context.op} reads` }
  return {
    steps,
    success: t.success, output: t.output, halt: t.halt_reason ?? undefined,
  }
})
