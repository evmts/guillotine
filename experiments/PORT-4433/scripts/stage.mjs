// Copy the parts of this checkout that the engine build needs into <out>/guillotine and
// apply the edits in portable-gates.json to that copy. The checkout itself is never edited.
//
//   node scripts/stage.mjs [out-dir] [--skip=<comma-separated edit ids>]
//
// Every edit must match its `find` text exactly `count` times, so a change upstream that
// moves a gate stops the build here instead of silently producing a different artifact.
// `--skip=kzg,bls-signature,bls12-381` keeps upstream's wasm stubs: the negative control.
import { cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const repo = resolve(here, '../../..')
const args = process.argv.slice(2)
const skip = args.find((a) => a.startsWith('--skip='))?.slice(7).split(',') ?? []
const out = resolve(args.find((a) => !a.startsWith('--')) ?? join(here, '../out/stage'), 'guillotine')
if (existsSync(out)) throw new Error(`${out} already exists: pass a new output directory`)

const parts = [
	'build.zig', 'build.zig.zon', 'src', 'lib', 'bench', 'tools', 'zig-pkg',
	'Cargo.toml', 'Cargo.lock', 'LICENSE', 'sdks/c/include', 'sdks/typescript/native',
]
for (const part of parts) {
	const from = join(repo, part)
	if (!existsSync(from)) throw new Error(`Missing ${part}: run from a full checkout (source archives omit sdks/)`)
	mkdirSync(dirname(join(out, part)), { recursive: true })
	cpSync(from, join(out, part), { recursive: true, verbatimSymlinks: true })
}

const { add, edits } = JSON.parse(readFileSync(join(here, '../portable-gates.json'), 'utf8'))
for (const { from, to } of add) cpSync(join(here, '..', from), join(out, to), { errorOnExist: true, force: false })
for (const edit of edits) {
	if (skip.includes(edit.id)) continue
	const path = join(out, edit.file)
	const text = readFileSync(path, 'utf8')
	const pieces = text.split(edit.find)
	if (pieces.length - 1 !== edit.count) {
		throw new Error(`${edit.id}: expected ${edit.count} match(es) in ${edit.file}, found ${pieces.length - 1}`)
	}
	writeFileSync(path, pieces.join(edit.replace))
	console.log(`${edit.id}: ${edit.file} (${edit.count})`)
}
console.log(out)
