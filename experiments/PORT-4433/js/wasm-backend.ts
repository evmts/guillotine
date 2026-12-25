// `NativeBackend` of the TypeScript SDK over guillotine.wasm (zig/portable.zig).
//
// All EVMs share one WebAssembly instance, as they share one native library. A trap (a wasm
// stack overflow, an out-of-memory panic) leaves its memory in an unknown state, so every EVM
// in that instance is lost and says so; the next `create` starts a new instance.
import { GuillotineError } from '../../../sdks/typescript/src/errors.js'
import {
	BLOCK_TX_SIZE,
	EXECUTION_OPTIONS_SIZE,
	type HandleToken,
	JIT_STATS_SIZE,
	type NativeBackend,
	type RawBlockResult,
	type RawExecutionResult,
	type RawLogEntry,
} from '../../../sdks/typescript/src/native/backend.js'
import { wasi } from './wasi.js'

const CALL_SIZE = 136
const TX_SIZE = 232
const CHAIN_INFO_SIZE = 96

type Call = (...args: (number | bigint)[]) => number
interface Exports {
	memory: WebAssembly.Memory
	_initialize(): void
	[name: string]: unknown
}

/** One instance of the engine and a scratch buffer inside its memory. */
class Engine {
	readonly fn: Record<string, Call>
	private readonly memory: WebAssembly.Memory
	private scratch = 0
	private capacity = 0
	dead: string | null = null

	/** Browsers only allow asynchronous instantiation of a module this large on the main thread. */
	static async open(module: WebAssembly.Module): Promise<Engine> {
		let engine: Engine | undefined
		const host = wasi(() => (engine as Engine).memory)
		const instance = await WebAssembly.instantiate(module, host.imports)
		engine = new Engine(instance, host)
		engine.fn._initialize?.()
		engine.run('guillotine_init')
		return engine
	}

	private constructor(
		instance: WebAssembly.Instance,
		private readonly host: ReturnType<typeof wasi>,
	) {
		const exports = instance.exports as unknown as Exports
		this.memory = exports.memory
		this.fn = exports as unknown as Record<string, Call>
	}

	/** Call an export. A trap makes this instance unusable, and says so. */
	run(name: string, ...args: (number | bigint)[]): number {
		if (this.dead !== null) throw GuillotineError.vmNotInitialized(this.dead)
		try {
			return (this.fn[name] as Call)(...args)
		} catch (error) {
			const text = error instanceof Error ? error.message : String(error)
			const panic = this.host.stderr()
			const why = error instanceof RangeError ? 'the host stack is too small for this call depth' : panic || text
			this.dead = `The engine stopped: ${why}. All open EVMs are lost; create new ones.`
			throw GuillotineError.executionFailed(this.dead, error instanceof Error ? error : new Error(text))
		}
	}

	/** Copy byte arrays into one scratch block and return their addresses. */
	put(...parts: Uint8Array[]): number[] {
		let size = 0
		for (const part of parts) size += (part.length + 15) & ~15
		if (size > this.capacity) {
			if (this.scratch !== 0) this.run('portable_free', this.scratch, this.capacity)
			this.scratch = 0
			this.capacity = 0
			const capacity = Math.max(size, 4096)
			this.scratch = this.run('portable_alloc', capacity)
			if (this.scratch === 0) throw GuillotineError.memoryError(`Cannot allocate ${capacity} bytes in wasm memory`)
			this.capacity = capacity
		}
		const bytes = new Uint8Array(this.memory.buffer)
		let at = this.scratch
		return parts.map((part) => {
			const address = at
			bytes.set(part, address)
			at += (part.length + 15) & ~15
			return address
		})
	}

	write(address: number, bytes: Uint8Array): void {
		new Uint8Array(this.memory.buffer).set(bytes, address >>> 0)
	}

	read(address: number, length: number): Uint8Array {
		return new Uint8Array(this.memory.buffer, address >>> 0, length).slice()
	}

	/** Copy a length-prefixed reply out of linear memory. */
	reply(address: number): Reply {
		const length = new DataView(this.memory.buffer).getUint32(address >>> 0, true)
		return new Reply(this.read((address >>> 0) + 4, length))
	}

	lastError(): string {
		const start = this.run('guillotine_get_last_error') >>> 0
		const bytes = new Uint8Array(this.memory.buffer)
		return new TextDecoder().decode(bytes.slice(start, bytes.indexOf(0, start)))
	}
}

class Reply {
	private readonly view: DataView
	private at = 0
	constructor(private readonly bytes: Uint8Array) {
		this.view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
	}
	u8(): number {
		return this.view.getUint8(this.at++)
	}
	u32(): number {
		this.at += 4
		return this.view.getUint32(this.at - 4, true)
	}
	u64(): bigint {
		this.at += 8
		return this.view.getBigUint64(this.at - 8, true)
	}
	take(length: number): Uint8Array {
		this.at += length
		return this.bytes.slice(this.at - length, this.at)
	}
	blob(): Uint8Array {
		return this.take(this.u32())
	}
	list<T>(read: () => T): T[] {
		const out: T[] = []
		for (let left = this.u32(); left > 0; left--) out.push(read())
		return out
	}
	log(): RawLogEntry {
		return { address: this.take(20), topics: this.list(() => this.take(32)), data: this.blob() }
	}
}

function callResult(r: Reply): RawExecutionResult {
	const success = r.u8() !== 0
	const created = r.u8() !== 0
	const createdAddress = r.take(20)
	const gasLeft = r.u64()
	const output = r.blob()
	const error = new TextDecoder().decode(r.blob())
	const logs = r.list(() => r.log())
	const selfdestructs = r.list(() => ({ contract: r.take(20), beneficiary: r.take(20) }))
	const accessedAddresses = r.list(() => r.take(20))
	const accessedStorage = r.list(() => ({ address: r.take(20), slot: r.take(32) }))
	const trace = r.blob()
	return {
		success,
		gasLeft,
		output,
		errorMessage: success || error === '' ? null : error,
		logs,
		selfdestructs,
		accessedAddresses,
		accessedStorage,
		createdAddress: created ? createdAddress : null,
		traceJson: trace.length === 0 ? null : new TextDecoder().decode(trace),
	}
}

function blockResult(r: Reply): RawBlockResult {
	const gasUsed = r.u64()
	const threads = r.u32()
	const executions = r.u64()
	const reexecutions = r.u64()
	const validations = r.u64()
	const results = r.list(() => {
		const success = r.u8() !== 0
		const created = r.u8() !== 0
		const createdAddress = r.take(20)
		return {
			success,
			gasUsed: r.u64(),
			gasLeft: r.u64(),
			output: r.blob(),
			logs: r.list(() => r.log()),
			createdAddress: created ? createdAddress : null,
		}
	})
	return { results, gasUsed, threads, executions, reexecutions, validations }
}

const EMPTY = new Uint8Array(0)

/**
 * Bind the SDK to a compiled guillotine.wasm. The SDK types `runtime` as `'napi' | 'bun-ffi'`;
 * adopting this backend means adding `'wasm'` there, so the one cast below marks that change.
 *
 * `ready` must be awaited before `createEvm*` and before calls without a handle, which is what
 * the SDK does with `loadNativeBackend`: only it may start an instance, asynchronously.
 */
export function wasmBackend(module: WebAssembly.Module, path: string): { backend: NativeBackend; ready(): Promise<void> } {
	const live = new Map<number, { e: Engine; evm: number }>()
	let nextToken = 1
	let lastError = ''
	let current: Engine | null = null
	let starting: Promise<Engine> | null = null

	const ready = async () => {
		if (current !== null && current.dead === null) return
		starting ??= Engine.open(module).finally(() => {
			starting = null
		})
		current = await starting
	}
	const common = (): Engine => {
		if (current === null) throw GuillotineError.vmNotInitialized('The engine is not ready')
		return current
	}
	const open = (handle: HandleToken) => {
		const found = live.get(Number(handle))
		if (found === undefined) throw GuillotineError.vmNotInitialized('Unknown EVM handle')
		return found
	}
	const create = (start: (e: Engine) => number): number | null => {
		const e = common()
		const evm = start(e)
		if (evm === 0) return failed(e)
		live.set(nextToken, { e, evm })
		return nextToken++
	}
	/** Keep the message of a failed call; the SDK asks for it without naming an EVM. */
	const failed = (e: Engine): null => {
		lastError = e.lastError()
		return null
	}
	const set = (handle: HandleToken, name: string, ...parts: Uint8Array[]): boolean => {
		const { e, evm } = open(handle)
		const ok = e.run(name, evm, ...e.put(...parts)) !== 0
		if (!ok) failed(e)
		return ok
	}
	const get = (e: Engine, length: number, name: string, before: (number | bigint)[], ...parts: Uint8Array[]) => {
		const at = e.put(new Uint8Array(length), ...parts)
		const [out, ...inputs] = at
		return e.run(name, ...before, ...inputs, out as number) !== 0 ? e.read(out as number, length) : failed(e)
	}

	const call = (
		simulate: boolean,
		...[handle, caller, to, value, input, gas, callType, salt]: Parameters<NativeBackend['call']>
	): RawExecutionResult | null => {
		const { e, evm } = open(handle)
		const [record, data] = e.put(new Uint8Array(CALL_SIZE), input) as [number, number]
		const params = new Uint8Array(CALL_SIZE)
		const view = new DataView(params.buffer)
		params.set(caller, 0)
		params.set(to, 20)
		params.set(value, 40)
		view.setBigUint64(72, BigInt(data), true)
		view.setBigUint64(80, BigInt(input.length), true)
		view.setBigUint64(88, gas, true)
		params[96] = callType
		params.set(salt, 97)
		e.write(record, params)
		const reply = e.run('portable_call', evm, record, simulate ? 1 : 0)
		return reply === 0 ? failed(e) : callResult(e.reply(reply))
	}

	const backend: NativeBackend = {
		runtime: 'wasm' as string as NativeBackend['runtime'],
		path,
		getLastError: () => lastError || 'unknown engine error',
		createEvm: (block, config, fork) =>
			create((e) => {
				const [info] = e.put(block) as [number]
				return fork !== undefined
					? e.run('guillotine_evm_create_with_fork', info, fork)
					: e.run('guillotine_evm_create_with_config', info, config)
			}),
		createEvmWithOptions: (block, options) =>
			create((e) => e.run('guillotine_evm_create_with_options', ...e.put(block, options))),
		createEvmForChain: (block, chain, options) =>
			create((e) => {
				const [info, opts] = e.put(block, options) as [number, number]
				return e.run('guillotine_evm_create_for_chain', info, chain, opts)
			}),
		destroyEvm(handle) {
			const found = live.get(Number(handle))
			live.delete(Number(handle))
			if (found !== undefined && found.e.dead === null) found.e.run('guillotine_evm_destroy', found.evm)
		},
		setBlockInfo: (handle, block) => set(handle, 'guillotine_set_block_info', block),
		setBalance: (handle, address, balance) => set(handle, 'guillotine_set_balance', address, balance),
		setNonce(handle, address, nonce) {
			const { e, evm } = open(handle)
			const [at] = e.put(address) as [number]
			const ok = e.run('guillotine_set_nonce', evm, at, nonce) !== 0
			if (!ok) failed(e)
			return ok
		},
		getNonce(handle, address) {
			const { e, evm } = open(handle)
			const out = get(e, 8, 'guillotine_get_nonce', [evm], address)
			return out === null ? null : new DataView(out.buffer).getBigUint64(0, true)
		},
		setCode(handle, address, code) {
			const { e, evm } = open(handle)
			const [at, data] = e.put(address, code) as [number, number]
			const ok = e.run('guillotine_set_code', evm, at, data, code.length) !== 0
			if (!ok) failed(e)
			return ok
		},
		setStorage: (handle, address, key, value) => set(handle, 'guillotine_set_storage', address, key, value),
		getBalance(handle, address) {
			const { e, evm } = open(handle)
			return get(e, 32, 'guillotine_get_balance', [evm], address)
		},
		getStorage(handle, address, key) {
			const { e, evm } = open(handle)
			return get(e, 32, 'guillotine_get_storage', [evm], address, key)
		},
		getCode(handle, address) {
			const { e, evm } = open(handle)
			const [out, at] = e.put(new Uint8Array(8), address) as [number, number]
			if (e.run('guillotine_get_code', evm, at, out, out + 4) === 0) return failed(e)
			const words = new DataView(e.read(out, 8).buffer)
			const code = words.getUint32(0, true)
			const length = words.getUint32(4, true)
			if (length === 0) return EMPTY
			try {
				return e.read(code, length)
			} finally {
				e.run('guillotine_free_code', code, length)
			}
		},
		call: (...args) => call(false, ...args),
		simulate: (...args) => call(true, ...args),
		executeTx(
			...[handle, type, from, to, nonce, gasLimit, value, gasPrice, maxFee, tip, input, free, chainMeta, envelope]
		) {
			const { e, evm } = open(handle)
			const meta = chainMeta?.slice() ?? EMPTY
			const wire = envelope ?? EMPTY
			const tx = new Uint8Array(TX_SIZE)
			const [record, data, extra, signed] = e.put(tx, input, meta, wire) as [number, number, number, number]
			const view = new DataView(tx.buffer)
			tx[0] = type
			tx.set(from, 1)
			if (to !== null) {
				tx.set(to, 21)
				tx[41] = 1
			}
			if (nonce !== null) {
				view.setBigUint64(48, nonce, true)
				tx[56] = 1
			}
			view.setBigUint64(64, gasLimit, true)
			tx.set(value, 72)
			tx.set(gasPrice, 104)
			if (maxFee !== null) {
				tx.set(maxFee, 136)
				tx[168] = 1
			}
			tx.set(tip, 169)
			view.setBigUint64(208, BigInt(data), true)
			view.setBigUint64(216, BigInt(input.length), true)
			tx[224] = free ? 1 : 0
			e.write(record, tx)
			if (meta.length > 0) {
				const fields = new DataView(meta.buffer)
				fields.setBigUint64(0, BigInt(signed), true)
				fields.setBigUint64(8, BigInt(wire.length), true)
				e.write(extra, meta)
			}
			const reply = e.run('portable_execute_tx', evm, record, meta.length > 0 ? extra : 0)
			return reply === 0 ? failed(e) : callResult(e.reply(reply))
		},
		defaultExecutionOptions() {
			const e = common()
			const [out] = e.put(new Uint8Array(EXECUTION_OPTIONS_SIZE)) as [number]
			e.run('guillotine_execution_options_default', out)
			return e.read(out, EXECUTION_OPTIONS_SIZE)
		},
		jitSupported: () => common().run('guillotine_jit_supported') !== 0,
		getExecutionOptions(handle) {
			const { e, evm } = open(handle)
			const options = new Uint8Array(EXECUTION_OPTIONS_SIZE)
			new DataView(options.buffer).setUint32(0, EXECUTION_OPTIONS_SIZE, true)
			const [out] = e.put(options) as [number]
			return e.run('guillotine_get_execution_options', evm, out) !== 0
				? e.read(out, EXECUTION_OPTIONS_SIZE)
				: failed(e)
		},
		getJitStats(handle) {
			const { e, evm } = open(handle)
			return get(e, JIT_STATS_SIZE, 'guillotine_get_jit_stats', [evm])
		},
		executeBlockParallel(handle, records, inputs, threads) {
			if (records.length !== inputs.length * BLOCK_TX_SIZE) {
				throw GuillotineError.invalidValue(
					`Block records hold ${records.length} bytes, expected ${inputs.length * BLOCK_TX_SIZE}`,
				)
			}
			if (!Number.isInteger(threads) || threads < 1 || threads > 256) {
				lastError = `threads is ${threads}, expected 1 to 256`
				return null
			}
			const { e, evm } = open(handle)
			const txs = records.slice()
			const [record, ...data] = e.put(txs, ...inputs) as [number, ...number[]]
			const view = new DataView(txs.buffer)
			inputs.forEach((input, index) => {
				const base = index * BLOCK_TX_SIZE
				view.setBigUint64(base + 208, BigInt(data[index] as number), true)
				view.setBigUint64(base + 216, BigInt(input.length), true)
			})
			e.write(record, txs)
			const reply = e.run('portable_execute_block', evm, record, inputs.length)
			return reply === 0 ? failed(e) : blockResult(e.reply(reply))
		},
		getChainId(handle) {
			const { e, evm } = open(handle)
			const out = get(e, 8, 'guillotine_get_chain_id', [evm])
			return out === null ? null : new DataView(out.buffer).getBigUint64(0, true)
		},
		chainCount: () => common().run('guillotine_chain_count'),
		chainInfo: (id) => get(common(), CHAIN_INFO_SIZE, 'portable_chain_info', [id]),
		chainInfoAt: (index) => get(common(), CHAIN_INFO_SIZE, 'portable_chain_info_at', [index]),
		chainIdFromName(name) {
			const e = common()
			const [out, at] = e.put(new Uint8Array(8), name) as [number, number]
			if (e.run('guillotine_chain_id_from_name', at, name.length, out) === 0) return failed(e)
			return new DataView(e.read(out, 8).buffer).getBigUint64(0, true)
		},
	}
	return { backend, ready }
}
