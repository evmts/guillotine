#!/usr/bin/env node
/**
 * guillotine-foundry: run a Foundry project's unit, fuzz and invariant tests on
 * the Guillotine EVM with one command.
 *
 *   node scripts/guillotine-foundry.mjs --project <dir> --runs 10000 --threads 8
 *
 * Steps:
 *   1. `forge build --root <project>` (skip with --no-build).
 *   2. Build `zig-out/bin/guillotine-foundry` in ReleaseFast when it is missing
 *      (force with --rebuild, or point GUILLOTINE_FOUNDRY_BIN at a binary).
 *   3. Run the binary with the remaining arguments and exit with its status.
 *
 * `--evmc` builds the EVMC v12 plugin instead and prints how EVMC hosts load it.
 */
import { spawnSync } from "node:child_process"
import { existsSync } from "node:fs"
import { homedir } from "node:os"
import { delimiter, dirname, join, resolve } from "node:path"
import { fileURLToPath, pathToFileURL } from "node:url"

export const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..")

export const usage = `Usage: guillotine-foundry [wrapper options] [accelerator options]

Wrapper options:
  --no-build       Do not run \`forge build\`; use the artifacts already in out/
  --rebuild        Rebuild zig-out/bin/guillotine-foundry before running
  --forge <path>   Foundry's forge binary (default: FOUNDRY_FORGE, ~/.foundry/bin/forge, PATH)
  --evmc           Build the EVMC v12 plugin and print how to load it; runs no tests
  -h, --help       Show this help, then the accelerator's own options

Environment:
  GUILLOTINE_FOUNDRY_BIN   Prebuilt accelerator binary to run
  FOUNDRY_FORGE            Foundry's forge binary
  ZIG                      Zig 0.17.1 binary (default: zig on PATH)
`

/** Split wrapper flags from the arguments passed through to the accelerator. */
export function parseArgs(argv) {
  const options = { build: true, rebuild: false, evmc: false, help: false, forge: null, project: ".", rest: [] }
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === "--no-build") options.build = false
    else if (arg === "--rebuild") options.rebuild = true
    else if (arg === "--evmc") options.evmc = true
    else if (arg === "-h" || arg === "--help") options.help = true
    else if (arg === "--forge") {
      i += 1
      if (i >= argv.length) throw new Error("--forge needs a path")
      options.forge = argv[i]
    } else if (arg.startsWith("--forge=")) options.forge = arg.slice("--forge=".length)
    else {
      if (arg === "--project" && i + 1 < argv.length) options.project = argv[i + 1]
      else if (arg.startsWith("--project=")) options.project = arg.slice("--project=".length)
      options.rest.push(arg)
    }
  }
  return options
}

/**
 * Whether `forge --version` output comes from Foundry. Other tools install a
 * binary named `forge`; Foundry prints `forge Version: 1.5.1-stable` (1.x) or
 * `forge 0.2.0 (<commit> <timestamp>)` (0.x).
 */
export function isFoundryVersion(output) {
  const first = output.trimStart().split("\n")[0]
  return /^forge Version: \d/.test(first) || /^forge \d+\.\d+\.\d+\S* \(/.test(first)
}

/** The first candidate that is Foundry's forge, or null. */
export function findForge(explicit, env = process.env) {
  const candidates = []
  if (explicit) candidates.push(explicit)
  if (env.FOUNDRY_FORGE) candidates.push(env.FOUNDRY_FORGE)
  candidates.push(join(env.HOME ?? homedir(), ".foundry", "bin", "forge"))
  for (const dir of (env.PATH ?? "").split(delimiter)) if (dir) candidates.push(join(dir, "forge"))
  for (const candidate of candidates) {
    if (!existsSync(candidate)) continue
    const probe = spawnSync(candidate, ["--version"], { encoding: "utf8", timeout: 15000 })
    if (probe.status === 0 && isFoundryVersion(probe.stdout)) return candidate
  }
  return null
}

function run(command, args, options = {}) {
  const result = spawnSync(command, args, { stdio: "inherit", ...options })
  if (result.error) throw new Error(`cannot run ${command}: ${result.error.message}`)
  return result.status ?? 1
}

function zig(args) {
  const status = run(process.env.ZIG ?? "zig", ["build", ...args], { cwd: repoRoot })
  if (status !== 0) throw new Error(`zig build ${args.join(" ")} failed with status ${status}`)
}

/** Path of the accelerator binary, building it when needed. */
export function ensureBinary(rebuild, env = process.env) {
  if (env.GUILLOTINE_FOUNDRY_BIN) {
    if (!existsSync(env.GUILLOTINE_FOUNDRY_BIN)) throw new Error(`GUILLOTINE_FOUNDRY_BIN does not exist: ${env.GUILLOTINE_FOUNDRY_BIN}`)
    return env.GUILLOTINE_FOUNDRY_BIN
  }
  const binary = join(repoRoot, "zig-out", "bin", "guillotine-foundry")
  if (rebuild || !existsSync(binary)) zig(["foundry-accel-build", "-Doptimize=ReleaseFast"])
  return binary
}

function buildEvmc() {
  zig(["evmc", "-Doptimize=ReleaseFast"])
  const library = join(repoRoot, "zig-out", "lib", process.platform === "darwin" ? "libguillotine_evmc.dylib" : "libguillotine_evmc.so")
  if (!existsSync(library)) throw new Error(`zig build evmc did not produce ${library}`)
  process.stdout.write(`EVMC v12 plugin: ${library}
Entry symbol:    evmc_create_guillotine

Load it from any EVMC host, for example:
  evmc run --vm ${library} 6001600201
  evmone-statetest --vm ${library} <fixtures>

forge cannot load this plugin: Foundry links revm statically and has no EVMC or
VM plugin interface. To run Foundry tests on Guillotine, drop --evmc.
`)
}

export function main(argv) {
  const options = parseArgs(argv)
  if (options.evmc) {
    buildEvmc()
    return 0
  }
  if (options.help) process.stdout.write(`${usage}\n`)
  if (options.build && !options.help) {
    const forge = findForge(options.forge)
    if (!forge) throw new Error("Foundry's forge was not found. Install Foundry (https://getfoundry.sh), pass --forge <path>, or pass --no-build to use existing artifacts.")
    const status = run(forge, ["build", "--root", resolve(options.project)])
    if (status !== 0) throw new Error(`forge build failed with status ${status}`)
  }
  return run(ensureBinary(options.rebuild), options.help ? ["--help"] : options.rest)
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  try {
    process.exit(main(process.argv.slice(2)))
  } catch (error) {
    process.stderr.write(`guillotine-foundry: ${error.message}\n`)
    process.exit(2)
  }
}
