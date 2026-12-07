import { GuillotineError } from '../errors.js'
import {
	BLOCK_TX_SIZE,
	EXECUTION_OPTIONS_SIZE,
	type HandleToken,
	JIT_STATS_SIZE,
	type NativeBackend,
	type RawBlockResult,
	type RawExecutionResult,
	type RawLogEntry,
} from '../native/backend.js'
import { loadNativeBackend } from '../native/library.js'
import { Address } from '../primitives/address.js'
import { Bytes } from '../primitives/bytes.js'
import { U256 } from '../primitives/u256.js'
import {
	ExecutionResult,
	type LogEntry,
	type SelfDestructRecord,
	type StorageAccessRecord,
} from './execution-result.js'

/** Block context copied into the native EVM at creation or updated via `setBlockInfo`. */
export interface BlockInfo {
	number?: bigint
	/** Defaults to the current Unix time in seconds. */
	timestamp?: bigint
	gasLimit?: bigint
	coinbase?: Address
	baseFee?: bigint
	/** 0 to 2^64-1 as a bigint, or a non-negative safe integer number. Defaults to 1. */
	chainId?: bigint | number
	difficulty?: bigint
	/** Exactly 32 bytes. */
	prevRandao?: Bytes
}

/** Native `call_type` tags from `guillotine.h`. */
export enum CallType {
	CALL = 0,
	CALLCODE = 1,
	DELEGATECALL = 2,
	STATICCALL = 3,
	CREATE = 4,
	CREATE2 = 5,
}

/** Supported hardforks for runtime fork selection (`guillotine_evm_create_with_fork`). */
export type Hardfork = 'shanghai' | 'cancun' | 'prague' | 'osaka' | 'amsterdam' | 'bogota'

const HARDFORK_IDS: Record<Hardfork, number> = {
	shanghai: 15,
	cancun: 16,
	prague: 17,
	osaka: 18,
	amsterdam: 19,
	bogota: 20,
}

/** Parameters for one top-level message call or contract creation. */
export interface ExecutionParams {
	caller: Address
	/** Ignored by the native EVM for CREATE and CREATE2. */
	to: Address
	value: U256
	/** Calldata for calls, init code for CREATE/CREATE2. */
	input: Bytes
	/** Gas limit, 0 to 2^64-1. */
	gas: bigint
	/** Defaults to CALL. */
	callType?: CallType
	/** CREATE2 salt; defaults to zero. */
	salt?: U256
}

/** Experimental Hegotá frame transaction; nonceKey is a 192-bit nonce lane. */
export interface FrameTransactionParams {
    from: Address
    nonce: bigint
    nonceKey?: bigint
    gasLimit: bigint
    maxFeePerGas: U256
    maxPriorityFeePerGas?: U256
    frames: readonly { mode: 0 | 1 | 2; target: Address; gasLimit: bigint; data?: Bytes }[]
}

/** Parameters for full Ethereum transaction execution (`executeTx`). */
export interface TransactionParams {
	/** 0=legacy, 1=EIP-2930, 2=EIP-1559, 3=EIP-4844, 4=EIP-7702. Defaults to 2 when maxFeePerGas is set, else 0. */
	txType?: number
	from: Address
	/** Omit or pass null for contract creation (CREATE). */
	to?: Address | null
	/** When set, enforces strict sender nonce equality before incrementing. */
	nonce?: bigint
	gasLimit: bigint
	value?: U256
	gasPrice?: U256
	maxFeePerGas?: U256
	maxPriorityFeePerGas?: U256
	input?: Bytes
	/** Skip sender balance deduction (useful for eth_call / simulation). */
	disableBalanceCheck?: boolean
}

/**
 * Execution tiers of an EVM. Tiers change how fast code runs, never what it computes:
 * every combination returns the same results, gas and state.
 *
 * - Tier 0: baseline interpreter for code that misses the dispatch cache.
 * - Tier 1: preprocessed dispatch schedule, with or without opcode fusion.
 * - Tier 2: native code for hot contracts (JIT; AArch64 and x86_64 hosts).
 */
export interface ExecutionOptions {
	/** Run code that misses the dispatch cache in the Tier 0 interpreter. Defaults to true. */
	enableColdTier0?: boolean
	/**
	 * Static gas a Tier 0 frame executes before a backward jump promotes it to Tier 1.
	 * With Tier 0 enabled, the native library accepts its build value (50000).
	 * With Tier 0 disabled, it ignores this option.
	 */
	coldTier0OsrGas?: bigint
	/** Compile hot contracts to native code. Defaults to false. */
	enableJit?: boolean
	/** Calls of one code hash before it compiles; 0 and 1 compile on first use. Defaults to 2. */
	jitHotThreshold?: number
	/** Fuse common opcode sequences into one dispatch step. Defaults to true. */
	enableFusion?: boolean
}

/** The tiers an EVM runs with, as the native library reports them. */
export interface ResolvedExecutionOptions {
	enableColdTier0: boolean
	coldTier0OsrGas: bigint
	/** False on a host without native code support, whatever was requested. */
	enableJit: boolean
	/** At least one for an active JIT. Handles without a JIT cache report two. */
	jitHotThreshold: number
	enableFusion: boolean
}

/** Counters of the native JIT of one EVM. */
export interface JitStats {
	/** Frames that ran as native code. */
	nativeFrames: bigint
	/** Frames of deployed code the interpreter ran instead (not hot yet, or not compilable). */
	interpretedFrames: bigint
	/** Frames of code without a hash to cache under (init code, EIP-7702 designators). */
	unhashedFrames: bigint
	/** Compilations that failed with an error. */
	compileFailures: bigint
}

/** Outcome of one transaction of `executeBlockParallel`, at the transaction's index. */
export interface BlockTransactionResult {
	success: boolean
	/** Gas the sender paid for, after refunds and the EIP-7623 floor. */
	gasUsed: bigint
	/** `gasLimit - gasUsed`. */
	gasLeft: bigint
	/** Return data, or the revert data of a reverted transaction. */
	output: Bytes
	/** Logs of a successful transaction. */
	logs: LogEntry[]
	createdAddress: Address | null
}

export interface BlockExecutionResult {
	results: BlockTransactionResult[]
	/** Sum of `gasUsed` over the block. */
	gasUsed: bigint
	/** Worker threads that ran: `min(threads, transactions)`. */
	threads: number
	/** Scheduling statistics. They vary from run to run; the results never do. */
	executions: bigint
	reexecutions: bigint
	validations: bigint
}

export interface BlockExecutionOptions {
	/** Block-STM worker threads, 1 to 256. Defaults to 4. */
	threads?: number
}

export interface CreateOptions extends ExecutionOptions {
	/** Enable full per-opcode `structLogs` trace JSON on calls. */
	tracing?: boolean
	/** Enable structured Geth `callTracer` JSON without per-opcode `structLogs` overhead. */
	callTracer?: boolean
	/** Select Shanghai through Bogota. Defaults to Osaka; PQ precompiles require explicit opt-in. */
	hardfork?: Hardfork
	/** Path to `guillotine.node` or `libguillotine_ffi`. Defaults to env vars, then bundled prebuilds. */
	libraryPath?: string
}

const U64_MAX = (1n << 64n) - 1n
const U32_MAX = 0xffff_ffff
const MAX_BLOCK_THREADS = 256
const DEFAULT_BLOCK_THREADS = 4
const BLOCK_INFO_SIZE = 104
const CONFIG_MAINNET = 0
const CONFIG_TRACER = 1
const CONFIG_CALL_TRACER = 3

function u64(name: string, value: bigint, max: bigint = U64_MAX): bigint {
	if (value < 0n || value > max) {
		throw GuillotineError.invalidValue(`${name} must be between 0 and ${max}, got ${value}`)
	}
	return value
}

function chainId(value: bigint | number): bigint {
	if (typeof value === 'number') {
		if (!Number.isSafeInteger(value) || value < 0) {
			throw GuillotineError.invalidValue(
				`chainId must be an integer between 0 and ${Number.MAX_SAFE_INTEGER} when given as a number (use a bigint up to ${U64_MAX}), got ${value}`,
			)
		}
		return BigInt(value)
	}
	if (typeof value !== 'bigint') {
		throw GuillotineError.invalidValue(`chainId must be a bigint or number, got ${typeof value}`)
	}
	return u64('chainId', value)
}

function encodeBlockInfo(blockInfo: BlockInfo): Uint8Array {
	const block = new Uint8Array(BLOCK_INFO_SIZE)
	const view = new DataView(block.buffer)
	view.setBigUint64(0, u64('number', blockInfo.number ?? 0n), true)
	view.setBigUint64(8, u64('timestamp', blockInfo.timestamp ?? BigInt(Math.floor(Date.now() / 1000))), true)
	view.setBigUint64(16, u64('gasLimit', blockInfo.gasLimit ?? 30_000_000n), true)
	block.set((blockInfo.coinbase ?? Address.zero()).toBytes(), 24)
	view.setBigUint64(48, u64('baseFee', blockInfo.baseFee ?? 0n), true)
	view.setBigUint64(56, chainId(blockInfo.chainId ?? 1n), true)
	view.setBigUint64(64, u64('difficulty', blockInfo.difficulty ?? 0n), true)
	if (blockInfo.prevRandao !== undefined) {
		if (blockInfo.prevRandao.length() !== 32) {
			throw GuillotineError.invalidValue(`prevRandao must be 32 bytes, got ${blockInfo.prevRandao.length()}`)
		}
		block.set(blockInfo.prevRandao.toBytes(), 72)
	}
	return block
}

const EXECUTION_OPTION_KEYS = [
	'enableColdTier0',
	'coldTier0OsrGas',
	'enableJit',
	'jitHotThreshold',
	'enableFusion',
] as const satisfies readonly (keyof ExecutionOptions)[]

function hasExecutionOptions(options: ExecutionOptions): boolean {
	return EXECUTION_OPTION_KEYS.some((key) => options[key] !== undefined)
}

// LP64 layout of GuillotineExecutionOptions in sdks/c/include/guillotine.h:
// 0: struct_size (u32), 4: enable_cold_tier0, 5: enable_jit, 6: enable_fusion,
// 8: jit_hot_threshold (u32), 16: cold_tier0_osr_gas (u64).
function decodeExecutionOptions(buf: Uint8Array): ResolvedExecutionOptions {
	if (buf.length < EXECUTION_OPTIONS_SIZE) {
		throw GuillotineError.memoryError(`Native execution options hold ${buf.length} bytes`)
	}
	const view = new DataView(buf.buffer, buf.byteOffset, buf.byteLength)
	return {
		enableColdTier0: view.getUint8(4) !== 0,
		enableJit: view.getUint8(5) !== 0,
		enableFusion: view.getUint8(6) !== 0,
		jitHotThreshold: view.getUint32(8, true),
		coldTier0OsrGas: view.getBigUint64(16, true),
	}
}

/** Overlay the caller's choices on the native defaults (`defaults` is not modified). */
function encodeExecutionOptions(defaults: Uint8Array, options: ExecutionOptions): Uint8Array {
	const buf = defaults.slice(0, EXECUTION_OPTIONS_SIZE)
	const view = new DataView(buf.buffer)
	view.setUint32(0, EXECUTION_OPTIONS_SIZE, true)
	if (options.enableColdTier0 !== undefined) view.setUint8(4, options.enableColdTier0 ? 1 : 0)
	if (options.enableJit !== undefined) view.setUint8(5, options.enableJit ? 1 : 0)
	if (options.enableFusion !== undefined) view.setUint8(6, options.enableFusion ? 1 : 0)
	if (options.jitHotThreshold !== undefined) {
		const threshold = options.jitHotThreshold
		if (!Number.isInteger(threshold) || threshold < 0 || threshold > U32_MAX) {
			throw GuillotineError.invalidValue(
				`jitHotThreshold must be an integer between 0 and ${U32_MAX}, got ${threshold}`,
			)
		}
		view.setUint32(8, threshold, true)
	}
	if (options.coldTier0OsrGas !== undefined) {
		view.setBigUint64(16, u64('coldTier0OsrGas', options.coldTier0OsrGas), true)
	}
	return buf
}

interface NativeTransaction {
	txType: number
	from: Uint8Array
	to: Uint8Array | null
	nonce: bigint | null
	gasLimit: bigint
	value: Uint8Array
	gasPrice: Uint8Array
	maxFeePerGas: Uint8Array | null
	maxPriorityFeePerGas: Uint8Array
	input: Uint8Array
	disableBalanceCheck: boolean
}

function toNativeTransaction(params: TransactionParams): NativeTransaction {
	const txType = params.txType ?? (params.maxFeePerGas !== undefined ? 2 : 0)
	if (!Number.isInteger(txType) || txType < 0 || txType > 4) {
		throw GuillotineError.invalidValue(`txType must be an integer between 0 and 4, got ${txType}`)
	}
	return {
		txType,
		from: params.from.toBytes(),
		to: params.to !== undefined && params.to !== null ? params.to.toBytes() : null,
		nonce: params.nonce !== undefined ? u64('nonce', params.nonce) : null,
		gasLimit: u64('gasLimit', params.gasLimit),
		value: (params.value ?? U256.zero()).toBytes(),
		gasPrice: (params.gasPrice ?? U256.zero()).toBytes(),
		maxFeePerGas: params.maxFeePerGas !== undefined ? params.maxFeePerGas.toBytes() : null,
		maxPriorityFeePerGas: (params.maxPriorityFeePerGas ?? U256.zero()).toBytes(),
		input: (params.input ?? Bytes.empty()).toBytes(),
		disableBalanceCheck: params.disableBalanceCheck ?? false,
	}
}

// One GuillotineBlockTx record: TxParamsFFI (LP64) followed by the list fields, which
// this binding leaves zero. The backend fills the input pointer (208) and length (216).
// 0: tx_type, 1: from (20), 21: to (20), 41: has_to, 48: nonce, 56: has_nonce,
// 64: gas_limit, 72: value (32), 104: gas_price (32), 136: max_fee_per_gas (32),
// 168: has_max_fee, 169: max_priority_fee_per_gas (32), 224: disable_balance_check.
function encodeBlockTx(records: Uint8Array, index: number, tx: NativeTransaction): void {
	if (tx.txType < 0 || tx.txType > 2 || !Number.isInteger(tx.txType)) {
		throw GuillotineError.unsupportedOperation(
			`executeBlockParallel supports transaction types 0, 1 and 2 without lists; transaction ${index} has type ${tx.txType}`,
		)
	}
	const base = index * BLOCK_TX_SIZE
	const view = new DataView(records.buffer, records.byteOffset, records.byteLength)
	records[base] = tx.txType
	records.set(tx.from, base + 1)
	if (tx.to !== null) {
		records.set(tx.to, base + 21)
		records[base + 41] = 1
	}
	if (tx.nonce !== null) {
		view.setBigUint64(base + 48, tx.nonce, true)
		records[base + 56] = 1
	}
	view.setBigUint64(base + 64, tx.gasLimit, true)
	records.set(tx.value, base + 72)
	records.set(tx.gasPrice, base + 104)
	if (tx.maxFeePerGas !== null) {
		records.set(tx.maxFeePerGas, base + 136)
		records[base + 168] = 1
	}
	records.set(tx.maxPriorityFeePerGas, base + 169)
	records[base + 224] = tx.disableBalanceCheck ? 1 : 0
}

function toLogEntries(raw: readonly RawLogEntry[]): LogEntry[] {
	return raw.map((entry) => ({
		address: Address.fromBytes(entry.address),
		topics: entry.topics.map((t) => U256.fromBytes(t)),
		data: Bytes.fromBytes(entry.data),
	}))
}

function toBlockResult(raw: RawBlockResult): BlockExecutionResult {
	return {
		results: raw.results.map((tx) => ({
			success: tx.success,
			gasUsed: tx.gasUsed,
			gasLeft: tx.gasLeft,
			output: Bytes.fromBytes(tx.output),
			logs: toLogEntries(tx.logs),
			createdAddress: tx.createdAddress !== null ? Address.fromBytes(tx.createdAddress) : null,
		})),
		gasUsed: raw.gasUsed,
		threads: raw.threads,
		executions: raw.executions,
		reexecutions: raw.reexecutions,
		validations: raw.validations,
	}
}

function toExecutionResult(raw: RawExecutionResult): ExecutionResult {
	const logs = toLogEntries(raw.logs)
	const selfdestructs: SelfDestructRecord[] = raw.selfdestructs.map((sd) => ({
		contract: Address.fromBytes(sd.contract),
		beneficiary: Address.fromBytes(sd.beneficiary),
	}))
	const accessedAddresses: Address[] = raw.accessedAddresses.map((addr) => Address.fromBytes(addr))
	const accessedStorage: StorageAccessRecord[] = raw.accessedStorage.map((st) => ({
		address: Address.fromBytes(st.address),
		slot: U256.fromBytes(st.slot),
	}))
	const createdAddress = raw.createdAddress !== null ? Address.fromBytes(raw.createdAddress) : null
	return new ExecutionResult(
		raw.success,
		raw.gasLeft,
		Bytes.fromBytes(raw.output),
		raw.errorMessage,
		logs,
		selfdestructs,
		accessedAddresses,
		accessedStorage,
		createdAddress,
		raw.traceJson,
	)
}

interface NativeHandle {
	readonly id: number
	readonly backend: NativeBackend
	handle: HandleToken | null
}

const liveHandles = new Set<number>()
let nextHandleId = 1
let spuriousFinalizations = 0

function release(state: NativeHandle): boolean {
	const handle = state.handle
	if (handle === null) return false
	state.handle = null
	liveHandles.delete(state.id)
	state.backend.destroyEvm(handle)
	return true
}

const finalizer = new FinalizationRegistry<NativeHandle>((state) => {
	if (!release(state)) spuriousFinalizations++
})

/**
 * Internal diagnostics for tests: ids of native handles not yet destroyed, and the number of
 * finalizer callbacks that found their handle already released (always 0 unless unregister failed).
 */
export function nativeHandleStats(): { live: ReadonlySet<number>; spuriousFinalizations: number } {
	return { live: new Set(liveHandles), spuriousFinalizations }
}

function cause(error: unknown): Error {
	return error instanceof Error ? error : new Error(String(error))
}

/**
 * A Guillotine EVM instance backed by either the zero-node-gyp Node-API addon
 * (`guillotine.node`, working in Node.js >=20, Bun >=1.1, and Deno) or Bun FFI
 * (`libguillotine_ffi`). Each instance owns separate state; release it with
 * `dispose()`, `close()`, or a `using` declaration.
 */
export class GuillotineEvm implements Disposable {
	private readonly state: NativeHandle
	private readonly backend: NativeBackend
	readonly tracing: boolean
	readonly callTracer: boolean

	private constructor(backend: NativeBackend, handle: HandleToken, tracing: boolean, callTracer: boolean) {
		this.backend = backend
		this.tracing = tracing
		this.callTracer = callTracer
		this.state = { id: nextHandleId++, backend, handle }
		liveHandles.add(this.state.id)
		finalizer.register(this, this.state, this)
	}

	/** Active native transport (`'napi'` in Node.js / Node-API mode, `'bun-ffi'` for Bun FFI). */
	get runtime(): 'napi' | 'bun-ffi' {
		return this.backend.runtime
	}

	/** Create an EVM with the given block context. */
	static async create(blockInfo: BlockInfo = {}, options: CreateOptions = {}): Promise<GuillotineEvm> {
		const block = encodeBlockInfo(blockInfo)
		const tracing = options.tracing ?? false
		const callTracer = options.callTracer ?? false
		if (tracing && callTracer) {
			throw GuillotineError.invalidValue('Cannot enable both tracing (structLogs) and callTracer at the same time')
		}
		if (options.hardfork !== undefined && (tracing || callTracer)) {
			throw GuillotineError.unsupportedOperation(
				'Custom hardfork cannot currently be combined with tracing or callTracer',
			)
		}
		const forkId = options.hardfork !== undefined ? HARDFORK_IDS[options.hardfork] : undefined
		if (options.hardfork !== undefined && forkId === undefined) {
			throw GuillotineError.invalidValue(`Unknown hardfork: ${String(options.hardfork)}`)
		}

		const tiers = hasExecutionOptions(options)
		if (tiers && (tracing || callTracer || options.hardfork !== undefined)) {
			throw GuillotineError.unsupportedOperation(
				'Execution options (enableColdTier0, coldTier0OsrGas, enableJit, jitHotThreshold, enableFusion) cannot be combined with tracing, callTracer or hardfork',
			)
		}

		const backend = await loadNativeBackend(options.libraryPath)
		const configByte = tracing ? CONFIG_TRACER : callTracer ? CONFIG_CALL_TRACER : CONFIG_MAINNET
		const handle = tiers
			? backend.createEvmWithOptions(block, encodeExecutionOptions(backend.defaultExecutionOptions(), options))
			: backend.createEvm(block, configByte, forkId)
		if (handle === null) {
			throw GuillotineError.vmCreationFailed(`Failed to create EVM: ${backend.getLastError()}`)
		}
		return new GuillotineEvm(backend, handle, tracing, callTracer)
	}

	/** True until `dispose()` or `close()` releases the native handle. */
	get isOpen(): boolean {
		return this.state.handle !== null
	}

	/** Update block context in place without recreating the EVM or discarding its dispatch cache. */
	async setBlockInfo(blockInfo: BlockInfo): Promise<void> {
		const handle = this.open()
		const block = encodeBlockInfo(blockInfo)
		this.check(this.backend.setBlockInfo(handle, block), 'set block info')
	}

	/** Execute a message call or contract creation and commit its state changes. */
	async call(params: ExecutionParams): Promise<ExecutionResult> {
		const handle = this.open()
		return this.runCall(params, (caller, to, value, input, gas, callType, salt) =>
			this.backend.call(handle, caller, to, value, input, gas, callType, salt),
		)
	}

	/** Execute a CALL without committing database changes. */
	async simulate(params: ExecutionParams): Promise<ExecutionResult> {
		const handle = this.open()
		const callType = params.callType ?? CallType.CALL
		if (callType !== CallType.CALL) {
			throw GuillotineError.unsupportedOperation(`simulate supports CALL only, got ${CallType[callType] ?? callType}`)
		}
		return this.runCall(params, (caller, to, value, input, gas, ct, salt) =>
			this.backend.simulate(handle, caller, to, value, input, gas, ct, salt),
		)
	}

	/** Mount or remove the experimental PQ precompile pack. */
	enablePqPrecompiles(enabled = true): void {
		this.check(this.backend.enablePqPrecompiles(this.open(), enabled), 'enable PQ precompiles')
	}

	async executeFrameTx(params: FrameTransactionParams): Promise<ExecutionResult> {
		const handle = this.open()
		if (params.frames.length < 1 || params.frames.length > 64) {
			throw GuillotineError.invalidValue('Frame transaction requires 1..64 frames')
		}
		const key = params.nonceKey ?? 0n
		if (key < 0n || key >= (1n << 192n)) throw GuillotineError.invalidValue('nonceKey exceeds u192')
		const header = new Uint8Array(192)
		const view = new DataView(header.buffer)
		header.set(params.from.toBytes(), 0)
		for (let i = 0; i < 24; i++) header[43 - i] = Number((key >> BigInt(8 * i)) & 255n)
		view.setBigUint64(48, u64('nonce', params.nonce), true)
		view.setBigUint64(56, u64('gasLimit', params.gasLimit), true)
		header.set(params.maxFeePerGas.toBytes(), 64)
		header.set((params.maxPriorityFeePerGas ?? U256.zero()).toBytes(), 96)
		const records = new Uint8Array(params.frames.length * 48)
		const fv = new DataView(records.buffer)
		const inputs = params.frames.map((frame, index) => {
			if (![0, 1, 2].includes(frame.mode)) throw GuillotineError.invalidValue('Invalid frame mode')
			records[index * 48] = frame.mode
			records.set(frame.target.toBytes(), index * 48 + 1)
			fv.setBigUint64(index * 48 + 24, u64('frame gasLimit', frame.gasLimit), true)
			return (frame.data ?? Bytes.empty()).toBytes()
		})
		const raw = this.backend.executeFrameTx(handle, header, records, inputs)
		if (raw === null) throw GuillotineError.executionFailed(this.backend.getLastError())
		return toExecutionResult(raw)
	}

	/**
	 * Execute a full Ethereum transaction (intrinsic gas, EIP-1559 fee validation,
	 * EIP-7623 calldata floor, EIP-3529 refund cap, EIP-7825 gas cap, coinbase tip).
	 */
	async executeTx(params: TransactionParams): Promise<ExecutionResult> {
		const handle = this.open()
		const tx = toNativeTransaction(params)
		let raw: RawExecutionResult | null
		try {
			raw = this.backend.executeTx(
				handle,
				tx.txType,
				tx.from,
				tx.to,
				tx.nonce,
				tx.gasLimit,
				tx.value,
				tx.gasPrice,
				tx.maxFeePerGas,
				tx.maxPriorityFeePerGas,
				tx.input,
				tx.disableBalanceCheck,
			)
		} catch (error) {
			throw GuillotineError.executionFailed('Native executeTx threw', cause(error))
		}
		if (raw === null) {
			throw GuillotineError.executionFailed(`Transaction execution failed: ${this.backend.getLastError()}`)
		}
		return toExecutionResult(raw)
	}

	/**
	 * Execute the transactions of one block, in order, on Block-STM worker threads and
	 * commit the post-state. For every thread count the per-transaction results and the
	 * post-state are those of calling `executeTx` for each transaction in turn.
	 *
	 * Opt-in: the EVM must run Osaka (the default) and the transactions must be of
	 * type 0, 1 or 2. A transaction that fails admission (nonce, balance, intrinsic
	 * gas, EIP-7825 gas cap, fee caps) makes the block invalid: the call throws `ExecutionFailed` naming
	 * the transaction index and the state is unchanged.
	 */
	async executeBlockParallel(
		transactions: readonly TransactionParams[],
		options: BlockExecutionOptions = {},
	): Promise<BlockExecutionResult> {
		const handle = this.open()
		const threads = options.threads ?? DEFAULT_BLOCK_THREADS
		if (!Number.isInteger(threads) || threads < 1 || threads > MAX_BLOCK_THREADS) {
			throw GuillotineError.invalidValue(
				`threads must be an integer between 1 and ${MAX_BLOCK_THREADS}, got ${threads}`,
			)
		}
		const records = new Uint8Array(transactions.length * BLOCK_TX_SIZE)
		const inputs = transactions.map((params, index) => {
			const tx = toNativeTransaction(params)
			encodeBlockTx(records, index, tx)
			return tx.input
		})
		let raw: RawBlockResult | null
		try {
			raw = this.backend.executeBlockParallel(handle, records, inputs, threads)
		} catch (error) {
			throw GuillotineError.executionFailed('Native executeBlockParallel threw', cause(error))
		}
		if (raw === null) {
			throw GuillotineError.executionFailed(`Block execution failed: ${this.backend.getLastError()}`)
		}
		return toBlockResult(raw)
	}

	/** The execution tiers this EVM runs with, as the native library reports them. */
	async getExecutionOptions(): Promise<ResolvedExecutionOptions> {
		const handle = this.open()
		const out = this.backend.getExecutionOptions(handle)
		if (out === null) {
			throw GuillotineError.stateError(`Failed to get execution options: ${this.backend.getLastError()}`)
		}
		return decodeExecutionOptions(out)
	}

	/** JIT counters, or null when this EVM runs without the JIT. */
	async getJitStats(): Promise<JitStats | null> {
		const handle = this.open()
		const out = this.backend.getJitStats(handle)
		if (out === null) return null
		if (out.length < JIT_STATS_SIZE) {
			throw GuillotineError.memoryError(`Native JIT stats hold ${out.length} bytes`)
		}
		const view = new DataView(out.buffer, out.byteOffset, out.byteLength)
		return {
			nativeFrames: view.getBigUint64(0, true),
			interpretedFrames: view.getBigUint64(8, true),
			unhashedFrames: view.getBigUint64(16, true),
			compileFailures: view.getBigUint64(24, true),
		}
	}

	/** True when the native library can run JIT-compiled code on this host. */
	static async jitSupported(libraryPath?: string): Promise<boolean> {
		const backend = await loadNativeBackend(libraryPath)
		return backend.jitSupported()
	}

	async setBalance(address: Address, balance: U256): Promise<void> {
		const handle = this.open()
		this.check(this.backend.setBalance(handle, address.toBytes(), balance.toBytes()), 'set balance')
	}

	async setNonce(address: Address, nonce: bigint): Promise<void> {
		const handle = this.open()
		this.check(this.backend.setNonce(handle, address.toBytes(), u64('nonce', nonce)), 'set nonce')
	}

	async getNonce(address: Address): Promise<bigint> {
		const handle = this.open()
		const nonce = this.backend.getNonce(handle, address.toBytes())
		if (nonce === null) {
			throw GuillotineError.stateError(`Failed to get nonce: ${this.backend.getLastError()}`)
		}
		return nonce
	}

	async setCode(address: Address, code: Bytes): Promise<void> {
		const handle = this.open()
		this.check(this.backend.setCode(handle, address.toBytes(), code.toBytes()), 'set code')
	}

	async setStorage(address: Address, key: U256, value: U256): Promise<void> {
		const handle = this.open()
		this.check(this.backend.setStorage(handle, address.toBytes(), key.toBytes(), value.toBytes()), 'set storage')
	}

	async getBalance(address: Address): Promise<U256> {
		const handle = this.open()
		const out = this.backend.getBalance(handle, address.toBytes())
		if (out === null) {
			throw GuillotineError.stateError(`Failed to get balance: ${this.backend.getLastError()}`)
		}
		return U256.fromBytes(out)
	}

	async getStorage(address: Address, key: U256): Promise<U256> {
		const handle = this.open()
		const out = this.backend.getStorage(handle, address.toBytes(), key.toBytes())
		if (out === null) {
			throw GuillotineError.stateError(`Failed to get storage: ${this.backend.getLastError()}`)
		}
		return U256.fromBytes(out)
	}

	async getCode(address: Address): Promise<Bytes> {
		const handle = this.open()
		const out = this.backend.getCode(handle, address.toBytes())
		if (out === null) {
			throw GuillotineError.stateError(`Failed to get code: ${this.backend.getLastError()}`)
		}
		return out.length === 0 ? Bytes.empty() : Bytes.fromBytes(out)
	}

	/** Release the native handle. Safe to call more than once. */
	dispose(): void {
		if (this.state.handle === null) return
		finalizer.unregister(this)
		release(this.state)
	}

	/** Alias of `dispose()`. */
	close(): void {
		this.dispose()
	}

	[Symbol.dispose](): void {
		this.dispose()
	}

	private open(): HandleToken {
		const handle = this.state.handle
		if (handle === null) throw GuillotineError.vmNotInitialized('EVM instance is not initialized: it was closed')
		return handle
	}

	private check(ok: boolean, operation: string): void {
		if (!ok) throw GuillotineError.stateError(`Failed to ${operation}: ${this.backend.getLastError()}`)
	}

	private runCall(
		params: ExecutionParams,
		invoke: (
			caller: Uint8Array,
			to: Uint8Array,
			value: Uint8Array,
			input: Uint8Array,
			gas: bigint,
			callType: number,
			salt: Uint8Array,
		) => RawExecutionResult | null,
	): ExecutionResult {
		const callType = params.callType ?? CallType.CALL
		if (CallType[callType] === undefined) {
			throw GuillotineError.invalidValue(`Unknown call type ${callType}`)
		}
		const gas = u64('gas', params.gas)
		let raw: RawExecutionResult | null
		try {
			raw = invoke(
				params.caller.toBytes(),
				params.to.toBytes(),
				params.value.toBytes(),
				params.input.toBytes(),
				gas,
				callType,
				(params.salt ?? U256.zero()).toBytes(),
			)
		} catch (error) {
			throw GuillotineError.executionFailed('Native call threw', cause(error))
		}
		if (raw === null) {
			throw GuillotineError.executionFailed(`EVM execution failed: ${this.backend.getLastError()}`)
		}
		return toExecutionResult(raw)
	}
}
