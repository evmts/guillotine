import { GuillotineError } from './errors.js'

/** Authenticated chain context. Envelopes are the actual signed EIP-2718 bytes. */
export interface ChainTxMeta {
	txEnvelope?: Uint8Array
	isDeposit?: boolean
	isSystemTransaction?: boolean
	sourceHash?: Uint8Array
	mint?: bigint
	/** Supply L1 prices explicitly; otherwise OP hosts read the L1Block predeploy. */
	hasL1Context?: boolean
	l1BaseFee?: bigint
	l1BlobBaseFee?: bigint
	l1FeeOverhead?: bigint
	l1BaseFeeScalar?: number
	l1BlobBaseFeeScalar?: number
	operatorFeeScalar?: number
	operatorFeeConstant?: bigint
	daFootprintGasScalar?: number
	l1BlockNumber?: bigint
	/** Mantle dual-token deposit amounts. */
	depositEthMint?: bigint
	depositEthValue?: bigint
}

export function encodeChainMeta(meta: ChainTxMeta): Uint8Array {
	const out = new Uint8Array(280)
	const view = new DataView(out.buffer)
	out[16] = meta.isDeposit ? 1 : 0
	out[17] = meta.isSystemTransaction ? 1 : 0
	out[18] = meta.hasL1Context ? 1 : 0
	if (meta.sourceHash) {
		if (meta.sourceHash.length !== 32) throw GuillotineError.invalidValue('sourceHash must be 32 bytes')
		out.set(meta.sourceHash, 19)
	}
	for (const [offset, value] of [[51, meta.mint], [83, meta.l1BaseFee], [115, meta.l1BlobBaseFee], [147, meta.l1FeeOverhead], [216, meta.depositEthMint], [248, meta.depositEthValue]] as const) {
		let n = value ?? 0n
		if (n < 0n || n >= 1n << 256n) throw GuillotineError.invalidValue('Chain fee must fit uint256')
		for (let i = offset + 31; i >= offset; i--) {
			out[i] = Number(n & 255n)
			n >>= 8n
		}
	}
	for (const [offset, value] of [[180, meta.l1BaseFeeScalar], [184, meta.l1BlobBaseFeeScalar], [188, meta.operatorFeeScalar]] as const) {
		const n = value ?? 0
		if (!Number.isInteger(n) || n < 0 || n > 0xffffffff) throw GuillotineError.invalidValue('Chain scalar must fit uint32')
		view.setUint32(offset, n, true)
	}
	for (const [offset, value] of [[192, meta.operatorFeeConstant], [208, meta.l1BlockNumber]] as const) {
		const n = value ?? 0n
		if (n < 0n || n >= 1n << 64n) throw GuillotineError.invalidValue('Chain context must fit uint64')
		view.setBigUint64(offset, n, true)
	}
	const da = meta.daFootprintGasScalar ?? 0
	if (!Number.isInteger(da) || da < 0 || da > 65535) throw GuillotineError.invalidValue('DA scalar must fit uint16')
	view.setUint16(200, da, true)
	return out
}
