/**
 * Fetches for `BlockingFork` while its thread is stopped. Requests and replies are
 * JSON in shared memory, so neither side needs its event loop. `flag[0]` is the turn (0 idle, 1 request, 2 reply), `flag[1]` the length.
 */
import { post } from '../src/rpc.ts'

declare const self: Worker

self.onmessage = async ({ data: { signal, payload } }) => {
	const flag = new Int32Array(signal)
	const buffer = new Uint8Array(payload)
	self.postMessage('ready')
	for (;;) {
		while (Atomics.load(flag, 0) !== 1) Atomics.wait(flag, 0, Atomics.load(flag, 0) === 2 ? 2 : 0, 1000)
		const { url, requests } = JSON.parse(new TextDecoder().decode(buffer.slice(0, flag[1])))
		const reply = await post(url, requests).then(
			(results) => ({ results }),
			(error: Error) => ({ error: error.message }),
		)
		const text = new TextEncoder().encode(JSON.stringify(reply))
		buffer.set(text)
		flag[1] = text.length
		Atomics.store(flag, 0, 2)
		Atomics.notify(flag, 0)
	}
}
