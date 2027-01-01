/** The fixture chain, built and later used as a second opinion with ethereumjs. */
import { Common, Hardfork, Mainnet } from '@ethereumjs/common'
import { createEVM } from '@ethereumjs/evm'
import { SimpleStateManager } from '@ethereumjs/statemanager'
import { Account, Address, createAddressFromString } from '@ethereumjs/util'
import solc from 'solc'
import { type Block, bytes, type Call, type Hex, hex, word } from '../src/native.ts'

export interface State {
	accounts: Record<Hex, { balance: Hex; nonce: Hex; code: Hex }>
	/** Keyed by address, then by 32-byte slot. */
	slots: Record<Hex, Record<Hex, Hex>>
}

type Contract = { bytecode: Hex; selectors: Record<string, string> }

async function compile(): Promise<Record<string, Contract>> {
	const input = {
		language: 'Solidity',
		sources: { 'contracts.sol': { content: await Bun.file(new URL('./contracts.sol', import.meta.url)).text() } },
		settings: {
			evmVersion: 'cancun',
			optimizer: { enabled: true, runs: 200 },
			outputSelection: { '*': { '*': ['evm.bytecode.object', 'evm.methodIdentifiers'] } },
		},
	}
	const output = JSON.parse(solc.compile(JSON.stringify(input)))
	const errors = (output.errors ?? []).filter((e: { severity: string }) => e.severity === 'error')
	if (errors.length > 0) throw new Error(errors.map((e: { formattedMessage: string }) => e.formattedMessage).join('\n'))
	return Object.fromEntries(
		Object.entries<any>(output.contracts['contracts.sol']).map(([name, c]) => [
			name,
			{ bytecode: `0x${c.evm.bytecode.object}`, selectors: c.evm.methodIdentifiers },
		]),
	)
}

type Arg = bigint | number | Hex | Hex[]

/** ABI encoding for static words and address arrays, which is all the fixture uses. */
function encode(args: Arg[]): string {
	const toWord = (a: bigint | number | Hex) => hex(word(BigInt(a))).slice(2)
	let head = ''
	let tail = ''
	for (const a of args) {
		if (!Array.isArray(a)) {
			head += toWord(a)
			continue
		}
		head += toWord(args.length * 32 + tail.length / 2)
		tail += toWord(a.length) + a.map(toWord).join('')
	}
	return head + tail
}

const ADMIN = createAddressFromString(`0x${'ad'.repeat(20)}`)
export const TOKENS = 8
export const USERS = 60

export function user(i: number): Hex {
	return `0x${(0x1000_0000 + i).toString(16).padStart(40, 'a')}` as Hex
}

export async function createWorld() {
	const contracts = await compile()
	const state = new SimpleStateManager()
	const common = new Common({ chain: Mainnet, hardfork: Hardfork.Cancun })
	const evm = await createEVM({ common, stateManager: state })
	await state.putAccount(ADMIN, new Account(1n))

	const data = (name: string, method: string, args: Arg[]): Hex => {
		const contract = contracts[name] as Contract
		const signature = Object.keys(contract.selectors).find((s) => s.startsWith(`${method}(`))
		if (!signature) throw new Error(`${name} has no method ${method}`)
		return `0x${contract.selectors[signature]}${encode(args)}`
	}
	const run = async (to: Address | undefined, input: Hex, from = ADMIN, value = 0n) => {
		const result = await evm.runCall({
			caller: from,
			origin: from,
			to,
			data: bytes(input),
			gasLimit: 30_000_000n,
			value,
		})
		evm.journal.cleanup()
		return result
	}
	const must = async (to: Hex | undefined, input: Hex) => {
		const result = await run(to && createAddressFromString(to), input)
		if (result.execResult.exceptionError) throw new Error(`Fixture call failed: ${hex(result.execResult.returnValue)}`)
		return result
	}
	const deploy = async (name: string, args: Arg[] = []) => {
		const { createdAddress } = await must(undefined, `${contracts[name]?.bytecode as Hex}${encode(args)}` as Hex)
		if (!createdAddress) throw new Error(`${name} was not created`)
		return createdAddress.toString() as Hex
	}
	const proxied = async (implementation: Hex) => deploy('Proxy', [implementation])

	const tokenCode = await deploy('Token')
	const poolCode = await deploy('Pool')
	const registry = await deploy('Registry')
	const router = await deploy('Router', [registry])
	const market = await proxied(await deploy('Market'))
	const adverse = await deploy('Adverse')
	const tokens: Hex[] = []
	const feeds: Hex[] = []
	const pools: Hex[] = []
	for (let i = 0; i < TOKENS; i++) {
		tokens.push(await proxied(tokenCode))
		feeds.push(await deploy('Feed'))
		await must(feeds[i], data('Feed', 'push', [100 + i]))
		await must(market, data('Market', 'list', [tokens[i] as Hex, feeds[i] as Hex, 8000]))
	}
	for (let i = 0; i + 1 < TOKENS; i++) {
		const [a, b] = [tokens[i] as Hex, tokens[i + 1] as Hex]
		const pool = await proxied(poolCode)
		pools.push(pool)
		await must(registry, data('Registry', 'set', [a, b, pool]))
		await must(pool, data('Pool', 'init', [registry, a, b, 10n ** 24n, 2n * 10n ** 24n]))
		await must(a, data('Token', 'mint', [pool, 10n ** 24n]))
		await must(b, data('Token', 'mint', [pool, 2n * 10n ** 24n]))
	}
	for (let i = 0; i < USERS; i++) {
		const from = createAddressFromString(user(i))
		await state.putAccount(from, new Account(1n, 10n ** 18n))
		for (const token of tokens) {
			await must(token, data('Token', 'mint', [user(i), 10n ** 21n]))
			await run(createAddressFromString(token), data('Token', 'approve', [router, 10n ** 30n]), from)
		}
		await must(market, data('Market', 'open', [user(i), tokens, 10n ** 18n, 10n ** 18n]))
	}
	await must(adverse, data('Adverse', 'link', [64]))

	const swap = (from: number, first = 0, hops = 3, amount = 10n ** 18n, min = 0n): Call => ({
		from: user(from),
		to: router,
		data: data('Router', 'swap', [tokens.slice(first, first + hops + 1), amount, min]),
	})
	return {
		calls: {
			swap,
			health: (of: number): Call => ({ from: user(of), to: market, data: data('Market', 'health', [user(of)]) }),
			adverse: (method: string, args: Arg[] = []): Call => ({
				from: user(0),
				to: adverse,
				data: data('Adverse', method, args),
			}),
			balance: (of: number, token: number): Call => ({
				from: user(of),
				to: tokens[token] as Hex,
				data: data('Token', 'balanceOf', [user(of)]),
			}),
		},
		tokens,
		pools,
		market,
		adverse,
		registry,
		contracts,
		/** Change the chain the way one busy block does: trades move reserves, feeds update. */
		async nextBlock(): Promise<void> {
			for (let i = 0; i + 1 < TOKENS; i++) {
				const call = swap(USERS - 1, i, 1, 10n ** 19n)
				const result = await run(createAddressFromString(call.to), call.data as Hex, createAddressFromString(call.from))
				if (result.execResult.exceptionError) throw new Error('Fixture trade failed')
			}
			for (const [i, feed] of feeds.entries()) await must(feed, data('Feed', 'push', [101 + i]))
		},
		upgradeTokens: async (): Promise<void> => {
			// A new implementation address behind token 0: every guess through the proxy is now wrong.
			const next = await deploy('Token')
			const slot = bytes('0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc', 32)
			await state.putStorage(createAddressFromString(tokens[0] as Hex), slot, bytes(next, 20))
		},
		async snapshot(): Promise<State> {
			const out: State = { accounts: {}, slots: {} }
			for (const [address, account] of state.accountStack[0] as Map<Hex, Account | undefined>) {
				if (!account) continue
				const code = await state.getCode(createAddressFromString(address))
				out.accounts[address] = {
					balance: `0x${account.balance.toString(16)}`,
					nonce: `0x${account.nonce.toString(16)}`,
					code: hex(code),
				}
			}
			for (const [key, value] of state.storageStack[0] as Map<string, Uint8Array>) {
				const [address, slot] = key.split('_') as [Hex, Hex]
				out.slots[address] ??= {}
				;(out.slots[address] as Record<Hex, Hex>)[slot] = hex(word(BigInt(value.length ? hex(value) : 0)))
			}
			return out
		},
		/** The result of a bundle according to ethereumjs. State is restored afterwards. */
		async reference(calls: Call[], block: Block) {
			await state.checkpoint()
			try {
				const results = []
				for (const call of calls) {
					const from = createAddressFromString(call.from)
					const { execResult } = await evm.runCall({
						caller: from,
						origin: from,
						to: createAddressFromString(call.to),
						data: bytes(call.data ?? '0x'),
						value: call.value ?? 0n,
						gasLimit: call.gas ?? 10_000_000n,
						block: { header: { ...evmHeader(block) } } as never,
					})
					evm.journal.cleanup()
					results.push({
						success: execResult.exceptionError === undefined,
						output: hex(execResult.returnValue),
						logs: execResult.exceptionError
							? []
							: (execResult.logs ?? []).map(([address, topics, body]) => ({
									address: hex(address),
									topics: topics.map(hex),
									data: hex(body),
								})),
					})
				}
				return results
			} finally {
				await state.revert()
			}
		},
	}
}

function evmHeader(b: Block) {
	return {
		number: b.number,
		timestamp: b.timestamp,
		coinbase: new Address(new Uint8Array(20)),
		difficulty: 0n,
		prevRandao: new Uint8Array(32),
		gasLimit: b.gasLimit ?? 30_000_000n,
		baseFeePerGas: b.baseFee ?? 0n,
		getBlobGasPrice: () => 1n,
	}
}

export type World = Awaited<ReturnType<typeof createWorld>>

export function block(number: bigint): Block {
	return { number, hash: hex(word(0xb10c_0000n + number)), timestamp: 1_700_000_000n + number * 12n }
}
