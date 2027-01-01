// Does Guillotine work on this machine? Run it next to an installed @tevm/guillotine:
//
//   npm install <tarball>
//   node check-platform.mjs
//
// Prints one JSON line and exits with 1 if any answer is wrong. This is the check to run on
// Windows, Alpine, Windows on Arm and other hosts that the experiment could not reach.
import { pathToFileURL } from 'node:url'
import { createRequire } from 'node:module'
import { join } from 'node:path'

const started = performance.now()
const entry = process.argv[2]
	? pathToFileURL(process.argv[2]).href
	: pathToFileURL(createRequire(join(process.cwd(), 'x.js')).resolve('@tevm/guillotine')).href
const report = { platform: `${process.platform}-${process.arch}`, host: process.versions.bun ? `bun ${process.versions.bun}` : `node ${process.version}`, ok: false }
try {
	const { Address, Bytes, GuillotineEvm, U256 } = await import(entry)
	const evm = await GuillotineEvm.create({ number: 1n })
	const caller = Address.fromHex(`0x${'11'.repeat(20)}`)
	const to = Address.fromHex(`0x${'22'.repeat(20)}`)
	const call = async (code, gas = 16_000_000n) => {
		await evm.setCode(to, Bytes.fromBytes(new Uint8Array(Buffer.from(code, 'hex'))))
		const result = await evm.call({ caller, to, value: U256.zero(), input: Bytes.empty(), gas })
		if (!result.success) return `failed: ${result.errorMessage}`
		return `${result.success}:${Buffer.from(result.output.toBytes()).toString('hex').replace(/^0+/, '')}`
	}
	// 2 + 3; keccak-256 of 32 zero bytes; a loop of 100,000 rounds; sha-256 of nothing.
	const add = await call('600260030160005260206000f3')
	report.firstResultMs = Math.round(performance.now() - started)
	const answers = {
		add,
		keccak: await call('60205f205f5260205ff3'),
		loop: await call('63000186a05b600190038060055760015f5260205ff3'),
		sha256: await call('60205f5f5f60025afa5060205ff3'),
	}
	const expected = {
		add: 'true:5',
		keccak: 'true:290decd9548b62a8d60345a988386fc84ba6bc95484008f6362f93160ef3e563',
		loop: 'true:1',
		sha256: 'true:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
	}
	report.runtime = evm.runtime
	report.wrong = Object.keys(expected).filter((name) => answers[name] !== expected[name]).map((name) => `${name}: ${answers[name]}`)
	report.ok = report.wrong.length === 0
	evm.dispose()
} catch (error) {
	report.error = String(error.message ?? error).split('\n')[0]
	report.cause = error.cause ? String(error.cause.message ?? error.cause).split('\n')[0] : undefined
}
console.log(JSON.stringify(report))
process.exitCode = report.ok ? 0 : 1
