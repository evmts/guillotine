// Offline regression: replays traces recorded from the real engines on the reduced fixture.
import assert from 'node:assert/strict'
import fs from 'node:fs'
import test from 'node:test'
import { buildReport } from '../first-divergence.mjs'
import { toJob } from '../fixture.mjs'

const read = (f) => JSON.parse(fs.readFileSync(new URL(`../fixtures/${f}`, import.meta.url)))
const id = 'create2-nonempty-storage'

test('recorded traces first disagree right after CREATE2, and the fixture sides with the rejecting engines', () => {
  const recorded = read(`${id}.traces.json`)
  const { job, post } = toJob(id, read(`${id}.json`)[id], 'Cancun')
  const r = buildReport({ caseId: id, fork: 'Cancun', job, post, specs: recorded.engines, answers: recorded.answers })
  assert.deepEqual([r.divergence.step, r.divergence.previous.op, r.divergence.field], [5, 'CREATE2', 'gas'])
  assert.deepEqual(r.divergence.groups.map((g) => g.engines), [['guillotine-mini@main', 'zevm@0.2.0', 'tevm@main-host', 'guillotine@0.1.1'], ['tevm@next.149']])
  assert.deepEqual(r.engines.map((e) => e.storageMatchesFixture), [true, true, false, true, true])
  assert.deepEqual(r.independentInterpreters, ['guillotine-mini', 'EthereumJS', 'guillotine'])
})
