import { GuillotineError } from '../../../sdks/typescript/src/errors.js'
import type { NativeBackend } from '../../../sdks/typescript/src/native/backend.js'
import { wasmBackend } from './wasm-backend.js'

let loading: Promise<ReturnType<typeof wasmBackend>> | null = null
let supplied: WebAssembly.Module | BufferSource | null = null

/**
 * Give the engine its module instead of letting it find `guillotine.wasm` next to this file.
 * Edge workers need this: they forbid compiling bytes at run time and import modules instead.
 */
export function useWasm(source: WebAssembly.Module | BufferSource): void {
	if (loading !== null) throw GuillotineError.initializationFailed('The engine is already loaded')
	supplied = source
}

type ReadFile = (url: URL) => Promise<BufferSource>

async function compile(url: URL, readFile?: ReadFile): Promise<WebAssembly.Module> {
	if (supplied instanceof WebAssembly.Module) return supplied
	if (supplied !== null) return WebAssembly.compile(supplied)
	if (url.protocol === 'file:') {
		// No `node:` import here: it would break bundlers that target browsers.
		const host = globalThis as { process?: { getBuiltinModule?: (id: string) => { readFile: ReadFile } } }
		const read = readFile ?? host.process?.getBuiltinModule?.('node:fs/promises').readFile
		if (read === undefined) throw new Error('this host cannot read files; pass the engine to useWasm()')
		return WebAssembly.compile(await read(url))
	}
	const response = await fetch(url)
	if (!response.ok) throw new Error(`HTTP ${response.status} for ${url}`)
	return response.headers.get('content-type')?.startsWith('application/wasm')
		? WebAssembly.compileStreaming(response)
		: WebAssembly.compile(await response.arrayBuffer())
}

/** Compile guillotine.wasm once per process, and prepare an instance for the caller. */
export async function loadWasm(readFile?: ReadFile): Promise<NativeBackend> {
	loading ??= (async () => {
		const url = new URL('./guillotine.wasm', import.meta.url)
		try {
			return wasmBackend(await compile(url, readFile), url.href)
		} catch (error) {
			loading = null
			throw GuillotineError.initializationFailed(
				`Cannot load the WebAssembly engine from ${url.href}`,
				error instanceof Error ? error : new Error(String(error)),
			)
		}
	})()
	const { backend, ready } = await loading
	await ready()
	return backend
}
