import { readFileSync, writeFileSync, readdirSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = join(dirname(fileURLToPath(import.meta.url)), '..')
const path = join(root, 'package.json')
const parent = JSON.parse(readFileSync(path, 'utf8'))
const check = process.argv.includes('--check')
for (const target of readdirSync(join(root, 'npm'))) {
	const file = join(root, 'npm', target, 'package.json')
	const pkg = JSON.parse(readFileSync(file, 'utf8'))
	if (check) {
		if (pkg.version !== parent.version || parent.optionalDependencies[pkg.name] !== parent.version) {
			throw new Error(`Version mismatch: ${pkg.name}`)
		}
	} else {
		pkg.version = parent.version
		parent.optionalDependencies[pkg.name] = parent.version
		writeFileSync(file, JSON.stringify(pkg, null, 2) + '\n')
	}
}
if (!check) writeFileSync(path, JSON.stringify(parent, null, '\t') + '\n')
