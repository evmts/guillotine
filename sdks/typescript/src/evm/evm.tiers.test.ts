import { describe, expect, it } from 'bun:test'
import { LOOP_CODE, LOOP_STATIC_GAS, word } from '../../test/block-fixture.js'
import { Address } from '../primitives/address.js'
import { Bytes } from '../primitives/bytes.js'
import { U256 } from '../primitives/u256.js'
import { type CreateOptions, GuillotineEvm } from './evm.js'

// Not 0x10: addresses up to 0x11 are precompiles on Osaka.
const contract = Address.fromHex('0x0000000000000000000000000000000000001010')
const caller = Address.fromHex('0x00000000000000000000000000000000000000a0')
const GAS = 1_000_000n
const CALLS = 6

interface LoopCall {
	success: boolean
	gasLeft: bigint
	output: bigint
}

/** Call the loop contract CALLS times: the first call is cold, later ones are cached or hot. */
async function runLoop(evm: GuillotineEvm): Promise<LoopCall[]> {
	await evm.setCode(contract, Bytes.fromBytes(LOOP_CODE))
	const calls: LoopCall[] = []
	for (let i = 0; i < CALLS; i++) {
		const result = await evm.call({ caller, to: contract, value: U256.zero(), input: Bytes.empty(), gas: GAS })
		calls.push({ success: result.success, gasLeft: result.gasLeft, output: word(result.output) })
	}
	return calls
}

describe('execution tier options', () => {
	it('reports the default tiers of GuillotineEvm.create', async () => {
		using evm = await GuillotineEvm.create()
		expect(await evm.getExecutionOptions()).toEqual({
			enableColdTier0: true,
			coldTier0OsrGas: 50_000n,
			enableJit: false,
			jitHotThreshold: 2,
			enableFusion: true,
		})
		expect(await evm.getJitStats()).toBeNull()
	})

	it('reports Tier 0 off on a tracing EVM, whose tracer follows Tier 1 schedules', async () => {
		using evm = await GuillotineEvm.create({}, { tracing: true })
		const options = await evm.getExecutionOptions()
		expect(options.enableColdTier0).toBe(false)
		expect(options.enableJit).toBe(false)
	})

	it('returns the same results and gas for all 8 tier combinations', async () => {
		using reference = await GuillotineEvm.create()
		const expected = await runLoop(reference)
		expected.forEach((call, i) => {
			expect(call.success).toBe(true)
			// The contract increments slot 0 once per call and returns it.
			expect(call.output).toBe(BigInt(i + 1))
			expect(call.gasLeft).toBeLessThan(GAS - LOOP_STATIC_GAS)
		})

		const jitSupported = await GuillotineEvm.jitSupported()
		let nativeEvms = 0
		for (const enableFusion of [true, false]) {
			for (const enableColdTier0 of [true, false]) {
				for (const enableJit of [true, false]) {
					const requested: CreateOptions = { enableFusion, enableColdTier0, enableJit, jitHotThreshold: 3 }
					using evm = await GuillotineEvm.create({}, requested)
					const effective = await evm.getExecutionOptions()
					expect(effective.enableFusion).toBe(enableFusion)
					expect(effective.enableColdTier0).toBe(enableColdTier0)
					expect(effective.enableJit).toBe(enableJit && jitSupported)

					expect(await runLoop(evm)).toEqual(expected)

					const stats = await evm.getJitStats()
					if (!effective.enableJit) {
						expect(stats).toBeNull()
						continue
					}
					expect(effective.jitHotThreshold).toBe(3)
					// Calls 1 and 2 are below the threshold of 3; calls 3 to 6 run natively.
					expect(stats).toEqual({
						nativeFrames: BigInt(CALLS - 2),
						interpretedFrames: 2n,
						unhashedFrames: 0n,
						compileFailures: 0n,
					})
					nativeEvms++
				}
			}
		}
		expect(nativeEvms).toBe(jitSupported ? 4 : 0)
	})

	it('rejects a Tier 0 promotion threshold the library is not built with', async () => {
		await expect(GuillotineEvm.create({}, { coldTier0OsrGas: 1n })).rejects.toMatchObject({
			type: 'VMCreationFailed',
			message: expect.stringContaining('cold_tier0_osr_gas'),
		})
		// Its default is accepted, and it is not read at all without Tier 0.
		using defaults = await GuillotineEvm.create({}, { coldTier0OsrGas: 50_000n })
		expect((await defaults.getExecutionOptions()).coldTier0OsrGas).toBe(50_000n)
		using warm = await GuillotineEvm.create({}, { enableColdTier0: false, coldTier0OsrGas: 1n })
		expect((await warm.getExecutionOptions()).enableColdTier0).toBe(false)
	})

	it('validates option values before native code', async () => {
		for (const jitHotThreshold of [-1, 1.5, 2 ** 32, Number.NaN]) {
			await expect(GuillotineEvm.create({}, { enableJit: true, jitHotThreshold })).rejects.toMatchObject({
				type: 'InvalidValue',
			})
		}
		await expect(GuillotineEvm.create({}, { coldTier0OsrGas: -1n })).rejects.toMatchObject({ type: 'InvalidValue' })
	})

	it('refuses execution options together with tracing, callTracer or hardfork', async () => {
		const conflicts: CreateOptions[] = [
			{ enableJit: true, tracing: true },
			{ enableFusion: false, callTracer: true },
			{ enableColdTier0: false, hardfork: 'cancun' },
		]
		for (const options of conflicts) {
			await expect(GuillotineEvm.create({}, options)).rejects.toMatchObject({ type: 'UnsupportedOperation' })
		}
	})
})
