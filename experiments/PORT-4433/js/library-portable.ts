// Replaces `sdks/typescript/src/native/library.ts` in builds that carry only the WebAssembly
// engine: browsers, edge workers, and any host without a native package.
import { GuillotineError } from '../../../sdks/typescript/src/errors.js'
import type { NativeBackend } from '../../../sdks/typescript/src/native/backend.js'
import { loadWasm } from './load-wasm.js'

export const LIBRARY_ENV = 'GUILLOTINE_LIB_PATH'
export const NAPI_ENV = 'GUILLOTINE_NAPI_PATH'

export function resolveLibraryPath(explicit?: string): string {
	return explicit ?? new URL('./guillotine.wasm', import.meta.url).href
}

export function resolveNapiPath(): string {
	throw GuillotineError.unsupportedOperation('This build runs the WebAssembly engine only')
}

export async function loadNativeBackend(libraryPath?: string): Promise<NativeBackend> {
	if (libraryPath !== undefined) {
		throw GuillotineError.unsupportedOperation('libraryPath needs a build with native packages')
	}
	return loadWasm()
}
