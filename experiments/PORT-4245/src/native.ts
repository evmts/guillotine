/** Bindings to the published Guillotine library: the host constructor and calls of its C ABI. */
import { CString, dlopen, type Pointer, ptr, toArrayBuffer } from 'bun:ffi'
import { resolveLibraryPath } from '@tevm/guillotine'

export type Hex = `0x${string}`

export interface Block {
	number: bigint
	/** State is read at this hash, so every read of one simulation sees one state. */
	hash: Hex
	timestamp: bigint
	gasLimit?: bigint
	coinbase?: Hex
	baseFee?: bigint
	chainId?: bigint
	prevRandao?: Hex
}

export interface Call {
	from: Hex
	to: Hex
	data?: Hex
	value?: bigint
	gas?: bigint
}

/** Local what-if edits, applied before the first call of a bundle. */
export interface Override {
	address: Hex
	balance?: bigint
	code?: Hex
	slots?: Record<Hex, Hex>
}

export interface Log {
	address: Hex
	topics: Hex[]
	data: Hex
}

export interface CallResult {
	success: boolean
	gasUsed: bigint
	output: Hex
	logs: Log[]
	error: string | null
}

export function bytes(hex: string, size?: number): Uint8Array {
	const digits = hex.startsWith('0x') ? hex.slice(2) : hex
	if (!/^([0-9a-fA-F]{2})*$/.test(digits)) throw new Error(`Invalid hex bytes: ${hex.slice(0, 80)}`)
	if (size !== undefined && digits.length !== size * 2) {
		throw new Error(`Expected ${size} bytes, got ${digits.length / 2}: ${hex.slice(0, 80)}`)
	}
	return Uint8Array.from(Buffer.from(digits, 'hex'))
}

export function hex(data: Uint8Array): Hex {
	return `0x${Buffer.from(data.buffer, data.byteOffset, data.byteLength).toString('hex')}`
}

export function word(value: bigint): Uint8Array {
	if (value < 0n || value >> 256n !== 0n) throw new Error(`Value does not fit in 256 bits: ${value}`)
	return bytes(value.toString(16).padStart(64, '0'), 32)
}

const symbols = {
	guillotine_init: { args: [], returns: 'void' },
	guillotine_get_last_error: { args: [], returns: 'ptr' },
	guillotine_evm_create_with_host: { args: ['ptr', 'ptr', 'ptr'], returns: 'ptr' },
	guillotine_evm_destroy: { args: ['ptr'], returns: 'void' },
	guillotine_call: { args: ['ptr', 'ptr'], returns: 'ptr' },
	guillotine_free_result: { args: ['ptr'], returns: 'void' },
	guillotine_set_balance: { args: ['ptr', 'ptr', 'ptr'], returns: 'bool' },
	guillotine_set_code: { args: ['ptr', 'ptr', 'ptr', 'usize'], returns: 'bool' },
	guillotine_set_storage: { args: ['ptr', 'ptr', 'ptr', 'ptr'], returns: 'bool' },
} as const

const DEFAULT_GAS = 10_000_000n

function copy(address: number, length: number): Uint8Array {
	if (length === 0) return new Uint8Array()
	return new Uint8Array(toArrayBuffer(address as Pointer, 0, length)).slice()
}

export class Engine {
	private readonly lib
	private input: Uint8Array = new Uint8Array()

	constructor(path = process.env.GUILLOTINE_LIB_PATH || resolveLibraryPath()) {
		this.lib = dlopen(path, symbols).symbols
		this.lib.guillotine_init()
	}

	private lastError(): string {
		const message = this.lib.guillotine_get_last_error()
		return message ? new CString(message as Pointer).toString() : 'no error message'
	}

	private check(ok: boolean, action: string): void {
		if (!ok) throw new Error(`${action} failed: ${this.lastError()}`)
	}

	/**
	 * Run calls in order on fresh state backed by a host; each call sees the writes of
	 * the ones before it. `null` marks a call the engine refused to run.
	 *
	 * The handle is new every time on purpose: an engine-side cache could otherwise
	 * keep a guess from an earlier round and hide it from the read log.
	 */
	run(block: Block, vtable: Pointer, context: Pointer | null, calls: Call[], overrides: Override[] = []) {
		const created = this.lib.guillotine_evm_create_with_host(encodeBlock(block), vtable, context)
		if (!created) throw new Error(`Creating the EVM failed: ${this.lastError()}`)
		const handle = created as Pointer
		try {
			for (const o of overrides) this.override(handle, o)
			return calls.map((call) => this.call(handle, call))
		} finally {
			this.lib.guillotine_evm_destroy(handle)
		}
	}

	private override(handle: Pointer, o: Override): void {
		const address = bytes(o.address, 20)
		if (o.balance !== undefined) {
			this.check(this.lib.guillotine_set_balance(handle, address, word(o.balance)), 'Balance override')
		}
		if (o.code !== undefined) {
			const code = bytes(o.code)
			const data = code.length ? code : new Uint8Array(1)
			this.check(this.lib.guillotine_set_code(handle, address, data, code.length), 'Code override')
		}
		for (const [key, value] of Object.entries(o.slots ?? {})) {
			const ok = this.lib.guillotine_set_storage(handle, address, bytes(key, 32), bytes(value, 32))
			this.check(ok, 'Storage override')
		}
	}

	private call(handle: Pointer, call: Call): CallResult | { refused: string } {
		const input = bytes(call.data ?? '0x')
		// `params` holds the address of the input, so a field keeps the input alive during the call.
		this.input = input.length ? input : new Uint8Array(1)
		const gas = call.gas ?? DEFAULT_GAS
		// CallParams, LP64: caller 0, to 20, value 40, input 72, input_len 80, gas 88, call_type 96, salt 97.
		const params = new Uint8Array(136)
		const view = new DataView(params.buffer)
		params.set(bytes(call.from, 20), 0)
		params.set(bytes(call.to, 20), 20)
		params.set(word(call.value ?? 0n), 40)
		view.setBigUint64(72, BigInt(ptr(this.input)), true)
		view.setBigUint64(80, BigInt(input.length), true)
		view.setBigUint64(88, gas, true)
		const result = this.lib.guillotine_call(handle, params)
		if (!result) return { refused: this.lastError() }
		try {
			return decodeResult(result as Pointer, gas)
		} finally {
			this.lib.guillotine_free_result(result as Pointer)
		}
	}
}

/** BlockInfoFFI, LP64. */
function encodeBlock(b: Block): Uint8Array {
	const out = new Uint8Array(104)
	const view = new DataView(out.buffer)
	view.setBigUint64(0, b.number, true)
	view.setBigUint64(8, b.timestamp, true)
	view.setBigUint64(16, b.gasLimit ?? 30_000_000n, true)
	if (b.coinbase) out.set(bytes(b.coinbase, 20), 24)
	view.setBigUint64(48, b.baseFee ?? 0n, true)
	view.setBigUint64(56, b.chainId ?? 1n, true)
	if (b.prevRandao) out.set(bytes(b.prevRandao, 32), 72)
	return out
}

/** EvmResult, LP64: the frozen layout documented in guillotine.h. */
function decodeResult(address: Pointer, gas: bigint): CallResult {
	const view = new DataView(toArrayBuffer(address, 0, 144))
	const at = (offset: number) => Number(view.getBigUint64(offset, true))
	const logs = Array.from({ length: at(48) }, (_, i): Log => {
		const entry = new DataView(toArrayBuffer((at(40) + i * 56) as Pointer, 0, 56))
		const field = (offset: number) => Number(entry.getBigUint64(offset, true))
		const topics = copy(field(24), field(32) * 32)
		return {
			address: hex(copy(at(40) + i * 56, 20)),
			topics: Array.from({ length: topics.length / 32 }, (_, t) => hex(topics.subarray(t * 32, t * 32 + 32))),
			data: hex(copy(field(40), field(48))),
		}
	})
	const success = view.getUint8(0) !== 0
	const message = at(32) ? new CString(at(32) as Pointer).toString() : ''
	return {
		success,
		gasUsed: gas - view.getBigUint64(8, true),
		output: hex(copy(at(16), at(24))),
		logs,
		error: success ? null : message || 'reverted',
	}
}
