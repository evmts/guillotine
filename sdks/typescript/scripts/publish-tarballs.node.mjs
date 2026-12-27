import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { publishTarballs } from './publish-tarballs.mjs'

test('resumes a partial platform-first publish only with matching tarballs', async (t) => {
	const scratch = mkdtempSync(join(tmpdir(), 'guillotine-publish-test-'))
	t.after(() => rmSync(scratch, { recursive: true, force: true }))
	mkdirSync(join(scratch, 'package'))
	const names = ['@tevm/guillotine-darwin-arm64', '@tevm/guillotine-linux-x64-gnu', '@tevm/guillotine']
	const version = '1.2.3'
	const tarballs = names.map((name, index) => {
		const tarball = join(scratch, index + '.tgz')
		writeFileSync(join(scratch, 'package/package.json'), JSON.stringify({ name, version }))
		execFileSync('tar', ['-czf', tarball, '-C', scratch, 'package'])
		return tarball
	})
	const registry = new Map()
	const calls = []
	const lookup = async (url) => {
		const [, name, requestedVersion] = new URL(url).pathname.split('/')
		assert.equal(requestedVersion, version)
		const existing = registry.get(decodeURIComponent(name))
		return existing ? Response.json(existing) : new Response(null, { status: 404 })
	}
	let fail = true
	const publish = (tarball) => {
		const index = tarballs.indexOf(tarball)
		const name = names[index]
		calls.push(name)
		if (index === 1 && fail) throw new Error('simulated publication failure')
		const integrity = 'sha512-' + createHash('sha512').update(readFileSync(tarball)).digest('base64')
		registry.set(name, { name, version, dist: { integrity } })
		if (index === 2) throw new Error('response lost after acceptance')
	}
	await assert.rejects(publishTarballs(tarballs, lookup, publish), (error) => {
		assert.match(error.message, /Re-run failed jobs/)
		assert.equal(error.cause.message, 'simulated publication failure')
		return true
	})
	assert.deepEqual(calls, names.slice(0, 2))

	fail = false
	calls.length = 0
	await publishTarballs(tarballs, lookup, publish)
	assert.deepEqual(calls, names.slice(1))

	const noPublish = () => assert.fail('Unexpected publication')
	await publishTarballs(tarballs, lookup, noPublish)

	registry.set(names[0], { name: names[0], version, dist: { integrity: 'sha512-other' } })
	await assert.rejects(publishTarballs(tarballs, lookup, noPublish), /Published tarball differs/)
	await assert.rejects(
		publishTarballs(tarballs, async () => new Response(null, { status: 503 }), noPublish),
		/HTTP 503/,
	)
	// Exercise the CLI and its real subprocess argument construction offline.
	// The registry stub accepts GETs for these exact packages only.
	const lookupStub = join(scratch, 'registry.mjs')
	writeFileSync(lookupStub, `
globalThis.fetch = async (url) => {
	const allowed = ${JSON.stringify(names.map((name) => 'https://registry.npmjs.org/' + encodeURIComponent(name) + '/' + version))}
	if (!allowed.includes(url)) throw new Error('Unexpected registry lookup ' + url)
	return new Response(null, { status: 404 })
}
`)
	const callsFile = join(scratch, 'npm-args.jsonl')
	writeFileSync(join(scratch, 'npm'), `#!/usr/bin/env node
require('node:fs').appendFileSync(process.env.CALLS_FILE, JSON.stringify(process.argv.slice(2)) + '\\n')
`, { mode: 0o755 })
	execFileSync(process.execPath, [
		'--import', lookupStub, fileURLToPath(new URL('./publish-tarballs.mjs', import.meta.url)), ...tarballs,
	], { env: { ...process.env, PATH: scratch + ':' + process.env.PATH, CALLS_FILE: callsFile } })
	assert.deepEqual(readFileSync(callsFile, 'utf8').trim().split('\n').map((line) => JSON.parse(line)), tarballs.map((tarball) => [
		'publish', tarball, '--registry=https://registry.npmjs.org', '--provenance', '--access', 'public', '--ignore-scripts',
	]))

})

test('retry policy matches the finite registry model for every two-package state', async (t) => {
	const scratch = mkdtempSync(join(tmpdir(), 'guillotine-retry-model-'))
	t.after(() => rmSync(scratch, { recursive: true, force: true }))
	t.mock.method(console, 'log', () => {})
	mkdirSync(join(scratch, 'package'))
	const release = ['platform', 'sdk'].map((name) => {
		const manifest = { name, version: '1.0.0' }
		writeFileSync(join(scratch, 'package/package.json'), JSON.stringify(manifest))
		const tarball = join(scratch, name + '.tgz')
		execFileSync('tar', ['-czf', tarball, '-C', scratch, 'package'])
		const integrity = 'sha512-' + createHash('sha512').update(readFileSync(tarball)).digest('base64')
		return { manifest, tarball, integrity }
	})
	const states = ['absent', 'same', 'different', 'unavailable']
	const seed = 0x61f3
	let random = seed
	// Include every two-package state and longer sequences from a replayable seed.
	const cases = states.flatMap((first) => states.map((second) => [first, second]))
	for (let i = 0; i < 32; i++) {
		random = (Math.imul(random, 1664525) + 1013904223) >>> 0
		const length = 1 + (random % 8)
		cases.push(Array.from({ length }, () => {
			random = (Math.imul(random, 1664525) + 1013904223) >>> 0
			return states[random >>> 30]
		}))
	}
	for (const initial of cases) {
		const calls = []
		let step = 0
		const tarballs = initial.map((_, index) => release[index % release.length].tarball)
		const lookup = async () => {
			const state = initial[step]
			const { manifest, integrity } = release[step++ % release.length]
			if (state === 'absent') return new Response(null, { status: 404 })
			if (state === 'unavailable') return new Response(null, { status: 503 })
			return Response.json({ ...manifest, dist: { integrity: state === 'same' ? integrity : 'sha512-other' } })
		}
		const blocked = initial.findIndex((state) => state === 'different' || state === 'unavailable')
		const prefix = blocked < 0 ? initial : initial.slice(0, blocked)
		const expected = tarballs.slice(0, prefix.length).filter((_, index) => prefix[index] === 'absent')
		const result = publishTarballs(tarballs, lookup, (tarball) => calls.push(tarball))
		const replay = 'seed=' + seed + ' states=' + initial.join(',')
		if (blocked < 0) await result
		else await assert.rejects(result, initial[blocked] === 'different' ? /differs/ : /HTTP 503/, replay)
		assert.deepEqual(calls, expected, replay)
		assert.equal(step, blocked < 0 ? initial.length : blocked + 1, replay)
	}
})

for (const [target, extension] of [
	['darwin-arm64', 'dylib'],
	['darwin-x64', 'dylib'],
	['linux-arm64-gnu', 'so'],
	['linux-x64-gnu', 'so'],
	['win32-x64-msvc', 'dll'],
]) {
	test(`${target} manifest selects the right host and packs both native exports`, (t) => {
		const sdk = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'))
		const source = readFileSync(new URL(`../npm/${target}/package.json`, import.meta.url), 'utf8')
		const manifest = JSON.parse(source)
		const [os, cpu] = target.split('-')
		assert.equal(manifest.name, `@tevm/guillotine-${target}`)
		assert.equal(manifest.version, sdk.version)
		assert.equal(sdk.optionalDependencies[manifest.name], manifest.version)
		assert.deepEqual(manifest.os, [os])
		assert.deepEqual(manifest.cpu, [cpu])
		if (os === 'linux') assert.deepEqual(manifest.libc, ['glibc'])

		// Exercise npm's actual files rules without needing a cross-compiled build.
		const scratch = mkdtempSync(join(tmpdir(), 'guillotine-pack-'))
		t.after(() => rmSync(scratch, { recursive: true, force: true }))
		writeFileSync(join(scratch, 'package.json'), source)
		const binaries = ['guillotine.node', `libguillotine_ffi.${extension}`]
		for (const file of binaries) {
			assert.equal(manifest.exports[`./${file}`], `./${file}`)
			writeFileSync(join(scratch, file), file)
		}
		const [pack] = JSON.parse(
			execFileSync('npm', ['pack', '--dry-run', '--ignore-scripts', '--offline', '--json'], {
				cwd: scratch,
				encoding: 'utf8',
			}),
		)
		for (const file of binaries) {
			assert.ok(pack.files.some((entry) => entry.path === file), `${manifest.name} omits ${file}`)
		}
	})
}
