#!/usr/bin/env bun
// Bundle the TypeScript SDK's own sources with the experimental loaders into a package that
// can be packed and installed.
//
//   bun scripts/build-js.ts <guillotine.wasm> <new-package-dir>
import { cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'

const [wasm, dir] = process.argv.slice(2)
if (!wasm || !dir) throw new Error('usage: bun scripts/build-js.ts <guillotine.wasm> <new-package-dir>')
const out = resolve(dir)
if (existsSync(out)) throw new Error(`${out} already exists`)
const here = join(dirname(Bun.main), '..')
const sdk = resolve(here, '../../sdks/typescript')
const manifest = JSON.parse(readFileSync(join(sdk, 'package.json'), 'utf8'))
mkdirSync(join(out, 'dist'), { recursive: true })

/** Send the SDK's import of `native/library.js` to `js/<loader>.ts`, except from the loader itself. */
async function bundle(loader: string, target: 'node' | 'browser', name: string) {
	const result = await Bun.build({
		entrypoints: [join(here, 'js/index.ts')],
		target,
		format: 'esm',
		external: ['bun:ffi', '@noble/hashes', '@noble/hashes/*'],
		naming: name,
		outdir: join(out, 'dist'),
		plugins: [
			{
				name: 'loader',
				setup(build) {
					build.onResolve({ filter: /native\/library\.js$/ }, ({ importer }) =>
						importer.includes('/experiments/') ? undefined : { path: join(here, `js/${loader}.ts`) },
					)
				},
			},
		],
	})
	if (!result.success) throw new AggregateError(result.logs, `bundling ${name} failed`)
}
await bundle('library-hybrid', 'node', 'index.js')
await bundle('library-portable', 'browser', 'portable.js')
cpSync(wasm, join(out, 'dist/guillotine.wasm'))

writeFileSync(
	join(out, 'package.json'),
	`${JSON.stringify(
		{
			name: '@tevm/guillotine',
			version: `${manifest.version}-port4433.0`,
			private: true,
			description: 'Experiment PORT-4433: the Guillotine SDK with a portable WebAssembly engine',
			license: manifest.license,
			type: 'module',
			sideEffects: false,
			exports: {
				'.': { workerd: './dist/portable.js', browser: './dist/portable.js', default: './dist/index.js' },
				'./portable': './dist/portable.js',
				'./guillotine.wasm': './dist/guillotine.wasm',
				'./package.json': './package.json',
			},
			engines: manifest.engines,
			dependencies: manifest.dependencies,
			optionalDependencies: process.env.WITH_NATIVE === '1' ? manifest.optionalDependencies : undefined,
		},
		null,
		'\t',
	)}\n`,
)
console.log(out)
