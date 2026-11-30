import { describe, expect, it } from 'bun:test'
import {
	BLOCK_INFO,
	BLOCK_TXS,
	buildBlock,
	COINBASE,
	COUNTER,
	COUNTER_CODE,
	LOGGER,
	readPostState,
	SENDERS,
	seedBlockState,
	TIP,
	TX,
	TX_GAS_LIMIT,
	word,
} from '../../test/block-fixture.js'
import type { Address } from '../primitives/address.js'
import { Bytes } from '../primitives/bytes.js'
import { U256 } from '../primitives/u256.js'
import { type BlockTransactionResult, GuillotineEvm } from './evm.js'

async function blockEvm(options = {}): Promise<GuillotineEvm> {
	const evm = await GuillotineEvm.create(BLOCK_INFO, options)
	await seedBlockState(evm)
	return evm
}

/** The oracle: the same transactions through `executeTx`, one at a time. */
async function executeSerially(evm: GuillotineEvm): Promise<BlockTransactionResult[]> {
	const results: BlockTransactionResult[] = []
	for (const tx of buildBlock()) {
		const result = await evm.executeTx(tx)
		results.push({
			success: result.success,
			gasUsed: tx.gasLimit - result.gasLeft,
			gasLeft: result.gasLeft,
			output: result.output,
			logs: [...result.logs],
			createdAddress: result.createdAddress,
		})
	}
	return results
}

describe('executeBlockParallel', () => {
	it('matches serial executeTx results and post-state with 1 and with 4 workers', async () => {
		using serial = await blockEvm()
		const expected = await executeSerially(serial)
		const expectedState = await readPostState(serial)
		const totalGas = expected.reduce((sum, tx) => sum + tx.gasUsed, 0n)

		for (const threads of [1, 4]) {
			using evm = await blockEvm()
			const block = await evm.executeBlockParallel(buildBlock(), { threads })
			expect(block.threads).toBe(threads)
			expect(block.results).toEqual(expected)
			expect(block.gasUsed).toBe(totalGas)
			expect(block.executions).toBe(BigInt(BLOCK_TXS) + block.reexecutions)
			expect(await readPostState(evm)).toEqual(expectedState)
		}

		// Ethereum semantics of the fixture, not just agreement between the two paths.
		expect(expected.filter((tx) => !tx.success).length).toBe(1)
		const reverted = expected[TX.revert] as BlockTransactionResult
		expect(reverted.success).toBe(false)
		expect(word(reverted.output)).toBe(42n)
		expect(reverted.logs).toEqual([])
		const logged = expected[TX.log] as BlockTransactionResult
		expect(logged.logs.length).toBe(1)
		expect(logged.logs[0]?.address.equals(LOGGER)).toBe(true)
		expect(logged.logs[0]?.topics.map((topic) => topic.toBigInt())).toEqual([0xaan])
		expect(word((expected[TX.firstCounter] as BlockTransactionResult).output)).toBe(1n)
		// A plain value transfer costs the intrinsic 21000 gas.
		expect((expected[0] as BlockTransactionResult).gasUsed).toBe(21_000n)
		expect((expected[0] as BlockTransactionResult).gasLeft).toBe(TX_GAS_LIMIT - 21_000n)
		// The coinbase earns the tip on every unit of gas; the base fee is burned.
		expect(expectedState.balances[SENDERS.length + 1]).toBe(totalGas * TIP)
		expect(expectedState.nonces.reduce((sum, nonce) => sum + nonce, 0n)).toBe(BigInt(BLOCK_TXS))
	})

	it('installs the created contract and lets later calls continue from the block state', async () => {
		using evm = await blockEvm({ enableJit: true, enableColdTier0: true, jitHotThreshold: 1 })
		using plain = await blockEvm()
		const block = await evm.executeBlockParallel(buildBlock(), { threads: 4 })
		expect(block.results).toEqual((await plain.executeBlockParallel(buildBlock(), { threads: 2 })).results)

		const created = block.results[TX.create]?.createdAddress as Address
		expect(created).not.toBeNull()
		expect((await evm.getCode(created)).toBytes()).toEqual(COUNTER_CODE)

		const counter = (await readPostState(evm)).counter
		expect(counter).toBeGreaterThanOrEqual(3n)
		const next = await evm.call({
			caller: SENDERS[0] as Address,
			to: COUNTER,
			value: U256.zero(),
			input: Bytes.empty(),
			gas: 100_000n,
		})
		expect(next.success).toBe(true)
		expect(word(next.output)).toBe(counter + 1n)
	})

	it('rejects an invalid block with its transaction index and leaves the state unchanged', async () => {
		using evm = await blockEvm()
		const before = await readPostState(evm)
		const txs = buildBlock()
		// Transaction 2 is the second one of sender 0: its nonce must be 1.
		txs[2] = { ...(txs[2] as (typeof txs)[number]), nonce: 7n }
		await expect(evm.executeBlockParallel(txs, { threads: 4 })).rejects.toMatchObject({
			type: 'ExecutionFailed',
			message: expect.stringMatching(/transaction 2: NonceMismatch/),
		})
		expect(await readPostState(evm)).toEqual(before)
		expect((await evm.getBalance(COINBASE)).toBigInt()).toBe(0n)

		// The handle still executes the valid block afterwards.
		const block = await evm.executeBlockParallel(buildBlock(), { threads: 3 })
		expect(block.results.length).toBe(BLOCK_TXS)
	})

	it('accepts an empty block and validates the thread count', async () => {
		using evm = await blockEvm()
		const empty = await evm.executeBlockParallel([], { threads: 8 })
		expect(empty.results).toEqual([])
		expect(empty.gasUsed).toBe(0n)
		for (const threads of [0, -1, 257, 1.5, Number.NaN]) {
			await expect(evm.executeBlockParallel(buildBlock(), { threads })).rejects.toMatchObject({ type: 'InvalidValue' })
		}
	})

	it('refuses transaction types that carry lists and non-Osaka EVMs', async () => {
		using evm = await blockEvm()
		const [first] = buildBlock()
		const blob = { ...(first as NonNullable<typeof first>), txType: 3 }
		await expect(evm.executeBlockParallel([blob])).rejects.toMatchObject({ type: 'UnsupportedOperation' })

		using shanghai = await GuillotineEvm.create(BLOCK_INFO, { hardfork: 'shanghai' })
		await expect(shanghai.executeBlockParallel(buildBlock())).rejects.toMatchObject({
			type: 'ExecutionFailed',
			message: expect.stringContaining('Osaka'),
		})
	})

	it('throws once the EVM is closed', async () => {
		const evm = await blockEvm()
		evm.dispose()
		await expect(evm.executeBlockParallel(buildBlock())).rejects.toMatchObject({ type: 'VMNotInitialized' })
		await expect(evm.getExecutionOptions()).rejects.toMatchObject({ type: 'VMNotInitialized' })
	})
})
