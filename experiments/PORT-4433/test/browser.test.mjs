// The portable build in a real browser: page and worker, no bundler, no special headers.
//
//   PACKAGE=<dir from build-js.ts> NOBLE=<node_modules/@noble/hashes> node --test test/browser.test.mjs
//
// Needs Playwright with Chromium.
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { existsSync, readFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { createRequire } from 'node:module'
import { extname, join, normalize, resolve } from 'node:path'
import test from 'node:test'
import { forward, hashing, hex, loop, precompiles, recurse } from './cases.mjs'

const { chromium } = createRequire(import.meta.url)('playwright')
const { PACKAGE, NOBLE } = process.env
assert.ok(PACKAGE && NOBLE, 'set PACKAGE and NOBLE')
const TYPES = { '.js': 'text/javascript', '.wasm': 'application/wasm', '.html': 'text/html' }
const page = `<!doctype html><script type="importmap">{"imports":{"@noble/hashes/sha3":"/noble/esm/sha3.js","@noble/hashes/utils":"/noble/esm/utils.js","@noble/hashes/crypto":"/noble/esm/crypto.js"}}</script>`

const server = createServer((request, response) => {
	const path = normalize(decodeURIComponent(new URL(request.url, 'http://x').pathname))
	if (path === '/') return response.setHeader('content-type', 'text/html').end(page)
	const file = path.startsWith('/noble/') ? join(resolve(NOBLE), path.slice(7)) : join(resolve(PACKAGE), 'dist', path)
	if (!existsSync(file)) return response.writeHead(404).end()
	response.setHeader('content-type', TYPES[extname(file)] ?? 'application/octet-stream').end(readFileSync(file))
})
await new Promise((done) => server.listen(0, '127.0.0.1', done))
const browser = await chromium.launch()
test.after(async () => {
	await browser.close()
	server.close()
})
const open = async () => {
	const tab = await browser.newPage()
	await tab.goto(`http://127.0.0.1:${server.address().port}/`)
	await tab.evaluate(async () => {
		const started = performance.now()
		const { Address, Bytes, GuillotineEvm, U256 } = await import('/portable.js')
		const bytes = (text) => Bytes.fromBytes(Uint8Array.from(text.match(/../g) ?? [], (pair) => Number.parseInt(pair, 16)))
		window.newEvm = () => GuillotineEvm.create({ number: 1n }, { hardfork: 'prague' })
		window.call = async (evm, code, input = '', gas = '2000000000') => {
			const to = Address.fromHex(`0x${'22'.padStart(40, '0')}`)
			await evm.setCode(to, bytes(code))
			const result = await evm.call({ caller: Address.fromHex(`0x${'11'.padStart(40, '0')}`), to, value: U256.zero(), input: bytes(input), gas: BigInt(gas) })
			if (!result.success) throw new Error(`the call failed: ${result.errorMessage}`)
			return { success: result.success, output: result.output.toHex(), runtime: evm.runtime }
		}
		window.evm = await window.newEvm()
		window.firstResult = (await window.call(window.evm, '5f5ff3'), performance.now() - started)
	})
	return tab
}

test('Chromium runs contracts and every precompile', async (t) => {
	const tab = await open()
	t.diagnostic(`first result after ${(await tab.evaluate(() => window.firstResult)).toFixed(0)} ms, Chromium ${browser.version()}`)
	const call = (code, input = new Uint8Array(0)) => tab.evaluate(([c, i]) => window.call(window.evm, c, i), [hex(code), hex(input)])
	const add = await call([0x60, 2, 0x60, 3, 0x01, 0x5f, 0x52, 0x60, 32, 0x5f, 0xf3])
	assert.deepEqual([add.runtime, BigInt(add.output)], ['wasm', 5n])
	assert.equal((await call(loop(1_000_000))).success, true)
	assert.equal((await call(hashing(1000))).success, true)
	for (const { name, address, input, out } of precompiles((data) => createHash('sha256').update(data).digest())) {
		const result = await call(forward(address, out), input)
		assert.equal(BigInt(result.output.slice(0, 66)), 1n, name)
	}
})

test('a deep call stack in a page either works or fails with a clear error, and the page survives', async (t) => {
	const tab = await open()
	const depth = async (frames) => tab.evaluate(async ([code, input]) => {
		const evm = await window.newEvm()
		try {
			return Number(BigInt((await window.call(evm, code, input)).output))
		} catch (error) {
			return error.message
		}
	}, [hex(recurse(0x22)), frames.toString(16).padStart(64, '0')])
	assert.equal(await depth(100), 100)
	const deepest = await depth(1100)
	t.diagnostic(`1100 nested calls: ${deepest}`)
	assert.ok(deepest > 700 || /host stack is too small/.test(deepest), String(deepest))
	assert.equal(await depth(100), 100)
})
