// The WebAssembly engine must return what the native engine returns, through the same SDK.
//
//   GUILLOTINE_NAPI_PATH=<guillotine.node> PACKAGE=<dir from build-js.ts> node --test test/parity.test.mjs
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { resolve } from 'node:path'
import test from 'node:test'
import { pathToFileURL } from 'node:url'
import { forward, hashing, hex, loop, precompiles, program, random, recurse } from './cases.mjs'

assert.ok(process.env.GUILLOTINE_NAPI_PATH && process.env.PACKAGE, 'set GUILLOTINE_NAPI_PATH and PACKAGE')
const from = (file) => import(pathToFileURL(resolve(process.env.PACKAGE, 'dist', file)).href)
const native = await from('index.js')
const wasm = await from('portable.js')
const PROGRAMS = Number(process.env.PROGRAMS ?? 3000)
const SEED = Number(process.env.SEED ?? 4433)

const at = (sdk, n) => sdk.Address.fromHex(`0x${n.toString(16).padStart(40, '0')}`)
const block = (sdk) => ({ number: 23_000_000n, timestamp: 1_760_000_000n, baseFee: 7n, gasLimit: 60_000_000n, coinbase: at(sdk, 0xcb), chainId: 1n })
/** Plain data: byte classes become hex, so results of two bundles compare by value. */
const plain = (value) => {
	if (value === null || typeof value !== 'object') return value
	if (value instanceof Uint8Array) return hex(value)
	if (typeof value.toBytes === 'function') return hex(value.toBytes())
	if (Array.isArray(value)) return value.map(plain)
	return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, plain(item)]))
}
const attempt = async (run) => {
	try {
		return plain(await run())
	} catch (error) {
		return { type: error.type, message: error.message }
	}
}
/** Run `scenario` on both engines and compare everything it returns. */
async function same(scenario, label) {
	const expected = await scenario(native)
	assert.deepEqual(await scenario(wasm), expected, label)
	return expected
}
/** Call `use` with a new EVM and dispose it. (`using` needs Node.js 24.) */
async function withEvm(sdk, options, use) {
	const evm = await sdk.GuillotineEvm.create(block(sdk), options)
	try {
		assert.equal(evm.runtime, sdk === native ? 'napi' : 'wasm')
		return await use(evm)
	} finally {
		evm.dispose()
	}
}
const run = (sdk, evm, code, { input = new Uint8Array(0), gas = 1_000_000n, callType = 0, value = 0n } = {}) =>
	attempt(async () => {
		if (callType < 4) await evm.setCode(at(sdk, 0x22), sdk.Bytes.fromBytes(new Uint8Array(code)))
		return evm.call({
			caller: at(sdk, 0x11),
			to: at(sdk, 0x22),
			value: sdk.U256.fromBigInt(value),
			input: sdk.Bytes.fromBytes(callType < 4 ? input : new Uint8Array(code)),
			gas,
			callType,
		})
	})

test('every precompile accepts valid input and agrees on damaged input', async () => {
	const cases = precompiles((bytes) => createHash('sha256').update(bytes).digest())
	for (const { name, address, input, out } of cases) {
		const damaged = input.slice()
		damaged[damaged.length - 1] ^= 1
		for (const [kind, bytes] of [['valid', input], ['damaged', damaged], ['short', input.slice(0, -1)], ['empty', input.slice(0, 0)]]) {
			const result = await same((sdk) => withEvm(sdk, {}, (evm) => run(sdk, evm, forward(address, out), { input: bytes })), `${name}, ${kind} input`)
			assert.equal(result.success, true, name)
			// Without this, two engines that both reject everything would agree.
			if (kind === 'valid') {
				assert.equal(BigInt(`0x${result.output.slice(0, 64)}`), 1n, `${name} rejected valid input`)
				assert.match(result.output.slice(64), /[1-9a-f]/, `${name} returned zeros`)
			}
		}
	}
})

test('random programs', async () => {
	const rng = random(SEED)
	const seen = { success: 0, failed: 0, logs: 0, created: 0, storage: 0 }
	for (let i = 0; i < PROGRAMS; i++) {
		const code = program(rng)
		const input = rng.bytes(rng.int(0, 96))
		const callType = rng.pick([0, 0, 0, 0, 1, 2, 3, 4])
		const gas = BigInt(rng.pick([25_000, 100_000, 1_000_000, 1_000_000]))
		const options = { hardfork: rng.pick(['shanghai', 'cancun', 'prague', 'osaka']) }
		const result = await same((sdk) => withEvm(sdk, options, async (evm) => {
			await evm.setBalance(at(sdk, 0x11), sdk.U256.fromBigInt(10n ** 18n))
			await evm.setNonce(at(sdk, 0x11), 3n)
			for (let slot = 0n; slot < 4n; slot++) await evm.setStorage(at(sdk, 0x22), sdk.U256.fromBigInt(slot), sdk.U256.fromBigInt(slot * 1000n + 7n))
			await evm.setCode(at(sdk, 0x33), sdk.Bytes.fromBytes(new Uint8Array(forward(4, 32))))
			const call = await run(sdk, evm, code, { input, gas, callType, value: BigInt(i % 3) * (callType === 0 ? 1n : 0n) })
			const slots = []
			for (let slot = 0n; slot < 8n; slot++) slots.push(plain(await evm.getStorage(at(sdk, 0x22), sdk.U256.fromBigInt(slot))))
			return { call, slots, balance: plain(await evm.getBalance(at(sdk, 0x22))), nonce: await evm.getNonce(at(sdk, 0x11)), code: plain(await evm.getCode(at(sdk, 0x33))) }
		}), `program ${i} of seed ${SEED}: ${hex(code)}`)
		if (result.call.success) seen.success++
		else seen.failed++
		if (result.call.logs?.length) seen.logs++
		if (result.call.createdAddress) seen.created++
		if (result.slots.some((slot, i) => BigInt(`0x${slot}`) !== (i < 4 ? BigInt(i) * 1000n + 7n : 0n))) seen.storage++
	}
	console.log(`# ${PROGRAMS} programs, seed ${SEED}: ${JSON.stringify(seen)}`)
	for (const [kind, count] of Object.entries(seen)) assert.ok(count > PROGRAMS / 200, `only ${count} programs with ${kind}`)
})

test('long loops, tracing, chains and state survive between calls', async () => {
	// Osaka caps a transaction at 2^24 gas, so the long runs use the rules before it.
	const loops = await same((sdk) => withEvm(sdk, { hardfork: 'prague' }, async (evm) => [
		await run(sdk, evm, loop(2_000_000), { gas: 10n ** 9n }),
		await run(sdk, evm, hashing(2000), { gas: 10n ** 9n }),
	]), 'loops')
	for (const result of loops) assert.equal(result.success, true)
	const traced = await same((sdk) => withEvm(sdk, { tracing: true }, (evm) => run(sdk, evm, loop(5))), 'trace')
	assert.ok(JSON.parse(traced.traceJson).structLogs.length > 50)
	await same(async (sdk) => plain(await sdk.listChains()), 'chains')
	await same((sdk) => withEvm(sdk, {}, async (evm) => {
		const bad = await attempt(() => evm.executeTx({ from: at(sdk, 0x11), to: at(sdk, 0x22), nonce: 5n, gasLimit: 21_000n }))
		await evm.setBalance(at(sdk, 0x11), sdk.U256.fromBigInt(10n ** 18n))
		const price = sdk.U256.fromBigInt(9n)
		const good = await attempt(() => evm.executeTx({ from: at(sdk, 0x11), to: at(sdk, 0x22), nonce: 0n, gasLimit: 21_000n, gasPrice: price }))
		return { bad, good, coinbase: plain(await evm.getBalance(at(sdk, 0xcb))) }
	}), 'transactions')
})

test('the deepest call stack that gas can buy', async () => {
	const result = await same((sdk) => withEvm(sdk, { hardfork: 'prague' }, (evm) => {
		const input = new Uint8Array(32)
		new DataView(input.buffer).setUint32(28, 1100)
		return run(sdk, evm, recurse(0x22), { input, gas: 2_000_000_000n })
	}), 'depth')
	assert.equal(result.success, true)
	// The engine caps a frame near 2^31 gas and each call passes on 63/64, so gas runs out first.
	console.log(`# ${BigInt(`0x${result.output}`)} nested frames`)
	assert.ok(BigInt(`0x${result.output}`) > 700n)
})

/** RLP of a list of byte strings, each shorter than 56 bytes. */
function rlpList(items) {
	const body = items.flatMap((item) => (item.length === 1 && item[0] < 0x80 ? [...item] : [0x80 + item.length, ...item]))
	return body.length < 56 ? [0xc0 + body.length, ...body] : [0xf8, body.length, ...body]
}

test('rollup transactions carry their chain context', async () => {
	const seen = await same((sdk) => withEvm(sdk, { chain: 'base' }, async (evm) => {
		const [sender, to] = [at(sdk, 0x11), at(sdk, 0x22)]
		const balance = async () => plain(await evm.getBalance(sender))
		const tx = { from: sender, to, gasLimit: 200_000n, value: sdk.U256.fromBigInt(5n) }
		const sourceHash = new Uint8Array(32).fill(7)
		const mint = 10n ** 18n
		const fields = [sourceHash, sender.toBytes(), to.toBytes(), Buffer.from(mint.toString(16).padStart(16, '0'), 'hex'), [5], [3, 13, 64], [], []]
		const deposit = { isDeposit: true, mint, sourceHash, txEnvelope: new Uint8Array([0x7e, ...rlpList(fields)]) }
		const out = { deposit: await attempt(() => evm.executeTx({ ...tx, gasPrice: sdk.U256.zero() }, deposit)), balances: [await balance()], signed: [] }
		const fees = { hasL1Context: true, l1BaseFee: 30_000_000_000n, l1BlobBaseFee: 7n, l1BaseFeeScalar: 5227, l1BlobBaseFeeScalar: 1_014_213, operatorFeeScalar: 3, operatorFeeConstant: 11n, daFootprintGasScalar: 400 }
		for (const length of [0, 110, 900]) {
			// Only the type byte and the compressed size matter here: they set the L1 fee.
			const txEnvelope = random(length).bytes(length).map((byte, i) => (i === 0 ? 0xf8 : byte))
			out.signed.push(await attempt(() => evm.executeTx({ ...tx, gasPrice: sdk.U256.fromBigInt(9n) }, { ...fees, txEnvelope })))
			out.balances.push(await balance())
		}
		return out
	}), 'base')
	const [minted, , short, long] = seen.balances.map((balance) => BigInt(`0x${balance}`))
	console.log(`# base: deposit ${seen.deposit.success ?? seen.deposit.message}, fees ${minted - short} and ${short - long} wei`)
	assert.equal(seen.deposit.success, true, 'the deposit must run')
	assert.match(seen.signed[0].message, /MissingTxEnvelope/)
	assert.deepEqual([seen.signed[1].success, seen.signed[2].success], [true, true], 'the signed transactions must run')
	assert.ok(short - long > minted - short, 'a longer envelope must cost more')
})

test('a block gives the same results, apart from the thread count', async () => {
	const runBlock = (sdk) => withEvm(sdk, {}, async (evm) => {
		const senders = [0x101, 0x102, 0x103, 0x104]
		for (const sender of senders) await evm.setBalance(at(sdk, sender), sdk.U256.fromBigInt(10n ** 18n))
		// Every call reads and writes slot 0, so transactions conflict with each other.
		await evm.setCode(at(sdk, 0x22), sdk.Bytes.fromBytes(new Uint8Array([0x5f, 0x54, 0x60, 1, 0x01, 0x80, 0x5f, 0x55, 0x5f, 0x52, 0x60, 32, 0x5f, 0xa0, 0x60, 32, 0x5f, 0xf3])))
		const txs = Array.from({ length: 40 }, (_, i) => ({
			from: at(sdk, senders[i % 4]),
			to: i % 7 === 6 ? null : at(sdk, 0x22),
			nonce: BigInt(i >> 2),
			gasLimit: 150_000n,
			gasPrice: sdk.U256.fromBigInt(9n),
			input: sdk.Bytes.fromBytes(new Uint8Array(i % 7 === 6 ? [0x5f, 0x5f, 0xf3] : [i])),
		}))
		const block = await evm.executeBlockParallel(txs, { threads: 4 })
		return { threads: block.threads, results: plain(block.results), gasUsed: block.gasUsed, counter: plain(await evm.getStorage(at(sdk, 0x22), sdk.U256.zero())) }
	})
	const [expected, actual] = [await runBlock(native), await runBlock(wasm)]
	assert.deepEqual([expected.threads, actual.threads], [4, 1])
	assert.deepEqual({ ...actual, threads: 0 }, { ...expected, threads: 0 })
	assert.equal(BigInt(`0x${expected.counter}`), 35n)
	assert.equal(expected.results.filter((result) => result.createdAddress).length, 5)
})
