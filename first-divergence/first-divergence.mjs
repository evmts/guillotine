#!/usr/bin/env node
// Run one execution-spec state-test case on several engines and report the first disagreement.
// Exit: 0 all traces agree, 1 disagreement found, 2 usage error or fewer than two engines produced a trace.
import fs from 'node:fs'
import { parseArgs } from 'node:util'
import { compareTraces, matchesPost } from './compare.mjs'
import { runEngines } from './engines.mjs'
import { toJob } from './fixture.mjs'

export function buildReport({ caseId, fork, job, post, specs, answers }) {
  const engines = specs.map((s) => {
    const base = { name: s.name, source: s.source, interpreter: s.interpreter }
    if (s.unavailable) return { ...base, status: 'unsupported-build', reason: s.unavailable }
    const a = answers.find((x) => x.engine === s.name)
    if (!a || a.error) return { ...base, status: 'error', reason: a?.error ?? 'no answer' }
    if (a.unsupported) return { ...base, status: 'unsupported-case', reason: a.unsupported }
    return { ...base, status: 'ran', steps: a.steps.length, success: a.success, output: a.output, halt: a.halt,
      storageMatchesFixture: matchesPost(a, job.pre[job.to].storage, post?.[job.to]?.storage) }
  })
  const ran = answers.filter((a) => a.steps)
  const interpreters = [...new Set(engines.filter((e) => e.status === 'ran').map((e) => e.interpreter))]
  return { case: caseId, fork, engines, independentInterpreters: interpreters,
    ...(ran.length < 2 ? { verdict: 'insufficient', notes: [], divergence: null } : { verdict: 'compared', ...compareTraces(ran) }) }
}

export function format(r) {
  const lines = [`case  ${r.case}`, `fork  ${r.fork}`, '']
  for (const e of r.engines) {
    const oracle = { true: 'storage matches fixture', false: 'STORAGE DIFFERS FROM FIXTURE', null: 'storage not derivable from trace' }
    lines.push(`${e.status.padEnd(17)} ${e.name} [${e.interpreter ?? '?'}] ` +
      (e.status === 'ran' ? `${e.steps} steps, success=${e.success}, ${oracle[e.storageMatchesFixture]}` : e.reason))
  }
  lines.push('', `independent interpreters: ${r.independentInterpreters.join(', ') || 'none'}`)
  if (r.verdict === 'insufficient') return [...lines, 'RESULT insufficient: fewer than two engines produced a trace'].join('\n')
  for (const n of r.notes) lines.push(`note  tracer reporting only: ${n.omittedBy.join(', ')} omitted ${n.count} frame-ending step(s) from pc=${n.step.pc} ${n.step.op} depth=${n.step.depth}`)
  const d = r.divergence
  if (!d) return [...lines, 'RESULT all traces agree'].join('\n')
  const show = (s) => (s ? `pc=${s.pc} ${s.op} depth=${s.depth} gas=${s.gas} stack(top last)=[${s.stack.slice(-4).join(', ')}]` : 'none')
  lines.push(`RESULT first disagreement: ${d.kind === 'outcome' ? 'final outcome' : `step ${d.step}`}, field "${d.field}"`,
    `  last agreed step: ${show(d.previous)}`)
  for (const g of d.groups) lines.push(`  ${g.engines.join(', ')}: ${JSON.stringify(g.value)}`, ...(d.at?.[g.engines[0]] ? [`    next: ${show(d.at[g.engines[0]])}`] : []))
  return lines.join('\n')
}

/** Parse an engine config, replacing ${NAME} with the environment variable NAME. */
export function loadEngines(text, env = process.env) {
  return JSON.parse(text.replace(/\$\{(\w+)\}/g, (_, name) => {
    if (env[name] === undefined) throw new Error(`engine config needs the environment variable ${name}`)
    return JSON.stringify(env[name]).slice(1, -1)
  }))
}

async function main() {
  const { values: v } = parseArgs({ options: { fixture: { type: 'string' }, case: { type: 'string' }, fork: { type: 'string' },
    engines: { type: 'string' }, timeout: { type: 'string', default: '60000' }, json: { type: 'boolean' } } })
  if (!v.fixture || !v.engines || !v.fork) throw new Error('usage: first-divergence.mjs --fixture F --fork FORK --engines CONFIG [--case ID] [--timeout MS] [--json]')
  const tests = JSON.parse(fs.readFileSync(v.fixture))
  const caseId = v.case ?? Object.keys(tests).find((k) => tests[k].post?.[v.fork])
  if (!tests[caseId]) throw new Error(`case not found: ${caseId}`)
  const { job, post, skip } = toJob(caseId, tests[caseId], v.fork)
  if (skip) throw new Error(`case is outside the single-call model: ${skip}`)
  const specs = loadEngines(fs.readFileSync(v.engines, 'utf8'))
  const runnable = specs.filter((s) => !s.unavailable)
  const answers = runnable.length ? (await runEngines(runnable, [job], Number(v.timeout))).get(caseId) : []
  const report = buildReport({ caseId, fork: v.fork, job, post, specs, answers })
  console.log(v.json ? JSON.stringify(report, null, 1) : format(report))
  process.exitCode = report.verdict === 'insufficient' ? 2 : report.divergence ? 1 : 0
}
if (import.meta.main ?? process.argv[1]?.endsWith('first-divergence.mjs')) main().catch((e) => { console.error(e.message); process.exitCode = 2 })
