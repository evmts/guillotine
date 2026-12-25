/**
 * The comparison fork: the best the current host ABI does. The engine calls back for
 * each unknown read and stands still until the network answers. An account costs one
 * batched round trip (balance, nonce, code), a slot costs one. Values are cached for
 * the block, and `prefetch` can load a known read set first.
 */
import { JSCallback, type Pointer, ptr, toArrayBuffer } from 'bun:ffi'
import { type Block, type Call, type CallResult, Engine, hex } from '../src/native.ts'
import {
	type AccountValue,
	decodeValues,
	encodeRequests,
	type Key,
	type Request,
	RpcSource,
	type Value,
} from '../src/rpc.ts'

const signal = new SharedArrayBuffer(8)
const payload = new SharedArrayBuffer(1 << 20)
let started: Promise<Worker> | undefined

/** The fetch thread, one per process. It cannot start while this thread waits for it. */
function start(): Promise<Worker> {
	started ??= new Promise((resolve, reject) => {
		const worker = new Worker(new URL('./blocking.worker.ts', import.meta.url).href)
		worker.onmessage = () => resolve(worker)
		worker.onerror = (event) => reject(new Error(event.message))
		worker.postMessage({ signal, payload })
	})
	return started
}

/** Send one batch and stop this thread until the reply is there. */
function fetchBlocking(url: string, requests: Request[]): string[] {
	const flag = new Int32Array(signal)
	const buffer = new Uint8Array(payload)
	const text = new TextEncoder().encode(JSON.stringify({ url, requests }))
	buffer.set(text)
	flag[1] = text.length
	Atomics.store(flag, 0, 1)
	Atomics.notify(flag, 0)
	if (Atomics.wait(flag, 0, 1, 30_000) === 'timed-out') throw new Error('State RPC timed out')
	const reply = JSON.parse(new TextDecoder().decode(buffer.slice(0, flag[1])))
	if (reply.error) throw new Error(reply.error)
	return reply.results
}

const id = (k: Key) => (k.slot !== undefined ? k.address + k.slot : k.address)

export class BlockingFork implements Disposable {
	private readonly known = new Map<string, Value>()
	private readonly callbacks: JSCallback[]
	private readonly vtable: BigUint64Array
	private failure: Error | null = null
	/** Reads since construction, in order: the read set `prefetch` accepts. */
	readonly reads = new Map<string, Key>()
	rounds = 0

	static async create(url: string, block: Block, engine?: Engine): Promise<BlockingFork> {
		await start()
		return new BlockingFork(url, block, engine)
	}

	private constructor(
		private readonly url: string,
		private readonly block: Block,
		private readonly engine = new Engine(),
	) {
		const address = (p: Pointer) => hex(new Uint8Array(toArrayBuffer(p, 0, 20)))
		const guard = (read: () => void): boolean => {
			try {
				read()
				return true
			} catch (error) {
				this.failure ??= error as Error
				return false
			}
		}
		this.callbacks = [
			new JSCallback(
				(_: Pointer, a: Pointer, out: Pointer) =>
					guard(() => {
						const value = this.get({ address: address(a) }) as AccountValue
						const view = new DataView(toArrayBuffer(out, 0, 48))
						new Uint8Array(view.buffer, view.byteOffset).set(value.balance)
						view.setBigUint64(32, value.nonce, true)
						view.setUint8(40, value.nonce > 0n || value.code.length > 0 || value.balance.some((b) => b !== 0) ? 1 : 0)
					}),
				{ args: ['ptr', 'ptr', 'ptr'], returns: 'bool' },
			),
			new JSCallback(
				(_: Pointer, a: Pointer, key: Pointer, out: Pointer) =>
					guard(() => {
						const slot = hex(new Uint8Array(toArrayBuffer(key, 0, 32)))
						new Uint8Array(toArrayBuffer(out, 0, 32)).set(this.get({ address: address(a), slot }) as Uint8Array)
					}),
				{ args: ['ptr', 'ptr', 'ptr', 'ptr'], returns: 'bool' },
			),
			new JSCallback(
				(_: Pointer, a: Pointer, buf: Pointer | null, length: number | bigint) => {
					let code = new Uint8Array()
					guard(() => {
						code = (this.get({ address: address(a) }) as AccountValue).code as Uint8Array<ArrayBuffer>
					})
					const size = Number(length)
					if (buf && size) new Uint8Array(toArrayBuffer(buf, 0, size)).set(code.subarray(0, size))
					return code.length
				},
				{ args: ['ptr', 'ptr', 'ptr', 'usize'], returns: 'usize' },
			),
		]
		this.vtable = BigUint64Array.from(this.callbacks, (c) => BigInt(c.ptr as number))
	}

	private get(key: Key): Value {
		this.reads.set(id(key), key)
		const cached = this.known.get(id(key))
		if (cached) return cached
		const [value] = decodeValues([key], fetchBlocking(this.url, encodeRequests(this.block, [key])))
		this.known.set(id(key), value as Value)
		this.rounds++
		return value as Value
	}

	/** Fetch a read set in one round trip before running. */
	async prefetch(keys: Key[]): Promise<void> {
		const values = await new RpcSource(this.url).fetch(this.block, keys)
		keys.forEach((k, i) => {
			this.known.set(id(k), values[i] as Value)
		})
		this.rounds++
	}

	simulate(calls: Call[]): CallResult[] {
		this.failure = null
		const outcome = this.engine.run(this.block, ptr(this.vtable), null, calls)
		if (this.failure) throw this.failure
		return outcome.map((r) => {
			if ('refused' in r) throw new Error(r.refused)
			return r
		})
	}

	[Symbol.dispose](): void {
		for (const c of this.callbacks) c.close()
	}
}
