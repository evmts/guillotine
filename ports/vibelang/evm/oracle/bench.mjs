// Verified, interleaved EVM execution timings. All engines must implement
// "run CASE" and "bench CASE ROUNDS". Only the engines' execution timers count.
// node oracle/bench.mjs ZIG NATIVE BUN CASE... > results.json
import { createHash } from "node:crypto"
import { execFileSync } from "node:child_process"
import { readFileSync } from "node:fs"
import { arch, cpus, loadavg, platform, release } from "node:os"
import { basename } from "node:path"

const [zig, native, bun, ...cases] = process.argv.slice(2)
if (!cases.length) throw Error("need Zig oracle, native engine, Bun engine, and at least one .case")
const warmup = Number(process.env.WARMUP ?? 5)
const processes = Number(process.env.PROCESSES ?? 6)
const rounds = Number(process.env.ROUNDS ?? 20)
for (const n of [warmup, processes, rounds]) if (!Number.isSafeInteger(n) || n < 1) throw Error("invalid repeat count")
const digest = data => createHash("sha256").update(data).digest("hex")
const targets = { zig, native, bun }
if (process.env.BASELINE) targets.baseline = process.env.BASELINE
const engines = Object.keys(targets)
const run = (name, args) => execFileSync(targets[name], args, { maxBuffer: 128 << 20, timeout: 180000, stdio: ["ignore", "pipe", "pipe"] })
const report = { platform: platform(), release: release(), arch: arch(), cpu: cpus()[0]?.model,
  warmup, processes, rounds, units: "ns", started: new Date().toISOString(), initialLoad: loadavg(),
  binaries: Object.fromEntries(engines.map(k => [k, digest(readFileSync(targets[k]))])), cases: [] }

for (const file of cases) {
  const want = run("zig", ["run", file])
  if (!want.length || !/^(tx |[01] |system )/m.test(want.toString())) throw Error("no execution in " + file)
  for (const name of engines.slice(1)) {
    if (!want.equals(run(name, ["run", file]))) throw Error(name + " output mismatch in " + file)
  }
  const raw = Object.fromEntries(engines.map(k => [k, []]))
  // Rotate the process order, so the first and last slots visit each engine.
  for (let i = 0; i < processes; i++) {
    for (let j = 0; j < engines.length; j++) {
      const name = engines[(i + j) % engines.length]
      const ns = run(name, ["bench", file, String(rounds + warmup)]).toString().trim().split(/\s+/).map(Number)
      if (ns.length !== rounds + warmup || ns.some(t => !Number.isSafeInteger(t) || t <= 0)) {
        throw Error(name + " returned invalid timings in " + file)
      }
      raw[name].push(ns)
    }
  }
  const summary = {}
  for (const name of engines) {
    const xs = raw[name].flatMap(a => a.slice(warmup)).sort((a, b) => a - b)
    const quantile = q => {
      const at = (xs.length - 1) * q, i = Math.floor(at)
      return xs[i] + (at - i) * (xs[Math.ceil(at)] - xs[i])
    }
    const median = quantile(0.5)
    summary[name] = { p25: quantile(0.25), median, p75: quantile(0.75), relativeToZig: median / (summary.zig?.median ?? median) }
  }
  report.cases.push({ case: basename(file), input: digest(readFileSync(file)), output: digest(want), summary, raw })
}
report.finalLoad = loadavg()
report.finished = new Date().toISOString()
console.log(JSON.stringify(report, null, 2))
