// Which engine a user gets, and what they are told, on hosts that lack native code.
//
//   PACKAGE=<dir from build-js.ts> node --test test/loader.test.mjs
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { cpSync, mkdirSync, mkdtempSync, readFileSync, renameSync, symlinkSync, writeFileSync } from 'node:fs'
import { join, resolve } from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'

assert.ok(process.env.PACKAGE && process.env.WORK, 'set PACKAGE, and WORK to a directory for temporary installs')
const cases = new URL('./cases.mjs', import.meta.url).href
const check = fileURLToPath(new URL('../scripts/check-platform.mjs', import.meta.url))
mkdirSync(process.env.WORK, { recursive: true })

/** A fresh node_modules with the package, plus the given fake native package. */
function install(native) {
	const dir = mkdtempSync(join(resolve(process.env.WORK), 'install-'))
	const modules = join(dir, 'node_modules')
	const target = join(modules, '@tevm/guillotine')
	const engine = join('dist', 'guillotine.wasm')
	cpSync(process.env.PACKAGE, target, { recursive: true, filter: (path) => !path.endsWith(engine) })
	symlinkSync(resolve(process.env.PACKAGE, engine), join(target, engine)) // 20 MB, so not copied
	if (process.env.NOBLE) cpSync(process.env.NOBLE, join(modules, '@noble/hashes'), { recursive: true })
	if (native !== undefined) {
		const name = `@tevm/guillotine-${{ win32: 'win32-x64-msvc', darwin: `darwin-${process.arch}` }[process.platform] ?? `linux-${process.arch}-gnu`}`
		mkdirSync(join(modules, name), { recursive: true })
		writeFileSync(join(modules, name, 'package.json'), JSON.stringify({ name, version: '0.1.1', exports: { './guillotine.node': './guillotine.node', './package.json': './package.json' } }))
		writeFileSync(join(modules, name, 'guillotine.node'), native)
	}
	return dir
}
function run(dir, env = {}) {
	const { GUILLOTINE_NAPI_PATH: _, GUILLOTINE_LIB_PATH: __, GUILLOTINE_BACKEND: ___, ...clean } = process.env
	const child = spawnSync(process.execPath, [check], { cwd: dir, env: { ...clean, ...env }, encoding: 'utf8' })
	return { status: child.status, report: JSON.parse(child.stdout), stderr: child.stderr }
}

test('without a native package the WebAssembly engine answers, silently', () => {
	const { status, report, stderr } = run(install())
	assert.deepEqual([status, report.runtime, report.ok, stderr], [0, 'wasm', true, ''])
})

test('a native package that does not load gives a warning and correct answers', () => {
	const { status, report, stderr } = run(install('not a shared library'))
	assert.deepEqual([status, report.runtime, report.ok], [0, 'wasm', true])
	assert.match(stderr, /GuillotineWarning: .*does not load on this host.*slower WebAssembly engine/s)
})

test('an explicit native path never falls back', () => {
	const dir = install()
	for (const env of [{ GUILLOTINE_NAPI_PATH: join(dir, 'missing.node') }, { GUILLOTINE_BACKEND: 'native' }]) {
		const { status, report } = run(dir, env)
		assert.equal(status, 1)
		assert.equal(report.runtime, undefined)
		assert.ok(report.error)
	}
})

test('a damaged engine file is an error, not a wrong answer', () => {
	const damage = {
		truncated: (bytes) => bytes.subarray(0, 1_000_000),
		'not wasm': () => Buffer.from('<!doctype html>'),
		empty: () => Buffer.alloc(0),
	}
	for (const [name, change] of Object.entries(damage)) {
		const dir = install()
		const file = join(dir, 'node_modules/@tevm/guillotine/dist/guillotine.wasm')
		const damaged = `${file}.damaged`
		writeFileSync(damaged, change(readFileSync(file)))
		renameSync(damaged, file) // replaces the link, not the package's own file
		const { status, report } = run(dir)
		assert.equal(status, 1, name)
		assert.match(report.error, /Cannot load the WebAssembly engine/, name)
	}
})

test('a host stack that is too small stops the engine loudly, and a new EVM works', () => {
	const script = `
		import { GuillotineEvm, Address, Bytes, U256 } from '@tevm/guillotine'
		import { recurse } from ${JSON.stringify(cases)}
		const to = Address.fromHex('0x' + '22'.padStart(40, '0'))
		const open = async () => {
			const evm = await GuillotineEvm.create({ number: 1n }, { hardfork: 'prague' })
			await evm.setCode(to, Bytes.fromBytes(new Uint8Array(recurse(0x22))))
			return evm
		}
		const depth = async (evm, frames) => {
			const input = new Uint8Array(32)
			new DataView(input.buffer).setUint32(28, frames)
			try {
				const result = await evm.call({ caller: Address.zero(), to, value: U256.zero(), input: Bytes.fromBytes(input), gas: 2_000_000_000n })
				return Number(BigInt(result.output.toHex()))
			} catch (error) {
				return [error.message, error.cause?.message].join(' ')
			}
		}
		const [first, sibling] = [await open(), await open()]
		console.log(JSON.stringify([await depth(first, 10), await depth(first, 1100), await depth(sibling, 10), await depth(await open(), 10)]))`
	const child = spawnSync(process.execPath, ['--stack-size=250', '--input-type=module', '-e', script], { cwd: install(), encoding: 'utf8' })
	// This test failed once in about 30 runs, for a reason not found, so it reports all it has.
	const seen = `status ${child.status}, signal ${child.signal}, stdout ${child.stdout}, stderr ${child.stderr}`
	assert.equal(child.status, 0, seen)
	const [shallow, deep, sibling, fresh] = JSON.parse(child.stdout)
	assert.deepEqual([shallow, fresh], [10, 10], seen)
	assert.match(String(deep), /host stack is too small/, seen)
	assert.match(String(sibling), /All open EVMs are lost/, seen)
})
