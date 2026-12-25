// The few WASI calls that guillotine.wasm links through libc. The engine opens no files and
// no sockets: clocks and randomness are real, text written to stderr (a panic message) is
// kept for the error the host throws, and everything else reports "not supported".
const ENOSYS = 52
const EBADF = 8

export function wasi(memory: () => WebAssembly.Memory) {
	let text = ''
	const view = () => new DataView(memory().buffer)
	const calls: Record<string, (...args: never[]) => number | undefined> = {
		clock_time_get(id: number, _precision: bigint, out: number) {
			const ms = id === 0 ? Date.now() : performance.now()
			view().setBigUint64(out, BigInt(Math.round(ms * 1e6)), true)
			return 0
		},
		clock_res_get(_id: number, out: number) {
			view().setBigUint64(out, 1000n, true)
			return 0
		},
		random_get(at: number, length: number) {
			for (let done = 0; done < length; done += 65536) {
				const chunk = new Uint8Array(Math.min(65536, length - done))
				crypto.getRandomValues(chunk)
				new Uint8Array(memory().buffer).set(chunk, at + done)
			}
			return 0
		},
		environ_sizes_get(count: number, size: number) {
			view().setUint32(count, 0, true)
			view().setUint32(size, 0, true)
			return 0
		},
		environ_get: () => 0,
		sched_yield: () => 0,
		fd_write(fd: number, iovs: number, count: number, written: number) {
			if (fd !== 1 && fd !== 2) return EBADF
			let total = 0
			for (let i = 0; i < count; i++) {
				const at = view().getUint32(iovs + i * 8, true)
				const length = view().getUint32(iovs + i * 8 + 4, true)
				if (fd === 2) text += new TextDecoder().decode(new Uint8Array(memory().buffer, at, length).slice())
				total += length
			}
			text = text.slice(-2000)
			view().setUint32(written, total, true)
			return 0
		},
		// libc probes the standard descriptors; there are no preopened directories.
		fd_prestat_get: () => EBADF,
		proc_exit(code: number) {
			throw new Error(`the engine exited with code ${code}`)
		},
	}
	const table = new Proxy(calls, {
		get: (known, name: string) => known[name] ?? (() => ENOSYS),
		has: () => true,
	})
	return {
		imports: { wasi_snapshot_preview1: table } as unknown as WebAssembly.Imports,
		/** Text written to stderr since the last call. */
		stderr() {
			const out = text.trim()
			text = ''
			return out
		},
	}
}
