// Copy the native libraries built by `zig build shared napi` into prebuilds/<platform>-<arch>/.
import { copyFileSync, mkdirSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const suffix = process.platform === 'darwin' ? 'dylib' : process.platform === 'win32' ? 'dll' : 'so'
const libDir = join(here, '..', '..', '..', 'zig-out', 'lib')
const target = join(here, '..', 'prebuilds', `${process.platform}-${process.arch}`)
mkdirSync(target, { recursive: true })

const files = [`libguillotine_ffi.${suffix}`, 'guillotine.node']
for (const file of files) {
	copyFileSync(join(libDir, file), join(target, file))
	console.log(`copied ${file} to ${target}`)
}
