/** The server behind `startNode`: JSON-RPC state reads, each answered after a delay. */
import type { Hex } from '../src/native.ts'
import type { NodeStats } from './node.ts'
import type { State } from './world.ts'

const ZERO = `0x${'0'.repeat(64)}`

declare const self: Worker

const states = new Map<string, State>()
let delay = 0
let failing: string | null = null
let stats: NodeStats = { http: 0, calls: 0, bytes: 0 }

const answer = (request: { id: number; method: string; params: [Hex, ...unknown[]] }) => {
	const { id, method, params } = request
	const error = (message: string) => ({ jsonrpc: '2.0', id, error: { code: -32000, message } })
	const address = params[0]
	if (address === failing) return error('resource not available')
	const at = params.at(-1) as { blockHash?: string }
	const state = states.get(at.blockHash ?? '')
	if (!state) return error('header for hash not found')
	const account = state.accounts[address]
	const methods: Record<string, () => string> = {
		eth_getBalance: () => account?.balance ?? '0x0',
		eth_getTransactionCount: () => account?.nonce ?? '0x0',
		eth_getCode: () => account?.code ?? '0x',
		eth_getStorageAt: () => state.slots[address]?.[params[1] as Hex] ?? ZERO,
	}
	const result = methods[method]?.()
	return result === undefined ? error(`method ${method} not found`) : { jsonrpc: '2.0', id, result }
}

const server = Bun.serve({
	port: 0,
	hostname: '127.0.0.1',
	async fetch(request) {
		const body = await request.json()
		const text = JSON.stringify(body.map(answer))
		stats.http++
		stats.calls += body.length
		stats.bytes += text.length
		await Bun.sleep(delay)
		return new Response(text, { headers: { 'content-type': 'application/json' } })
	},
})

self.onmessage = ({ data }) => {
	let reply: unknown = null
	if (data.type === 'add') states.set(data.hash, data.state)
	if (data.type === 'delay') delay = data.ms
	if (data.type === 'fail') failing = data.address
	if (data.type === 'stats') {
		reply = stats
		stats = { http: 0, calls: 0, bytes: 0 }
	}
	self.postMessage({ reply })
}
self.postMessage({ reply: server.port })
