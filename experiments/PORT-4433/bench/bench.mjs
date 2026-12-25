// Native and WebAssembly engines on identical input, through the same SDK bundle.
//
//   GUILLOTINE_NAPI_PATH=<guillotine.node> node bench/bench.mjs <package-dir> [samples]
//
// Every sample is a new process, and the engines take turns, so machine noise hits both.
import { execFileSync } from 'node:child_process'
import { loadavg } from 'node:os'
import { resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { hashing, hex, loop, precompiles, forward } from '../test/cases.mjs'
import { createHash } from 'node:crypto'

const [dir, samples = '15', child] = process.argv.slice(2)

if (child) {
	const start = performance.now()
	const sdk = await import(pathToFileURL(resolve(dir, 'dist/index.js')).href)
	const evm = await sdk.GuillotineEvm.create({ number: 1n }, { hardfork: 'prague' }) // Osaka caps the gas of one call
	const address = (n) => sdk.Address.fromHex(`0x${n.toString(16).padStart(40, '0')}`)
	const to = address(0x22)
	let expected
	const call = async (code, input = new Uint8Array(0)) => {
		if (code) await evm.setCode(to, sdk.Bytes.fromBytes(new Uint8Array(code)))
		const result = await evm.call({ caller: address(0x11), to, value: sdk.U256.zero(), input: sdk.Bytes.fromBytes(input), gas: 2_000_000_000n })
		if (!result.success) throw new Error('the benchmark call failed')
		return hex(result.output.toBytes())
	}
	const answers = [await call(loop(1))]
	const out = { runtime: evm.runtime, 'first result': performance.now() - start }
	const time = async (name, count, run) => {
		answers.push(await run()) // warm-up, also checks the answer
		const begin = performance.now()
		for (let i = 0; i < count; i++) await run()
		out[name] = (performance.now() - begin) / count
	}
	const p = Object.fromEntries(precompiles((b) => createHash('sha256').update(b).digest()).map((c) => [c.name, c]))
	await call(loop(1))
	await time('small call', 2000, () => call())
	await call(loop(1_000_000))
	await time('arithmetic loop, 1M rounds', 3, () => call())
	await call(hashing(20_000))
	await time('keccak of 1 KiB, 20k times', 3, () => call())
	for (const name of ['ecrecover', 'bn254 pairing', 'kzg point evaluation']) {
		await call(forward(p[name].address, p[name].out), p[name].input)
		await time(name, 20, () => call(undefined, p[name].input))
	}
	out.answers = createHash('sha256').update(answers.join()).digest('hex')
	console.log(JSON.stringify(out))
} else {
	const self = fileURLToPath(import.meta.url)
	const runs = { native: [], wasm: [] }
	const load = [loadavg()[0]]
	for (let i = 0; i < Number(samples) * 2; i++) {
		const backend = (i + (i >> 1)) % 2 ? 'wasm' : 'native'
		const text = execFileSync(process.execPath, [self, dir, '1', 'child'], { env: { ...process.env, GUILLOTINE_BACKEND: backend } })
		runs[backend].push(JSON.parse(text))
	}
	load.push(loadavg()[0])
	const answers = new Set(Object.values(runs).flat().map((run) => run.answers))
	if (answers.size !== 1) throw new Error('the engines returned different answers')
	const spread = (list) => {
		const sorted = list.toSorted((a, b) => a - b)
		const q = (f) => sorted[Math.min(sorted.length - 1, Math.floor(f * sorted.length))]
		return { median: q(0.5), p10: q(0.1), p90: q(0.9) }
	}
	console.log(`node ${process.version}, ${samples} processes per engine, load average ${load.map((l) => l.toFixed(2)).join(' to ')}, ms`)
	for (const name of Object.keys(runs.native[0]).filter((key) => !['runtime', 'answers'].includes(key))) {
		const [n, w] = [runs.native, runs.wasm].map((list) => spread(list.map((run) => run[name])))
		const show = (s) => `${s.median.toFixed(3)} (${s.p10.toFixed(3)} to ${s.p90.toFixed(3)})`
		console.log(`${name.padEnd(28)} native ${show(n).padEnd(32)} wasm ${show(w).padEnd(32)} wasm/native ${(w.median / n.median).toFixed(2)}`)
	}
}
