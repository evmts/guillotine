import { afterAll, beforeAll, beforeEach, expect, test } from 'bun:test'
import { Address, Bytes, GuillotineEvm, U256 } from '@tevm/guillotine'
import { BlockingFork } from '../fixture/blocking.ts'
import { type FixtureNode, startNode } from '../fixture/node.ts'
import { block, createWorld, type State, user, type World } from '../fixture/world.ts'
import { Fork } from '../src/fork.ts'
import { type Call, type CallResult, Engine } from '../src/native.ts'
import { type Key, RpcSource, type StateSource, type Value } from '../src/rpc.ts'

let world: World
let node: FixtureNode
let first: State
const engine = new Engine()
const at = block(100n)

beforeAll(async () => {
	world = await createWorld()
	node = await startNode()
	first = await world.snapshot()
	await node.add(at.hash, first)
}, 60_000)
afterAll(() => node[Symbol.dispose]())
beforeEach(async () => {
	await node.stats()
})

const plain = (results: CallResult[]) => results.map(({ success, output, logs }) => ({ success, output, logs }))
const fork = (source: StateSource = new RpcSource(node.url)) => new Fork(source, at, engine)
const blocking = async (calls: Call[], where = at) => {
	using f = await BlockingFork.create(node.url, where, engine)
	return { results: f.simulate(calls), rounds: f.rounds }
}

const cases: Record<string, () => Call[]> = {
	'3-hop swap': () => [world.calls.swap(1)],
	'7-hop swap': () => [world.calls.swap(2, 0, 7)],
	'swap that reverts at the last check': () => [world.calls.swap(3, 0, 3, 10n ** 18n, 10n ** 30n)],
	'lending health over 8 assets': () => [world.calls.health(4)],
	'swap, then health, then the reverse trade': () => [
		world.calls.swap(5),
		world.calls.health(5),
		world.calls.swap(5, 2, 2),
	],
	'reads inside a reverted call': () => [world.calls.adverse('swallow')],
	'a guess that burns all gas': () => [world.calls.adverse('spin')],
	'pointer chase': () => [world.calls.adverse('chase', [40])],
	'an address with no account': () => [{ from: user(1), to: `0x${'77'.repeat(20)}`, value: 5n }],
	'a transfer the sender cannot pay': () => [{ from: user(1), to: user(2), value: 10n ** 30n }],
}

for (const [name, calls] of Object.entries(cases)) {
	test(`${name}: same result as blocking reads and as ethereumjs, in no more round trips`, async () => {
		using f = fork()
		const { results, stats } = await f.simulate([{ calls: calls() }])
		const slow = await blocking(calls())
		expect(results[0]).toEqual(slow.results)
		expect(stats.rounds).toBeLessThanOrEqual(slow.rounds)
		expect(plain(results[0] as CallResult[])).toEqual(await world.reference(calls(), at))
	})
}

test('the same result, gas included, as the published SDK with all state copied in', async () => {
	using evm = await GuillotineEvm.create({ number: at.number, timestamp: at.timestamp })
	for (const [address, account] of Object.entries(first.accounts)) {
		const a = Address.fromHex(address)
		await evm.setBalance(a, U256.fromBigInt(BigInt(account.balance)))
		await evm.setNonce(a, BigInt(account.nonce))
		if (account.code !== '0x') await evm.setCode(a, Bytes.fromHex(account.code))
	}
	for (const [address, slots] of Object.entries(first.slots)) {
		for (const [slot, value] of Object.entries(slots)) {
			await evm.setStorage(Address.fromHex(address), U256.fromBigInt(BigInt(slot)), U256.fromBigInt(BigInt(value)))
		}
	}
	const call = world.calls.swap(1)
	const gas = 10_000_000n
	const expected = await evm.call({
		caller: Address.fromHex(call.from),
		to: Address.fromHex(call.to),
		value: U256.zero(),
		input: Bytes.fromHex(call.data as string),
		gas,
	})
	using f = fork()
	const result = (await f.simulate([{ calls: [call] }])).results[0]?.[0] as CallResult
	expect(result.success).toBe(true)
	expect(result.output).toBe(expected.output.toHex() as `0x${string}`)
	expect(result.gasUsed).toBe(expected.getGasUsed(gas))
})

test('after a new block, known and unseen users finish in two round trips with that block’s state', async () => {
	const later = await createWorld()
	await later.nextBlock()
	const next = block(101n)
	await node.add(next.hash, await later.snapshot())
	using f = fork()
	const before = await f.simulate([{ calls: [world.calls.swap(1)] }, { calls: [world.calls.health(1)] }])
	f.advance(next)
	const bundles = [1, 7, 8, 9].flatMap((u) => [{ calls: [world.calls.swap(u)] }, { calls: [world.calls.health(u)] }])
	const { results, stats } = await f.simulate(bundles)
	for (const [i, b] of bundles.entries()) {
		expect(results[i]).toEqual((await blocking(b.calls, next)).results)
		expect(plain(results[i] as CallResult[])).toEqual(await later.reference(b.calls, next))
	}
	expect(results[0]).not.toEqual(before.results[0])
	// Trip 1 confirms every guess; trip 2 reads the price at the round the feeds moved to.
	expect(stats.rounds).toBe(2)
	f.advance(next)
	expect((await f.simulate(bundles)).stats.rounds).toBe(1)
}, 30_000)

test('a contract upgrade makes every guess wrong and still gives the exact result', async () => {
	const later = await createWorld()
	await later.upgradeTokens()
	const next = block(102n)
	await node.add(next.hash, await later.snapshot())
	using f = fork()
	const calls = [world.calls.swap(1)]
	await f.simulate([{ calls }])
	f.advance(next)
	const { results, stats } = await f.simulate([{ calls }])
	expect(results[0]).toEqual((await blocking(calls, next)).results)
	expect(stats.rounds).toBeGreaterThan(1)
}, 30_000)

test('bundles share round trips and never see each other’s writes', async () => {
	const bundles = Array.from({ length: 20 }, (_, i) => ({ calls: [world.calls.swap(i)] }))
	using together = fork()
	const all = await together.simulate(bundles)
	using alone = fork()
	const one = await alone.simulate(bundles.slice(0, 1))
	expect(all.stats.rounds).toBe(one.stats.rounds)
	const outputs = all.results.map((r) => r[0]?.output)
	expect(new Set(outputs).size).toBe(1)
	expect(all.results[7]).toEqual((await blocking([world.calls.swap(7)])).results)
})

test('an override applies to its own bundle only', async () => {
	const address = world.adverse
	const slot = `0x${'0'.repeat(63)}1` as const
	const value = `0x${'0'.repeat(62)}2a` as const
	const calls = [world.calls.adverse('spin')]
	using f = fork()
	const { results } = await f.simulate([{ calls, overrides: [{ address, slots: { [slot]: value } }] }, { calls }])
	expect(BigInt(results[0]?.[0]?.output ?? 0)).toBe(42n)
	expect(BigInt(results[1]?.[0]?.output ?? 0)).toBe(7n)
})

test('small RPC batch limits change requests, not round trips or results', async () => {
	const bundles = [{ calls: [world.calls.health(1)] }]
	using wide = fork()
	using narrow = fork(new RpcSource(node.url, 2))
	const a = await wide.simulate(bundles)
	const b = await narrow.simulate(bundles)
	expect(b.results).toEqual(a.results)
	expect(b.stats.rounds).toBe(a.stats.rounds)
})

// Negative controls: what goes wrong without each part of the design.

test('control: the published SDK alone returns a wrong answer without an error', async () => {
	using evm = await GuillotineEvm.create({ number: at.number, timestamp: at.timestamp })
	const call = world.calls.balance(1, 0)
	const result = await evm.call({
		caller: Address.fromHex(call.from),
		to: Address.fromHex(call.to),
		value: U256.zero(),
		input: Bytes.fromHex(call.data as string),
		gas: 1_000_000n,
	})
	expect(result.success).toBe(true)
	expect(result.output.toHex()).toBe('0x')
	const [reference] = await world.reference([call], at)
	expect(BigInt(reference?.output ?? 0)).toBe(10n ** 21n)
})

test('control: a source that hides one value changes the result, so the comparison can fail', async () => {
	const real = new RpcSource(node.url)
	const slot = `0x${'0'.repeat(63)}1`
	const lying: StateSource = {
		async fetch(b, keys: Key[]): Promise<Value[]> {
			const values = await real.fetch(b, keys)
			return values.map((v, i) =>
				keys[i]?.slot === slot && keys[i]?.address === world.adverse ? new Uint8Array(32) : v,
			)
		},
	}
	using f = fork(lying)
	const { results } = await f.simulate([{ calls: [world.calls.adverse('spin')] }])
	expect(results[0]?.[0]?.success).toBe(false)
})

test('control: a failed read rejects and is never taken as zero', async () => {
	using f = fork()
	await node.fail(world.tokens[0] ?? null)
	try {
		await expect(f.simulate([{ calls: [world.calls.swap(1)] }])).rejects.toThrow('resource not available')
		await expect(blocking([world.calls.swap(1)])).rejects.toThrow('resource not available')
	} finally {
		await node.fail(null)
	}
	const { results } = await f.simulate([{ calls: [world.calls.swap(1)] }])
	expect(results[0]).toEqual((await blocking([world.calls.swap(1)])).results)
})

test('control: a block the node does not have rejects', async () => {
	using f = new Fork(new RpcSource(node.url), block(999n), engine)
	await expect(f.simulate([{ calls: [world.calls.swap(1)] }])).rejects.toThrow('header for hash not found')
})

test('the round limit stops a long pointer chase', async () => {
	using f = new Fork(new RpcSource(node.url), at, engine, 10)
	await expect(f.simulate([{ calls: [world.calls.adverse('chase', [40])] }])).rejects.toThrow('after 10 round trips')
})

test('one fork refuses overlapping use', async () => {
	using f = fork()
	const running = f.simulate([{ calls: [world.calls.swap(1)] }])
	await expect(f.simulate([])).rejects.toThrow('already running')
	expect(() => f.advance(block(101n))).toThrow('while a simulation runs')
	await running
})

test('a disposed fork refuses to run, and disposing twice is harmless', async () => {
	const f = fork()
	f[Symbol.dispose]()
	f[Symbol.dispose]()
	await expect(f.simulate([{ calls: [world.calls.swap(1)] }])).rejects.toThrow('disposed')
})

test('code that may read ancestor block hashes is reported', async () => {
	using f = fork()
	const { stats } = await f.simulate([{ calls: [world.calls.adverse('ancestor')] }])
	expect(stats.blockhash).toContain(world.adverse)
})
