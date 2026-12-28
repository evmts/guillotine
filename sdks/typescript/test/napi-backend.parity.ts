// Node-API addon check under Bun: `bun test ./test/napi-backend.parity.ts` (or
// `bun run test:napi`) after `zig build napi`. It is not part of `bun test`, which
// runs the SDK on `libguillotine_ffi`: one process loads one native backend, and this
// file makes that backend `guillotine.node`. The Node.js run of the addon is
// `npm run test:node`.
import { describe, expect, it } from 'bun:test'
import { existsSync } from 'node:fs'
import { join } from 'node:path'
import { type BlockTransactionResult, type CreateOptions, GuillotineEvm } from '../src/evm/evm.js'
import { Address } from '../src/primitives/address.js'
import { Bytes } from '../src/primitives/bytes.js'
import { U256 } from '../src/primitives/u256.js'
import {
	BLOCK_INFO,
	BLOCK_TXS,
	buildBlock,
	LOOP_CODE,
	readPostState,
	SENDERS,
	seedBlockState,
	TIP,
	TX,
	word,
} from './block-fixture.js'

const addon =
	process.env.GUILLOTINE_NAPI_PATH || join(import.meta.dir, '..', '..', '..', 'zig-out', 'lib', 'guillotine.node')
if (!existsSync(addon)) {
	throw new Error(`missing ${addon}; run \`zig build napi\` from the repository root first`)
}

function create(block = {}, options: CreateOptions = {}): Promise<GuillotineEvm> {
	return GuillotineEvm.create(block, { ...options, libraryPath: addon })
}

describe('Node-API addon: execution tiers and parallel blocks', () => {
	it('loads guillotine.node as the native backend', async () => {
		using evm = await create()
		expect(evm.runtime).toBe('napi')
		expect(await evm.getExecutionOptions()).toEqual({
			enableColdTier0: true,
			coldTier0OsrGas: 50_000n,
			enableJit: false,
			jitHotThreshold: 2,
			enableFusion: true,
		})
		expect(await evm.getJitStats()).toBeNull()
	})

	it('returns the same loop results for all 8 tier combinations', async () => {
		const contract = Address.fromHex('0x0000000000000000000000000000000000001010')
		const caller = Address.fromHex('0x00000000000000000000000000000000000000a0')
		const runLoop = async (evm: GuillotineEvm) => {
			await evm.setCode(contract, Bytes.fromBytes(LOOP_CODE))
			const calls: { gasLeft: bigint; output: bigint }[] = []
			for (let i = 0; i < 6; i++) {
				const result = await evm.call({
					caller,
					to: contract,
					value: U256.zero(),
					input: Bytes.empty(),
					gas: 1_000_000n,
				})
				expect(result.success).toBe(true)
				calls.push({ gasLeft: result.gasLeft, output: word(result.output) })
			}
			return calls
		}
		using reference = await create()
		const expected = await runLoop(reference)
		expect(expected.map((call) => call.output)).toEqual([1n, 2n, 3n, 4n, 5n, 6n])

		const jitSupported = await GuillotineEvm.jitSupported(addon)
		for (let bits = 0; bits < 8; bits++) {
			const requested = {
				enableFusion: (bits & 1) !== 0,
				enableColdTier0: (bits & 2) !== 0,
				enableJit: (bits & 4) !== 0,
				jitHotThreshold: 3,
			}
			using evm = await create({}, requested)
			const effective = await evm.getExecutionOptions()
			expect(effective.enableFusion).toBe(requested.enableFusion)
			expect(effective.enableColdTier0).toBe(requested.enableColdTier0)
			expect(effective.enableJit).toBe(requested.enableJit && jitSupported)
			expect(await runLoop(evm)).toEqual(expected)
			const stats = await evm.getJitStats()
			if (effective.enableJit) {
				expect(stats).toEqual({ nativeFrames: 4n, interpretedFrames: 2n, unhashedFrames: 0n, compileFailures: 0n })
			} else {
				expect(stats).toBeNull()
			}
		}
		await expect(create({}, { coldTier0OsrGas: 1n })).rejects.toMatchObject({ type: 'VMCreationFailed' })
	})

	it('executes a parallel block like serial executeTx, with 1 and with 4 workers', async () => {
		using serial = await create(BLOCK_INFO)
		await seedBlockState(serial)
		const expected: BlockTransactionResult[] = []
		for (const tx of buildBlock()) {
			const result = await serial.executeTx(tx)
			expected.push({
				success: result.success,
				gasUsed: tx.gasLimit - result.gasLeft,
				gasLeft: result.gasLeft,
				output: result.output,
				logs: [...result.logs],
				createdAddress: result.createdAddress,
			})
		}
		const expectedState = await readPostState(serial)
		const totalGas = expected.reduce((sum, tx) => sum + tx.gasUsed, 0n)
		expect(expectedState.balances[SENDERS.length + 1]).toBe(totalGas * TIP)
		expect(word((expected[TX.revert] as BlockTransactionResult).output)).toBe(42n)
		expect((expected[TX.log] as BlockTransactionResult).logs.length).toBe(1)
		expect((expected[TX.create] as BlockTransactionResult).createdAddress).not.toBeNull()

		for (const threads of [1, 4]) {
			using evm = await create(BLOCK_INFO)
			await seedBlockState(evm)
			const block = await evm.executeBlockParallel(buildBlock(), { threads })
			expect(block.threads).toBe(threads)
			expect(block.results).toEqual(expected)
			expect(block.gasUsed).toBe(totalGas)
			expect(await readPostState(evm)).toEqual(expectedState)
		}
	})

	it('rejects an invalid block and an empty block is valid', async () => {
		using evm = await create(BLOCK_INFO)
		await seedBlockState(evm)
		const before = await readPostState(evm)
		const txs = buildBlock()
		txs[2] = { ...(txs[2] as (typeof txs)[number]), nonce: 7n }
		await expect(evm.executeBlockParallel(txs, { threads: 4 })).rejects.toMatchObject({
			type: 'ExecutionFailed',
			message: expect.stringMatching(/transaction 2: NonceMismatch/),
		})
		expect(await readPostState(evm)).toEqual(before)
		expect((await evm.executeBlockParallel([], { threads: 2 })).results).toEqual([])
		expect((await evm.executeBlockParallel(buildBlock(), { threads: 2 })).results.length).toBe(BLOCK_TXS)
	})
})
