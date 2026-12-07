import { existsSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { GuillotineError } from '../errors.js'
import type { NativeBackend } from './backend.js'
import { loadBunBackend } from './bun-backend.js'
import { loadNapiBackend } from './napi-backend.js'
import { resolvePrebuild } from './prebuild.js'

export const LIBRARY_ENV = 'GUILLOTINE_LIB_PATH'
export const NAPI_ENV = 'GUILLOTINE_NAPI_PATH'

const NAPI_FILE = 'guillotine.node'

function isBunRuntime(): boolean {
	return typeof (globalThis as { Bun?: unknown }).Bun !== 'undefined'
}

function resolvePath(napi: boolean): string {
	const here = dirname(fileURLToPath(import.meta.url))
	const root = existsSync(join(here, '..', 'package.json')) ? join(here, '..') : join(here, '..', '..')
	const report = process.platform === 'linux' ? process.report?.getReport() : undefined
	const glibc =
		report &&
		typeof report === 'object' &&
		'header' in report &&
		(report.header as { glibcVersionRuntime?: string }).glibcVersionRuntime
	return resolvePrebuild({
		root,
		platform: process.platform,
		arch: process.arch,
		libc: process.platform === 'linux' && !glibc ? 'musl' : 'glibc',
		env: process.env,
		bun: isBunRuntime(),
		napi,
	})
}

/** Explicit path, environment, platform package, local prebuild, then repository build. */
export function resolveLibraryPath(explicit?: string): string {
	return explicit ?? resolvePath(false)
}

/** Resolve only Node-API binaries; a shared-library override applies to the FFI loader. */
export function resolveNapiPath(explicit?: string): string {
	return explicit ?? resolvePath(true)
}

let loaded: NativeBackend | null = null

/**
 * Load the Guillotine native engine once per process.
 * - On Node.js (and whenever a `.node` path is given): loads `guillotine.node` via Node-API.
 * - On Bun with a shared library (`.dylib`/`.so`/`.dll`): loads `libguillotine_ffi` via `bun:ffi`.
 */
export async function loadNativeBackend(libraryPath?: string): Promise<NativeBackend> {
	if (loaded !== null && libraryPath === undefined) return loaded
	let path = resolveLibraryPath(libraryPath)
	if (loaded !== null) {
		if (libraryPath !== undefined && loaded.path !== path) {
			throw GuillotineError.initializationFailed(
				`Guillotine native library is already loaded from ${loaded.path}; cannot load a second copy from ${path}`,
			)
		}
		return loaded
	}
	if (new Uint8Array(new Uint16Array([1]).buffer)[0] !== 1) {
		throw GuillotineError.initializationFailed('Guillotine FFI requires a little-endian host')
	}

	// If running on Node.js and caller pointed GUILLOTINE_LIB_PATH at libguillotine_ffi.*,
	// look for sibling guillotine.node in the same directory before failing.
	if (!isBunRuntime() && !path.endsWith('.node')) {
		const sibling = join(dirname(path), NAPI_FILE)
		if (existsSync(sibling)) {
			path = sibling
		} else {
			throw GuillotineError.initializationFailed(
				`Node.js requires the Node-API addon (${NAPI_FILE}), not ${path}. Build it with \`zig build napi\` and set ${NAPI_ENV}.`,
			)
		}
	}

	if (!existsSync(path)) {
		const buildHint = path.endsWith('.node')
			? `Build it with \`zig build napi\` and set ${NAPI_ENV}`
			: `Build it with \`zig build shared\` and set ${LIBRARY_ENV}`
		throw GuillotineError.initializationFailed(
			`Native library not found at ${path}. ${buildHint}, or install a package with prebuilds for ${process.platform}-${process.arch}.`,
		)
	}

	const backend = path.endsWith('.node') ? loadNapiBackend(path) : await loadBunBackend(path)
	loaded = backend
	return backend
}
