import { describe, expect, test } from 'bun:test'
import { platformPackage, resolvePrebuild } from '../src/native/prebuild.js'

describe('platform prebuild resolution', () => {
	for (const [os, arch, target] of [
		['darwin', 'arm64', 'darwin-arm64'],
		['darwin', 'x64', 'darwin-x64'],
		['linux', 'x64', 'linux-x64-gnu'],
		['linux', 'arm64', 'linux-arm64-gnu'],
		['win32', 'x64', 'win32-x64-msvc'],
	] as const) {
		test(target, () => {
			expect(platformPackage(os, arch)).toBe(`@tevm/guillotine-${target}`)
			const options = {
				root: '/sdk',
				platform: os,
				arch,
				env: {},
				bun: false,
				resolve: (name: string) => `/installed/${name}`,
				exists: () => true,
			}
			expect(
				resolvePrebuild({ ...options, env: { GUILLOTINE_NAPI_PATH: '/override', GUILLOTINE_LIB_PATH: '/ffi' } }),
			).toBe('/override')
			expect(resolvePrebuild({ ...options, env: { GUILLOTINE_LIB_PATH: '/ffi' } })).toBe('/ffi')
			expect(resolvePrebuild(options)).toBe(`/installed/@tevm/guillotine-${target}/guillotine.node`)
			const missing = () => {
				throw Object.assign(new Error('missing'), { code: 'MODULE_NOT_FOUND' })
			}
			expect(resolvePrebuild({ ...options, resolve: missing })).toBe(`/sdk/prebuilds/${os}-${arch}/guillotine.node`)
			expect(resolvePrebuild({ ...options, resolve: missing, exists: (path) => path.includes('zig-out') })).toBe(
				'/zig-out/lib/guillotine.node',
			)
			expect(() => resolvePrebuild({ ...options, resolve: missing, exists: () => false })).toThrow(
				'Install optional dependencies',
			)
			expect(() =>
				resolvePrebuild({
					...options,
					resolve: () => {
						throw new Error('invalid package')
					},
				}),
			).toThrow('invalid package')
		})
	}
	test('unsupported architectures and musl do not select a GNU package', () => {
		expect(platformPackage('linux', 'x64', 'musl')).toBeUndefined()
		expect(platformPackage('win32', 'arm64')).toBeUndefined()
		expect(platformPackage('freebsd', 'x64')).toBeUndefined()
	})
})

test('staged host package resolves and loads a real native addon', async () => {
	const { mkdtempSync, mkdirSync, symlinkSync, rmSync } = await import('node:fs')
	const { createRequire } = await import('node:module')
	const { tmpdir } = await import('node:os')
	const { join, resolve } = await import('node:path')
	const pkg = platformPackage(process.platform, process.arch)
	expect(pkg).toBeDefined()
	const target = pkg!.replace('@tevm/guillotine-', '')
	const staging = resolve(import.meta.dir, '..', 'npm', target)
	const consumer = mkdtempSync(join(tmpdir(), 'guillotine-resolution-'))
	try {
		mkdirSync(join(consumer, 'node_modules', '@tevm'), { recursive: true })
		symlinkSync(staging, join(consumer, 'node_modules', '@tevm', `guillotine-${target}`), 'dir')
		const require = createRequire(join(consumer, 'index.cjs'))
		const path = resolvePrebuild({
			root: consumer,
			platform: process.platform,
			arch: process.arch,
			env: {},
			bun: false,
			resolve: require.resolve,
		})
		expect(path).toBe(join(staging, 'guillotine.node'))
		const addon = require(path)
		expect(typeof addon.init).toBe('function')
		addon.init()
		expect(typeof addon.jitSupported()).toBe('boolean')
	} finally {
		rmSync(consumer, { recursive: true, force: true })
	}
})

test('Bun can use FFI at each level while Node and napi-only resolution require an addon', () => {
	const missing = () => {
		throw Object.assign(new Error('missing'), { code: 'MODULE_NOT_FOUND' })
	}
	const options = {
		root: '/sdk',
		platform: 'darwin',
		arch: 'arm64',
		env: {},
		bun: true,
		exists: (path: string) => path.endsWith('.dylib'),
		resolve: missing,
	}
	expect(resolvePrebuild(options)).toBe('/sdk/prebuilds/darwin-arm64/libguillotine_ffi.dylib')
	expect(resolvePrebuild({ ...options, exists: (path) => path.includes('zig-out') && path.endsWith('.dylib') })).toBe(
		'/zig-out/lib/libguillotine_ffi.dylib',
	)
	expect(
		resolvePrebuild({ ...options, resolve: (name) => (name.endsWith('.node') ? missing() : '/installed/ffi.dylib') }),
	).toBe('/installed/ffi.dylib')
	expect(() => resolvePrebuild({ ...options, bun: false })).toThrow('No Guillotine native prebuild')
	expect(() => resolvePrebuild({ ...options, napi: true, env: { GUILLOTINE_LIB_PATH: '/ffi' } })).toThrow(
		'No Guillotine native prebuild',
	)
})
