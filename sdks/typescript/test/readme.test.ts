import { afterAll, describe, expect, spyOn, test } from 'bun:test'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

// Runs the README examples as written and checks the values in their comments.

const packageRoot = join(import.meta.dir, '..')
const entry = JSON.stringify(join(packageRoot, 'src', 'index.ts'))
const readRoot = (path: string) => readFile(join(packageRoot, '..', '..', path), 'utf8')
const rootReadme = await readRoot('README.md')
const sdkReadme = await readRoot('sdks/typescript/README.md')
const workspace = await mkdtemp(join(tmpdir(), 'guillotine-readme-'))
afterAll(() => rm(workspace, { recursive: true, force: true }))

/** Returns the first TypeScript example under a heading. */
function example(markdown: string, heading: string): string {
	const start = markdown.indexOf(`\n${heading}\n`)
	expect(start, `heading ${heading}`).toBeGreaterThanOrEqual(0)
	const code = markdown.slice(start).match(/^```ts\n([\s\S]*?)^```$/m)?.[1]
	expect(code, `example under ${heading}`).toBeDefined()
	return code as string
}

let count = 0
/** Runs `code` as a module, with imports of this package pointed at its source. Returns its exports and output. */
async function run(code: string, { before = '', after = '' } = {}) {
	const file = join(workspace, `example-${count++}.ts`)
	await writeFile(file, `${before}\n${code}\n${after}\n`.replaceAll("'@tevm/guillotine'", entry))
	const output: string[] = []
	const log = spyOn(console, 'log').mockImplementation((...values) => {
		output.push(values.map(String).join(' '))
	})
	try {
		return { exports: await import(file), output }
	} finally {
		log.mockRestore()
	}
}

const imports = "import { Address, Bytes, GuillotineEvm, U256 } from '@tevm/guillotine'"

describe('repository README', () => {
	test('the TypeScript example prints the documented result', async () => {
		const code = example(rootReadme, '### TypeScript (Node.js & Bun)')
		expect(code).toContain('// true 5n')
		expect((await run(code)).output).toEqual(['true 5'])
	})
})

describe('SDK README', () => {
	test('Use: calls a contract and executes a transaction', async () => {
		const code = example(sdkReadme, '## Use')
		expect(code).toContain('result.success // true')
		expect(code).toContain('toBigInt() // 5n')
		const { exports } = await run(code, {
			after: `export const values = {
	success: result.success,
	output: U256.fromBytes(result.output.toBytes()).toBigInt(),
	gasUsed: result.getGasUsed(gas),
	txSuccess: tx.success,
	nonce: await evm.getNonce(caller),
}`,
		})
		// `call` commits its state, so it and the transaction each use one nonce.
		expect(exports.values).toMatchObject({ success: true, output: 5n, txSuccess: true, nonce: 2n })
		expect(exports.values.gasUsed).toBeGreaterThan(21_000n)
	})

	test('Chain selection: the chain option sets the chain ID', async () => {
		const code = example(sdkReadme, '### Chain selection')
		expect(code).toContain('// 8453n')
		expect((await run(code)).output).toEqual(['8453'])
	})

	test('Execution tiers: the JIT counters have the documented names', async () => {
		const code = example(sdkReadme, '### Execution tiers')
		const documented = code.match(/\/\/ \{ (.*) \}/)?.[1]?.split(', ')
		const { exports } = await run(code, { before: imports, after: 'export { stats }' })
		expect(Object.keys(exports.stats).sort()).toEqual([...(documented ?? [])].sort())
	})

	test('Execution tiers: the table lists the real defaults', async () => {
		const { exports } = await run('', {
			before: `${imports}\nusing evm = await GuillotineEvm.create()`,
			after: 'export const options = await evm.getExecutionOptions()',
		})
		const rows = [...sdkReadme.matchAll(/^\| `(\w+)` \| `([\w]+)` \| (?:Tier|Kept|Calls)/gm)]
		expect(rows).toHaveLength(5)
		for (const [, name, value] of rows) {
			const actual = exports.options[name as string]
			expect(typeof actual === 'bigint' ? `${actual}n` : String(actual), name).toBe(value as string)
		}
	})

	test('Parallel block execution: results equal serial execution', async () => {
		const code = example(sdkReadme, '### Parallel block execution')
		const before = `${imports}
const alice = Address.fromHex('0x00000000000000000000000000000000000000a1')
const bob = Address.fromHex('0x00000000000000000000000000000000000000b0')
const carol = Address.fromHex('0x00000000000000000000000000000000000000ca')
const contract = Address.fromHex('0x00000000000000000000000000000000000010c0')
const fee = U256.fromBigInt(10n)
async function prepare(evm: GuillotineEvm) {
	await evm.setBalance(alice, U256.fromBigInt(1_000_000_000n))
	await evm.setBalance(carol, U256.fromBigInt(1_000_000_000n))
	await evm.setCode(contract, Bytes.fromHex('0x600260030160005260206000f3'))
}
using evm = await GuillotineEvm.create({ number: 1n, baseFee: 10n, chainId: 1n })
await prepare(evm)`
		const after = `using serial = await GuillotineEvm.create({ number: 1n, baseFee: 10n, chainId: 1n })
await prepare(serial)
const first = await serial.executeTx({ from: alice, to: bob, nonce: 0n, gasLimit: 21_000n, value: U256.fromBigInt(1n), maxFeePerGas: fee })
const second = await serial.executeTx({ from: carol, to: contract, nonce: 0n, gasLimit: 100_000n, maxFeePerGas: fee })
export const values = {
	parallel: block.results.map((tx) => [tx.success, tx.gasUsed, tx.output.toHex()]),
	serial: [
		[first.success, first.getGasUsed(21_000n), first.output.toHex()],
		[second.success, second.getGasUsed(100_000n), second.output.toHex()],
	],
	bob: (await evm.getBalance(bob)).toBigInt(),
}`
		const { exports, output } = await run(code, { before, after })
		expect(output).toHaveLength(2)
		expect(exports.values.parallel).toEqual(exports.values.serial)
		expect(exports.values.parallel[0][0]).toBe(true)
		expect(exports.values.bob).toBe(1n)
	})
})
