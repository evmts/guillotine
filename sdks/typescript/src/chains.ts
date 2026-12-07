import { GuillotineError } from './errors.js'
import { loadNativeBackend } from './native/library.js'

/** Canonical slugs are resolved by the native registry, including testnets. */
export type Chain = string | bigint
export type ChainFamily = 'ethereum_l1' | 'op_stack' | 'arbitrum_orbit' | 'custom_l1'
export type BaseFeeSink = 'burn' | 'collector' | 'sponsored_zero'
export type GasAccountingModel =
	| 'gas_used'
	| 'gas_limit_upfront'
	| 'op_stack_l1_da'
	| 'cosmos_ethermint'
	| 'arbitrum_2d'

/** Metadata for the registered chain tip; not a historical fork lookup. */
export interface ChainInfo {
	readonly chainId: bigint
	readonly name: string
	readonly family: ChainFamily
	readonly maxBytecodeSize: number
	readonly maxInitcodeSize: number
	readonly blockGasLimit: bigint
	readonly baseFeeSink: BaseFeeSink
	readonly baseFeeCollector: Uint8Array
	readonly gasAccountingModel: GasAccountingModel
	readonly defaultHardfork: number
	readonly isSupported: boolean
}

function decode(bytes: Uint8Array): ChainInfo {
	if (bytes.byteLength !== 96) throw GuillotineError.memoryError('Invalid chain info layout')
	const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
	const length = view.getBigUint64(40, true)
	const family = (['ethereum_l1', 'op_stack', 'arbitrum_orbit', 'custom_l1'] as const)[bytes[84]!]
	const sink = (['burn', 'collector', 'sponsored_zero'] as const)[bytes[85]!]
	const models = ['gas_used', 'gas_limit_upfront', 'op_stack_l1_da', 'cosmos_ethermint', 'arbitrum_2d'] as const
	const gas = models[bytes[86]!]
	if (length >= 32n || !family || !sink || !gas) throw GuillotineError.memoryError('Invalid chain info fields')
	return {
		chainId: view.getBigUint64(0, true),
		name: new TextDecoder('utf-8', { fatal: true }).decode(bytes.subarray(8, 8 + Number(length))),
		family,
		maxBytecodeSize: view.getUint32(48, true),
		maxInitcodeSize: view.getUint32(52, true),
		blockGasLimit: view.getBigUint64(56, true),
		baseFeeSink: sink,
		baseFeeCollector: bytes.slice(64, 84),
		gasAccountingModel: gas,
		defaultHardfork: bytes[87]!,
		isSupported: bytes[88] === 1,
	}
}

/** Enumerate the loaded native library's registry. No hardcoded chain list. */
export async function listChains(): Promise<readonly ChainInfo[]> {
	const backend = await loadNativeBackend()
	const count = backend.chainCount()
	const out: ChainInfo[] = []
	for (let index = 0; index < count; index++) {
		const bytes = backend.chainInfoAt(index)
		if (bytes === null) throw GuillotineError.stateError(backend.getLastError())
		out.push(decode(bytes))
	}
	return out
}

/** Resolve a registered numeric EIP-155 ID, canonical slug, or supported alias. */
export async function getChainInfo(chain: Chain): Promise<ChainInfo> {
	if (typeof chain !== 'string' && typeof chain !== 'bigint') {
		throw new GuillotineError('InvalidValue', 'Chain must be a name or bigint ID')
	}
	if (typeof chain === 'bigint' && (chain < 0n || chain > 0xffffffffffffffffn)) {
		throw new GuillotineError('InvalidValue', 'Chain ID must fit uint64')
	}
	const backend = await loadNativeBackend()
	const id = typeof chain === 'bigint' ? chain : backend.chainIdFromName(new TextEncoder().encode(chain))
	if (id === null) throw new GuillotineError('InvalidValue', backend.getLastError())
	const bytes = backend.chainInfo(id)
	if (bytes === null) throw new GuillotineError('InvalidValue', backend.getLastError())
	return decode(bytes)
}
