// Normalized trace shape shared by all adapters:
//   { engine, steps: [{ pc, op, gas, depth, stack }], success, output, error? }
// `gas` is gas remaining BEFORE the step; `stack` is bottom-first canonical 0x words.
import readline from 'node:readline'

const NAMED = {
  0x00: 'STOP ADD MUL SUB DIV SDIV MOD SMOD ADDMOD MULMOD EXP SIGNEXTEND',
  0x10: 'LT GT SLT SGT EQ ISZERO AND OR XOR NOT BYTE SHL SHR SAR CLZ',
  0x20: 'KECCAK256',
  0x30: 'ADDRESS BALANCE ORIGIN CALLER CALLVALUE CALLDATALOAD CALLDATASIZE CALLDATACOPY CODESIZE CODECOPY GASPRICE EXTCODESIZE EXTCODECOPY RETURNDATASIZE RETURNDATACOPY EXTCODEHASH',
  0x40: 'BLOCKHASH COINBASE TIMESTAMP NUMBER PREVRANDAO GASLIMIT CHAINID SELFBALANCE BASEFEE BLOBHASH BLOBBASEFEE',
  0x50: 'POP MLOAD MSTORE MSTORE8 SLOAD SSTORE JUMP JUMPI PC MSIZE GAS JUMPDEST TLOAD TSTORE MCOPY PUSH0',
  0xa0: 'LOG0 LOG1 LOG2 LOG3 LOG4',
  0xf0: 'CREATE CALL CALLCODE RETURN DELEGATECALL CREATE2',
}
const names = new Map([[0xfa, 'STATICCALL'], [0xfd, 'REVERT'], [0xfe, 'INVALID'], [0xff, 'SELFDESTRUCT']])
for (const [base, list] of Object.entries(NAMED)) list.split(' ').forEach((n, i) => names.set(Number(base) + i, n))
for (let i = 1; i <= 32; i++) names.set(0x5f + i, `PUSH${i}`)
for (let i = 1; i <= 16; i++) { names.set(0x7f + i, `DUP${i}`); names.set(0x8f + i, `SWAP${i}`) }
const ALIAS = { SHA3: 'KECCAK256', DIFFICULTY: 'PREVRANDAO', RANDOM: 'PREVRANDAO', SUICIDE: 'SELFDESTRUCT' }

export const opName = (op) =>
  typeof op === 'number' ? names.get(op) ?? `0x${op.toString(16).padStart(2, '0')}` : ALIAS[op] ?? op
export const word = (v) => {
  if (typeof v === 'bigint') return `0x${v.toString(16)}`
  return `0x${BigInt(v.startsWith('0x') ? v : `0x${v}`).toString(16)}`
}
export const hex = (b) => `0x${Buffer.from(b).toString('hex')}`

// A larger answer can break the pipe and take later jobs down with it.
const MAX_ANSWER = 64 * 1024 * 1024

/** Serve JSONL jobs on stdin; one JSONL answer per job. Engine failures are data, never silence. */
export async function serve(engine, run) {
  for await (const line of readline.createInterface({ input: process.stdin })) {
    if (!line.trim()) continue
    const job = JSON.parse(line)
    const answer = (out) => JSON.stringify({ id: job.id, engine, ...out })
    let text
    try {
      text = answer(await run(job))
      if (text.length > MAX_ANSWER) throw new Error(`trace of ${text.length} characters exceeds the ${MAX_ANSWER} limit`)
    } catch (e) { text = answer({ error: String(e?.message ?? e).slice(0, 500) }) }
    process.stdout.write(`${text}\n`)
  }
}
