import { copyFileSync, mkdirSync, readFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { platformPackage } from '../src/native/prebuild.js'

const root = join(dirname(fileURLToPath(import.meta.url)), '..')
const host = platformPackage(process.platform, process.arch)?.replace('@tevm/guillotine-', '')
const target = process.argv[2] ?? host
if (!target || !/^(darwin-(arm64|x64)|linux-(arm64|x64)-gnu|win32-x64-msvc)$/.test(target)) {
	throw new Error(`Unsupported target: ${target}`)
}
const dest = join(root, 'npm', target)
const pkg = JSON.parse(readFileSync(join(dest, 'package.json'), 'utf8'))
const source = resolve(process.argv[3] ?? join(root, '..', '..', 'zig-out', 'lib'))
mkdirSync(dest, { recursive: true })
for (const [key, file] of Object.entries(pkg.exports) as [string, string][]) {
	if (key === './package.json') continue
	copyFileSync(join(source, file), join(dest, file))
	console.log(`Staged ${target}/${file}`)
}
