import { expect, test } from 'bun:test'
import type { Address, Bytes, Hash, U256 } from '../primitives/index.js'
import type { FromJson, Jsonified } from './json-types.js'

type Equal<A, B> = (<X>() => X extends A ? 1 : 2) extends (<X>() => X extends B ? 1 : 2) ? true : false
type RoundTrip<T> = Equal<FromJson<Jsonified<T>, T>, T>

// The type checker enforces this: a failed round trip is `false` and rejects `true`.
const roundTrips: [
	RoundTrip<U256>,
	RoundTrip<Address>,
	RoundTrip<Hash>,
	RoundTrip<Bytes>,
	RoundTrip<{ to: Address; amount: U256 }>,
] = [true, true, true, true, true]

test('SDK primitives survive a JSON type round trip', () => {
	expect(roundTrips).toEqual([true, true, true, true, true])
})
