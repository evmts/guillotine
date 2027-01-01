/** Batched, block-pinned state reads over Ethereum JSON-RPC. */
import { type Block, bytes, type Hex, word } from './native.ts'

export interface AccountKey {
	address: Hex
	slot?: undefined
}
export interface SlotKey {
	address: Hex
	slot: Hex
}
export type Key = AccountKey | SlotKey

export interface AccountValue {
	balance: Uint8Array
	nonce: bigint
	code: Uint8Array
}
/** An account for an `AccountKey`, 32 bytes for a `SlotKey`. */
export type Value = AccountValue | Uint8Array

export interface StateSource {
	/** One network round trip: values in the order of `keys`. Rejects if any read fails. */
	fetch(block: Block, keys: Key[]): Promise<Value[]>
}

export interface Request {
	method: string
	params: unknown[]
}

export function encodeRequests(block: Block, keys: Key[]): Request[] {
	const at = { blockHash: block.hash, requireCanonical: true }
	return keys.flatMap((k): Request[] =>
		k.slot !== undefined
			? [{ method: 'eth_getStorageAt', params: [k.address, k.slot, at] }]
			: [
					{ method: 'eth_getBalance', params: [k.address, at] },
					{ method: 'eth_getTransactionCount', params: [k.address, at] },
					{ method: 'eth_getCode', params: [k.address, at] },
				],
	)
}

function quantity(value: string, method: string): bigint {
	if (!/^0x[0-9a-fA-F]{1,64}$/.test(value)) throw new Error(`${method} returned an invalid quantity`)
	return BigInt(value)
}

export function decodeValues(keys: Key[], results: string[]): Value[] {
	let next = 0
	const take = (method: string): string => {
		const value = results[next++]
		if (typeof value !== 'string') throw new Error(`${method} returned no value`)
		return value
	}
	return keys.map((k): Value => {
		// Some nodes trim leading zeros of a storage word, so it is read as a quantity.
		if (k.slot !== undefined) return word(quantity(take('eth_getStorageAt'), 'eth_getStorageAt'))
		return {
			balance: word(quantity(take('eth_getBalance'), 'eth_getBalance')),
			nonce: quantity(take('eth_getTransactionCount'), 'eth_getTransactionCount'),
			code: bytes(take('eth_getCode')),
		}
	})
}

/** Send one JSON-RPC batch. A missing or failed item rejects: it must never read as zero. */
export async function post(url: string, requests: Request[]): Promise<string[]> {
	const response = await fetch(url, {
		method: 'POST',
		headers: { 'content-type': 'application/json' },
		body: JSON.stringify(requests.map((r, id) => ({ jsonrpc: '2.0', id, ...r }))),
	})
	if (!response.ok) throw new Error(`State RPC returned HTTP ${response.status}`)
	const body: unknown = await response.json()
	if (!Array.isArray(body)) throw new Error('State RPC did not answer the batch')
	const results = new Array<string>(requests.length)
	for (const item of body) {
		if (item.error) throw new Error(`${requests[item.id]?.method ?? 'State RPC'} failed: ${item.error.message}`)
		results[item.id] = item.result
	}
	return results
}

export class RpcSource implements StateSource {
	/** `maxBatch` caps calls per HTTP request; the requests of one fetch run concurrently. */
	constructor(
		readonly url: string,
		readonly maxBatch = 500,
	) {}

	async fetch(block: Block, keys: Key[]): Promise<Value[]> {
		const requests = encodeRequests(block, keys)
		const chunks: Request[][] = []
		for (let i = 0; i < requests.length; i += this.maxBatch) chunks.push(requests.slice(i, i + this.maxBatch))
		return decodeValues(keys, (await Promise.all(chunks.map((c) => post(this.url, c)))).flat())
	}
}
