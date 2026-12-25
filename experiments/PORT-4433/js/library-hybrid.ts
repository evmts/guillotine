// Replaces `sdks/typescript/src/native/library.ts` in the Node.js, Bun and Deno build: the
// native engine when this host has one, the WebAssembly engine otherwise. The original
// resolver stays in charge of finding and loading native code.
import { existsSync } from 'node:fs'
import { readFile } from 'node:fs/promises'
import type { NativeBackend } from '../../../sdks/typescript/src/native/backend.js'
import * as native from '../../../sdks/typescript/src/native/library.js'
import { loadWasm } from './load-wasm.js'

export { LIBRARY_ENV, NAPI_ENV, resolveLibraryPath, resolveNapiPath } from '../../../sdks/typescript/src/native/library.js'
/** `auto` (default), `native` or `wasm`. */
export const BACKEND_ENV = 'GUILLOTINE_BACKEND'

let chosen: Promise<NativeBackend> | null = null

async function choose(): Promise<NativeBackend> {
	const wanted = process.env[BACKEND_ENV] ?? 'auto'
	if (wanted === 'wasm') return loadWasm(readFile)
	// An explicit choice of native code must fail loudly, as it does today.
	if (wanted === 'native' || process.env[native.NAPI_ENV] || process.env[native.LIBRARY_ENV]) {
		return native.loadNativeBackend()
	}
	let path: string
	try {
		path = native.resolveLibraryPath()
		if (!existsSync(path)) return loadWasm(readFile)
	} catch {
		return loadWasm(readFile) // No native package for this platform, or it was not installed.
	}
	try {
		return await native.loadNativeBackend()
	} catch (error) {
		// Installed but not loadable: an old glibc, no libunwind, no permission to load code.
		const cause = error instanceof Error && error.cause instanceof Error ? error.cause.message : String(error)
		process.emitWarning(`${path} does not load on this host (${cause}). Using the slower WebAssembly engine.`, 'GuillotineWarning')
		return loadWasm(readFile)
	}
}

export async function loadNativeBackend(libraryPath?: string): Promise<NativeBackend> {
	if (libraryPath !== undefined) return native.loadNativeBackend(libraryPath)
	chosen ??= choose()
	const backend = await chosen
	return backend.runtime === 'napi' || backend.runtime === 'bun-ffi' ? backend : loadWasm(readFile)
}
