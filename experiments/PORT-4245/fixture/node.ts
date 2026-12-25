/**
 * An archive node with a fixed round-trip time, in its own thread so that a blocking
 * client cannot stall it. `startNode` returns its URL and control functions.
 */
import type { Hex } from '../src/native.ts'
import type { State } from './world.ts'

export interface NodeStats {
	http: number
	calls: number
	bytes: number
}

export interface FixtureNode extends Disposable {
	url: string
	/** Serve `state` under a block hash. */
	add(hash: Hex, state: State): Promise<void>
	delay(ms: number): Promise<void>
	/** Make every request that asks for this address fail, as an overloaded node does. */
	fail(address: Hex | null): Promise<void>
	/** Counters since the last call. */
	stats(): Promise<NodeStats>
}

export async function startNode(): Promise<FixtureNode> {
	const worker = new Worker(new URL('./node.worker.ts', import.meta.url).href)
	const receive = () =>
		new Promise<any>((resolve, reject) => {
			worker.onmessage = ({ data }) => resolve(data.reply)
			worker.onerror = (event) => reject(new Error(event.message))
		})
	const send = (message: object) => {
		const reply = receive()
		worker.postMessage(message)
		return reply
	}
	const port = await receive()
	return {
		url: `http://127.0.0.1:${port}`,
		add: (hash, state) => send({ type: 'add', hash, state }),
		delay: (ms) => send({ type: 'delay', ms }),
		fail: (address) => send({ type: 'fail', address }),
		stats: () => send({ type: 'stats' }),
		[Symbol.dispose]: () => worker.terminate(),
	}
}
