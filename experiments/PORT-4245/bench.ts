/**
 * Speculative fork against blocking forks: same engine, same host ABI, same node,
 * same calls. `bun bench.ts [runs]` prints medians. Every timed result is compared
 * with the blocking result, and a difference aborts the benchmark.
 */
import { BlockingFork } from './fixture/blocking.ts'
import { startNode } from './fixture/node.ts'
import { block, createWorld } from './fixture/world.ts'
import { Fork } from './src/fork.ts'
import { type Block, type Call, type CallResult, Engine } from './src/native.ts'
import { type Key, RpcSource } from './src/rpc.ts'

const RUNS = Number(process.argv[2] ?? 5)
const DELAYS = [0, 10, 50]

const world = await createWorld()
const node = await startNode()
const [old, now, upgraded] = [block(100n), block(101n), block(102n)]
await node.add(old.hash, await world.snapshot())
await world.nextBlock()
await node.add(now.hash, await world.snapshot())
await world.upgradeTokens()
await node.add(upgraded.hash, await world.snapshot())

const warmup = performance.now()
const engine = new Engine()
const first = await BlockingFork.create(node.url, now, engine)
first.simulate([{ from: world.adverse, to: world.adverse }])
console.log(`library: ${process.env.GUILLOTINE_LIB_PATH ?? '@tevm/guillotine 0.1.1'}`)
console.log(`first EVM of the process (paid once by every method): ${(performance.now() - warmup).toFixed(0)} ms`)

interface Scenario {
	name: string
	/** Bundles run on the previous block before timing starts. */
	before?: Call[][]
	block: Block
	bundles: Call[][]
}

const { swap, health, adverse } = world.calls
const users = (from: number, count: number) =>
	Array.from({ length: count }, (_, i) => from + i).flatMap((u) => [[swap(u)], [health(u)]])

const scenarios: Scenario[] = [
	{ name: 'first use: one 3-hop swap', block: now, bundles: [[swap(1)]] },
	{ name: 'first use: 20 users, swap and health', block: now, bundles: users(1, 20) },
	{ name: 'new block: same user', before: users(1, 1), block: now, bundles: users(1, 1) },
	{ name: 'new block: 20 users never seen', before: users(1, 1), block: now, bundles: users(10, 20) },
	{ name: 'adverse: token upgraded in the new block', before: users(1, 1), block: upgraded, bundles: users(1, 1) },
	{ name: 'adverse: 40-step pointer chase', block: now, bundles: [[adverse('chase', [40])]] },
]

interface Sample {
	ms: number
	trips: number
	calls: number
	kb: number
	results: CallResult[][]
}

async function measure(work: () => Promise<{ results: CallResult[][]; trips: number }>): Promise<Sample> {
	await node.stats()
	const start = performance.now()
	const { results, trips } = await work()
	const ms = performance.now() - start
	const { calls, bytes } = await node.stats()
	return { ms, trips, calls, kb: bytes / 1024, results }
}

/** What the scenario's earlier simulations read on the previous block. */
async function readSet(s: Scenario): Promise<Key[]> {
	if (!s.before) return []
	using prior = await BlockingFork.create(node.url, old, engine)
	for (const b of s.before) prior.simulate(b)
	return [...prior.reads.values()]
}

const methods: Record<string, (s: Scenario) => Promise<Sample>> = {
	async blocking(s) {
		using fork = await BlockingFork.create(node.url, s.block, engine)
		return await measure(async () => {
			const results = s.bundles.map((b) => fork.simulate(b))
			return { results, trips: fork.rounds }
		})
	},
	async 'blocking+prefetch'(s) {
		const known = await readSet(s)
		using fork = await BlockingFork.create(node.url, s.block, engine)
		return await measure(async () => {
			if (known.length > 0) await fork.prefetch(known)
			const results = s.bundles.map((b) => fork.simulate(b))
			return { results, trips: fork.rounds }
		})
	},
	async speculative(s) {
		using fork = new Fork(new RpcSource(node.url), s.before ? old : s.block, engine)
		if (s.before) {
			await fork.simulate(s.before.map((calls) => ({ calls })))
			fork.advance(s.block)
		}
		return await measure(async () => {
			const { results, stats } = await fork.simulate(s.bundles.map((calls) => ({ calls })))
			return { results, trips: stats.rounds }
		})
	},
}

const median = (values: number[]) => [...values].sort((a, b) => a - b)[Math.floor(values.length / 2)] as number

for (const s of scenarios) {
	console.log(`\n${s.name} (${s.bundles.length} simulations)`)
	console.log('  RTT   method              trips   RPC calls      KB   median ms   [min, max]')
	// The fewest trips blocking could need with one thread per simulation: the longest single one.
	const known = await readSet(s)
	const longest = { blocking: 0, 'blocking+prefetch': 0 }
	for (const b of s.bundles) {
		for (const name of ['blocking', 'blocking+prefetch'] as const) {
			using alone = await BlockingFork.create(node.url, s.block, engine)
			if (name === 'blocking+prefetch' && known.length > 0) await alone.prefetch(known)
			alone.simulate(b)
			longest[name] = Math.max(longest[name], alone.rounds)
		}
	}
	for (const delay of DELAYS) {
		await node.delay(delay)
		const samples: Record<string, Sample[]> = {}
		for (let run = 0; run < RUNS; run++) {
			const order = Object.keys(methods)
			if (run % 2 === 1) order.reverse()
			for (const name of order) {
				if (name === 'blocking+prefetch' && !s.before) continue
				samples[name] ??= []
				samples[name].push(await (methods[name] as (s: Scenario) => Promise<Sample>)(s))
			}
		}
		const expected = samples.blocking?.[0]?.results
		for (const name of Object.keys(methods)) {
			const all = samples[name]
			const last = all?.at(-1)
			if (!all || !last) continue
			if (!all.every((x) => Bun.deepEquals(x.results, expected))) throw new Error(`${name} returned a different result`)
			const ms = all.map((x) => x.ms)
			console.log(
				`${String(delay).padStart(5)}   ${name.padEnd(18)}${String(last.trips).padStart(7)}${String(last.calls).padStart(12)}${last.kb.toFixed(0).padStart(8)}${median(ms).toFixed(1).padStart(12)}   [${Math.min(...ms).toFixed(1)}, ${Math.max(...ms).toFixed(1)}]`,
			)
		}
	}
	await node.delay(0)
	console.log(
		`  one thread per simulation, trips at best: blocking ${longest.blocking}, blocking+prefetch ${longest['blocking+prefetch']}`,
	)
}
process.exit(0)
