import { existsSync } from 'node:fs'
import { createRequire } from 'node:module'
import { join } from 'node:path'
import { GuillotineError } from '../errors.js'

export function platformPackage(platform: string, arch: string, libc = 'glibc'): string | undefined {
	if (platform === 'darwin' && (arch === 'arm64' || arch === 'x64')) return `@tevm/guillotine-${platform}-${arch}`
	if (platform === 'linux' && libc === 'glibc' && (arch === 'arm64' || arch === 'x64'))
		return `@tevm/guillotine-linux-${arch}-gnu`
	if (platform === 'win32' && arch === 'x64') return '@tevm/guillotine-win32-x64-msvc'
	return undefined
}

const require = createRequire(import.meta.url)

export interface Resolution {
	root: string
	platform: string
	arch: string
	libc?: string
	env: Record<string, string | undefined>
	bun: boolean
	napi?: boolean
	exists?: (path: string) => boolean
	resolve?: (specifier: string) => string
}

/** Only a missing optional dependency permits fallback; malformed packages are errors. */
export function resolvePrebuild(options: Resolution): string {
	const { root, platform, arch, env } = options
	const exists = options.exists ?? existsSync
	const resolve = options.resolve ?? require.resolve
	if (env.GUILLOTINE_NAPI_PATH) return env.GUILLOTINE_NAPI_PATH
	if (!options.napi && env.GUILLOTINE_LIB_PATH) return env.GUILLOTINE_LIB_PATH
	const suffix = platform === 'darwin' ? 'dylib' : platform === 'win32' ? 'dll' : 'so'
	const files = ['guillotine.node']
	if (options.bun && !options.napi) files.push(`libguillotine_ffi.${suffix}`)
	const pkg = platformPackage(platform, arch, options.libc)
	if (pkg) {
		for (const file of files) {
			try {
				return resolve(`${pkg}/${file}`)
			} catch (error) {
				if (!(error instanceof Error) || !('code' in error) || error.code !== 'MODULE_NOT_FOUND') throw error
				// npm can omit optional dependencies. Continue to explicit local prebuilds.
			}
		}
	}
	for (const dir of [join(root, 'prebuilds', `${platform}-${arch}`), join(root, '..', '..', 'zig-out', 'lib')]) {
		for (const file of files) {
			const path = join(dir, file)
			if (exists(path)) return path
		}
	}
	throw GuillotineError.initializationFailed(
		`No Guillotine native prebuild for ${platform}-${arch}. Install optional dependencies (npm install --include=optional), or set GUILLOTINE_NAPI_PATH / GUILLOTINE_LIB_PATH to a compatible build.`,
	)
}
