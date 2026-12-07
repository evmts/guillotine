import { Bytes } from './primitives/bytes.js'
import { describe, expect, test } from 'bun:test'
import { getChainInfo, listChains } from './chains.js'

describe('native chain registry', () => {
	test('enumerates unique entries and roundtrips every ID and name', async () => {
		const chains = await listChains()
		expect(chains.length).toBeGreaterThan(0)
		expect(new Set(chains.map((chain) => chain.chainId)).size).toBe(chains.length)
		for (const chain of chains) {
			expect(await getChainInfo(chain.name)).toEqual(chain)
			expect(await getChainInfo(chain.chainId)).toEqual(chain)
			expect(chain.isSupported).toBe(true)
		}
	})
	test('decodes chain caps and resolves aliases', async () => {
		expect((await getChainInfo('polygon')).maxBytecodeSize).toBe(32768)
		expect((await getChainInfo('optimism')).chainId).toBe(10n)
		expect(await getChainInfo('op_mainnet')).toEqual(await getChainInfo(10n))
		expect((await getChainInfo('arbitrum')).chainId).toBe(42161n)
		expect((await getChainInfo('robinhood')).chainId).toBe(4663n)
	})
	test('rejects unregistered IDs, names, and uint64 overflow', async () => {
		for (const chain of [999_999_999n, 'unregistered-chain', '', 'base\0extra', -1n, 1n << 64n]) {
			await expect(getChainInfo(chain)).rejects.toThrow()
		}
	})
})

import { GuillotineEvm } from './evm/evm.js'
import { Address } from './primitives/address.js'
import { U256 } from './primitives/u256.js'

const sender = Address.fromHex('0x00000000000000000000000000000000000000c1')
const receiver = Address.fromHex('0x00000000000000000000000000000000000000c2')

describe('chain consensus execution', () => {
	test('Polygon credits BurntContract and Monad bills the full gas limit', async () => {
		for (const chain of ['polygon', 'monad'] as const) {
			using vm = await GuillotineEvm.create({ number: 90_000_000n, timestamp: 1_800_000_000n, baseFee: 100n, gasLimit: 60_000_000n }, { chain })
			await vm.setBalance(sender, U256.fromBigInt(1n << 32n))
			const result = await vm.executeChainTx({ from: sender, to: receiver, gasLimit: 50_000n, gasPrice: U256.fromBigInt(100n) })
			expect(result.success).toBe(true)
			const billed = chain === 'monad' ? 50_000n : 21_000n
			expect((await vm.getBalance(sender)).toBigInt()).toBe((1n << 32n) - billed * 100n)
			if (chain === 'polygon') {
				const info = await getChainInfo(chain)
				expect((await vm.getBalance(Address.fromBytes(info.baseFeeCollector))).toBigInt()).toBe(2_100_000n)
			}
		}
	})
	test('Base requires the wire envelope and settles L1 and operator fees into vaults', async () => {
		const sender = Address.fromHex('0x7e5f4552091a69125d5dfcb7b8c2659029395bdf')
		const vault = Address.fromHex('0x4200000000000000000000000000000000000011')
		using vm = await GuillotineEvm.create({ number: 90_000_000n, timestamp: 1_800_000_000n, baseFee: 100n, coinbase: vault }, { chain: 'base' })
		await vm.setBalance(sender, U256.fromBigInt(10_000_000_000n))
		const tx = { from: sender, to: receiver, gasLimit: 50_000n, gasPrice: U256.fromBigInt(103n) }
		await expect(vm.executeChainTx(tx)).rejects.toThrow('MissingTxEnvelope')
		const result = await vm.executeChainTx(tx, { txEnvelope: new Uint8Array(Buffer.from('f861806782c3509400000000000000000000000000000000000000c2808082422da079be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798a02bf141f48f6d392a50eb4279be11e99106a2d4474b911c930731f8964667fd6e', 'hex')), hasL1Context: true,
			l1BaseFee: 1000n, l1BaseFeeScalar: 1_000_000, operatorFeeConstant: 7n })
		expect(result.success).toBe(true)
		expect((await vm.getBalance(vault)).toBigInt()).toBe(63_000n)
		expect((await vm.getBalance(Address.fromHex('0x4200000000000000000000000000000000000019'))).toBigInt()).toBe(2_100_000n)
		expect((await vm.getBalance(Address.fromHex('0x420000000000000000000000000000000000001a'))).toBigInt()).toBeGreaterThan(0n)
		expect((await vm.getBalance(Address.fromHex('0x420000000000000000000000000000000000001b'))).toBigInt()).toBe(7n)
	})
	test('Base message calls warm stateful native precompiles', async () => {
		using vm = await GuillotineEvm.create({}, { chain: 'base' })
		await vm.setCode(receiver, Bytes.fromHex('0x738453000000000000000000000000000000000001315000'))
		const result = await vm.simulate({ caller: sender, to: receiver, gas: 100_000n, value: U256.zero(), input: Bytes.empty() })
		expect(result.success).toBe(true)
		expect(result.gasLeft).toBe(78_895n)
	})
	test('chain creation rejects unknown IDs', async () => {
		await expect(GuillotineEvm.create({}, { chain: 999_999_999n })).rejects.toThrow('registered')
	})
})
