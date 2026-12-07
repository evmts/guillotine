import { createRequire } from 'node:module'
import { resolve } from 'node:path'
import { GuillotineError } from '../errors.js'
import type { HandleToken, NativeBackend, RawBlockResult, RawExecutionResult } from './backend.js'

interface NapiAddon {
	getChainId(handle: bigint): bigint | null
	chainCount(): bigint
	chainInfo(chainId: bigint): Uint8Array | null
	chainInfoAt(index: number): Uint8Array | null
	chainIdFromName(name: Uint8Array): bigint | null

	init(): void
	getLastError(): string
	createEvm(blockInfoBuf: Uint8Array, configByte: number, hardforkId?: number): bigint | null
	destroyEvm(handle: bigint): void
	setBlockInfo(handle: bigint, blockInfoBuf: Uint8Array): boolean
	setBalance(handle: bigint, address: Uint8Array, balance: Uint8Array): boolean
	setNonce(handle: bigint, address: Uint8Array, nonce: bigint): boolean
	getNonce(handle: bigint, address: Uint8Array): bigint | null
	setCode(handle: bigint, address: Uint8Array, code: Uint8Array): boolean
	setStorage(handle: bigint, address: Uint8Array, key: Uint8Array, value: Uint8Array): boolean
	getBalance(handle: bigint, address: Uint8Array): Uint8Array | null
	getStorage(handle: bigint, address: Uint8Array, key: Uint8Array): Uint8Array | null
	getCode(handle: bigint, address: Uint8Array): Uint8Array | null
	call(
		handle: bigint,
		caller: Uint8Array,
		to: Uint8Array,
		value: Uint8Array,
		input: Uint8Array,
		gas: bigint,
		callType: number,
		salt: Uint8Array,
	): RawExecutionResult | null
	simulate(
		handle: bigint,
		caller: Uint8Array,
		to: Uint8Array,
		value: Uint8Array,
		input: Uint8Array,
		gas: bigint,
		callType: number,
		salt: Uint8Array,
	): RawExecutionResult | null
	executeTx(
		handle: bigint,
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
	defaultExecutionOptions(): Uint8Array
	jitSupported(): boolean
	createEvmWithOptions(blockInfoBuf: Uint8Array, optionsBuf: Uint8Array): bigint | null
	createEvmForChain(blockInfoBuf: Uint8Array, chain: bigint, optionsBuf: Uint8Array): bigint | null
	getExecutionOptions(handle: bigint): Uint8Array | null
	getJitStats(handle: bigint): Uint8Array | null
	executeBlockParallel(
		handle: bigint,
		records: Uint8Array,
		inputs: readonly Uint8Array[],
		threads: number,
	): RawBlockResult | null
}

function asBigInt(handle: HandleToken): bigint {
	return typeof handle === 'bigint' ? handle : BigInt(handle)
}

/** Load the zero-node-gyp Node-API addon (`guillotine.node`) via Node's native loader. */
export function loadNapiBackend(path: string): NativeBackend {
	const require = createRequire(import.meta.url)
	const resolvedPath = resolve(path)
	let addon: NapiAddon
	try {
		addon = require(resolvedPath) as NapiAddon
	} catch (error) {
		throw GuillotineError.initializationFailed(
			`Failed to load Node-API addon at ${resolvedPath}`,
			error instanceof Error ? error : new Error(String(error)),
		)
	}
	addon.init()
	return {
		runtime: 'napi',
		getChainId: (handle) => addon.getChainId(asBigInt(handle)),
		chainCount: () => Number(addon.chainCount()),
		chainInfo: (id) => addon.chainInfo(id),
		chainInfoAt: (index) => addon.chainInfoAt(index),
		chainIdFromName: (name) => addon.chainIdFromName(name),
		path,
		getLastError: () => addon.getLastError() || 'unknown native error',
		createEvm: (blockInfoBuf, configByte, hardforkId) => addon.createEvm(blockInfoBuf, configByte, hardforkId),
		destroyEvm: (handle) => addon.destroyEvm(asBigInt(handle)),
		setBlockInfo: (handle, blockInfoBuf) => addon.setBlockInfo(asBigInt(handle), blockInfoBuf),
		setBalance: (handle, address, balance) => addon.setBalance(asBigInt(handle), address, balance),
		setNonce: (handle, address, nonce) => addon.setNonce(asBigInt(handle), address, nonce),
		getNonce: (handle, address) => addon.getNonce(asBigInt(handle), address),
		setCode: (handle, address, code) => addon.setCode(asBigInt(handle), address, code),
		setStorage: (handle, address, key, value) => addon.setStorage(asBigInt(handle), address, key, value),
		getBalance: (handle, address) => addon.getBalance(asBigInt(handle), address),
		getStorage: (handle, address, key) => addon.getStorage(asBigInt(handle), address, key),
		getCode: (handle, address) => addon.getCode(asBigInt(handle), address),
		call: (handle, caller, to, value, input, gas, callType, salt) =>
			addon.call(asBigInt(handle), caller, to, value, input, gas, callType, salt),
		simulate: (handle, caller, to, value, input, gas, callType, salt) =>
			addon.simulate(asBigInt(handle), caller, to, value, input, gas, callType, salt),
		executeTx: (
			handle,
			txType,
			from,
			to,
			nonce,
			gasLimit,
			value,
			gasPrice,
			maxFeePerGas,
			maxPriorityFeePerGas,
			input,
			disableBalanceCheck,
			chainMeta,
			envelope,
		) =>
			addon.executeTx(
				asBigInt(handle),
				txType,
				from,
				to,
				nonce,
				gasLimit,
				value,
				gasPrice,
				maxFeePerGas,
				maxPriorityFeePerGas,
				input,
				disableBalanceCheck,
				chainMeta,
				envelope,
			),
		defaultExecutionOptions: () => new Uint8Array(addon.defaultExecutionOptions()),
		jitSupported: () => addon.jitSupported(),
		createEvmForChain: (block, chain, options) => addon.createEvmForChain(block, chain, options),
		createEvmWithOptions: (blockInfoBuf, optionsBuf) => addon.createEvmWithOptions(blockInfoBuf, optionsBuf),
		getExecutionOptions: (handle) => {
			const out = addon.getExecutionOptions(asBigInt(handle))
			return out === null ? null : new Uint8Array(out)
		},
		getJitStats: (handle) => {
			const out = addon.getJitStats(asBigInt(handle))
			return out === null ? null : new Uint8Array(out)
		},
		executeBlockParallel: (handle, records, inputs, threads) =>
			addon.executeBlockParallel(asBigInt(handle), records, inputs, threads),
	}
}
