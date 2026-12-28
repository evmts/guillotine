import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'

const read = (path) => readFileSync(new URL(`../${path}`, import.meta.url), 'utf8')

test('unreleased chains module is marked as missing from the pinned tag', () => {
  const unreleased = read('src/pages/changelog.mdx').split('\n## ')[1]
  if (!unreleased.includes('`chains` module')) return
  const tag = read('src/pages/installation.mdx').match(/refs\/tags\/(v[\d.]+)\.tar\.gz/)[1]
  for (const page of ['installation', 'getting-started']) {
    assert.ok(read(`src/pages/${page}.mdx`).includes(`not in \`${tag}\``), page)
  }
})

test('getting-started filter selects every example', () => {
  const page = read('src/pages/getting-started.mdx')
  const names = [...page.matchAll(/^test "([^"]+)"/gm)].map((match) => match[1])
  const filter = page.match(/-Dtest-filter='([^']+)'/)[1]
  assert.equal(names.length, 4)
  assert.deepEqual(names.filter((name) => !name.includes(filter)), [])
})

test('binding guide names exactly the templates that deploy code', () => {
  const section = read('building-custom-sdks.md').split('\n## Binding templates\n')[1].split('\n## ')[0]
  const [intro, ...templates] = section.split('\n### ')
  const deploying = templates
    .filter((template) => template.includes('guillotine_set_code'))
    .map((template) => template.match(/^\w+/)[0])
  const claimed = intro.match(/The (\w+) and (\w+) templates\s+deploy code/)
  assert.deepEqual(claimed?.slice(1), deploying)
})

test('C ABI version and export count agree across pages', () => {
  const sdk = read('building-custom-sdks.md')
  const status = read('src/pages/status.mdx').match(/`(\d+)` exported symbols, C ABI v(\d+)/)
  assert.equal(status[1], sdk.match(/verifies its (\d+) exports/)[1])
  assert.equal(status[2], sdk.match(/complete C ABI v1–v(\d+)/)[1])
  const tiers = sdk.match(/^### Execution tiers .*\(C ABI v(\d+)\)$/m)[1]
  const blockStm = read('src/pages/index.mdx').match(/`evm\.block`, C ABI v(\d+)/)[1]
  assert.equal(tiers, blockStm)
})

test('status describes Amsterdam as a preview', () => {
  const status = read('src/pages/status.mdx')
  assert.doesNotMatch(status, /does not\s+support that\s+fork/)
  assert.match(status, /Amsterdam support is a preview/)
})

test('README links to the Lean totals instead of copying them', () => {
  const row = read('README.md').split('\n').find((line) => line.startsWith('| `zig build verify-lean`'))
  assert.doesNotMatch(row, /\d+` theorems/)
  assert.match(row, /status\.mdx/)
})
