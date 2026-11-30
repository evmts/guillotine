// Shared fixture of the execution-tier and parallel-block tests: bytecode derived
// opcode by opcode, and one block that mixes nonce chains, a contended storage slot,
// value transfers, a log, a revert and a contract creation.
import type { GuillotineEvm, TransactionParams } from '../src/evm/evm.js'
import { Address } from '../src/primitives/address.js'
import { Bytes } from '../src/primitives/bytes.js'
import { U256 } from '../src/primitives/u256.js'

/**
 * Counts 4096 down to 0, which is 4096 * 26 = 106496 static gas and so crosses the
 * Tier 0 promotion threshold of 50000, then increments slot 0 and returns it.
 *
 *   PUSH2 0x1000
 *   JUMPDEST            pc 3
 *   PUSH1 1 SWAP1 SUB   i = i - 1 (SUB pops i first, then 1)
 *   DUP1 PUSH1 3 JUMPI  loop while i != 0
 *   PUSH1 0 SLOAD PUSH1 1 ADD DUP1 PUSH1 0 SSTORE
 *   PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN
 */
export const LOOP_CODE = new Uint8Array([
	0x61, 0x10, 0x00, 0x5b, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x03, 0x57, 0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x80,
	0x60, 0x00, 0x55, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
])
export const LOOP_STATIC_GAS = 4096n * 26n

/** PUSH1 0 SLOAD PUSH1 1 ADD DUP1 PUSH1 0 SSTORE PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN */
export const COUNTER_CODE = new Uint8Array([
	0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x80, 0x60, 0x00, 0x55, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
])
/** PUSH1 18 PUSH1 12 PUSH1 0 CODECOPY PUSH1 18 PUSH1 0 RETURN, then COUNTER_CODE. */
export const COUNTER_INITCODE = new Uint8Array([
	0x60,
	0x12,
	0x60,
	0x0c,
	0x60,
	0x00,
	0x39,
	0x60,
	0x12,
	0x60,
	0x00,
	0xf3,
	...COUNTER_CODE,
])
/** PUSH1 0xAA PUSH1 0 PUSH1 0 LOG1 STOP: one log with topic 0xAA and no data. */
export const LOG_CODE = new Uint8Array([0x60, 0xaa, 0x60, 0x00, 0x60, 0x00, 0xa1, 0x00])
/** PUSH1 42 PUSH1 0 MSTORE PUSH1 32 PUSH1 0 REVERT: reverts with the word 42. */
export const REVERT_CODE = new Uint8Array([0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xfd])

function lastByteAddress(last: number): Address {
	const bytes = new Uint8Array(20)
	bytes[19] = last
	return Address.fromBytes(bytes)
}

export const SENDERS = [0xa1, 0xa2, 0xa3, 0xa4].map(lastByteAddress)
export const RECIPIENT = lastByteAddress(0xb0)
export const COUNTER = lastByteAddress(0xc1)
export const LOGGER = lastByteAddress(0xc2)
export const REVERTER = lastByteAddress(0xc3)
export const COINBASE = lastByteAddress(0xcb)
export const BLOCK_INFO = { number: 100n, timestamp: 1_700_000_000n, baseFee: 10n, coinbase: COINBASE, chainId: 1n }
export const TX_GAS_LIMIT = 200_000n
/** Priority fee of every fixture transaction; the base fee of 10 is burned. */
export const TIP = 2n
export const BLOCK_TXS = 28
/** Indexes of the fixture's notable transactions. */
export const TX = { firstCounter: 1, log: 3, revert: 4, create: 5 } as const

/** Fund the senders and deploy the fixture contracts. */
export async function seedBlockState(evm: GuillotineEvm): Promise<void> {
	for (const sender of SENDERS) await evm.setBalance(sender, U256.fromBigInt(1_000_000_000_000n))
	await evm.setCode(COUNTER, Bytes.fromBytes(COUNTER_CODE))
	await evm.setCode(LOGGER, Bytes.fromBytes(LOG_CODE))
	await evm.setCode(REVERTER, Bytes.fromBytes(REVERT_CODE))
}

/** The fixture block: EIP-1559 transactions with consecutive nonces per sender. */
export function buildBlock(): TransactionParams[] {
	const nonces = [0n, 0n, 0n, 0n]
	const from = (sender: number): TransactionParams => {
		const nonce = nonces[sender] ?? 0n
		nonces[sender] = nonce + 1n
		return {
			txType: 2,
			from: SENDERS[sender] as Address,
			nonce,
			gasLimit: TX_GAS_LIMIT,
			maxFeePerGas: U256.fromBigInt(20n),
			maxPriorityFeePerGas: U256.fromBigInt(TIP),
		}
	}
	const call = (sender: number, to: Address, value = 0n): TransactionParams => ({
		...from(sender),
		to,
		value: U256.fromBigInt(value),
	})
	const txs: TransactionParams[] = [
		call(0, RECIPIENT, 1000n),
		call(1, COUNTER),
		call(0, COUNTER),
		call(2, LOGGER),
		call(1, REVERTER),
		{ ...from(3), input: Bytes.fromBytes(COUNTER_INITCODE) },
		call(2, SENDERS[3] as Address, 5n),
		call(0, COUNTER),
	]
	while (txs.length < BLOCK_TXS) {
		const n = txs.length
		const sender = n % SENDERS.length
		if (n % 5 === 0) txs.push(call(sender, SENDERS[(sender + 1) % SENDERS.length] as Address, BigInt(n)))
		else txs.push(call(sender, n % 7 === 0 ? LOGGER : COUNTER))
	}
	return txs
}

export interface PostState {
	balances: bigint[]
	nonces: bigint[]
	counter: bigint
}

/** Balances of the senders, the recipient and the coinbase; sender nonces; the counter slot. */
export async function readPostState(evm: GuillotineEvm): Promise<PostState> {
	const balances: bigint[] = []
	const nonces: bigint[] = []
	for (const account of [...SENDERS, RECIPIENT, COINBASE]) balances.push((await evm.getBalance(account)).toBigInt())
	for (const sender of SENDERS) nonces.push(await evm.getNonce(sender))
	return { balances, nonces, counter: (await evm.getStorage(COUNTER, U256.zero())).toBigInt() }
}

export function word(bytes: Bytes): bigint {
	return U256.fromBytes(bytes.toBytes()).toBigInt()
}
