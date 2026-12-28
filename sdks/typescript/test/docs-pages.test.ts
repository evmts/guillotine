import { expect, test } from 'bun:test'
import { readFile } from 'node:fs/promises'
import { join } from 'node:path'

// `test/docs_test.zig` runs the Zig examples and checks the defaults from copies
// in `test/docs`. These tests require each copy to match its page.

const read = (path: string) => readFile(join(import.meta.dir, '..', '..', '..', path), 'utf8')

test('getting started: every Zig example on the page is one that runs', async () => {
	const page = await read('docs/src/pages/getting-started.mdx')
	const tested = await read('test/docs/getting_started.zig')
	const examples = [...page.matchAll(/^```zig\n([\s\S]*?)^```$/gm)]
		.map((match) => match[1] as string)
		// This one registers a test file that belongs to the reader.
		.filter((code) => !code.includes('my_example.zig'))
	expect(examples).toHaveLength(4)
	expect(tested.replace(/^(\/\/!.*\n)+/, '')).toBe(examples.join('\n'))
})

test('configuration: the options and defaults on the page are the ones checked', async () => {
	const page = await read('docs/src/pages/guides/configuration.mdx')
	const tested = await read('test/docs/evm_config_defaults.txt')
	const section = page.split('\n## Every field\n')[1]?.split('\n## Recipes\n')[0] ?? ''
	const code = (cell = '') => [...cell.matchAll(/`([^`]*)`/g)].map((match) => match[1] as string)
	const options = section
		.split('\n')
		.filter((line) => line.startsWith('| `'))
		.flatMap((line) => {
			const [names, defaults] = line.slice(2).split(' | ')
			// A row may name several policy fields and print the prefix once.
			const prefix = names?.startsWith('`tier_policy.') ? 'tier_policy.' : ''
			const values = code(defaults)
			return code(names).map((name, i) => `${name.startsWith(prefix) ? '' : prefix}${name} = ${values[i]}`)
		})
	expect(`${options.join('\n')}\n`).toBe(tested)
})

test('native JIT: the policy printed as "the default" is the default', async () => {
	const page = await read('docs/src/pages/concepts/native-jit.mdx')
	const defaults = (await read('test/docs/evm_config_defaults.txt')).split('\n')
	const policy =
		page.split('// Every field shown is the default.')[1]?.split('.tier_policy = .{\n')[1]?.split('\n    },')[0] ?? ''
	const fields = [...policy.matchAll(/^ {8}\.(\w+) = ([^,]+),/gm)]
	expect(fields).toHaveLength(6)
	for (const [, name, value] of fields) expect(defaults).toContain(`tier_policy.${name} = ${value}`)
	const named = [...page.matchAll(/^- \*\*`(\.\w+)` \(default\):\*\*/gm)].map((match) => match[1] as string)
	expect(named.map((value) => `tier_policy.admission = ${value}`)).toEqual(
		defaults.filter((line) => line.startsWith('tier_policy.admission = ')),
	)
})

test('multi-chain: the table lists every registered chain', async () => {
	const page = await read('docs/src/pages/guides/multi-chain.mdx')
	const registered = (await read('test/docs/chains.txt')).trimEnd().split('\n')
	const section = page.split('\n## Registered chains\n')[1]?.split('\n## ')[0] ?? ''
	const rows = section
		.split('\n')
		.filter((line) => line.startsWith('| `'))
		.map((line) => line.slice(2, -2).split(' | ').map((cell) => cell.replaceAll('`', '')).join(' '))
	expect(rows).toEqual(registered)
	expect(page).not.toMatch(/registry currently contains \d+/)
})
