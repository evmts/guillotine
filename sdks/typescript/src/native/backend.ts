/**
 * Runtime-agnostic interface over Guillotine's native EVM engine.
 * Implemented by both the Node-API addon (`guillotine.node`, working in Node.js >=20,
 * Bun >=1.1, and Deno) and Bun FFI (`libguillotine_ffi.{dylib,so,dll}`).
 */

export type HandleToken = bigint | number

export interface RawLogEntry {
	readonly address: Uint8Array
	readonly topics: readonly Uint8Array[]
	readonly data: Uint8Array
}

export interface RawSelfDestructRecord {
	readonly contract: Uint8Array
	readonly beneficiary: Uint8Array
}

export interface RawStorageAccessRecord {
	readonly address: Uint8Array
	readonly slot: Uint8Array
}

export interface RawExecutionResult {
	readonly success: boolean
	readonly gasLeft: bigint
	readonly output: Uint8Array
	readonly errorMessage: string | null
	readonly logs: readonly RawLogEntry[]
	readonly selfdestructs: readonly RawSelfDestructRecord[]
	readonly accessedAddresses: readonly Uint8Array[]
	readonly accessedStorage: readonly RawStorageAccessRecord[]
	readonly createdAddress: Uint8Array | null
	readonly traceJson: string | null
}

/** Outcome of one transaction of a block, at the transaction's index. */
export interface RawBlockTxResult {
	readonly success: boolean
	readonly gasUsed: bigint
	readonly gasLeft: bigint
	readonly output: Uint8Array
	readonly logs: readonly RawLogEntry[]
	readonly createdAddress: Uint8Array | null
}

export interface RawBlockResult {
	readonly results: readonly RawBlockTxResult[]
	readonly gasUsed: bigint
	readonly threads: number
	readonly executions: bigint
	readonly reexecutions: bigint
	readonly validations: bigint
}

/** Byte size of `GuillotineExecutionOptions` (LP64 little-endian layout of `guillotine.h`). */
export const EXECUTION_OPTIONS_SIZE = 24
/** Byte size of `GuillotineJitStats`. */
export const JIT_STATS_SIZE = 32
/** Byte size of one `GuillotineBlockTx` record. */
export const BLOCK_TX_SIZE = 288

export interface NativeBackend {
	getChainId(handle: HandleToken): bigint | null
	chainCount(): number
	chainInfo(chainId: bigint): Uint8Array | null
	chainInfoAt(index: number): Uint8Array | null
	chainIdFromName(name: Uint8Array): bigint | null

	readonly runtime: 'napi' | 'bun-ffi'
	readonly path: string
	getLastError(): string
	createEvm(blockInfoBuf: Uint8Array, configByte: number, hardforkId?: number): HandleToken | null
	destroyEvm(handle: HandleToken): void
	setBlockInfo(handle: HandleToken, blockInfoBuf: Uint8Array): boolean
	setBalance(handle: HandleToken, address: Uint8Array, balance: Uint8Array): boolean
	setNonce(handle: HandleToken, address: Uint8Array, nonce: bigint): boolean
	getNonce(handle: HandleToken, address: Uint8Array): bigint | null
	setCode(handle: HandleToken, address: Uint8Array, code: Uint8Array): boolean
	setStorage(handle: HandleToken, address: Uint8Array, key: Uint8Array, value: Uint8Array): boolean
	getBalance(handle: HandleToken, address: Uint8Array): Uint8Array | null
	getStorage(handle: HandleToken, address: Uint8Array, key: Uint8Array): Uint8Array | null
	getCode(handle: HandleToken, address: Uint8Array): Uint8Array | null
	call(
		handle: HandleToken,
		caller: Uint8Array,
		to: Uint8Array,
		value: Uint8Array,
		input: Uint8Array,
		gas: bigint,
		callType: number,
		salt: Uint8Array,
	): RawExecutionResult | null
	simulate(
		handle: HandleToken,
		caller: Uint8Array,
		to: Uint8Array,
		value: Uint8Array,
		input: Uint8Array,
		gas: bigint,
		callType: number,
		salt: Uint8Array,
	): RawExecutionResult | null
	executeTx(
		handle: HandleToken,
		txType: number,
		from: Uint8Array,
		to: Uint8Array | null,
		nonce: bigint | null,
		gasLimit: bigint,
		value: Uint8Array,
		gasPrice: Uint8Array,
		maxFeePerGas: Uint8Array | null,
		maxPriorityFeePerGas: Uint8Array,
		input: Uint8Array,
		disableBalanceCheck: boolean,
		chainMeta?: Uint8Array,
		envelope?: Uint8Array,
	): RawExecutionResult | null
	/** `GuillotineExecutionOptions` of `guillotine_evm_create`, as its native bytes. */
	defaultExecutionOptions(): Uint8Array
	/** True when the native library can run JIT-compiled code on this host. */
	jitSupported(): boolean
	/** Create an Osaka EVM from a native `GuillotineExecutionOptions` buffer. */
	createEvmWithOptions(blockInfoBuf: Uint8Array, optionsBuf: Uint8Array): HandleToken | null
	createEvmForChain(blockInfoBuf: Uint8Array, chain: bigint, optionsBuf: Uint8Array): HandleToken | null
	/** The effective `GuillotineExecutionOptions` of a handle, as its native bytes. */
	getExecutionOptions(handle: HandleToken): Uint8Array | null
	/** `GuillotineJitStats` bytes, or null for a handle without the JIT. */
	getJitStats(handle: HandleToken): Uint8Array | null
	/**
	 * Execute one block on `threads` Block-STM workers. `records` holds one
	 * `GuillotineBlockTx` per transaction with its pointer fields zero; `inputs[i]`
	 * is the calldata or init code of transaction `i`.
	 */
	executeBlockParallel(
		handle: HandleToken,
		records: Uint8Array,
		inputs: readonly Uint8Array[],
		threads: number,
	): RawBlockResult | null
}
