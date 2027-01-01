import { afterAll, beforeAll, expect, test } from 'bun:test'
import { execFileSync } from 'node:child_process'
import { copyFileSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { extname, join, relative } from 'node:path'

// One process loads one native backend, so every case runs in a fresh Bun process.
const script = `
	const { entry, paths } = JSON.parse(process.env.GUILLOTINE_TEST_CASE)
	const { loadNativeBackend } = await import(entry)
	const results = await Promise.allSettled(paths.map((path) => loadNativeBackend(path)))
	const loaded = results.filter((result) => result.status === 'fulfilled').map((result) => result.value)
	const errors = results.filter((result) => result.status === 'rejected').map((result) => result.reason.message)
	console.log(JSON.stringify({ statuses: results.map((result) => result.status), backends: new Set(loaded).size, errors }))
`

interface Outcome {
	statuses: string[]
	backends: number
	errors: string[]
}

function loadConcurrently(paths: string[]): Outcome {
	const entry = join(import.meta.dir, '..', 'src', 'native', 'library.ts')
	const output = execFileSync(process.execPath, ['-e', script], {
		env: { ...process.env, GUILLOTINE_TEST_CASE: JSON.stringify({ entry, paths }) },
		encoding: 'utf8',
	})
	return JSON.parse(output) as Outcome
}

const source = process.env.GUILLOTINE_LIB_PATH as string
let dir = ''
let first = ''
let second = ''
let broken = ''

beforeAll(() => {
	dir = mkdtempSync(join(tmpdir(), 'guillotine-library-'))
	first = join(dir, `first${extname(source)}`)
	second = join(dir, `second${extname(source)}`)
	broken = join(dir, `broken${extname(source)}`)
	copyFileSync(source, first)
	copyFileSync(source, second)
	writeFileSync(broken, 'not a shared library')
})

afterAll(() => rmSync(dir, { recursive: true, force: true }))

test('concurrent first loads of distinct libraries keep the single-library guard', () => {
	const outcome = loadConcurrently([first, second])
	expect(outcome.statuses).toEqual(['fulfilled', 'rejected'])
	expect(outcome.errors[0]).toContain('already loaded')
})

test('concurrent first loads of one library share a backend', () => {
	const outcome = loadConcurrently([first, relative(process.cwd(), first)])
	expect(outcome).toEqual({ statuses: ['fulfilled', 'fulfilled'], backends: 1, errors: [] })
})

test('a failed load does not block a concurrent valid one', () => {
	const outcome = loadConcurrently([broken, second])
	expect(outcome.statuses).toEqual(['rejected', 'fulfilled'])
})
