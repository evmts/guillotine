// Line server around EthereumJS (Cancun): `<code hex>` -> `<S|F> <gas used> <output hex|->`.
// Needs @ethereumjs/evm and @ethereumjs/common; point NODE_MODULES at their node_modules.
import { createRequire } from 'node:module'
import { createInterface } from 'node:readline'
import { pathToFileURL } from 'node:url'

const require = createRequire(pathToFileURL(`${process.env.NODE_MODULES ?? '.'}/x.js`))
const { createEVM } = require('@ethereumjs/evm')
const { Common, Hardfork, Mainnet } = require('@ethereumjs/common')

const evm = await createEVM({ common: new Common({ chain: Mainnet, hardfork: Hardfork.Cancun }) })
for await (const line of createInterface({ input: process.stdin })) {
	const r = await evm.runCode({ code: Uint8Array.from(Buffer.from(line, 'hex')), gasLimit: 1000000n })
	const out = Buffer.from(r.returnValue).toString('hex') || '-'
	console.log(`${r.exceptionError ? 'F' : 'S'} ${r.executionGasUsed} ${r.exceptionError ? '-' : out}`)
}
