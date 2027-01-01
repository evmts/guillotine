// Spawn adapters described by an engine config and collect one answer per job.
import { spawn } from 'node:child_process'
import path from 'node:path'
import readline from 'node:readline'
import { fileURLToPath } from 'node:url'

const here = path.dirname(fileURLToPath(import.meta.url))

function runEngine(spec, jobs, timeoutMs) {
  return new Promise((resolve) => {
    const answers = new Map()
    const child = spawn(spec.runtime ?? process.execPath, [path.resolve(here, spec.adapter)], {
      env: { ...process.env, ...spec.env, ENGINE_LABEL: spec.name }, stdio: ['pipe', 'pipe', 'pipe'],
    })
    let stderr = ''
    let timedOut = false
    const timer = setTimeout(() => { timedOut = true; child.kill('SIGKILL') }, timeoutMs)
    child.stderr.on('data', (d) => { stderr = (stderr + d).slice(-2000) })
    child.stdin.on('error', () => {})
    const lines = readline.createInterface({ input: child.stdout })
    lines.on('line', (line) => {
      try { const a = JSON.parse(line); if (a.id !== undefined) answers.set(a.id, a) } catch { stderr = (stderr + line).slice(-2000) }
    })
    child.on('close', (code, signal) => {
      clearTimeout(timer)
      const why = timedOut ? `timed out after ${timeoutMs} ms` : `exited ${signal ?? code}: ${stderr.trim()}`
      resolve(jobs.map((j) => answers.get(j.id) ?? { id: j.id, engine: spec.name, error: `no answer; adapter ${why}` }))
    })
    for (const j of jobs) child.stdin.write(`${JSON.stringify(j)}\n`)
    child.stdin.end()
  })
}

/** Map of job id -> array of per-engine answers, in config order. */
export async function runEngines(specs, jobs, timeoutMs = 60_000) {
  const all = await Promise.all(specs.map((s) => runEngine(s, jobs, timeoutMs)))
  return new Map(jobs.map((j, i) => [j.id, all.map((a) => a[i])]))
}
