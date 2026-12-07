import { readFileSync } from 'node:fs'
import { expect, test } from 'bun:test'
import { Address, Bytes, GuillotineEvm, U256 } from '../src/index.js'

test('Hegota PQ mounting, frame approval, keyed nonce and replay rejection', async () => {
    const evm = await GuillotineEvm.create({}, { hardfork: 'bogota' })
    const sender = Address.fromHex('0x0000000000000000000000000000000000000041')
    const target = Address.fromHex('0x0000000000000000000000000000000000000042')
    try {
        evm.enablePqPrecompiles()
        for (const suffix of ['0200', '0201', '0202', '0203', '0204']) {
            const to = Address.fromHex('0x' + '0'.repeat(36) + suffix)
            const result = await evm.call({ caller: sender, to, gas: 1n, value: U256.zero(), input: Bytes.empty() })
            expect(result.success).toBe(false)
        }
        for (const [suffix, name] of [['0200', 'mldsa44'], ['0204', 'leansphincs']]) {
            const to = Address.fromHex('0x' + '0'.repeat(36) + suffix)
            const bytes = new Uint8Array(readFileSync(new URL('../../c/testdata/' + name + '.bin', import.meta.url)))
            const result = await evm.call({ caller: sender, to, gas: 1000000n,
                value: U256.zero(), input: Bytes.fromBytes(bytes) })
            expect(result.success).toBe(true)
            expect(result.output.toBytes()).toEqual(U256.fromBigInt(1n).toBytes())
            bytes[bytes.length - 1]! ^= 1
            const invalid = await evm.call({ caller: sender, to, gas: 1000000n,
                value: U256.zero(), input: Bytes.fromBytes(bytes) })
            expect(invalid.success).toBe(true)
            expect([...invalid.output.toBytes()].every(byte => byte === 0)).toBe(true)
        }
        await evm.setBalance(sender, U256.fromBigInt(10000000n))
        await evm.setCode(sender, Bytes.fromHex('0x60025f5faa'))
        await evm.setCode(target, Bytes.fromHex('0x602a5f5500'))
        const tx = {
            from: sender, nonce: 0n, nonceKey: 7n, gasLimit: 300000n,
            maxFeePerGas: U256.fromBigInt(1n),
            frames: [
                { mode: 1 as const, target: sender, gasLimit: 100000n },
                { mode: 2 as const, target, gasLimit: 100000n },
            ],
        }
        expect((await evm.executeFrameTx(tx)).success).toBe(true)
        expect((await evm.getStorage(target, U256.zero())).toBigInt()).toBe(42n)
        await expect(evm.executeFrameTx(tx)).rejects.toThrow()
        expect((await evm.executeFrameTx({ ...tx, nonce: 1n })).success).toBe(true)
        evm.enablePqPrecompiles(false)
    } finally { evm.dispose() }
})
