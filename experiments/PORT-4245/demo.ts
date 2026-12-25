/** Follow a block with 50 what-if simulations on a node 50 ms away: `bun demo.ts`. */
import { startNode } from './fixture/node.ts'
import { block, createWorld } from './fixture/world.ts'
import { Fork } from './src/fork.ts'
import { Engine } from './src/native.ts'
import { RpcSource } from './src/rpc.ts'

const world = await createWorld()
const node = await startNode()
await node.delay(50)
const engine = new Engine()
using fork = new Fork(new RpcSource(node.url), block(100n), engine)

for (let number = 100n; number < 104n; number++) {
	const at = block(number)
	await node.add(at.hash, await world.snapshot())
	fork.advance(at)
	const users = number === 100n ? [1] : Array.from({ length: 25 }, (_, i) => i + 1)
	const bundles = users.flatMap((u) => [{ calls: [world.calls.swap(u)] }, { calls: [world.calls.health(u)] }])
	const start = performance.now()
	const { results, stats } = await fork.simulate(bundles)
	const ms = performance.now() - start
	const out = BigInt(results[0]?.[0]?.output ?? 0)
	console.log(
		`block ${number}: ${bundles.length} simulations in ${ms.toFixed(0)} ms, ${stats.rounds} round trips; user 1 would receive ${out}`,
	)
	await world.nextBlock()
}
process.exit(0)
