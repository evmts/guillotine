import assert from 'node:assert/strict'
import test from 'node:test'
import { compareTraces, matchesPost, storageFromTrace } from '../compare.mjs'

const s = (pc, op, gas, stack = [], depth = 1) => ({ pc, op, gas, depth, stack })
const run = (engine, steps, extra = {}) => ({ engine, steps, success: true, output: '0x', ...extra })
const firstDivergence = (runs) => compareTraces(runs).divergence
const base = [s(0, 'PUSH1', 100), s(2, 'PUSH1', 97, ['0x1']), s(4, 'ADD', 94, ['0x1', '0x2']), s(5, 'PUSH1', 91, ['0x3'])]

test('identical traces agree', () => assert.equal(firstDivergence([run('a', base), run('b', base)]), null))

test('reports the earliest differing step and groups engines, without naming a culprit', () => {
  const bad = structuredClone(base)
  bad[2].gas = 90; bad[3].stack = ['0x4']
  const d = firstDivergence([run('a', base), run('b', bad), run('c', base)])
  assert.deepEqual([d.kind, d.step, d.field], ['step', 2, 'gas'])
  assert.deepEqual(d.groups, [{ value: 94, engines: ['a', 'c'] }, { value: 90, engines: ['b'] }])
  assert.equal(d.previous.pc, 2)
})

test('an implicit trailing STOP is not a disagreement', () => {
  assert.equal(firstDivergence([run('a', base), run('b', [...base, s(7, 'STOP', 88, ['0x3', '0x0'])])]), null)
})

test('a trace that ends early is reported at the first missing step', () => {
  const longer = [...base, s(7, 'STOP', 88, ['0x3', '0x0'])]
  const d = firstDivergence([run('a', longer), run('b', base.slice(0, 2))])
  assert.deepEqual([d.kind, d.step, d.field], ['length', 2, 'trace-end'])
  assert.deepEqual(d.groups, [{ value: 'continues', engines: ['a'] }, { value: 'ended', engines: ['b'] }])
})

test('equal steps with different outcomes are reported as an outcome', () => {
  const d = firstDivergence([run('a', base), run('b', base, { success: false })])
  assert.deepEqual([d.kind, d.field], ['outcome', 'success'])
})

test('storage oracle compares numerically, ignores zeros, and abstains on nested frames', () => {
  const store = run('a', [s(0, 'SSTORE', 9, ['0x5', '0x0']), s(1, 'SSTORE', 8, ['0x0', '0x1'])])
  assert.deepEqual(storageFromTrace(store, { '0x01': '0x07' }), { '0x0': '0x5' })
  assert.equal(matchesPost(store, { '0x01': '0x07' }, { '0x00': '0x05' }), true)
  assert.equal(matchesPost(store, {}, { '0x00': '0x06' }), false)
  assert.equal(matchesPost({ ...store, success: false }, { '0x01': '0x07' }, { '0x01': '0x07' }), true)
  assert.equal(matchesPost(run('a', [s(0, 'CALL', 9), s(0, 'SSTORE', 8, ['0x1', '0x1'], 2)]), {}, {}), null)
})

test('a frame-ending step only one tracer reports becomes a note when everything after it matches', () => {
  const call = s(0, 'CALL', 100, ['0x1'])
  const after = s(1, 'ISZERO', 40, ['0x0'])
  const failing = s(0, 'REVERT', 60, [], 2)
  const { divergence, notes } = compareTraces([run('a', [call, failing, after]), run('b', [call, after])])
  assert.equal(divergence, null)
  assert.deepEqual([notes.length, notes[0].reportedBy, notes[0].omittedBy, notes[0].step.op], [1, ['a'], ['b'], 'REVERT'])
})

test('the same shape with different gas afterwards stays a disagreement', () => {
  const call = s(0, 'CALL', 100, ['0x1'])
  const { divergence, notes } = compareTraces([run('a', [call, s(0, 'REVERT', 60, [], 2), s(1, 'ISZERO', 40, ['0x0'])]), run('b', [call, s(1, 'ISZERO', 39, ['0x0'])])])
  assert.deepEqual([divergence.step, divergence.field, notes.length], [1, 'depth', 0])
})

test('a block the engine refused to enter is a note only if that frame failed', () => {
  const call = s(0, 'CALL', 100, ['0x1'])
  const after = s(1, 'ISZERO', 40, ['0x0'])
  const tail = (last) => [s(0, 'PUSH1', 60, [], 2), s(2, last, 57, ['0x1'], 2)]
  const failed = compareTraces([run('a', [call, ...tail('SWAP1'), after]), run('b', [call, after])])
  assert.deepEqual([failed.divergence, failed.notes[0].count], [null, 2])
  const returned = compareTraces([run('a', [call, ...tail('RETURN'), after]), run('b', [call, after])])
  assert.equal(returned.divergence.step, 1)
})
