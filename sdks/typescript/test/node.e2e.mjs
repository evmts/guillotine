import assert from 'node:assert/strict'
import { existsSync } from 'node:fs'
import { dirname, join } from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'
import { Address, Bytes, CallType, GuillotineEvm, U256 } from '../dist/index.js'

const here = dirname(fileURLToPath(import.meta.url))
const addonPath =
	process.env.GUILLOTINE_NAPI_PATH || join(here, '..', '..', '..', 'zig-out', 'lib', 'guillotine.node')
assert.ok(existsSync(addonPath), `missing Node-API addon at ${addonPath}; run \`zig build napi\` first`)
process.env.GUILLOTINE_NAPI_PATH = addonPath

const alice = Address.fromHex('0x1000000000000000000000000000000000000001')
const target = Address.fromHex('0x2000000000000000000000000000000000000002')
const coinbase = Address.fromHex('0x3000000000000000000000000000000000000003')

test('Node.js native Node-API addon executes bytecode, state, and simulate', async () => {
	assert.equal(typeof globalThis.Bun, 'undefined', 'expected to run under Node.js, not Bun')
	const evm = await GuillotineEvm.create({ number: 50n, baseFee: 10n, coinbase })
	try {
		assert.equal(evm.runtime, 'napi')
		// PUSH1 20; PUSH1 22; ADD; PUSH1 0; MSTORE; PUSH1 32; PUSH1 0; RETURN => 42
		const code = Bytes.fromBytes(
			new Uint8Array([0x60, 0x14, 0x60, 0x16, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3]),
		)
		await evm.setCode(target, code)
		assert.deepEqual((await evm.getCode(target)).toBytes(), code.toBytes())

		await evm.setBalance(alice, U256.fromBigInt(1_000_000_000n))
		assert.equal((await evm.getBalance(alice)).toBigInt(), 1_000_000_000n)

		await evm.setStorage(target, U256.fromBigInt(7n), U256.fromBigInt(99n))
		assert.equal((await evm.getStorage(target, U256.fromBigInt(7n))).toBigInt(), 99n)

		const res = await evm.call({
			caller: alice,
			to: target,
			value: U256.zero(),
			input: Bytes.empty(),
			gas: 100_000n,
			callType: CallType.CALL,
		})
		assert.equal(res.success, true)
		assert.equal(U256.fromBytes(res.output.toBytes()).toBigInt(), 42n)

		const sim = await evm.simulate({
			caller: alice,
			to: target,
			value: U256.zero(),
			input: Bytes.empty(),
			gas: 100_000n,
		})
		assert.equal(sim.success, true)
		assert.equal(U256.fromBytes(sim.output.toBytes()).toBigInt(), 42n)
	} finally {
		evm.dispose()
	}
})

test('Node.js native Node-API addon supports setBlockInfo, executeTx, callTracer, and hardforks', async () => {
	const evm = await GuillotineEvm.create({ number: 1n, baseFee: 10n, coinbase }, { callTracer: true })
	try {
		assert.equal(evm.callTracer, true)
		// NUMBER; PUSH1 0; MSTORE; PUSH1 32; PUSH1 0; RETURN
		await evm.setCode(target, Bytes.fromBytes(new Uint8Array([0x43, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3])))
		await evm.setBlockInfo({ number: 123456n, baseFee: 10n, coinbase })
		await evm.setBalance(alice, U256.fromBigInt(1_000_000_000n))

		const tx = await evm.executeTx({
			from: alice,
			to: target,
			nonce: 0n,
			gasLimit: 100_000n,
			maxFeePerGas: U256.fromBigInt(20n),
			maxPriorityFeePerGas: U256.fromBigInt(5n),
		})
		assert.equal(tx.success, true)
		assert.equal(U256.fromBytes(tx.output.toBytes()).toBigInt(), 123456n)
		assert.equal(await evm.getNonce(alice), 1n)
		assert.ok(tx.traceJson && tx.traceJson.includes('"type":"CALL"'))
	} finally {
		evm.dispose()
	}

	const shanghai = await GuillotineEvm.create({}, { hardfork: 'shanghai' })
	try {
		// TSTORE should fail on Shanghai
		await shanghai.setCode(target, Bytes.fromBytes(new Uint8Array([0x60, 0x01, 0x60, 0x00, 0x5d, 0x00])))
		const res = await shanghai.call({
			caller: alice,
			to: target,
			value: U256.zero(),
			input: Bytes.empty(),
			gas: 100_000n,
		})
		assert.equal(res.success, false)
	} finally {
		shanghai.dispose()
	}
})

// PUSH1 0 SLOAD PUSH1 1 ADD DUP1 PUSH1 0 SSTORE PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN
const counterCode = Bytes.fromBytes(
	new Uint8Array([
		0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x80, 0x60, 0x00, 0x55, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
	]),
)

test('Node.js native Node-API addon selects execution tiers and reports JIT counters', async () => {
	const defaults = await GuillotineEvm.create()
	try {
		assert.deepEqual(await defaults.getExecutionOptions(), {
			enableColdTier0: true,
			coldTier0OsrGas: 50_000n,
			enableJit: false,
			jitHotThreshold: 2,
			enableFusion: true,
		})
		assert.equal(await defaults.getJitStats(), null)
	} finally {
		defaults.dispose()
	}

	const jitSupported = await GuillotineEvm.jitSupported()
	const evm = await GuillotineEvm.create({}, { enableJit: true, enableColdTier0: true, jitHotThreshold: 1 })
	try {
		const options = await evm.getExecutionOptions()
		assert.equal(options.enableJit, jitSupported)
		assert.equal(options.enableColdTier0, true)
		await evm.setCode(target, counterCode)
		for (let i = 1n; i <= 3n; i++) {
			const res = await evm.call({ caller: alice, to: target, value: U256.zero(), input: Bytes.empty(), gas: 100_000n })
			assert.equal(res.success, true)
			assert.equal(U256.fromBytes(res.output.toBytes()).toBigInt(), i)
		}
		const stats = await evm.getJitStats()
		if (jitSupported) {
			// A threshold of 1 compiles on first use: all three calls run natively.
			assert.deepEqual(stats, { nativeFrames: 3n, interpretedFrames: 0n, unhashedFrames: 0n, compileFailures: 0n })
		} else {
			assert.equal(stats, null)
		}
	} finally {
		evm.dispose()
	}

	await assert.rejects(GuillotineEvm.create({}, { coldTier0OsrGas: 1n }), { type: 'VMCreationFailed' })
})

test('Node.js native Node-API addon executes a parallel block like serial executeTx', async () => {
	const bob = Address.fromHex('0x4000000000000000000000000000000000000004')
	const block = { number: 7n, baseFee: 10n, coinbase }
	const fee = { maxFeePerGas: U256.fromBigInt(20n), maxPriorityFeePerGas: U256.fromBigInt(2n) }
	const txs = () => [
		{ from: alice, to: bob, nonce: 0n, gasLimit: 100_000n, value: U256.fromBigInt(1000n), ...fee },
		{ from: bob, to: target, nonce: 0n, gasLimit: 100_000n, ...fee },
		{ from: alice, to: target, nonce: 1n, gasLimit: 100_000n, ...fee },
		{ from: bob, to: target, nonce: 1n, gasLimit: 100_000n, ...fee },
	]
	const seed = async (evm) => {
		await evm.setBalance(alice, U256.fromBigInt(1_000_000_000n))
		await evm.setBalance(bob, U256.fromBigInt(1_000_000_000n))
		await evm.setCode(target, counterCode)
	}
	const state = async (evm) => [
		(await evm.getBalance(alice)).toBigInt(),
		(await evm.getBalance(bob)).toBigInt(),
		(await evm.getBalance(coinbase)).toBigInt(),
		await evm.getNonce(alice),
		await evm.getNonce(bob),
		(await evm.getStorage(target, U256.zero())).toBigInt(),
	]

	const serial = await GuillotineEvm.create(block)
	const expected = []
	let expectedState
	try {
		await seed(serial)
		for (const tx of txs()) {
			const res = await serial.executeTx(tx)
			expected.push({ success: res.success, gasLeft: res.gasLeft, output: res.output.toHex() })
		}
		expectedState = await state(serial)
	} finally {
		serial.dispose()
	}
	assert.equal(expectedState[5], 3n)

	for (const threads of [1, 4]) {
		const evm = await GuillotineEvm.create(block)
		try {
			await seed(evm)
			const result = await evm.executeBlockParallel(txs(), { threads })
			assert.equal(result.threads, threads)
			assert.deepEqual(
				result.results.map((tx) => ({ success: tx.success, gasLeft: tx.gasLeft, output: tx.output.toHex() })),
				expected,
			)
			assert.equal(
				result.gasUsed,
				result.results.reduce((sum, tx) => sum + tx.gasUsed, 0n),
			)
			assert.deepEqual(await state(evm), expectedState)

			const before = await state(evm)
			const invalid = txs().map((tx, index) => ({ ...tx, nonce: index === 1 ? 9n : tx.nonce + 2n }))
			await assert.rejects(evm.executeBlockParallel(invalid, { threads }), {
				type: 'ExecutionFailed',
				message: /transaction 1: NonceMismatch/,
			})
			assert.deepEqual(await state(evm), before)
		} finally {
			evm.dispose()
		}
	}
})
