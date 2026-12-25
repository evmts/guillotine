// Deterministic fake adapter for harness tests. STUB selects a failure mode.
import { serve } from '../engines/common.mjs'
const mode = process.env.STUB
if (mode === 'crash') { console.error('boom'); process.exit(3) }
if (mode === 'hang') setInterval(() => {}, 1000)
await serve(process.env.ENGINE_LABEL, async (job) => {
  if (mode === 'hang') return new Promise(() => {})
  if (mode === 'refuse') return { unsupported: 'not modelled' }
  const g = Number(job.gas)
  return { success: true, output: '0x', steps: [{ pc: 0, op: 'PUSH1', gas: g, depth: 1, stack: [] },
    { pc: 2, op: 'PUSH1', gas: g - (mode === 'gas' ? 4 : 3), depth: 1, stack: ['0x1'] },
    { pc: 4, op: 'SSTORE', gas: g - 6, depth: 1, stack: ['0x1', '0x2'] }] }
})
