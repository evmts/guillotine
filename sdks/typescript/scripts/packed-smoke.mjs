// Copy into an empty consumer project after installing the release tarball.
import assert from 'node:assert/strict'
import { Address, Bytes, GuillotineEvm, U256 } from '@tevm/guillotine'

const caller = Address.fromHex('0x00000000000000000000000000000000000000a1')
const contract = Address.fromHex('0x00000000000000000000000000000000000010c0')
assert.equal(await GuillotineEvm.jitSupported(), true)
const evm = await GuillotineEvm.create({ number: 1n, baseFee: 10n, chainId: 1n }, { enableJit: true, jitHotThreshold: 2 })
try {
	assert.equal(evm.runtime, process.env.GUILLOTINE_LIB_PATH ? 'bun-ffi' : 'napi')
	await evm.setCode(contract, Bytes.fromHex('0x600260030160005260206000f3'))
	for (let call = 0; call < 2; call++) {
		const result = await evm.call({ caller, to: contract, value: U256.zero(), input: Bytes.empty(), gas: 100_000n })
		assert.equal(result.success, true)
		assert.equal(U256.fromBytes(result.output.toBytes()).toBigInt(), 5n)
	}
	const stats = await evm.getJitStats()
	assert.equal(stats.interpretedFrames, 1n)
	assert.equal(stats.nativeFrames, 1n)
	assert.equal(stats.compileFailures, 0n)
	console.log(`Published API passed on ${process.platform}-${process.arch} via ${evm.runtime}`)
} finally {
	evm.dispose()
}
