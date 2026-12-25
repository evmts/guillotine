import assert from 'node:assert/strict'
import path from 'node:path'
import test from 'node:test'
import { runEngines } from '../engines.mjs'
import { buildReport, format, loadEngines } from '../first-divergence.mjs'
import { blobBaseFee, toJob } from '../fixture.mjs'

const stub = (name, env = {}) => ({ name, interpreter: name, adapter: 'test/stub-engine.mjs', env })
const to = '0x00000000000000000000000000000000000000aa'
const sender = '0x00000000000000000000000000000000000000bb'
const fixture = {
  env: { currentNumber: '0x01', currentTimestamp: '0x03e8', currentCoinbase: sender, currentGasLimit: '0x989680' },
  pre: { [to]: { nonce: '0x01', balance: '0x00', code: '0x6001600255', storage: {} }, [sender]: { nonce: '0x00', balance: '0xde0b6b3a7640000', code: '0x', storage: {} } },
  transaction: { to, sender, data: ['0x0001'], gasLimit: ['0x0186a0'], value: ['0x00'], gasPrice: '0x0a' },
  post: { Cancun: [{ indexes: { data: 0, gas: 0, value: 0 }, state: { [to]: { storage: { '0x02': '0x01' } } } }] },
}

test('fixture gas excludes intrinsic gas and out-of-model cases say why', () => {
  const { job } = toJob('x', fixture, 'Cancun')
  assert.equal(job.gas, String(100000 - 21000 - 4 - 16))
  assert.equal(BigInt(job.pre[sender].balance), 10n ** 18n - 1_000_000n)
  assert.equal(BigInt(job.pre[sender].nonce), 1n)
  assert.match(toJob('x', fixture, 'Osaka').skip, /no Osaka/)
  assert.match(toJob('x', { ...fixture, transaction: { ...fixture.transaction, to: '' } }, 'Cancun').skip, /creation/)
})

test('crash, hang and refusal are reported per engine and never count as agreement', async () => {
  const { job, post } = toJob('x', fixture, 'Cancun')
  const specs = [stub('good'), stub('crash', { STUB: 'crash' }), stub('hang', { STUB: 'hang' }), stub('refuse', { STUB: 'refuse' }),
    { name: 'missing', interpreter: 'missing', unavailable: 'no build' }]
  const answers = (await runEngines(specs.filter((s) => !s.unavailable), [job], 3000)).get('x')
  const report = buildReport({ caseId: 'x', fork: 'Cancun', job, post, specs, answers })
  assert.deepEqual(report.engines.map((e) => e.status), ['ran', 'error', 'error', 'unsupported-case', 'unsupported-build'])
  assert.match(report.engines[2].reason, /timed out/)
  assert.equal(report.verdict, 'insufficient')
  assert.equal(report.engines[0].storageMatchesFixture, true)
})

test('a disagreement is located and rendered end to end', async () => {
  const { job, post } = toJob('x', fixture, 'Cancun')
  const specs = [stub('good'), stub('other', { STUB: 'gas' })]
  const answers = (await runEngines(specs, [job], 10000)).get('x')
  const report = buildReport({ caseId: 'x', fork: 'Cancun', job, post, specs, answers })
  assert.deepEqual([report.divergence.step, report.divergence.field], [1, 'gas'])
  assert.match(format(report), /first disagreement: step 1, field "gas"/)
})

test('blob base fee follows EIP-4844', () => {
  assert.equal(blobBaseFee(0n, 'Cancun'), 1n)
  assert.equal(blobBaseFee(2314058n, 'Cancun'), 2n)
  assert.equal(blobBaseFee(2314057n, 'Cancun'), 1n)
})

test('engine config paths come from the environment and missing ones fail loudly', () => {
  assert.equal(loadEngines('[{"name":"${X}/a"}]', { X: '/p' })[0].name, '/p/a')
  assert.throws(() => loadEngines('["${X}"]', {}), /environment variable X/)
})
