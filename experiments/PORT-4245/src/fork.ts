/**
 * Speculative fork execution.
 *
 * A usual fork stops at every unknown slot and waits for the network. Here a run
 * never stops: unknown state reads as a guess (its value at an earlier block, else
 * what a similar run saw there, else zero) and is logged. Every guess, over all
 * bundles, is fetched in one round trip, and the bundles that guessed run again. A bundle is done when a run read
 * only confirmed state, which makes that run identical to one with all state local.
 *
 * Guesses can only cost time. They never reach a result.
 */
import { cc, type Pointer, ptr, toArrayBuffer } from 'bun:ffi'
import source from './host.c' with { type: 'file' }
import { type Block, bytes, type Call, type CallResult, Engine, type Hex, hex, type Override } from './native.ts'
import type { AccountValue, Key, StateSource, Value } from './rpc.ts'

const host = cc({
	source,
	symbols: {
		host_vtable: { args: [], returns: 'ptr' },
		host_new: { args: [], returns: 'ptr' },
		host_free: { args: ['ptr'], returns: 'void' },
		host_load: { args: ['ptr', 'ptr', 'usize', 'ptr', 'usize', 'ptr'], returns: 'void' },
		host_begin: { args: ['ptr', 'ptr', 'usize', 'ptr'], returns: 'void' },
		host_log_len: { args: ['ptr'], returns: 'usize' },
		host_log: { args: ['ptr'], returns: 'ptr' },
		host_failed: { args: ['ptr'], returns: 'bool' },
	},
}).symbols

const ACCOUNT_SIZE = 72
const SLOT_SIZE = 88
const READ_SIZE = 56
const GROUP_SIZE = 32
const CONFIRMED = 1
const SPECULATIVE = 2

export interface Bundle {
	/** Executed in order; each call sees the writes of the ones before it. */
	calls: Call[]
	overrides?: Override[]
}

export interface Stats {
	/** Network round trips. */
	rounds: number
	/** Bundle executions, including the ones that guessed. */
	executions: number
	/** Accounts and slots fetched. */
	fetched: number
	/** Fetched entries that no final run read: the cost of wrong guesses. */
	unused: number
	/** Milliseconds inside the engine. */
	engineMs: number
	/** Loaded contracts whose bytes hold opcode BLOCKHASH, which reads as zero here. */
	blockhash: Hex[]
}

export interface Simulation {
	results: CallResult[][]
	stats: Stats
}

interface Entry {
	key: Key
	value: Value
	status: number
}

interface Read {
	key: Key
	guessed: boolean
}

const id = (k: Key): string => (k.slot !== undefined ? k.address + k.slot.slice(2) : k.address)

/** Target and selector of every call: bundles that agree here tend to read alike. */
const entryPoint = (b: Bundle): string => b.calls.map((c) => c.to + (c.data ?? '0x').slice(2, 10)).join()

/** Opcode BLOCKHASH outside push data. Trailing data can match, so this over-reports. */
function mayUseBlockhash(code: Uint8Array): boolean {
	for (let pc = 0; pc < code.length; pc++) {
		const op = code[pc] as number
		if (op === 0x40) return true
		if (op >= 0x60 && op <= 0x7f) pc += op - 0x5f
	}
	return false
}

export class Fork implements Disposable {
	private readonly entries = new Map<string, Entry>()
	private readonly patterns = new Map<string, Map<Hex, string[]>>()
	/** Null after disposal. */
	private context: Pointer | null
	/** Buffers host.c borrows, referenced here so they are not collected. */
	private readonly borrowed: { tables: Uint8Array[]; guesses: Uint8Array[] } = { tables: [], guesses: [] }
	private busy = false

	constructor(
		private readonly source: StateSource,
		private block: Block,
		private readonly engine = new Engine(),
		private readonly maxRounds = 256,
	) {
		const context = host.host_new()
		if (!context) throw new Error('Out of memory')
		this.context = context as Pointer
	}

	/** Move to another block. State known so far becomes the guess for the new block. */
	advance(block: Block): void {
		if (this.busy) throw new Error('Cannot change the block while a simulation runs')
		this.block = block
		for (const entry of this.entries.values()) entry.status = SPECULATIVE
	}

	/** Simulate independent bundles together. They share round trips but not state. */
	async simulate(bundles: Bundle[]): Promise<Simulation> {
		if (this.busy) throw new Error('This fork is already running a simulation')
		if (!this.context) throw new Error('This fork is disposed')
		this.busy = true
		try {
			return await this.converge(bundles)
		} finally {
			this.busy = false
		}
	}

	private async converge(bundles: Bundle[]): Promise<Simulation> {
		const results = new Array<CallResult[]>(bundles.length)
		const fetched = new Set<string>()
		const used = new Set<string>()
		const stats: Stats = { rounds: 0, executions: 0, fetched: 0, unused: 0, engineMs: 0, blockhash: [] }
		let open = bundles.map((_, i) => i)
		for (;;) {
			this.load()
			const wanted = new Map<string, Key>()
			const start = performance.now()
			open = open.filter((i) => {
				const bundle = bundles[i] as Bundle
				const { outcome, reads } = this.execute(bundle)
				stats.executions++
				const guesses = reads.filter((r) => r.guessed)
				for (const { key } of guesses) wanted.set(id(key), key)
				if (guesses.length > 0) return true
				for (const { key } of reads) used.add(id(key))
				this.learn(bundle, reads)
				results[i] = outcome.map((r) => {
					if ('refused' in r) throw new Error(`Bundle ${i} could not run: ${r.refused}`)
					return r
				})
				return false
			})
			stats.engineMs += performance.now() - start
			if (open.length === 0) break
			if (stats.rounds === this.maxRounds) throw new Error(`No confirmed run after ${this.maxRounds} round trips`)
			const keys = [...wanted.values()]
			const values = await this.source.fetch(this.block, keys)
			if (values.length !== keys.length) throw new Error('State source answered a different number of reads')
			keys.forEach((key, i) => {
				this.entries.set(id(key), { key, value: values[i] as Value, status: CONFIRMED })
				fetched.add(id(key))
			})
			stats.rounds++
		}
		stats.fetched = fetched.size
		stats.unused = [...fetched].filter((key) => !used.has(key)).length
		for (const { key, value } of this.entries.values()) {
			if (key.slot === undefined && mayUseBlockhash((value as AccountValue).code)) stats.blockhash.push(key.address)
		}
		return { results, stats }
	}

	/** Remember which slots each contract read, in order, for later runs of this entry point. */
	private learn(bundle: Bundle, reads: Read[]): void {
		const order = new Map<Hex, string[]>()
		for (const { key } of reads) {
			if (key.slot === undefined) continue
			const slots = order.get(key.address)
			if (slots) slots.push(id(key))
			else order.set(key.address, [id(key)])
		}
		this.patterns.set(entryPoint(bundle), order)
	}

	/** The pattern of a bundle's entry point as the tables host.c reads, with the values known now. */
	private pattern(bundle: Bundle) {
		const order = [...(this.patterns.get(entryPoint(bundle)) ?? [])].sort(([a], [b]) => (a < b ? -1 : 1))
		const groups = new Uint8Array(order.length * GROUP_SIZE || 1)
		const values = new Uint8Array(order.reduce((n, [, slots]) => n + slots.length, 0) * 32 || 1)
		const view = new DataView(groups.buffer)
		let next = 0
		order.forEach(([address, slots], i) => {
			groups.set(bytes(address, 20), i * GROUP_SIZE)
			view.setUint32(i * GROUP_SIZE + 20, next, true)
			view.setUint32(i * GROUP_SIZE + 24, slots.length, true)
			for (const slot of slots) values.set(this.entries.get(slot)?.value as Uint8Array, next++ * 32)
		})
		return { groups, length: order.length, values }
	}

	/** Run one bundle once and return its outcome with every state read it made. */
	private execute(bundle: Bundle) {
		const { groups, length: count, values } = this.pattern(bundle)
		this.borrowed.guesses = [groups, values]
		host.host_begin(this.context, ptr(groups), count, ptr(values))
		const table = host.host_vtable() as Pointer
		const outcome = this.engine.run(this.block, table, this.context, bundle.calls, bundle.overrides)
		if (host.host_failed(this.context)) throw new Error('Out of memory while recording state reads')
		const length = Number(host.host_log_len(this.context))
		const reads: Read[] = []
		if (length > 0) {
			const log = new Uint8Array(toArrayBuffer(host.host_log(this.context) as Pointer, 0, length * READ_SIZE)).slice()
			const seen = new Set<string>()
			for (let at = 0; at < log.length; at += READ_SIZE) {
				const address = hex(log.subarray(at + 1, at + 21))
				const key: Key = log[at] === 1 ? { address, slot: hex(log.subarray(at + 21, at + 53)) } : { address }
				if (seen.has(id(key))) continue
				seen.add(id(key))
				reads.push({ key, guessed: log[at + 53] === 1 })
			}
		}
		return { outcome, reads }
	}

	/** Lay the known state out as the sorted tables host.c searches. */
	private load(): void {
		// Lowercase hex sorts like the bytes it encodes, which is the order memcmp expects.
		const sorted = [...this.entries].sort(([a], [b]) => (a < b ? -1 : 1)).map(([, entry]) => entry)
		const accounts = sorted.filter((e) => e.key.slot === undefined)
		const slots = sorted.filter((e) => e.key.slot !== undefined)
		const accountTable = new Uint8Array(accounts.length * ACCOUNT_SIZE || 1)
		const slotTable = new Uint8Array(slots.length * SLOT_SIZE || 1)
		const code = new Uint8Array(accounts.reduce((n, e) => n + (e.value as AccountValue).code.length, 0) || 1)
		const view = new DataView(accountTable.buffer)
		let offset = 0
		accounts.forEach((e, i) => {
			const at = i * ACCOUNT_SIZE
			const value = e.value as AccountValue
			accountTable.set(bytes(e.key.address, 20), at)
			accountTable[at + 20] = e.status
			accountTable[at + 21] = value.nonce > 0n || value.code.length > 0 || value.balance.some((b) => b !== 0) ? 1 : 0
			accountTable.set(value.balance, at + 24)
			view.setBigUint64(at + 56, value.nonce, true)
			view.setUint32(at + 64, offset, true)
			view.setUint32(at + 68, value.code.length, true)
			code.set(value.code, offset)
			offset += value.code.length
		})
		slots.forEach((e, i) => {
			const at = i * SLOT_SIZE
			slotTable.set(bytes(e.key.address, 20), at)
			slotTable.set(bytes(e.key.slot as Hex, 32), at + 20)
			slotTable.set(e.value as Uint8Array, at + 52)
			slotTable[at + 84] = e.status
		})
		this.borrowed.tables = [accountTable, slotTable, code]
		host.host_load(this.context, ptr(accountTable), accounts.length, ptr(slotTable), slots.length, ptr(code))
	}

	[Symbol.dispose](): void {
		if (this.busy) throw new Error('Cannot dispose a fork while a simulation runs')
		if (this.context) host.host_free(this.context)
		this.context = null
	}
}
