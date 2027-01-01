import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { copyFileSync, existsSync, mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, relative } from 'node:path'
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

test('Node.js accepts equivalent libraryPath values on every create', () => {
	const dir = mkdtempSync(join(tmpdir(), 'guillotine-library-path-'))
	try {
		const addon = join(dir, 'guillotine.node')
		copyFileSync(addonPath, addon)
		const shared = join(dir, 'libguillotine_ffi.so')
		// One process loads one native backend, so each case runs in a fresh process.
		const script = `
			const { sdk, paths } = JSON.parse(process.env.GUILLOTINE_TEST_CASE)
			const { GuillotineEvm } = await import(sdk)
			for (const libraryPath of paths) {
				const evm = await GuillotineEvm.create({}, { libraryPath })
				if (evm.runtime !== 'napi') throw new Error('unexpected runtime ' + evm.runtime)
				evm.dispose()
			}
		`
		const sdk = new URL('../dist/index.js', import.meta.url).href
		for (const paths of [
			[shared, shared],
			[relative(process.cwd(), addon), addon],
		]) {
			execFileSync(process.execPath, ['--input-type=module', '--eval', script], {
				env: { ...process.env, GUILLOTINE_TEST_CASE: JSON.stringify({ sdk, paths }) },
				stdio: 'pipe',
			})
		}
	} finally {
		rmSync(dir, { recursive: true, force: true })
	}
})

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

test('Node.js native Node-API addon E2E: CREATE/CREATE2, DELEGATECALL, STATICCALL, LOG1, REVERT, precompiles, and dispose guard', async () => {
	const evm = await GuillotineEvm.create({ number: 24_000_000n, baseFee: 10n, coinbase })
	try {
		await evm.setBalance(alice, U256.fromBigInt(10_000_000_000n))

		// 1. CREATE deploys counterCode and returns its runtime code at createdAddress
		const initCode = Bytes.fromBytes(
			new Uint8Array([
				0x60, 0x12, 0x60, 0x0c, 0x60, 0x00, 0x39, 0x60, 0x12, 0x60, 0x00, 0xf3,
				...counterCode.toBytes(),
			]),
		)
		const created = await evm.call({
			caller: alice,
			to: Address.zero(),
			value: U256.zero(),
			input: initCode,
			gas: 300_000n,
			callType: CallType.CREATE,
		})
		assert.equal(created.success, true)
		assert.ok(created.createdAddress, 'expected CREATE to return createdAddress')
		const deployedAddr = created.createdAddress
		assert.deepEqual((await evm.getCode(deployedAddr)).toBytes(), counterCode.toBytes())

		// 2. CREATE2 with deterministic salt deploys same contract to a distinct address
		const created2 = await evm.call({
			caller: alice,
			to: Address.zero(),
			value: U256.zero(),
			input: initCode,
			gas: 300_000n,
			callType: CallType.CREATE2,
			salt: U256.fromBigInt(0x1234n),
		})
		assert.equal(created2.success, true)
		assert.ok(created2.createdAddress)
		assert.notEqual(created2.createdAddress.toHex(), deployedAddr.toHex())

		// 3. CALL increments storage; STATICCALL to SSTORE contract fails and preserves storage
		const c1 = await evm.call({
			caller: alice,
			to: deployedAddr,
			value: U256.zero(),
			input: Bytes.empty(),
			gas: 100_000n,
			callType: CallType.CALL,
		})
		assert.equal(c1.success, true)
		assert.equal(U256.fromBytes(c1.output.toBytes()).toBigInt(), 1n)

		const sc = await evm.call({
			caller: alice,
			to: deployedAddr,
			value: U256.zero(),
			input: Bytes.empty(),
			gas: 100_000n,
			callType: CallType.STATICCALL,
		})
		assert.equal(sc.success, false)
		assert.equal((await evm.getStorage(deployedAddr, U256.zero())).toBigInt(), 1n)

		// 4. LOG1 capture & REVERT payload + state rollback
		const loggerAddr = Address.fromHex('0x5000000000000000000000000000000000000005')
		// PUSH1 0x42 PUSH0 MSTORE PUSH1 0xAA PUSH1 32 PUSH0 LOG1 STOP
		await evm.setCode(
			loggerAddr,
			Bytes.fromBytes(new Uint8Array([0x60, 0x42, 0x5f, 0x52, 0x60, 0xaa, 0x60, 0x20, 0x5f, 0xa1, 0x00])),
		)
		const logRes = await evm.call({
			caller: alice,
			to: loggerAddr,
			value: U256.zero(),
			input: Bytes.empty(),
			gas: 100_000n,
		})
		assert.equal(logRes.success, true)
		assert.equal(logRes.logs.length, 1)
		assert.equal(logRes.logs[0].topics.length, 1)
		assert.equal(logRes.logs[0].topics[0].toBigInt(), 0xaan)

		const reverterAddr = Address.fromHex('0x6000000000000000000000000000000000000006')
		// PUSH1 0x99 PUSH0 SSTORE PUSH1 0xde PUSH0 MSTORE PUSH1 32 PUSH0 REVERT
		await evm.setCode(
			reverterAddr,
			Bytes.fromBytes(new Uint8Array([0x60, 0x99, 0x5f, 0x55, 0x60, 0xde, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xfd])),
		)
		const revRes = await evm.call({
			caller: alice,
			to: reverterAddr,
			value: U256.zero(),
			input: Bytes.empty(),
			gas: 100_000n,
		})
		assert.equal(revRes.success, false)
		assert.equal(U256.fromBytes(revRes.output.toBytes()).toBigInt(), 0xden)
		assert.equal((await evm.getStorage(reverterAddr, U256.zero())).toBigInt(), 0n)

		// 5. simulate() does NOT mutate storage
		const sim = await evm.simulate({
			caller: alice,
			to: deployedAddr,
			value: U256.zero(),
			input: Bytes.empty(),
			gas: 100_000n,
		})
		assert.equal(sim.success, true)
		assert.equal(U256.fromBytes(sim.output.toBytes()).toBigInt(), 2n)
		assert.equal((await evm.getStorage(deployedAddr, U256.zero())).toBigInt(), 1n)

		// 6. Precompiles: SHA256 (0x02) and BN254-add (0x06, G + G = 2*G)
		const shaRes = await evm.call({
			caller: alice,
			to: Address.fromHex('0x0000000000000000000000000000000000000002'),
			value: U256.zero(),
			input: Bytes.fromBytes(new TextEncoder().encode('guillotine')),
			gas: 100_000n,
		})
		assert.equal(shaRes.success, true)
		assert.equal(shaRes.output.toBytes().length, 32)

		const bnAddIn = new Uint8Array(128)
		bnAddIn[31] = 1
		bnAddIn[63] = 2
		bnAddIn[95] = 1
		bnAddIn[127] = 2
		const bnRes = await evm.call({
			caller: alice,
			to: Address.fromHex('0x0000000000000000000000000000000000000006'),
			value: U256.zero(),
			input: Bytes.fromBytes(bnAddIn),
			gas: 100_000n,
		})
		assert.equal(bnRes.success, true)
		assert.equal(
			bnRes.output.toHex(),
			'0x030644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd315ed738c0e0a7c92e7845f96b2ae9c0a68a6a449e3538fc7ff3ebf7a5a18a2c4',
		)
	} finally {
		evm.dispose()
	}

	// 7. Disposing twice is a no-op; calling after dispose throws VMNotInitialized
	evm.dispose()
	await assert.rejects(() => evm.getBalance(alice), { type: 'VMNotInitialized' })
})

test('Node-API enumerates and resolves the native chain registry', async () => {
	const { listChains, getChainInfo } = await import('../dist/index.js')
	const evm = await GuillotineEvm.create({ chainId: (1n << 64n) - 1n })
	try {
		assert.equal(await evm.getChainId(), (1n << 64n) - 1n)
	} finally {
		evm.dispose()
	}
	const chains = await listChains()
	assert.ok(chains.length > 0)
	assert.equal(new Set(chains.map((chain) => chain.chainId)).size, chains.length)
	for (const chain of chains) {
		assert.deepEqual(await getChainInfo(chain.name), chain)
		assert.deepEqual(await getChainInfo(chain.chainId), chain)
	}
	assert.equal((await getChainInfo('optimism')).chainId, 10n)
	assert.equal((await getChainInfo('arbitrum')).chainId, 42161n)
	assert.equal((await getChainInfo('robinhood')).chainId, 4663n)
	await assert.rejects(getChainInfo(999_999_999n), /registered/)
	await assert.rejects(getChainInfo('unregistered-chain'), /registered/)
	await assert.rejects(getChainInfo(1n << 64n), /uint64/)
})

test('Node-API chain hosts route Polygon fees, bill Monad upfront, and reject unknown chains', async () => {
	for (const chain of ['polygon', 'monad']) {
		const vm = await GuillotineEvm.create({ number: 90_000_000n, timestamp: 1_800_000_000n, baseFee: 100n, gasLimit: 60_000_000n }, { chain })
		try {
			await vm.setBalance(alice, U256.fromBigInt(1n << 32n))
			const result = await vm.executeChainTx({ from: alice, to: target, gasLimit: 50_000n, gasPrice: U256.fromBigInt(100n) })
			assert.equal(result.success, true)
			assert.equal((await vm.getBalance(alice)).toBigInt(), (1n << 32n) - (chain === 'monad' ? 50_000n : 21_000n) * 100n)
		} finally { vm.dispose() }
	}
	await assert.rejects(GuillotineEvm.create({}, { chain: 999_999_999n }), /registered/)
})

test('Node-API Base metadata reaches L1 and operator fee settlement', async () => {
	const from = Address.fromHex('0x7e5f4552091a69125d5dfcb7b8c2659029395bdf')
	const to = Address.fromHex('0x00000000000000000000000000000000000000c2')
	const vault = Address.fromHex('0x4200000000000000000000000000000000000011')
	const vm = await GuillotineEvm.create({ number: 90_000_000n, timestamp: 1_800_000_000n, baseFee: 100n, coinbase: vault }, { chain: 'base' })
	try {
		await vm.setBalance(from, U256.fromBigInt(10_000_000_000n))
		const tx = { from, to, gasLimit: 50_000n, gasPrice: U256.fromBigInt(103n) }
		await assert.rejects(vm.executeChainTx(tx), /MissingTxEnvelope/)
		const result = await vm.executeChainTx(tx, {
			txEnvelope: new Uint8Array(Buffer.from('f861806782c3509400000000000000000000000000000000000000c2808082422da079be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798a02bf141f48f6d392a50eb4279be11e99106a2d4474b911c930731f8964667fd6e', 'hex')),
			hasL1Context: true, l1BaseFee: 1000n, l1BaseFeeScalar: 1_000_000, operatorFeeConstant: 7n,
		})
		assert.equal(result.success, true)
		assert.equal((await vm.getBalance(vault)).toBigInt(), 63_000n)
		assert.ok((await vm.getBalance(Address.fromHex('0x420000000000000000000000000000000000001a'))).toBigInt() > 0n)
		assert.equal((await vm.getBalance(Address.fromHex('0x420000000000000000000000000000000000001b'))).toBigInt(), 7n)
	} finally { vm.dispose() }
})
