// Pure trace comparison. No engine is treated as correct; the fixture's post-state is the only oracle.
const FIELDS = ['depth', 'pc', 'op', 'gas', 'stack']
const same = (a, b) => (Array.isArray(a) ? a.length === b.length && a.every((v, i) => v === b[i]) : a === b)

/** Group engines by equal values. Order: input order. */
export function group(entries) {
  const groups = []
  for (const [engine, value] of entries) {
    const g = groups.find((x) => same(x.value, value))
    if (g) g.engines.push(engine); else groups.push({ value, engines: [engine] })
  }
  return groups
}

const stepsEqual = (a, b) => a === b || (a && b && FIELDS.every((f) => same(a[f], b[f])))
const NORMAL_END = new Set(['STOP', 'RETURN', 'REVERT', 'SELFDESTRUCT'])

/** Number of steps from i to the end of its frame that a tracer may leave out, or 0. */
function omittable(steps, i) {
  const { depth } = steps[i]
  let end = i
  while (steps[end + 1]?.depth === depth) end++
  if (steps[end + 1]?.depth > depth) return 0
  // One step: an implicit STOP, or an instruction that fails its stack check.
  // Several: only when the frame then fails, so everything it did is rolled back.
  return end === i || !NORMAL_END.has(steps[end].op) ? end - i + 1 : 0
}

/**
 * Tracers disagree about reporting how a frame ends. Some omit the failing instruction; an engine that
 * checks gas and stack per basic block omits the whole block it refused to enter. When skipping such a
 * tail makes every trace identical again (position, gas, and stack), it is a reporting difference.
 * It is returned as a note, never dropped.
 */
function realign(runs, at) {
  const here = runs.map((r, n) => r.steps[at[n]])
  for (const [m, g] of here.entries()) {
    const count = g ? omittable(runs[m].steps, at[m]) : 0
    if (!count) continue
    const next = at.map((i, n) => (stepsEqual(here[n], g) ? i + omittable(runs[n].steps, i) : i))
    const landed = runs.map((r, n) => r.steps[next[n]])
    if (landed.every((s) => stepsEqual(s, landed[0]))) {
      const reported = runs.filter((_, n) => next[n] !== at[n]).map((r) => r.engine)
      return { next, note: { reportedBy: reported, omittedBy: runs.map((r) => r.engine).filter((e) => !reported.includes(e)), count, step: g } }
    }
  }
  return null
}

/** { divergence, notes }: the first execution disagreement (or null) and any reporting differences before it. */
export function compareTraces(runs) {
  const notes = []
  let at = runs.map(() => 0)
  let previous = null
  while (runs.some((r, n) => at[n] < r.steps.length)) {
    const here = runs.map((r, n) => r.steps[at[n]])
    if (here.every((s) => stepsEqual(s, here[0]))) { previous = here[0]; at = at.map((i) => i + 1); continue }
    const skip = realign(runs, at)
    if (skip) { notes.push(skip.note); at = skip.next; continue }
    const live = runs.map((r, n) => [r.engine, here[n]]).filter(([, s]) => s)
    const position = Object.fromEntries(runs.map((r, n) => [r.engine, at[n]]))
    for (const field of FIELDS) {
      const groups = group(live.map(([engine, s]) => [engine, s[field]]))
      if (groups.length > 1) return { notes, divergence: { kind: 'step', step: at[0], position, field, groups, previous,
        at: Object.fromEntries(live) } }
    }
    const groups = group(runs.map((r, n) => [r.engine, here[n] ? 'continues' : 'ended']))
    return { notes, divergence: { kind: 'length', step: at[0], position, field: 'trace-end', groups, previous, at: Object.fromEntries(live) } }
  }
  for (const field of ['success', 'output']) {
    const groups = group(runs.map((r) => [r.engine, r[field]]))
    if (groups.length > 1) return { notes, divergence: { kind: 'outcome', step: at[0], field, groups, previous, at: null } }
  }
  return { notes, divergence: null }
}

/** Storage of the called contract implied by its trace, or null when nested frames ran code and make it ambiguous. */
export function storageFromTrace(run, initial) {
  const storage = new Map(Object.entries(initial).map(([k, v]) => [BigInt(k), BigInt(v)]))
  if (run.success) for (const s of run.steps) {
    if (s.depth !== 1) return null
    if (s.op === 'SSTORE') storage.set(BigInt(s.stack.at(-1)), BigInt(s.stack.at(-2)))
  }
  return Object.fromEntries([...storage].filter(([, v]) => v !== 0n).sort(([a], [b]) => (a < b ? -1 : 1)).map(([k, v]) => [`0x${k.toString(16)}`, `0x${v.toString(16)}`]))
}
export function matchesPost(run, initial, expected) {
  if (!expected) return null
  const actual = storageFromTrace(run, initial)
  if (!actual) return null
  const want = Object.entries(expected).map(([k, v]) => [BigInt(k), BigInt(v)]).filter(([, v]) => v !== 0n)
  return want.length === Object.keys(actual).length && want.every(([k, v]) => BigInt(actual[`0x${k.toString(16)}`] ?? 0) === v)
}
